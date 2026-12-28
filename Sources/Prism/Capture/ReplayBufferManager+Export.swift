import AVFoundation
import CoreMedia
import Darwin
import Foundation
import os

extension ReplayBufferManager {
    // MARK: - Snapshot Export & Segment Selection

    /// Generates a unique timestamped replay file URL in `directory`.
    public static func makeReplayURL(in directory: URL, now: Date = Date()) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        let base = "Prism Replay \(formatter.string(from: now))"
        var candidate = directory.appendingPathComponent("\(base).mp4")
        var suffix = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(base) (\(suffix)).mp4")
            suffix += 1
        }
        return candidate
    }

    func exportSnapshotLocked(
        to outputDirectory: URL,
        state: WriterState,
        completion: @escaping @Sendable (Result<URL, Error>) -> Void
    ) {
        dispatchPrecondition(condition: .onQueue(writerQueue))
        let drops = fastState.withLock { $0.drops }
        PrismLog.replay.notice(
            "Instant Replay save drop summary: total=\(drops.total) backlog=\(drops.backlogCap) sparePrep=\(drops.sparePreparing) sinkNotReady=\(drops.sinkNotReady) backpressure=\(drops.encoderBackpressure) writerMismatch=\(drops.writerMismatch) nonMonotonic=\(drops.nonMonotonicPTS) gpuFailed=\(drops.gpuFailed)"
        )
        let targetSecs = Double(state.targetDurationSeconds)
        let chosen = Self.selectRecentSegments(from: state.completedSegments, targetDurationSeconds: targetSecs)
        guard let first = chosen.first, let last = chosen.last else {
            state.isSavingReplay = false
            let err = NSError(
                domain: "Prism.ReplayBuffer",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Not enough buffered video yet to save a replay."]
            )
            completion(.failure(err))
            return
        }

        // Pre-flight free disk space before copying segments into temporary export scratch.
        let totalSegmentBytes: Int64 = chosen.reduce(0) { sum, seg in
            let size = (try? seg.url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return sum + Int64(max(0, size))
        }
        let tempRequired = max(RecordingManager.criticalLowDiskSpaceBytes, totalSegmentBytes)
        let outputRequired = max(RecordingManager.criticalLowDiskSpaceBytes, totalSegmentBytes)
        let hasTempSpace = RecordingManager.hasSufficientDiskSpace(
            at: FileManager.default.temporaryDirectory,
            minimumBytes: tempRequired
        )
        let hasOutputSpace = RecordingManager.hasSufficientDiskSpace(
            at: outputDirectory,
            minimumBytes: outputRequired
        )
        guard hasTempSpace && hasOutputSpace else {
            state.isSavingReplay = false
            let err = NSError(
                domain: "Prism.ReplayBuffer",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Not enough free disk space to save Instant Replay."]
            )
            completion(.failure(err))
            return
        }

        // Copy segment files to a private snapshot folder so rolling pruning can't delete them during export.
        let exportScratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrismReplayExport-\(UUID().uuidString)", isDirectory: true)
        var copiedURLs: [URL] = []
        do {
            try FileManager.default.createDirectory(
                at: exportScratch,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            for (idx, seg) in chosen.enumerated() {
                let dst = exportScratch.appendingPathComponent("part-\(idx).mp4")
                try FileManager.default.copyItem(at: seg.url, to: dst)
                copiedURLs.append(dst)
            }
            try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        } catch {
            try? FileManager.default.removeItem(at: exportScratch)
            state.isSavingReplay = false
            completion(.failure(error))
            return
        }

        let audioStart = first.startPTS
        let audioEnd = CMTimeAdd(last.startPTS, last.duration)
        let boxedAudioSnapshot = UncheckedSendableBox<[CMSampleBuffer]>(
            state.hasAudio
                ? state.audioHistory.filter { buffer in
                    let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
                    let end = CMTimeAdd(pts, CMSampleBufferGetDuration(buffer))
                    return end > audioStart && pts < audioEnd
                }
                : []
        )
        let segmentStarts = chosen.map(\.startPTS)
        let outputURL = Self.makeReplayURL(in: outputDirectory)
        let wantsAudio = state.hasAudio
        let issueLock = audioIssueLock
        state.isSavingReplay = false

        Task.detached(priority: .userInitiated) {
            defer { try? FileManager.default.removeItem(at: exportScratch) }
            do {
                var audioURL: URL?
                var audioIssue: String?
                if wantsAudio {
                    let audioSnapshot = boxedAudioSnapshot.value
                    if audioSnapshot.isEmpty {
                        audioIssue = "no audio was received while buffering"
                    } else {
                        let url = exportScratch.appendingPathComponent("audio.mov")
                        audioIssue = await Self.encodeAudioTrack(audioSnapshot, start: audioStart, end: audioEnd, to: url)
                        if audioIssue == nil {
                            audioURL = url
                        }
                    }
                }
                let finalAudioIssue = audioIssue
                issueLock.withLock { $0 = finalAudioIssue }
                try await Self.stitchSegments(
                    segmentURLs: copiedURLs,
                    segmentStarts: segmentStarts,
                    audioURL: audioURL,
                    audioStart: audioStart,
                    maxDurationSeconds: targetSecs,
                    outputURL: outputURL
                )
                if let finalAudioIssue {
                    PrismLog.replay.warning(
                        "Instant Replay exported without audio (\(finalAudioIssue, privacy: .private)): path=\(outputURL.path, privacy: .private)"
                    )
                } else {
                    PrismLog.replay.info("Instant Replay exported: path=\(outputURL.path, privacy: .private)")
                }
                completion(.success(outputURL))
            } catch {
                PrismLog.replay.error(
                    "Instant Replay export failed: error=\(error.localizedDescription, privacy: .private) path=\(outputURL.path, privacy: .private)"
                )
                completion(.failure(error))
            }
        }
    }

    /// Pure helper selecting the newest segments needed to cover `targetDurationSeconds`.
    public static func selectRecentSegments(
        durations: [Double],
        targetDurationSeconds: Double
    ) -> Range<Int> {
        guard !durations.isEmpty else { return 0..<0 }
        var total: Double = 0
        var startIdx = durations.count
        for i in stride(from: durations.count - 1, through: 0, by: -1) {
            total += max(0, durations[i])
            startIdx = i
            if total >= targetDurationSeconds {
                break
            }
        }
        return startIdx..<durations.count
    }

    private static func selectRecentSegments(
        from segments: [CompletedSegment],
        targetDurationSeconds: Double
    ) -> [CompletedSegment] {
        let range = selectRecentSegments(
            durations: segments.map(\.durationSeconds),
            targetDurationSeconds: targetDurationSeconds
        )
        return Array(segments[range])
    }

    // MARK: - Audio History & Continuous AAC Encoding

    /// Copies an LPCM sample buffer's data into a private block buffer. Returns nil for non-PCM.
    static func deepCopyPCM(_ sampleBuffer: CMSampleBuffer) -> CMSampleBuffer? {
        guard let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM,
              let source = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            return nil
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let sampleCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard pts.isValid, pts.isNumeric, sampleCount > 0 else { return nil }

        var copiedBlock: CMBlockBuffer?
        guard CMBlockBufferCreateContiguous(
            allocator: kCFAllocatorDefault,
            sourceBuffer: source,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: 0,
            flags: kCMBlockBufferAlwaysCopyDataFlag,
            blockBufferOut: &copiedBlock
        ) == kCMBlockBufferNoErr, let copiedBlock else {
            return nil
        }

        var copy: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: copiedBlock,
            formatDescription: format,
            sampleCount: sampleCount,
            presentationTimeStamp: pts,
            packetDescriptions: nil,
            sampleBufferOut: &copy
        ) == noErr else {
            return nil
        }
        return copy
    }

    func appendAudioHistoryLocked(_ buffer: CMSampleBuffer, state: WriterState) {
        dispatchPrecondition(condition: .onQueue(writerQueue))
        let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
        if let last = state.audioHistory.last, pts <= CMSampleBufferGetPresentationTimeStamp(last) {
            return
        }
        state.audioHistory.append(buffer)

        // Keep a little more than the longest clip that can be saved from the current segments.
        let keepSeconds = Double(state.targetDurationSeconds) + 2 * segmentDurationSeconds + 2
        let cutoff = CMTimeSubtract(pts, CMTime(seconds: keepSeconds, preferredTimescale: 48_000))
        var dropCount = 0
        while dropCount < state.audioHistory.count - 1,
              CMSampleBufferGetPresentationTimeStamp(state.audioHistory[dropCount]) < cutoff {
            dropCount += 1
        }
        if dropCount > 0 {
            state.audioHistory.removeFirst(dropCount)
        }
    }

    private struct PCMFormatKey: Hashable {
        let sampleRate: Double
        let channels: UInt32
        let bitsPerChannel: UInt32
        let formatFlags: UInt32
        let bytesPerFrame: UInt32

        init?(sampleBuffer: CMSampleBuffer) {
            guard let format = CMSampleBufferGetFormatDescription(sampleBuffer),
                  let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
                  asbd.mFormatID == kAudioFormatLinearPCM else {
                return nil
            }
            self.sampleRate = asbd.mSampleRate
            self.channels = asbd.mChannelsPerFrame
            self.bitsPerChannel = asbd.mBitsPerChannel
            self.formatFlags = asbd.mFormatFlags
            self.bytesPerFrame = asbd.mBytesPerFrame
        }
    }

    /// AVAssetWriter's SampleBufferProcessor allocates its AudioBufferList from the first
    /// buffer's PCM layout; a mid-stream format change (e.g. interleaved <-> planar at device
    /// startup) fails with kCMSampleBufferError_ArrayTooSmall (-12737). Returns the dominant format.
    private static func selectDominantPCMFormat(_ buffers: [CMSampleBuffer]) -> [CMSampleBuffer]? {
        var counts: [PCMFormatKey: Int] = [:]
        var lastIndex: [PCMFormatKey: Int] = [:]
        for (idx, buffer) in buffers.enumerated() {
            if let key = PCMFormatKey(sampleBuffer: buffer) {
                counts[key, default: 0] += 1
                lastIndex[key] = idx
            }
        }
        guard let targetFormat = counts.max(by: { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value < rhs.value }
            return (lastIndex[lhs.key] ?? -1) < (lastIndex[rhs.key] ?? -1)
        })?.key else {
            return nil
        }
        let homogeneous = buffers.filter { PCMFormatKey(sampleBuffer: $0) == targetFormat }
        let skippedCount = buffers.count - homogeneous.count
        if skippedCount > 0 {
            PrismLog.replay.warning(
                "Instant Replay skipped \(skippedCount) mismatched-format PCM audio buffer(s) before encode"
            )
        }
        return homogeneous
    }

    /// Writes `fillSeconds` of silence starting at `silenceStart` in bounded chunks.
    /// Returns the updated `writtenEnd` on success, or an error string on failure.
    private static func appendSilenceGap(
        fillSeconds: Double,
        from silenceStart: CMTime,
        formatDescription: CMAudioFormatDescription,
        asbd: AudioStreamBasicDescription,
        sampleTimescale: CMTimeScale,
        sink: any SampleBufferSink,
        writer: AVAssetWriter
    ) async -> Result<CMTime, ReplaySilenceError> {
        let maxSilentChunkFrames = 4096
        var remainingFrames = Int((fillSeconds * asbd.mSampleRate).rounded())
        var silencePTS = silenceStart
        while remainingFrames > 0 {
            let chunkFrames = min(remainingFrames, maxSilentChunkFrames)
            guard let silentBuffer = makeSilentPCMBuffer(
                formatDescription: formatDescription,
                asbd: asbd,
                frameCount: chunkFrames,
                pts: silencePTS
            ) else {
                return .failure(ReplaySilenceError("could not allocate silence buffer for audio gap"))
            }
            do {
                try await sink.appendAsync(silentBuffer, writer: writer)
            } catch {
                return .failure(ReplaySilenceError("audio encoding stopped (\(writer.error?.localizedDescription ?? error.localizedDescription))"))
            }
            silencePTS = CMTimeAdd(silencePTS, CMTime(value: CMTimeValue(chunkFrames), timescale: sampleTimescale))
            remainingFrames -= chunkFrames
        }
        return .success(silencePTS)
    }

    private struct ReplaySilenceError: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    /// Encodes the buffered PCM into one continuous lossless LPCM track whose time 0 is `start`,
    /// padding late starts and real mid-clip gaps (> 5 ms, including skipped mismatched-format buffers)
    /// with silence so downstream AAC encoding preserves exact capture-clock A/V sync without injecting
    /// ticks on small device-clock timestamp wobble.
    /// Returns nil on success, or why it failed.
    static func encodeAudioTrack(
        _ buffers: [CMSampleBuffer],
        start: CMTime,
        end: CMTime,
        to url: URL
    ) async -> String? {
        guard let homogeneousBuffers = selectDominantPCMFormat(buffers),
              let firstBuffer = homogeneousBuffers.first,
              let pcmFormatDesc = CMSampleBufferGetFormatDescription(firstBuffer),
              let pcmASBD = CMAudioFormatDescriptionGetStreamBasicDescription(pcmFormatDesc)?.pointee,
              pcmASBD.mSampleRate.isFinite, pcmASBD.mSampleRate > 0,
              pcmASBD.mChannelsPerFrame > 0, pcmASBD.mBytesPerFrame > 0 else {
            return "no valid PCM audio buffers were available"
        }

        try? FileManager.default.removeItem(at: url)
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        } catch {
            return "could not create the audio file (\(error.localizedDescription))"
        }
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: pcmSettings)
        guard let sink = AssetWriterBridge.makeSampleBufferSink(
            writer: writer,
            input: input,
            expectsRealTime: false
        ) else {
            return "the PCM audio writer is unavailable"
        }
        do {
            try AssetWriterBridge.start(writer, errorDomain: "Prism.ReplayBuffer")
        } catch {
            return "the audio writer did not start (\(writer.error?.localizedDescription ?? error.localizedDescription))"
        }
        writer.startSession(atSourceTime: start)

        let sampleRate = pcmASBD.mSampleRate
        let sampleTimescale = CMTimeScale(max(1, Int32(sampleRate.rounded())))
        // Capture timestamps wobble slightly (converted between device clocks). Filling tiny steps
        // would insert audible ticks into continuous audio, so only real gaps (> 5 ms, e.g. a lost
        // 256-frame buffer at 48 kHz) are filled. A late start has no prior sound and is always filled.
        let gapThresholdSeconds = 0.005
        var expectedNextPTS = start
        // Tracks where the next sample actually lands in the file so wobble cannot accumulate drift.
        var writtenEnd = start
        var hasWrittenAudio = false

        for buffer in homogeneousBuffers {
            let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
            guard pts.isValid, pts.isNumeric else { continue }
            if end.isValid, end.isNumeric, pts >= end {
                break
            }

            let gapEnd = (end.isValid && end.isNumeric) ? CMTimeMinimum(pts, end) : pts
            let gapSeconds = CMTimeGetSeconds(CMTimeSubtract(gapEnd, expectedNextPTS))
            let fillSeconds = CMTimeGetSeconds(CMTimeSubtract(gapEnd, writtenEnd))
            if gapSeconds.isFinite, fillSeconds.isFinite, fillSeconds > 0,
               gapSeconds > (hasWrittenAudio ? gapThresholdSeconds : 0) {
                switch await appendSilenceGap(
                    fillSeconds: fillSeconds,
                    from: writtenEnd,
                    formatDescription: pcmFormatDesc,
                    asbd: pcmASBD,
                    sampleTimescale: sampleTimescale,
                    sink: sink,
                    writer: writer
                ) {
                case .success(let newEnd):
                    expectedNextPTS = gapEnd
                    writtenEnd = newEnd
                case .failure(let error):
                    return error.message
                }
            }

            do {
                try await sink.appendAsync(buffer, writer: writer)
            } catch {
                return "audio encoding stopped (\(writer.error?.localizedDescription ?? error.localizedDescription))"
            }

            let rawDuration = CMSampleBufferGetDuration(buffer)
            let bufferDuration: CMTime
            if rawDuration.isValid, rawDuration.isNumeric, CMTimeGetSeconds(rawDuration) > 0 {
                bufferDuration = rawDuration
            } else {
                let sampleCount = CMSampleBufferGetNumSamples(buffer)
                bufferDuration = CMTime(value: CMTimeValue(max(0, sampleCount)), timescale: sampleTimescale)
            }
            let bufferEnd = CMTimeAdd(pts, bufferDuration)
            // The writer trims what lies before `start`, so the first buffer may count only in part.
            writtenEnd = hasWrittenAudio || pts >= start
                ? CMTimeAdd(writtenEnd, bufferDuration)
                : CMTimeMaximum(bufferEnd, start)
            hasWrittenAudio = true
            if bufferEnd.isValid, bufferEnd.isNumeric, bufferEnd > expectedNextPTS {
                expectedNextPTS = bufferEnd
            }
        }
        sink.finish()
        writer.endSession(atSourceTime: end)
        await writer.finishWriting()
        guard writer.status == .completed else {
            return "audio encoding failed (\(writer.error?.localizedDescription ?? "unknown error"))"
        }
        return nil
    }

    /// Allocates a bounded silent LPCM `CMSampleBuffer` matching `formatDescription` / `asbd`
    /// (supports both interleaved and non-interleaved/planar PCM layouts).
    private static func makeSilentPCMBuffer(
        formatDescription: CMAudioFormatDescription,
        asbd: AudioStreamBasicDescription,
        frameCount: Int,
        pts: CMTime
    ) -> CMSampleBuffer? {
        guard frameCount > 0, asbd.mBytesPerFrame > 0, asbd.mChannelsPerFrame > 0 else { return nil }
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let planes = isNonInterleaved ? Int(asbd.mChannelsPerFrame) : 1
        let (planeBytes, planeOverflow) = frameCount.multipliedReportingOverflow(by: Int(asbd.mBytesPerFrame))
        guard !planeOverflow, planeBytes > 0 else { return nil }
        let (totalBytes, totalOverflow) = planeBytes.multipliedReportingOverflow(by: planes)
        guard !totalOverflow, totalBytes > 0 else { return nil }

        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: totalBytes,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: totalBytes,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block
        ) == kCMBlockBufferNoErr, let block else {
            return nil
        }

        // Unsigned 8-bit PCM silence is 0x80; signed integer and IEEE float silence is 0x00.
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isSigned = (asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0
        let fillByte: CChar = (!isFloat && !isSigned && asbd.mBitsPerChannel == 8) ? CChar(bitPattern: 0x80) : 0
        guard CMBlockBufferFillDataBytes(
            with: fillByte,
            blockBuffer: block,
            offsetIntoDestination: 0,
            dataLength: totalBytes
        ) == kCMBlockBufferNoErr else {
            return nil
        }

        var sampleBuffer: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: formatDescription,
            sampleCount: frameCount,
            presentationTimeStamp: pts,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        ) == noErr else {
            return nil
        }
        return sampleBuffer
    }

    // MARK: - Passthrough Stitching

    /// Joins segment files by passthrough, using each segment's own audio track if it has one.
    public static func stitchSegments(
        segmentURLs: [URL],
        maxDurationSeconds: Double,
        outputURL: URL
    ) async throws {
        try await stitchSegments(
            segmentURLs: segmentURLs,
            segmentStarts: nil,
            audioURL: nil,
            audioStart: nil,
            maxDurationSeconds: maxDurationSeconds,
            outputURL: outputURL
        )
    }

    /// Joins segment files by passthrough. With `audioURL`, audio comes from that single
    /// continuous track (time 0 = `audioStart`), placed against each segment's capture-clock start
    /// so A/V sync holds even if a segment is missing.
    static func stitchSegments(
        segmentURLs: [URL],
        segmentStarts: [CMTime]?,
        audioURL: URL?,
        audioStart: CMTime?,
        maxDurationSeconds: Double,
        outputURL: URL
    ) async throws {
        let (composition, exportRange) = try await makeComposition(
            segmentURLs: segmentURLs,
            segmentStarts: segmentStarts,
            audioURL: audioURL,
            audioStart: audioStart,
            maxDurationSeconds: maxDurationSeconds
        )
        try? FileManager.default.removeItem(at: outputURL)
        try await writeComposition(composition, range: exportRange, to: outputURL)
    }

    /// Lossless intermediate format so the audio is AAC-encoded only once, by the final writer.
    private static var pcmSettings: [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
    }

    /// Writes the composition with `AVAssetWriter`: video by passthrough, audio encoded to AAC here.
    /// `AVAssetExportSession` passthrough drops the AAC encoder-delay (`elst`/`sgpd`) info, which
    /// makes non-Apple players play the audio 44 ms late, and cannot sample-accurately trim leading audio.
    private static func writeComposition(
        _ composition: AVMutableComposition,
        range: CMTimeRange,
        to outputURL: URL
    ) async throws {
        func failure(_ message: String, _ underlying: Error?) -> Error {
            underlying ?? NSError(domain: "Prism.ReplayBuffer", code: 6, userInfo: [NSLocalizedDescriptionKey: message])
        }
        let reader = try AVAssetReader(asset: composition)
        reader.timeRange = range
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true

        var pipes: [UncheckedSendableBox<(output: AVAssetReaderTrackOutput, sink: any SampleBufferSink)>] = []
        for track in composition.tracks where !track.timeRange.isEmpty {
            let isVideo = track.mediaType == .video
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: isVideo ? nil : pcmSettings)
            output.alwaysCopiesSampleData = false
            let input: AVAssetWriterInput
            if isVideo {
                let hint = try await track.load(.formatDescriptions).first
                input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: hint)
            } else {
                input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            }
            guard reader.canAdd(output),
                  let sink = AssetWriterBridge.makeSampleBufferSink(writer: writer, input: input, expectsRealTime: false) else {
                throw failure("Could not set up the replay export.", nil)
            }
            reader.add(output)
            pipes.append(UncheckedSendableBox((output, sink)))
        }
        guard !pipes.isEmpty else {
            throw failure("Replay contained no playable tracks.", nil)
        }

        guard reader.startReading() else { throw failure("Could not read the replay.", reader.error) }
        let boxedWriter = UncheckedSendableBox(writer)
        do {
            try AssetWriterBridge.start(writer, errorDomain: "Prism.ReplayBuffer")
            writer.startSession(atSourceTime: range.start)
            // Feed video and audio tracks concurrently so AVAssetWriter interleaving cannot stall.
            try await withThrowingTaskGroup(of: Void.self) { group in
                for pipe in pipes {
                    group.addTask {
                        do {
                            while let sample = pipe.value.output.copyNextSampleBuffer() {
                                guard CMSampleBufferGetNumSamples(sample) > 0 else { continue }
                                try await pipe.value.sink.appendAsync(sample, writer: boxedWriter.value)
                            }
                            pipe.value.sink.finish()
                        } catch {
                            // Unblocks the other track if it is waiting on writer interleaving.
                            boxedWriter.value.cancelWriting()
                            throw error
                        }
                    }
                }
                try await group.waitForAll()
            }
            guard reader.status == .completed else { throw failure("Could not read the replay.", reader.error) }
            writer.endSession(atSourceTime: range.end)
            await writer.finishWriting()
            guard writer.status == .completed else { throw failure("Replay export failed.", writer.error) }
        } catch {
            reader.cancelReading()
            if writer.status == .writing { writer.cancelWriting() }
            try? FileManager.default.removeItem(at: outputURL)
            throw error
        }
    }

    /// Builds the replay timeline (no file I/O) and the range to export.
    static func makeComposition(
        segmentURLs: [URL],
        segmentStarts: [CMTime]?,
        audioURL: URL?,
        audioStart: CMTime?,
        maxDurationSeconds: Double
    ) async throws -> (AVMutableComposition, CMTimeRange) {
        let composition = AVMutableComposition()
        guard let compVideo = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw NSError(
                domain: "Prism.ReplayBuffer",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Could not create composition video track."]
            )
        }
        var compAudio: AVMutableCompositionTrack?
        func audioTrack() -> AVMutableCompositionTrack? {
            if compAudio == nil {
                compAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            }
            return compAudio
        }

        // An AVAssetTrack does not keep its asset alive, and inserting from a track whose asset is
        // gone fails (-12780). So the audio asset is held for the whole function, not just this block.
        var sharedAudioAsset: AVURLAsset?
        var sharedAudioTrack: AVAssetTrack?
        var sharedAudioRange = CMTimeRange.zero
        if let audioURL, audioStart != nil {
            let audioAsset = AVURLAsset(url: audioURL)
            sharedAudioAsset = audioAsset
            if let track = try await audioAsset.loadTracks(withMediaType: .audio).first {
                sharedAudioTrack = track
                sharedAudioRange = try await track.load(.timeRange)
            }
        }

        var cursor = CMTime.zero
        // Keep every segment's AVURLAsset alive until composition assembly completes (an AVAssetTrack
        // does not retain its owning asset, so early ARC release can cause insertTimeRange -12780).
        var segmentAssets: [AVURLAsset] = []
        segmentAssets.reserveCapacity(segmentURLs.count)
        // (composition position, length, capture-clock start) of each segment that made it in.
        var placed: [(at: CMTime, duration: CMTime, captureStart: CMTime)] = []
        for (index, url) in segmentURLs.enumerated() {
            let asset = AVURLAsset(url: url)
            segmentAssets.append(asset)
            let duration = try await asset.load(.duration)
            guard duration.isValid, CMTimeGetSeconds(duration) > 0.01 else { continue }
            let videoTracks = try await asset.loadTracks(withMediaType: .video)
            guard let vTrack = videoTracks.first else { continue }
            // The video track defines each segment's length.
            let videoRange = try await vTrack.load(.timeRange)
            let timeRange = (videoRange.duration.isValid && CMTimeGetSeconds(videoRange.duration) > 0.01)
                ? videoRange
                : CMTimeRange(start: .zero, duration: duration)
            try compVideo.insertTimeRange(timeRange, of: vTrack, at: cursor)

            if sharedAudioTrack != nil, let starts = segmentStarts, index < starts.count {
                placed.append((at: cursor, duration: timeRange.duration, captureStart: starts[index]))
            } else if sharedAudioTrack == nil, let aTrack = try await asset.loadTracks(withMediaType: .audio).first {
                let audioRange = try await aTrack.load(.timeRange).intersection(timeRange)
                if !audioRange.isEmpty {
                    let offset = CMTimeSubtract(audioRange.start, timeRange.start)
                    do {
                        try audioTrack()?.insertTimeRange(audioRange, of: aTrack, at: CMTimeAdd(cursor, offset))
                    } catch {
                        PrismLog.replay.warning(
                            "Could not insert per-segment audio track for segment \(index): \(error.localizedDescription, privacy: .private)"
                        )
                    }
                }
            }
            cursor = CMTimeAdd(cursor, timeRange.duration)
        }

        if let sharedAudioTrack, let audioStart, let firstPlaced = placed.first {
            // Segments are normally back to back; then the audio goes in as one unbroken range,
            // so the saved file has no audio joins at all. Only if a segment is missing is it
            // placed slice by slice against each segment's capture time (keeps sync).
            let tolerance = CMTime(value: 1, timescale: 1000)
            var contiguous = true
            for i in placed.indices.dropFirst() {
                let expected = CMTimeAdd(placed[i - 1].captureStart, placed[i - 1].duration)
                if CMTimeAbsoluteValue(CMTimeSubtract(placed[i].captureStart, expected)) > tolerance {
                    contiguous = false
                    break
                }
            }
            let pieces = contiguous
                ? [(at: firstPlaced.at, duration: cursor, captureStart: firstPlaced.captureStart)]
                : placed
            for piece in pieces {
                let sliceStart = CMTimeSubtract(piece.captureStart, audioStart)
                let slice = CMTimeRange(start: sliceStart, duration: piece.duration).intersection(sharedAudioRange)
                guard !slice.isEmpty else { continue }
                let offset = CMTimeSubtract(slice.start, sliceStart)
                try audioTrack()?.insertTimeRange(slice, of: sharedAudioTrack, at: CMTimeAdd(piece.at, offset))
            }
        }

        guard CMTimeGetSeconds(cursor) > 0.05 else {
            throw NSError(
                domain: "Prism.ReplayBuffer",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "Buffered replay segments contained no playable video."]
            )
        }

        // Trim leading excess so the saved clip is at most `maxDurationSeconds`.
        let totalSecs = CMTimeGetSeconds(cursor)
        let trimStart = totalSecs > maxDurationSeconds
            ? CMTime(seconds: totalSecs - maxDurationSeconds, preferredTimescale: 600)
            : .zero
        let exportRange = CMTimeRange(start: trimStart, duration: CMTimeSubtract(cursor, trimStart))
        withExtendedLifetime((sharedAudioAsset, segmentAssets)) {}
        return (composition, exportRange)
    }

    // MARK: - Stale Session Sweep

    /// Sweeps orphaned `$TMPDIR/PrismReplay/*` and `$TMPDIR/PrismReplayExport-*` directories left
    /// behind by crashed sessions. Skips `excluding`, any directory whose `owner.pid` is still alive,
    /// and any directory whose latest modification (directory or child file) is newer than `maxAgeSeconds`.
    static func sweepStaleReplayDirectories(
        excluding activeDir: URL?,
        maxAgeSeconds: TimeInterval = 3600,
        baseDirectory: URL = FileManager.default.temporaryDirectory
    ) {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-maxAgeSeconds)
        let excludedPath = activeDir?.standardizedFileURL.path

        func isOwnerAlive(in dir: URL) -> Bool {
            let pidURL = dir.appendingPathComponent("owner.pid")
            guard let text = try? String(contentsOf: pidURL, encoding: .utf8),
                  let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)),
                  pid > 0 else {
                return false
            }
            if kill(pid, 0) == 0 {
                return true
            }
            return errno == EPERM
        }

        func latestActivityDate(in dir: URL) -> Date? {
            let keys: Set<URLResourceKey> = [.contentModificationDateKey]
            var newest = (try? dir.resourceValues(forKeys: keys))?.contentModificationDate
            if let children = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(keys), options: []) {
                for child in children {
                    if let mtime = (try? child.resourceValues(forKeys: keys))?.contentModificationDate,
                       newest.map({ mtime > $0 }) ?? true {
                        newest = mtime
                    }
                }
            }
            return newest
        }

        func consider(_ candidate: URL) {
            if let excludedPath, candidate.standardizedFileURL.path == excludedPath {
                return
            }
            if isOwnerAlive(in: candidate) {
                return
            }
            guard let latest = latestActivityDate(in: candidate), latest < cutoff else {
                return
            }
            try? fm.removeItem(at: candidate)
        }

        let replayRoot = baseDirectory.appendingPathComponent("PrismReplay", isDirectory: true)
        if let sessions = try? fm.contentsOfDirectory(at: replayRoot, includingPropertiesForKeys: nil, options: []) {
            for session in sessions {
                consider(session)
            }
        }
        if let tmpItems = try? fm.contentsOfDirectory(at: baseDirectory, includingPropertiesForKeys: nil, options: []) {
            for item in tmpItems where item.lastPathComponent.hasPrefix("PrismReplayExport-") {
                consider(item)
            }
        }
    }
}

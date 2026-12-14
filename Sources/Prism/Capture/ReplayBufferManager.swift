import AVFoundation
import CoreMedia
import Darwin
import Foundation
import os
import VideoToolbox

/// Hardware-accelerated rolling clip buffer ("Instant Replay").
///
/// Video is encoded into short rolling `.mp4` segments (default 5 s each) on a dedicated serial
/// queue with a bounded pending-frame backlog, so `videoQueue` and the live preview are never
/// stalled. Audio is *not* encoded per segment: separately encoded AAC streams can't be joined
/// without a decoder glitch (an audible tick) at every join. Instead the raw PCM of the last
/// buffered window is kept, and saving encodes it once as a single continuous track, then joins
/// the video segments by passthrough (no video re-encoding).
///
/// Synchronization:
/// - `fastState`, `audioIssueLock`, `activeExportCountLock` (`OSAllocatedUnfairLock`): guard
///   cross-thread arming/backlog state, `lastSaveAudioIssue`, and in-flight export counts.
/// - `writerQueue` (serial `DispatchQueue`): guards `sessionDir`, `activeWriter`, `activeVideoSink`,
///   `activeVideoPixelSink`, `activeSegmentURL`, `activeSegmentStartPTS`, `lastVideoPTS`,
///   `lastVideoDuration`, `segmentIndex`, `completedSegments`, `sourceFormat`, `audioHistory`,
///   `targetDurationSeconds`, `bitrateMbps`, `codec`, `hasAudio`, `includeEffects`, `processedWidth`,
///   `processedHeight`, `colorSpaceMode`, `hdrSignalDetected`, `detectedHDRMode`, `isSavingReplay`,
///   `hasSweptStaleDirectories`, `sessionGeneration`.
/// - Immutable after `init`: `segmentDurationSeconds`.
public final class ReplayBufferManager: @unchecked Sendable {
    public static let supportedDurations: [Int] = [15, 30, 60]
    public static let defaultSegmentDurationSeconds: Double = 5.0
    private static let maxPendingVideoFrames = 3
    private static let maxPendingProcessedFrames = 2
    /// Audio that is still in flight when a save is requested (capture audio lags video slightly).
    private static let saveAudioSettleSeconds: Double = 0.15

    private struct FastState: Sendable {
        var isArmed = false
        var pendingVideoFrames = 0
        var includeAudio = true
        var includeEffects = false
    }

    private struct CompletedSegment: Sendable {
        let url: URL
        /// Capture-clock time of the segment's first frame (audio is placed against this).
        let startPTS: CMTime
        let duration: CMTime
        var durationSeconds: Double { CMTimeGetSeconds(duration) }
    }

    /// Encoder settings taken from the first real frame (size, color tags, bit depth), so the
    /// replay matches the live signal instead of a guessed format.
    private struct SourceVideoFormat {
        let width: Int
        let height: Int
        let colorProperties: [String: String]?
        let isTenBit: Bool
    }

    private static var audioSettings: [String: Any] {
        [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 320_000
        ]
    }

    private let fastState = OSAllocatedUnfairLock(initialState: FastState())
    private let writerQueue = DispatchQueue(
        label: "com.prism.replay.writer",
        qos: .utility,
        autoreleaseFrequency: .workItem
    )

    private var sessionDir: URL?
    private var activeWriter: AVAssetWriter?
    private var activeVideoSink: (any SampleBufferSink)?
    private var activeVideoPixelSink: (any PixelBufferSink)?
    private var activeSegmentURL: URL?
    private var activeSegmentStartPTS: CMTime = .invalid
    private var lastVideoPTS: CMTime = .invalid
    private var lastVideoDuration = CMTime(value: 1, timescale: 60)
    private var segmentIndex: Int = 0
    private var completedSegments: [CompletedSegment] = []
    private var sourceFormat: SourceVideoFormat?
    /// Private copies of recent capture audio (already on the video clock), oldest first.
    private var audioHistory: [CMSampleBuffer] = []

    private var targetDurationSeconds: Int = 30
    private var segmentDurationSeconds: Double = ReplayBufferManager.defaultSegmentDurationSeconds
    private var bitrateMbps: Int = 20
    private var codec: RecordingCodec = .h264
    private var hasAudio: Bool = true
    private var includeEffects: Bool = false
    private var processedWidth: Int = 1920
    private var processedHeight: Int = 1080
    private var colorSpaceMode: ColorSpaceMode = .auto
    private var hdrSignalDetected: Bool = false
    private var detectedHDRMode: ColorSpaceMode?
    private var isSavingReplay = false
    private var hasSweptStaleDirectories = false
    /// Incremented on every teardown so in-flight segment finalizers or settle timers from a
    /// previous session cannot leak deleted segment URLs or state into a newer session.
    private var sessionGeneration: UInt64 = 0

    public var isArmed: Bool {
        fastState.withLock { $0.isArmed }
    }

    public var usesProcessedVideoFrames: Bool {
        fastState.withLock { $0.includeEffects }
    }

    private let audioIssueLock = OSAllocatedUnfairLock<String?>(initialState: nil)
    /// Why the most recent saved replay has no audio (nil when it has audio or audio is off).
    /// Set before the save's completion runs.
    public var lastSaveAudioIssue: String? {
        audioIssueLock.withLock { $0 }
    }

    private let activeExports = DispatchGroup()
    private let activeExportCountLock = OSAllocatedUnfairLock(initialState: 0)
    /// True while an Instant Replay snapshot/export is in progress.
    public var hasActiveExport: Bool {
        activeExportCountLock.withLock { $0 > 0 }
    }

    /// Invokes `completion` once all in-flight replay exports have finished.
    public func whenIdle(completion: @escaping @Sendable () -> Void) {
        activeExports.notify(queue: writerQueue) {
            completion()
        }
    }

    public init(segmentDurationSeconds: Double = ReplayBufferManager.defaultSegmentDurationSeconds) {
        self.segmentDurationSeconds = max(1.0, segmentDurationSeconds)
    }

    deinit {
        let dir = sessionDir
        if let dir {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    /// Generates a unique timestamped replay file URL in `directory`.
    public static func makeReplayURL(in directory: URL, now: Date = Date()) -> URL {
        let formatter = DateFormatter()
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

    /// Starts (or restarts) the rolling replay buffer. When `config.includeEffectsInRecordings` is
    /// `true`, frames are rendered through `MetalRenderer` at `width`×`height` (matching regular
    /// recordings); otherwise the raw encoder is sized from the first frame.
    public func start(
        width: Int,
        height: Int,
        hasAudio: Bool,
        durationSeconds: Int,
        config: RecordingConfig,
        hdrSignalDetected: Bool = false,
        detectedHDRMode: ColorSpaceMode? = nil
    ) {
        let clampedDuration = Self.supportedDurations.contains(durationSeconds) ? durationSeconds : 30
        let selectedCodec: RecordingCodec = (config.codec == .proRes422) ? .hevc : config.codec
        let selectedBitrate = max(6, min(config.effectiveBitrateMbps, 50))
        let includeAudio = hasAudio && config.includeAudio
        let useProcessed = config.includeEffectsInRecordings
        let outWidth = max(2, (width + 1) & ~1)
        let outHeight = max(2, (height + 1) & ~1)

        fastState.withLock { state in
            state.isArmed = true
            state.pendingVideoFrames = 0
            state.includeAudio = includeAudio
            state.includeEffects = useProcessed
        }

        writerQueue.async { [weak self] in
            guard let self else { return }
            self.teardownLocked(removeDirectory: true)
            if !self.hasSweptStaleDirectories {
                self.hasSweptStaleDirectories = true
                Self.sweepStaleReplayDirectories(excluding: nil)
            }

            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("PrismReplay", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let pidURL = dir.appendingPathComponent("owner.pid")
                try? "\(ProcessInfo.processInfo.processIdentifier)".write(to: pidURL, atomically: true, encoding: .utf8)
            } catch {
                PrismLog.replay.error(
                    "Instant Replay failed to create session directory: error=\(error.localizedDescription, privacy: .private) path=\(dir.path, privacy: .private)"
                )
                self.fastState.withLock { $0.isArmed = false }
                return
            }

            self.sessionDir = dir
            self.hasAudio = includeAudio
            self.includeEffects = useProcessed
            self.processedWidth = outWidth
            self.processedHeight = outHeight
            self.colorSpaceMode = config.colorSpaceMode
            self.hdrSignalDetected = hdrSignalDetected
            self.detectedHDRMode = detectedHDRMode
            self.targetDurationSeconds = clampedDuration
            self.bitrateMbps = selectedBitrate
            self.codec = selectedCodec
            self.segmentIndex = 0
            self.completedSegments.removeAll()
            self.sourceFormat = nil
            PrismLog.replay.info(
                "Instant Replay started: codec=\(selectedCodec.rawValue, privacy: .public) \(outWidth)x\(outHeight) bitrate=\(selectedBitrate)Mbps duration=\(clampedDuration)s processed=\(useProcessed) audio=\(includeAudio)"
            )
            // The first segment opens on the first frame.
        }
    }

    /// Disarms the rolling buffer and removes temporary segment files.
    public func stop(completion: (@Sendable () -> Void)? = nil) {
        fastState.withLock { state in
            state.isArmed = false
            state.pendingVideoFrames = 0
        }
        writerQueue.async { [weak self] in
            if self?.sessionDir != nil {
                PrismLog.replay.info("Instant Replay stopped")
            }
            self?.teardownLocked(removeDirectory: true)
            completion?()
        }
    }

    /// Non-blocking video frame ingress from `videoQueue` (bounded backlog; drops excess frames).
    public func appendVideoSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        let admitted = fastState.withLock { state -> Bool in
            guard state.isArmed, state.pendingVideoFrames < Self.maxPendingVideoFrames else {
                return false
            }
            state.pendingVideoFrames += 1
            return true
        }
        guard admitted else { return }

        nonisolated(unsafe) let retainedSample = sampleBuffer
        writerQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.fastState.withLock { state in
                    state.pendingVideoFrames = max(0, state.pendingVideoFrames - 1)
                }
            }
            guard self.fastState.withLock({ $0.isArmed }) else { return }
            self.handleVideoSampleLocked(retainedSample)
        }
    }

    /// Non-blocking processed GPU video frame ingress from `videoQueue` when
    /// `includeEffectsInRecordings` is enabled. Renders effects, LUTs, aspect ratio, and color
    /// pipeline offscreen into the active segment's pixel buffer pool.
    public func appendProcessedVideoFrame(sampleBuffer: CMSampleBuffer, renderer: MetalRenderer?) {
        guard let renderer,
              let srcPixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let duration = CMSampleBufferGetDuration(sampleBuffer)
        guard pts.isValid, pts.isNumeric else { return }

        let admitted = fastState.withLock { state -> Bool in
            guard state.isArmed, state.includeEffects,
                  state.pendingVideoFrames < Self.maxPendingProcessedFrames else {
                return false
            }
            state.pendingVideoFrames += 1
            return true
        }
        guard admitted else { return }

        nonisolated(unsafe) let srcBuffer = srcPixelBuffer
        writerQueue.async { [weak self] in
            guard let self else { return }
            var handedToGPU = false
            defer {
                if !handedToGPU {
                    self.fastState.withLock { state in
                        state.pendingVideoFrames = max(0, state.pendingVideoFrames - 1)
                    }
                }
            }
            guard self.fastState.withLock({ $0.isArmed && $0.includeEffects }) else { return }
            handedToGPU = self.handleProcessedVideoSampleLocked(
                source: srcBuffer,
                pts: pts,
                duration: duration,
                renderer: renderer
            )
        }
    }

    /// Non-blocking audio sample ingress from `audioQueue` (timestamps already on the video clock).
    public func appendAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        let shouldAccept = fastState.withLock { $0.isArmed && $0.includeAudio }
        guard shouldAccept else { return }

        // Copy the PCM now so capture buffers are never held for up to a minute.
        guard let copy = Self.deepCopyPCM(sampleBuffer) else { return }
        nonisolated(unsafe) let retainedCopy = copy
        writerQueue.async { [weak self] in
            guard let self, self.fastState.withLock({ $0.isArmed }) else { return }
            self.appendAudioHistoryLocked(retainedCopy)
        }
    }

    /// Finalizes the active segment and saves the most recent buffered clip (`durationSeconds`)
    /// into `outputDirectory`: video by passthrough, audio encoded once as one continuous track.
    public func saveReplay(
        to outputDirectory: URL,
        completion: @escaping @Sendable (Result<URL, Error>) -> Void
    ) {
        let countLock = activeExportCountLock
        let exportsGroup = activeExports
        countLock.withLock { $0 += 1 }
        exportsGroup.enter()
        let finishOnceFlag = OSAllocatedUnfairLock(initialState: false)
        let finish: @Sendable (Result<URL, Error>) -> Void = { result in
            let first = finishOnceFlag.withLock { done -> Bool in
                if done { return false }
                done = true
                return true
            }
            guard first else { return }
            countLock.withLock { $0 = max(0, $0 - 1) }
            exportsGroup.leave()
            completion(result)
        }

        writerQueue.async { [weak self] in
            guard let self else {
                finish(.failure(NSError(
                    domain: "Prism.ReplayBuffer",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Instant Replay buffer was released."]
                )))
                return
            }
            guard self.fastState.withLock({ $0.isArmed }), !self.isSavingReplay else {
                let err = NSError(
                    domain: "Prism.ReplayBuffer",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Instant Replay buffer is not active or already saving."]
                )
                finish(.failure(err))
                return
            }

            self.isSavingReplay = true
            let saveGen = self.sessionGeneration
            // Finalize the current in-progress segment so the saved clip reaches "right now".
            let boundary = self.lastVideoPTS.isValid
                ? CMTimeAdd(self.lastVideoPTS, self.lastVideoDuration)
                : CMTime.invalid
            self.rotateActiveSegmentLocked(boundary: boundary) { [weak self] in
                guard let self else {
                    finish(.failure(NSError(
                        domain: "Prism.ReplayBuffer",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "Instant Replay buffer was released."]
                    )))
                    return
                }
                guard self.sessionGeneration == saveGen else {
                    finish(.failure(NSError(
                        domain: "Prism.ReplayBuffer",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "Instant Replay was stopped before saving completed."]
                    )))
                    return
                }
                // Give audio that is still in flight a moment to arrive before taking the snapshot.
                self.writerQueue.asyncAfter(deadline: .now() + Self.saveAudioSettleSeconds) { [weak self] in
                    guard let self else {
                        finish(.failure(NSError(
                            domain: "Prism.ReplayBuffer",
                            code: 1,
                            userInfo: [NSLocalizedDescriptionKey: "Instant Replay buffer was released."]
                        )))
                        return
                    }
                    guard self.sessionGeneration == saveGen else {
                        finish(.failure(NSError(
                            domain: "Prism.ReplayBuffer",
                            code: 1,
                            userInfo: [NSLocalizedDescriptionKey: "Instant Replay was stopped before saving completed."]
                        )))
                        return
                    }
                    self.exportSnapshotLocked(to: outputDirectory, completion: finish)
                }
            }
        }
    }

    private func exportSnapshotLocked(
        to outputDirectory: URL,
        completion: @escaping @Sendable (Result<URL, Error>) -> Void
    ) {
        dispatchPrecondition(condition: .onQueue(writerQueue))
        let targetSecs = Double(targetDurationSeconds)
        let chosen = Self.selectRecentSegments(from: completedSegments, targetDurationSeconds: targetSecs)
        guard let first = chosen.first, let last = chosen.last else {
            isSavingReplay = false
            let err = NSError(
                domain: "Prism.ReplayBuffer",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Not enough buffered video yet to save a replay."]
            )
            completion(.failure(err))
            return
        }

        // Copy segment files to a private snapshot folder so rolling pruning can't delete them during export.
        let exportScratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrismReplayExport-\(UUID().uuidString)", isDirectory: true)
        var copiedURLs: [URL] = []
        do {
            try FileManager.default.createDirectory(at: exportScratch, withIntermediateDirectories: true)
            for (idx, seg) in chosen.enumerated() {
                let dst = exportScratch.appendingPathComponent("part-\(idx).mp4")
                try FileManager.default.copyItem(at: seg.url, to: dst)
                copiedURLs.append(dst)
            }
            try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        } catch {
            try? FileManager.default.removeItem(at: exportScratch)
            isSavingReplay = false
            completion(.failure(error))
            return
        }

        let audioStart = first.startPTS
        let audioEnd = CMTimeAdd(last.startPTS, last.duration)
        nonisolated(unsafe) let audioSnapshot: [CMSampleBuffer] = hasAudio
            ? audioHistory.filter { buffer in
                let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
                let end = CMTimeAdd(pts, CMSampleBufferGetDuration(buffer))
                return end > audioStart && pts < audioEnd
            }
            : []
        let segmentStarts = chosen.map(\.startPTS)
        let outputURL = Self.makeReplayURL(in: outputDirectory)
        let wantsAudio = hasAudio
        let issueLock = audioIssueLock
        isSavingReplay = false

        Task.detached(priority: .userInitiated) {
            defer { try? FileManager.default.removeItem(at: exportScratch) }
            do {
                var audioURL: URL?
                var audioIssue: String?
                if wantsAudio {
                    if audioSnapshot.isEmpty {
                        audioIssue = "no audio was received while buffering"
                    } else {
                        let url = exportScratch.appendingPathComponent("audio.m4a")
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

    // MARK: - Audio history (writerQueue only)

    /// Copies an LPCM sample buffer's data into a private block buffer. Returns nil for non-PCM.
    private static func deepCopyPCM(_ sampleBuffer: CMSampleBuffer) -> CMSampleBuffer? {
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

    private func appendAudioHistoryLocked(_ buffer: CMSampleBuffer) {
        dispatchPrecondition(condition: .onQueue(writerQueue))
        let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
        if let last = audioHistory.last, pts <= CMSampleBufferGetPresentationTimeStamp(last) {
            return
        }
        audioHistory.append(buffer)

        // Keep a little more than the longest clip that can be saved from the current segments.
        let keepSeconds = Double(targetDurationSeconds) + 2 * segmentDurationSeconds + 2
        let cutoff = CMTimeSubtract(pts, CMTime(seconds: keepSeconds, preferredTimescale: 48_000))
        var dropCount = 0
        while dropCount < audioHistory.count - 1,
              CMSampleBufferGetPresentationTimeStamp(audioHistory[dropCount]) < cutoff {
            dropCount += 1
        }
        if dropCount > 0 {
            audioHistory.removeFirst(dropCount)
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

    /// Encodes the buffered PCM into one continuous AAC track whose time 0 is `start`.
    /// Returns nil on success, or why it failed.
    static func encodeAudioTrack(
        _ buffers: [CMSampleBuffer],
        start: CMTime,
        end: CMTime,
        to url: URL
    ) async -> String? {
        // AVAssetWriter's AAC SampleBufferProcessor allocates its AudioBufferList from the first
        // buffer's PCM layout; a mid-stream format change (e.g. interleaved <-> planar at device
        // startup) fails with kCMSampleBufferError_ArrayTooSmall (-12737). Keep the dominant format.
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
            return "no valid PCM audio buffers were available"
        }
        let homogeneousBuffers = buffers.filter { PCMFormatKey(sampleBuffer: $0) == targetFormat }
        let skippedCount = buffers.count - homogeneousBuffers.count
        if skippedCount > 0 {
            PrismLog.replay.warning(
                "Instant Replay skipped \(skippedCount) mismatched-format PCM audio buffer(s) before AAC encode"
            )
        }

        try? FileManager.default.removeItem(at: url)
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
        } catch {
            return "could not create the audio file (\(error.localizedDescription))"
        }
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        guard let sink = AssetWriterBridge.makeSampleBufferSink(
            writer: writer,
            input: input,
            expectsRealTime: false
        ) else {
            return "the AAC encoder is unavailable"
        }
        do {
            try AssetWriterBridge.start(writer, errorDomain: "Prism.ReplayBuffer")
        } catch {
            return "the audio encoder did not start (\(writer.error?.localizedDescription ?? error.localizedDescription))"
        }
        writer.startSession(atSourceTime: start)

        for buffer in homogeneousBuffers {
            do {
                try await sink.appendAsync(buffer, writer: writer)
            } catch {
                return "audio encoding stopped (\(writer.error?.localizedDescription ?? error.localizedDescription))"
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

    // MARK: - Video segment writer (writerQueue only)

    private static let tenBitFormats: Set<OSType> = [
        kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
        kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
        kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
        kCVPixelFormatType_ARGB2101010LEPacked,
        kCVPixelFormatType_64RGBAHalf
    ]

    private static func sourceFormat(of pixelBuffer: CVPixelBuffer) -> SourceVideoFormat {
        // CoreVideo's color attachment values are the same strings AVVideoSettings expects.
        func attachment(_ key: CFString) -> String? {
            CVBufferCopyAttachment(pixelBuffer, key, nil) as? String
        }
        let primaries = attachment(kCVImageBufferColorPrimariesKey)
        let transfer = attachment(kCVImageBufferTransferFunctionKey)
        let matrix = attachment(kCVImageBufferYCbCrMatrixKey)
        var colorProperties: [String: String]?
        if let primaries, let transfer, let matrix {
            colorProperties = [
                AVVideoColorPrimariesKey: primaries,
                AVVideoTransferFunctionKey: transfer,
                AVVideoYCbCrMatrixKey: matrix
            ]
        }
        return SourceVideoFormat(
            width: CVPixelBufferGetWidth(pixelBuffer),
            height: CVPixelBufferGetHeight(pixelBuffer),
            colorProperties: colorProperties,
            isTenBit: tenBitFormats.contains(CVPixelBufferGetPixelFormatType(pixelBuffer))
        )
    }

    private func handleVideoSampleLocked(_ sampleBuffer: CMSampleBuffer) {
        dispatchPrecondition(condition: .onQueue(writerQueue))
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid else { return }

        if sourceFormat == nil, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
            sourceFormat = Self.sourceFormat(of: pixelBuffer)
        }

        // Rotate before appending, so this frame is the next segment's first frame and the old
        // segment ends exactly where the new one starts (segments stay contiguous).
        if activeWriter?.status == .writing, activeSegmentStartPTS.isValid,
           CMTimeGetSeconds(CMTimeSubtract(pts, activeSegmentStartPTS)) >= segmentDurationSeconds {
            rotateActiveSegmentLocked(boundary: pts, completion: nil)
        }

        if activeWriter == nil {
            openNextSegmentLocked()
        }
        guard let writer = activeWriter, let videoSink = activeVideoSink else { return }

        if writer.status == .unknown {
            do {
                try AssetWriterBridge.start(writer, errorDomain: "Prism.ReplayBuffer")
            } catch {
                teardownActiveWriterOnlyLocked()
                return
            }
            writer.startSession(atSourceTime: pts)
            activeSegmentStartPTS = pts
            lastVideoPTS = .invalid
        } else if writer.status != .writing {
            teardownActiveWriterOnlyLocked()
            return
        }

        if lastVideoPTS.isValid, pts <= lastVideoPTS {
            return
        }

        do {
            if try videoSink.appendImmediately(sampleBuffer) {
                lastVideoPTS = pts
                let duration = CMSampleBufferGetDuration(sampleBuffer)
                if duration.isValid, duration.isNumeric, duration > .zero {
                    lastVideoDuration = duration
                }
            }
        } catch {
            teardownActiveWriterOnlyLocked()
        }
    }

    private func handleProcessedVideoSampleLocked(
        source: CVPixelBuffer,
        pts: CMTime,
        duration: CMTime,
        renderer: MetalRenderer
    ) -> Bool {
        dispatchPrecondition(condition: .onQueue(writerQueue))
        guard pts.isValid else { return false }

        if activeWriter?.status == .writing, activeSegmentStartPTS.isValid,
           CMTimeGetSeconds(CMTimeSubtract(pts, activeSegmentStartPTS)) >= segmentDurationSeconds {
            rotateActiveSegmentLocked(boundary: pts, completion: nil)
        }

        if activeWriter == nil {
            openNextSegmentLocked()
        }
        guard let writer = activeWriter, let pixelSink = activeVideoPixelSink else { return false }

        if writer.status == .unknown {
            do {
                try AssetWriterBridge.start(writer, errorDomain: "Prism.ReplayBuffer")
            } catch {
                teardownActiveWriterOnlyLocked()
                return false
            }
            writer.startSession(atSourceTime: pts)
            activeSegmentStartPTS = pts
            lastVideoPTS = .invalid
        } else if writer.status != .writing {
            teardownActiveWriterOnlyLocked()
            return false
        }

        if lastVideoPTS.isValid, pts <= lastVideoPTS {
            return false
        }

        guard pixelSink.isReadyForImmediateAppend,
              let dstPixelBuffer = pixelSink.makePixelBuffer() else {
            return false
        }

        nonisolated(unsafe) let renderedBuffer = dstPixelBuffer
        nonisolated(unsafe) let expectedWriter = writer
        return renderer.encodeOffscreenPixelBuffer(
            source: source,
            destination: dstPixelBuffer,
            presentationTime: pts
        ) { [weak self] success in
            guard let self else { return }
            self.writerQueue.async { [weak self] in
                guard let self else { return }
                defer {
                    self.fastState.withLock { state in
                        state.pendingVideoFrames = max(0, state.pendingVideoFrames - 1)
                    }
                }
                guard success,
                      self.fastState.withLock({ $0.isArmed }),
                      self.activeWriter === expectedWriter,
                      expectedWriter.status == .writing,
                      let pSink = self.activeVideoPixelSink else {
                    return
                }
                if self.lastVideoPTS.isValid, pts <= self.lastVideoPTS {
                    return
                }
                do {
                    if try pSink.appendImmediately(renderedBuffer, with: pts) {
                        self.lastVideoPTS = pts
                        if duration.isValid, duration.isNumeric, duration > .zero {
                            self.lastVideoDuration = duration
                        }
                    }
                } catch {
                    self.teardownActiveWriterOnlyLocked()
                }
            }
        }
    }

    private func openNextSegmentLocked() {
        dispatchPrecondition(condition: .onQueue(writerQueue))
        guard let sessionDir else { return }
        if !includeEffects && sourceFormat == nil { return }
        try? FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        segmentIndex += 1
        let url = sessionDir.appendingPathComponent(String(format: "seg-%05d.mp4", segmentIndex))
        try? FileManager.default.removeItem(at: url)

        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { return }
        writer.shouldOptimizeForNetworkUse = false

        let codecType: AVVideoCodecType = (codec == .hevc) ? .hevc : .h264
        let isProcessedHDR = includeEffects && (colorSpaceMode.isHDR || (colorSpaceMode == .auto && hdrSignalDetected))
        let useTenBit = includeEffects ? isProcessedHDR : (sourceFormat?.isTenBit ?? false)

        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: bitrateMbps * 1_000_000,
            AVVideoExpectedSourceFrameRateKey: 60,
            AVVideoMaxKeyFrameIntervalKey: 60,
            AVVideoAllowFrameReorderingKey: false
        ]
        if codec == .hevc, useTenBit {
            compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel as String
        }

        let segWidth = includeEffects ? processedWidth : (sourceFormat?.width ?? processedWidth)
        let segHeight = includeEffects ? processedHeight : (sourceFormat?.height ?? processedHeight)
        var videoSettings: [String: Any] = [
            AVVideoCodecKey: codecType,
            AVVideoWidthKey: segWidth,
            AVVideoHeightKey: segHeight,
            AVVideoCompressionPropertiesKey: compression
        ]
        if includeEffects {
            videoSettings[AVVideoColorPropertiesKey] = isProcessedHDR
                ? RecordingManager.videoColorProperties(for: .hdr10PQ)
                : RecordingManager.videoColorProperties(
                    for: colorSpaceMode,
                    hdrSignalDetected: hdrSignalDetected,
                    detectedHDRMode: detectedHDRMode
                )
        } else if let colorProperties = sourceFormat?.colorProperties {
            videoSettings[AVVideoColorPropertiesKey] = colorProperties
        }

        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        if includeEffects {
            let srcPixelFormat = isProcessedHDR ? kCVPixelFormatType_64RGBAHalf : kCVPixelFormatType_32BGRA
            guard let pSink = AssetWriterBridge.makePixelBufferSink(
                writer: writer,
                input: vInput,
                pixelFormat: srcPixelFormat,
                width: segWidth,
                height: segHeight
            ) else { return }
            activeVideoSink = nil
            activeVideoPixelSink = pSink
        } else {
            guard let vSink = AssetWriterBridge.makeSampleBufferSink(
                writer: writer,
                input: vInput,
                expectsRealTime: true
            ) else { return }
            activeVideoSink = vSink
            activeVideoPixelSink = nil
        }

        activeWriter = writer
        activeSegmentURL = url
        activeSegmentStartPTS = .invalid
        lastVideoPTS = .invalid
    }

    /// Ends the active segment exactly at `boundary`, opens the next one, and calls `completion`
    /// once the finished segment is on disk (or immediately if there was nothing to finish).
    private func rotateActiveSegmentLocked(boundary: CMTime, completion: (@Sendable () -> Void)?) {
        dispatchPrecondition(condition: .onQueue(writerQueue))
        guard let writer = activeWriter, let segURL = activeSegmentURL,
              writer.status == .writing, activeSegmentStartPTS.isValid, lastVideoPTS.isValid,
              boundary.isValid,
              CMTimeGetSeconds(CMTimeSubtract(boundary, activeSegmentStartPTS)) > 0.05 else {
            teardownActiveWriterOnlyLocked()
            if fastState.withLock({ $0.isArmed }) {
                openNextSegmentLocked()
            }
            completion?()
            return
        }

        let startPTS = activeSegmentStartPTS
        let vSink = activeVideoSink
        let pSink = activeVideoPixelSink
        activeWriter = nil
        activeVideoSink = nil
        activeVideoPixelSink = nil
        activeSegmentURL = nil
        activeSegmentStartPTS = .invalid
        lastVideoPTS = .invalid

        // Open the next segment now so incoming frames keep buffering without a gap.
        if fastState.withLock({ $0.isArmed }) {
            openNextSegmentLocked()
        }

        vSink?.finish()
        pSink?.finish()
        writer.endSession(atSourceTime: boundary)
        let duration = CMTimeSubtract(boundary, startPTS)
        let segmentGen = sessionGeneration
        nonisolated(unsafe) let finishedWriter = writer
        finishedWriter.finishWriting { [weak self] in
            let succeeded = (finishedWriter.status == .completed)
            guard let self else {
                try? FileManager.default.removeItem(at: segURL)
                completion?()
                return
            }
            self.writerQueue.async {
                if succeeded && self.sessionGeneration == segmentGen {
                    self.completedSegments.append(CompletedSegment(url: segURL, startPTS: startPTS, duration: duration))
                    self.pruneOldSegmentsLocked()
                } else {
                    try? FileManager.default.removeItem(at: segURL)
                }
                completion?()
            }
        }
    }

    private func pruneOldSegmentsLocked() {
        dispatchPrecondition(condition: .onQueue(writerQueue))
        // Keep enough completed segments to cover targetDurationSeconds + 1 extra safety segment.
        let maxBuffered = Double(targetDurationSeconds) + segmentDurationSeconds
        var total = completedSegments.reduce(0.0) { $0 + $1.durationSeconds }
        while completedSegments.count > 1 && (total - completedSegments[0].durationSeconds) >= maxBuffered {
            let removed = completedSegments.removeFirst()
            total -= removed.durationSeconds
            try? FileManager.default.removeItem(at: removed.url)
        }
    }

    private func teardownActiveWriterOnlyLocked() {
        dispatchPrecondition(condition: .onQueue(writerQueue))
        activeWriter?.cancelWriting()
        if let url = activeSegmentURL {
            try? FileManager.default.removeItem(at: url)
        }
        activeWriter = nil
        activeVideoSink = nil
        activeVideoPixelSink = nil
        activeSegmentURL = nil
        activeSegmentStartPTS = .invalid
        lastVideoPTS = .invalid
    }

    private func teardownLocked(removeDirectory: Bool) {
        dispatchPrecondition(condition: .onQueue(writerQueue))
        sessionGeneration &+= 1
        isSavingReplay = false
        teardownActiveWriterOnlyLocked()
        for seg in completedSegments {
            try? FileManager.default.removeItem(at: seg.url)
        }
        completedSegments.removeAll()
        audioHistory.removeAll()
        if removeDirectory, let dir = sessionDir {
            try? FileManager.default.removeItem(at: dir)
            sessionDir = nil
        }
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
        guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw NSError(
                domain: "Prism.ReplayBuffer",
                code: 5,
                userInfo: [NSLocalizedDescriptionKey: "Could not create passthrough replay exporter."]
            )
        }
        exporter.timeRange = exportRange
        exporter.shouldOptimizeForNetworkUse = true

        if #available(macOS 15.0, *) {
            try await exporter.export(to: outputURL, as: .mp4)
        } else {
            exporter.outputURL = outputURL
            exporter.outputFileType = .mp4
            await exporter.export()
            if exporter.status != .completed {
                throw exporter.error ?? NSError(
                    domain: "Prism.ReplayBuffer",
                    code: 6,
                    userInfo: [NSLocalizedDescriptionKey: "Replay export failed."]
                )
            }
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
                    try? audioTrack()?.insertTimeRange(audioRange, of: aTrack, at: CMTimeAdd(cursor, offset))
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
                    if let mtime = (try? child.resourceValues(forKeys: keys))?.contentModificationDate {
                        if newest == nil || mtime > newest! {
                            newest = mtime
                        }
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

@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import os
import VideoToolbox

/// Records incoming video and audio sample buffers using hardware-accelerated encoding
/// on a dedicated serial writer queue so the live Metal preview never blocks.
///
/// Synchronization:
/// - `fastState` (`OSAllocatedUnfairLock<FastState>`): guards cross-thread flags, pending/dropped
///   frame counters, active output URL, and error callback.
/// - `writerState` (`QueueIsolated<WriterState>` on `writeQueue`): guards `AVAssetWriter`, sinks,
///   session/finalization state, and timestamps.
public final class RecordingManager: Sendable {
    private struct FastState: Sendable {
        var isActive = false
        var usesProcessedMode = false
        var isSessionBusy = false
        var withholdHDRForSplit = false
        var activeOutputURL: URL?
        var pendingVideoFrames = 0
        var droppedVideoFrames = 0
        var onRecordingError: (@Sendable (Error) -> Void)?
    }

    private struct WriterState {
        var assetWriter: AVAssetWriter?
        var videoSampleSink: (any SampleBufferSink)?
        var videoPixelSink: (any PixelBufferSink)?
        var audioSink: (any SampleBufferSink)?
        var isWriting = false
        var isFinalizing = false
        var startedInHDR = false
        var sessionStarted = false
        var currentOutputURL: URL?
        var pendingStopCompletions: [@Sendable (URL?) -> Void] = []
        var lastAppendedVideoPTS: CMTime = .invalid
    }

    // userInitiated (below the userInteractive capture/render queues) so the writer is not starved
    // under load and falls behind, which is what lets frames pile up.
    private let writeQueue: DispatchQueue
    private let writerState: QueueIsolated<WriterState>
    public static let screenshotQueue = DispatchQueue(
        label: "com.prism.screenshot",
        qos: .utility,
        autoreleaseFrequency: .workItem
    )
    public static let partialFileURLUserInfoKey = "PrismPartialRecordingURL"

    public static func partialFileURL(from error: Error) -> URL? {
        (error as NSError).userInfo[partialFileURLUserInfoKey] as? URL
    }

    private let fastState = OSAllocatedUnfairLock(initialState: FastState())

    /// The output file URL of the recording currently being written, if any.
    public var activeOutputURL: URL? {
        fastState.withLock { $0.activeOutputURL }
    }

    /// Marks the currently closing SDR recording as splitting to HDR so trailing HDR frames
    /// queued before `stopRecording` drains are withheld. Reset automatically on each new recording.
    public func beginHDRSplitWithhold() {
        fastState.withLock { $0.withholdHDRForSplit = true }
    }

    public var onRecordingError: (@Sendable (Error) -> Void)? {
        get { fastState.withLock { $0.onRecordingError } }
        set { fastState.withLock { $0.onRecordingError = newValue } }
    }

    // MARK: Backpressure
    // Each queued video frame holds one of AVCaptureVideoDataOutput's pooled IOSurfaces. An unbounded
    // backlog would drain that pool and make capture (and therefore the live preview) drop frames, so
    // the recorder caps how many frames it holds and drops the newest instead.

    /// Raw frames allowed to wait on the writer queue at once.
    public static let maxPendingRawFrames = 3
    /// Processed frames allowed in flight at once (queued + rendering on the GPU).
    public static let maxPendingProcessedFrames = 2

    private let inFlightVideoFrames = DispatchGroup()

    /// Video frames left out of the current recording because the writer or GPU was behind.
    public var droppedVideoFrameCount: Int {
        fastState.withLock { $0.droppedVideoFrames }
    }

    private func reserveVideoSlot(limit: Int) -> Bool {
        let reserved = fastState.withLock { state -> Bool in
            guard state.pendingVideoFrames < limit else {
                state.droppedVideoFrames += 1
                return false
            }
            state.pendingVideoFrames += 1
            return true
        }
        if reserved {
            inFlightVideoFrames.enter()
        }
        return reserved
    }

    private func releaseVideoSlot() {
        fastState.withLock { $0.pendingVideoFrames = max(0, $0.pendingVideoFrames - 1) }
        inFlightVideoFrames.leave()
    }

    private func noteDroppedVideoFrame() {
        fastState.withLock { $0.droppedVideoFrames += 1 }
    }

    public var usesProcessedVideoFrames: Bool {
        fastState.withLock { $0.usesProcessedMode }
    }

    public var isRecordingActive: Bool {
        fastState.withLock { $0.isActive }
    }

    public var hasActiveOrFinalizingRecording: Bool {
        fastState.withLock { $0.isSessionBusy }
    }

    public static var defaultCaptureDirectory: URL {
        let moviesDir = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return moviesDir.appendingPathComponent("Prism Capture", isDirectory: true)
    }

    public init() {
        let queue = DispatchQueue(label: "com.prism.recording", qos: .userInitiated, autoreleaseFrequency: .workItem)
        self.writeQueue = queue
        self.writerState = QueueIsolated(queue: queue, initialState: WriterState())
    }

    private static let filenameDateFormatterLock: OSAllocatedUnfairLock<DateFormatter> = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return OSAllocatedUnfairLock(initialState: formatter)
    }()

    public static func makeCaptureURL(
        directory: URL? = nil,
        prefix: String = "Prism",
        fileExtension: String,
        date: Date = Date()
    ) -> URL {
        let baseDir = directory ?? defaultCaptureDirectory
        try? FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)

        let stamp = filenameDateFormatterLock.withLock { $0.string(from: date) }

        var candidate = baseDir.appendingPathComponent("\(prefix)_\(stamp).\(fileExtension)")
        var suffix = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = baseDir.appendingPathComponent("\(prefix)_\(stamp)-\(suffix).\(fileExtension)")
            suffix += 1
        }
        return candidate
    }

    public static let criticalLowDiskSpaceBytes: Int64 = 128 * 1024 * 1024

    public static func minimumRequiredRecordingBytes(for config: RecordingConfig) -> Int64 {
        config.codec == .proRes422 ? 512 * 1024 * 1024 : 256 * 1024 * 1024
    }

    public static func availableDiskSpaceBytes(at url: URL) -> Int64? {
        var probe = url
        let fm = FileManager.default
        while !fm.fileExists(atPath: probe.path) {
            let parent = probe.deletingLastPathComponent()
            if parent.path == probe.path { break }
            probe = parent
        }
        guard let values = try? probe.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey
        ]) else {
            return nil
        }
        if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 {
            return important
        }
        if let basic = values.volumeAvailableCapacity {
            return Int64(basic)
        }
        return nil
    }

    public static func hasSufficientDiskSpace(at directory: URL, minimumBytes: Int64) -> Bool {
        guard let available = availableDiskSpaceBytes(at: directory) else {
            return true
        }
        return available >= minimumBytes
    }

    public static func makeOutputURL(
        directory: URL? = nil,
        codec: RecordingCodec = .h264,
        date: Date = Date()
    ) -> URL {
        makeCaptureURL(
            directory: directory,
            prefix: "Prism",
            fileExtension: codec.fileExtension,
            date: date
        )
    }

    /// Resolves the hardware video codec for the active signal. 8-bit H.264 cannot encode 10-bit
    /// HDR10/HLG cleanly, so HDR captures automatically upgrade from `.h264` to `.hevc` (Main10,
    /// keeping the `.mp4` container).
    public static func resolvedCodec(for requested: RecordingCodec, isHDR: Bool) -> RecordingCodec {
        (requested == .h264 && isHDR) ? .hevc : requested
    }

    /// - Parameter detectedHDRMode: In `.auto`, the detected HDR transfer (`.hdr10PQ` or `.hlg`);
    ///   PQ is assumed when HDR is detected but the transfer is unknown.
    public static func videoColorProperties(
        for mode: ColorSpaceMode,
        hdrSignalDetected: Bool = false,
        detectedHDRMode: ColorSpaceMode? = nil,
        displayP3SignalDetected: Bool = false
    ) -> [String: Any] {
        let detected: ColorSpaceMode = detectedHDRMode.flatMap { $0.isHDR ? $0 : nil } ?? .hdr10PQ
        let resolved: ColorSpaceMode = (mode == .auto)
            ? (hdrSignalDetected ? detected : (displayP3SignalDetected ? .displayP3 : .rec709))
            : mode
        switch resolved {
        case .hdr10PQ:
            return [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_SMPTE_ST_2084_PQ,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020
            ]
        case .hlg:
            return [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020
            ]
        case .rec2020:
            return [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020
            ]
        case .displayP3:
            return [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_P3_D65,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ]
        case .rec601:
            return [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_SMPTE_C,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_601_4
            ]
        case .auto, .rec709:
            return [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ]
        }
    }

    static func makeVideoSettings(
        codec: RecordingCodec,
        width: Int,
        height: Int,
        bitrateBitsPerSecond: Int?,
        useTenBitHEVC: Bool,
        includeH264HighProfile: Bool = true,
        expectedFrameRate: Int? = nil,
        maxKeyFrameInterval: Int? = nil,
        colorProperties: [String: Any]?
    ) -> [String: Any] {
        var videoSettings: [String: Any] = [
            AVVideoCodecKey: codec.avCodecType,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ]
        if let colorProperties {
            videoSettings[AVVideoColorPropertiesKey] = colorProperties
        }
        if let bitrateBitsPerSecond {
            var compression: [String: Any] = [
                AVVideoAverageBitRateKey: bitrateBitsPerSecond,
                AVVideoAllowFrameReorderingKey: false
            ]
            if let expectedFrameRate {
                compression[AVVideoExpectedSourceFrameRateKey] = expectedFrameRate
            }
            if let maxKeyFrameInterval {
                compression[AVVideoMaxKeyFrameIntervalKey] = maxKeyFrameInterval
            }
            if codec == .h264 && includeH264HighProfile {
                compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
            } else if codec == .hevc && useTenBitHEVC {
                compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel as String
            }
            videoSettings[AVVideoCompressionPropertiesKey] = compression
        }
        return videoSettings
    }

    static func makeAudioSettings(proResPCM: Bool = false) -> [String: Any] {
        if proResPCM {
            return [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 24,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
        }
        return [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 320_000
        ]
    }

    public func startRecording(
        width: Int,
        height: Int,
        hasAudio: Bool,
        config: RecordingConfig = RecordingConfig(),
        hdrSignalDetected: Bool = false,
        detectedHDRMode: ColorSpaceMode? = nil,
        displayP3SignalDetected: Bool = false,
        completion: @escaping @Sendable (Result<URL, Error>) -> Void
    ) {
        let w = max(width, 2)
        let h = max(height, 2)
        writerState.async { state in
            if state.isWriting || state.isFinalizing {
                completion(.failure(NSError(
                    domain: "com.prism.recording",
                    code: -2,
                    userInfo: [NSLocalizedDescriptionKey: "A recording is already in progress or finishing."]
                )))
                return
            }

            let targetDir = config.effectiveDirectory
            do {
                try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
            } catch {
                completion(.failure(error))
                return
            }
            guard FileManager.default.isWritableFile(atPath: targetDir.path) else {
                completion(.failure(NSError(
                    domain: "com.prism.recording",
                    code: -3,
                    userInfo: [NSLocalizedDescriptionKey: "Save folder is not writable: \(targetDir.path)"]
                )))
                return
            }
            let minBytes = Self.minimumRequiredRecordingBytes(for: config)
            guard Self.hasSufficientDiskSpace(at: targetDir, minimumBytes: minBytes) else {
                let minMB = minBytes / (1024 * 1024)
                PrismLog.recording.warning(
                    "Recording start rejected: insufficient disk space in \(targetDir.path, privacy: .private) (minRequiredMB=\(minMB))"
                )
                completion(.failure(NSError(
                    domain: "com.prism.recording",
                    code: -5,
                    userInfo: [NSLocalizedDescriptionKey: "Not enough free disk space in \(targetDir.lastPathComponent) (at least \(minMB) MB required)."]
                )))
                return
            }

            let isHDR = config.colorSpaceMode.isHDR || (config.colorSpaceMode == .auto && hdrSignalDetected)
            let effectiveCodec = Self.resolvedCodec(for: config.codec, isHDR: isHDR)
            if effectiveCodec != config.codec {
                PrismLog.recording.info("HDR signal active: upgrading recording codec from H.264 to 10-bit HEVC Main10")
            }

            let url = Self.makeOutputURL(directory: targetDir, codec: effectiveCodec)
            do {
                let writer = try AVAssetWriter(outputURL: url, fileType: effectiveCodec.fileType)
                // Flush moof/mdat fragments every 2 s so a crash or power loss leaves a playable partial file.
                writer.movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)

                // Processed HDR frames are rendered as BT.2020 PQ whatever the source transfer;
                // raw frames keep the source's own transfer (PQ or HLG).
                let colorProps = (isHDR && config.includeEffectsInRecordings)
                    ? Self.videoColorProperties(for: .hdr10PQ)
                    : Self.videoColorProperties(
                        for: config.colorSpaceMode,
                        hdrSignalDetected: hdrSignalDetected,
                        detectedHDRMode: detectedHDRMode,
                        displayP3SignalDetected: displayP3SignalDetected
                    )
                let videoSettings = Self.makeVideoSettings(
                    codec: effectiveCodec,
                    width: w,
                    height: h,
                    bitrateBitsPerSecond: effectiveCodec.supportsBitrateControl ? config.effectiveBitsPerSecond : nil,
                    useTenBitHEVC: isHDR,
                    colorProperties: colorProps
                )

                let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
                var vSampleSink: (any SampleBufferSink)?
                var vPixelSink: (any PixelBufferSink)?
                if config.includeEffectsInRecordings {
                    let srcPixelFormat = isHDR ? kCVPixelFormatType_64RGBAHalf : kCVPixelFormatType_32BGRA
                    vPixelSink = AssetWriterBridge.makePixelBufferSink(
                        writer: writer,
                        input: vInput,
                        pixelFormat: srcPixelFormat,
                        width: w,
                        height: h
                    )
                } else {
                    vSampleSink = AssetWriterBridge.makeSampleBufferSink(
                        writer: writer,
                        input: vInput,
                        expectsRealTime: true
                    )
                }
                guard vPixelSink != nil || vSampleSink != nil else {
                    throw NSError(
                        domain: "com.prism.recording",
                        code: -6,
                        userInfo: [NSLocalizedDescriptionKey: "Could not add video input to AVAssetWriter."]
                    )
                }

                var aSink: (any SampleBufferSink)?
                if hasAudio && config.includeAudio {
                    let audioSettings = Self.makeAudioSettings(proResPCM: config.codec == .proRes422)
                    let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
                    aSink = AssetWriterBridge.makeSampleBufferSink(
                        writer: writer,
                        input: input,
                        expectsRealTime: true
                    )
                }

                try AssetWriterBridge.start(writer, errorDomain: "com.prism.recording")

                let useProcessed = (vPixelSink != nil)
                state.assetWriter = writer
                state.videoSampleSink = vSampleSink
                state.videoPixelSink = vPixelSink
                state.audioSink = aSink
                state.currentOutputURL = url
                state.startedInHDR = isHDR
                state.sessionStarted = false
                state.lastAppendedVideoPTS = .invalid
                state.isWriting = true
                self.fastState.withLock { fast in
                    fast.droppedVideoFrames = 0
                    fast.withholdHDRForSplit = false
                    fast.isSessionBusy = true
                    fast.usesProcessedMode = useProcessed
                    fast.activeOutputURL = url
                    fast.isActive = true
                }
                PrismLog.recording.info(
                    "Recording started: codec=\(effectiveCodec.rawValue, privacy: .public) \(w)x\(h) bitrate=\(config.effectiveBitrateMbps)Mbps processed=\(useProcessed) audio=\(aSink != nil) path=\(url.path, privacy: .private)"
                )
                completion(.success(url))
            } catch {
                PrismLog.recording.error(
                    "Recording failed to start: error=\(error.localizedDescription, privacy: .private) path=\(url.path, privacy: .private)"
                )
                completion(.failure(error))
            }
        }
    }

    // MARK: - Sample Buffer Ingestion

    /// Appends a captured raw video frame on the dedicated writer queue.
    public func appendVideoSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard fastState.withLock({ $0.isActive }),
              reserveVideoSlot(limit: Self.maxPendingRawFrames) else { return }
        let boxedBuffer = UncheckedSendableBox(sampleBuffer)
        writerState.async { [self] state in
            defer { self.releaseVideoSlot() }
            let buffer = boxedBuffer.value
            guard state.isWriting, let writer = state.assetWriter else {
                return
            }
            if writer.status == .failed {
                self.handleWriterFailureLocked(writer, state: &state)
                return
            }
            guard writer.status == .writing, let vSink = state.videoSampleSink else {
                return
            }
            if !state.startedInHDR,
               self.fastState.withLock({ $0.withholdHDRForSplit }),
               Self.isHDRSampleBuffer(buffer) {
                // An explicit SDR -> HDR split is finalizing: keep trailing HDR frames out of the closing SDR clip.
                return
            }

            let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
            guard pts.isValid, pts.isNumeric else { return }
            // AVAssetWriter rejects non-increasing timestamps; drop duplicate or backwards frames cleanly.
            if state.lastAppendedVideoPTS.isValid, CMTimeCompare(pts, state.lastAppendedVideoPTS) <= 0 {
                self.noteDroppedVideoFrame()
                return
            }

            if !state.sessionStarted {
                writer.startSession(atSourceTime: pts)
                state.sessionStarted = true
            }

            do {
                if try vSink.appendImmediately(buffer) {
                    state.lastAppendedVideoPTS = pts
                } else if writer.status == .failed {
                    self.handleWriterFailureLocked(writer, state: &state)
                } else {
                    self.noteDroppedVideoFrame()
                }
            } catch {
                self.handleWriterFailureLocked(writer, state: &state)
            }
        }
    }

    /// Renders GPU filters, LUTs, color corrections, and aspect overrides offscreen into the adaptor's
    /// IOSurface pixel buffer pool and appends to the active movie recording without delaying live preview.
    public func appendProcessedVideoFrame(sampleBuffer: CMSampleBuffer, renderer: MetalRenderer?) {
        guard fastState.withLock({ $0.isActive }),
              let srcPixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid, pts.isNumeric,
              reserveVideoSlot(limit: Self.maxPendingProcessedFrames) else { return }

        let boxedSource = UncheckedSendableBox(srcPixelBuffer)
        writerState.async { [self] state in
            // The slot is released here unless the frame is handed to the GPU, in which case the
            // GPU completion path releases it after the append.
            var handedToGPU = false
            defer {
                if !handedToGPU { self.releaseVideoSlot() }
            }
            guard state.isWriting, let writer = state.assetWriter else {
                return
            }
            if writer.status == .failed {
                self.handleWriterFailureLocked(writer, state: &state)
                return
            }
            guard writer.status == .writing,
                  let pSink = state.videoPixelSink,
                  let renderer else {
                return
            }
            if !state.startedInHDR,
               self.fastState.withLock({ $0.withholdHDRForSplit }),
               renderer.isHDRSignalDetected {
                // An explicit SDR -> HDR split is finalizing: don't encode an HDR frame into the closing
                // SDR clip while the split transition finalizes (prevents a 1-frame HDR tail flash).
                return
            }

            guard pSink.isReadyForImmediateAppend,
                  let dstPixelBuffer = pSink.makePixelBuffer() else {
                self.noteDroppedVideoFrame()
                return
            }

            guard renderer.isReadyForFirstFrame(source: boxedSource.value, destination: dstPixelBuffer) else { return }

            // Encode without waiting: the writer queue moves on while the GPU renders, and the
            // finished frame is appended back on the writer queue.
            let boxedRendered = UncheckedSendableBox(dstPixelBuffer)
            let boxedWriter = UncheckedSendableBox(writer)
            handedToGPU = renderer.encodeOffscreenPixelBuffer(
                source: boxedSource.value,
                destination: dstPixelBuffer,
                presentationTime: pts
            ) { [self] success in
                self.writerState.async { [self] state in
                    defer { self.releaseVideoSlot() }
                    guard success else {
                        self.noteDroppedVideoFrame()
                        return
                    }
                    self.appendRenderedFrameLocked(boxedRendered.value, at: pts, writer: boxedWriter.value, state: &state)
                }
            }
            if handedToGPU {
                if !state.sessionStarted {
                    writer.startSession(atSourceTime: pts)
                    state.sessionStarted = true
                }
            } else {
                self.noteDroppedVideoFrame()
            }
        }
    }

    /// Appends a GPU-rendered frame. Runs on the writer queue.
    private func appendRenderedFrameLocked(
        _ pixelBuffer: CVPixelBuffer,
        at pts: CMTime,
        writer: AVAssetWriter,
        state: inout WriterState
    ) {
        dispatchPrecondition(condition: .onQueue(writeQueue))
        guard state.isWriting,
              state.assetWriter === writer,
              writer.status == .writing,
              let pSink = state.videoPixelSink else {
            return
        }
        // AVAssetWriter rejects non-increasing timestamps; a frame that completes out of order is dropped.
        if state.lastAppendedVideoPTS.isValid, CMTimeCompare(pts, state.lastAppendedVideoPTS) <= 0 {
            self.noteDroppedVideoFrame()
            return
        }
        do {
            if try pSink.appendImmediately(pixelBuffer, with: pts) {
                state.lastAppendedVideoPTS = pts
            } else if writer.status == .failed {
                self.handleWriterFailureLocked(writer, state: &state)
            } else {
                self.noteDroppedVideoFrame()
            }
        } catch {
            self.handleWriterFailureLocked(writer, state: &state)
        }
    }

    /// Appends a captured audio buffer once the video session timestamp has started.
    public func appendAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard fastState.withLock({ $0.isActive }) else { return }
        let boxedBuffer = UncheckedSendableBox(sampleBuffer)
        writerState.async { [weak self] state in
            guard let self, state.isWriting, state.sessionStarted, let writer = state.assetWriter else {
                return
            }
            if writer.status == .failed {
                self.handleWriterFailureLocked(writer, state: &state)
                return
            }
            guard writer.status == .writing, let aSink = state.audioSink else {
                return
            }

            do {
                let accepted = try aSink.appendImmediately(boxedBuffer.value)
                if !accepted && writer.status == .failed {
                    self.handleWriterFailureLocked(writer, state: &state)
                }
            } catch {
                self.handleWriterFailureLocked(writer, state: &state)
            }
        }
    }

    private func enrichedFailureError(from writer: AVAssetWriter, sessionStarted: Bool) -> Error {
        let baseError = writer.error ?? NSError(
            domain: "com.prism.recording",
            code: -4,
            userInfo: [NSLocalizedDescriptionKey: "Recording aborted due to a media writer failure."]
        )
        let partialURL = writer.outputURL
        guard sessionStarted,
              let attrs = try? FileManager.default.attributesOfItem(atPath: partialURL.path),
              let size = attrs[.size] as? NSNumber,
              size.int64Value > 0 else {
            return baseError
        }
        let nsErr = baseError as NSError
        var userInfo = nsErr.userInfo
        userInfo[Self.partialFileURLUserInfoKey] = partialURL
        return NSError(domain: nsErr.domain, code: nsErr.code, userInfo: userInfo)
    }

    private func handleWriterFailureLocked(_ writer: AVAssetWriter, state: inout WriterState) {
        dispatchPrecondition(condition: .onQueue(writeQueue))
        let sessionStarted = state.sessionStarted
        let partialURL = writer.outputURL
        if !sessionStarted {
            try? FileManager.default.removeItem(at: partialURL)
        }
        let error = enrichedFailureError(from: writer, sessionStarted: sessionStarted)
        PrismLog.recording.error(
            "Recording writer failed: error=\(error.localizedDescription, privacy: .private) path=\(partialURL.path, privacy: .private)"
        )
        state.isWriting = false
        fastState.withLock { fast in
            fast.isActive = false
            fast.usesProcessedMode = false
        }
        cleanupLocked(onlyIfWriterMatches: writer, state: &state)
        onRecordingError?(error)
    }

    /// Finalizes the active recording and invokes `completion` with the saved URL (or `nil` on cancel/failure).
    public func stopRecording(completion: @escaping @Sendable (URL?) -> Void) {
        fastState.withLock { fast in
            fast.isActive = false
            fast.usesProcessedMode = false
        }
        // No new frames are admitted now; let frames already queued or rendering on the GPU land
        // in the file before the inputs are marked finished.
        inFlightVideoFrames.notify(queue: writeQueue) { [weak self] in
            guard let self else {
                completion(nil)
                return
            }
            self.writerState.withValue { state in
                if state.isFinalizing {
                    state.pendingStopCompletions.append(completion)
                    return
                }
                guard state.isWriting, let writer = state.assetWriter else {
                    completion(nil)
                    return
                }

                self.fastState.withLock { fast in
                    fast.isActive = false
                    fast.usesProcessedMode = false
                }
                state.isWriting = false
                state.isFinalizing = true
                state.pendingStopCompletions.append(completion)
                let url = state.currentOutputURL

                if !state.sessionStarted {
                    let failed = (writer.status == .failed)
                    if !failed {
                        state.videoSampleSink?.finish()
                        state.videoPixelSink?.finish()
                        state.audioSink?.finish()
                        writer.cancelWriting()
                    }
                    let failError = failed ? self.enrichedFailureError(from: writer, sessionStarted: false) : nil
                    if let url {
                        try? FileManager.default.removeItem(at: url)
                    }
                    let completions = state.pendingStopCompletions
                    state.pendingStopCompletions.removeAll()
                    state.isFinalizing = false
                    self.cleanupLocked(onlyIfWriterMatches: writer, state: &state)
                    if let failError {
                        self.onRecordingError?(failError)
                    }
                    for cb in completions { cb(nil) }
                    return
                }

                if writer.status != .writing {
                    let completions = state.pendingStopCompletions
                    state.pendingStopCompletions.removeAll()
                    state.isFinalizing = false
                    if writer.status == .failed {
                        self.handleWriterFailureLocked(writer, state: &state)
                    } else {
                        self.cleanupLocked(onlyIfWriterMatches: writer, state: &state)
                    }
                    for cb in completions { cb(nil) }
                    return
                }

                state.videoSampleSink?.finish()
                state.videoPixelSink?.finish()
                state.audioSink?.finish()

                let boxedWriter = UncheckedSendableBox(writer)
                let manager = self
                writer.finishWriting {
                    let finishedWriter = boxedWriter.value
                    let finalURL = (finishedWriter.status == .completed) ? url : nil
                    let failError: Error?
                    if let finalURL {
                        PrismLog.recording.info("Recording stopped and saved: path=\(finalURL.path, privacy: .private)")
                        failError = nil
                    } else {
                        let errMsg = finishedWriter.error?.localizedDescription ?? "status=\(finishedWriter.status.rawValue)"
                        PrismLog.recording.error("Recording finalization failed: \(errMsg, privacy: .private)")
                        failError = (finishedWriter.status == .failed)
                            ? manager.enrichedFailureError(from: finishedWriter, sessionStarted: true)
                            : nil
                    }
                    manager.writerState.async { state in
                        let completions = state.pendingStopCompletions
                        state.pendingStopCompletions.removeAll()
                        state.isFinalizing = false
                        manager.cleanupLocked(onlyIfWriterMatches: boxedWriter.value, state: &state)
                        if let failError {
                            manager.onRecordingError?(failError)
                        }
                        for cb in completions { cb(finalURL) }
                    }
                }
            }
        }
    }

    /// Test helper: awaits until queued writes and in-flight GPU encodes have drained on `writeQueue`.
    func drainWriteQueue() async {
        await withCheckedContinuation { cont in
            inFlightVideoFrames.notify(queue: writeQueue) {
                cont.resume()
            }
        }
    }

    /// Invokes `completion` once the recording queue is completely idle (after any in-flight stop finishes).
    public func whenIdle(completion: @escaping @Sendable () -> Void) {
        // Goes through the in-flight group (like stopRecording) so it runs after any pending stop.
        inFlightVideoFrames.notify(queue: writeQueue) { [weak self] in
            guard let self else {
                completion()
                return
            }
            self.writerState.withValue { state in
                if state.isFinalizing {
                    state.pendingStopCompletions.append { _ in completion() }
                } else {
                    completion()
                }
            }
        }
    }

    private func cleanupLocked(onlyIfWriterMatches writer: AVAssetWriter, state: inout WriterState) {
        dispatchPrecondition(condition: .onQueue(writeQueue))
        guard state.assetWriter === writer else { return }
        state.assetWriter = nil
        state.videoSampleSink = nil
        state.videoPixelSink = nil
        state.audioSink = nil
        state.currentOutputURL = nil
        state.startedInHDR = false
        state.sessionStarted = false
        state.lastAppendedVideoPTS = .invalid
        fastState.withLock { fast in
            fast.isActive = false
            fast.usesProcessedMode = false
            fast.activeOutputURL = nil
            fast.isSessionBusy = false
        }
    }

    private static func isHDRSampleBuffer(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let transfer = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, nil) else {
            return false
        }
        return CFEqual(transfer, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ)
            || CFEqual(transfer, kCVImageBufferTransferFunction_ITU_R_2100_HLG)
    }
}

import AVFoundation
import CoreMedia
import Foundation
import os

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
/// - `writerState` (`QueueIsolated<WriterState>` on `writerQueue`): guards all segment, audio
///   history, finishing barrier, and session configuration state.
/// - `segmentPrepQueue` (serial `DispatchQueue`): only builds and starts spare segment writers from a
///   `SegmentSpec` taken on `writerQueue`; touches no instance state. Results go back via `writerQueue`.
/// - Immutable after `init`: `segmentDurationSeconds`.
public final class ReplayBufferManager: Sendable {
    public static let supportedDurations: [Int] = [15, 30, 60]
    public static let defaultSegmentDurationSeconds: Double = 5.0
    static let maxPendingVideoFrames = 3
    static let maxPendingProcessedFrames = 2
    /// Audio that is still in flight when a save is requested (capture audio lags video slightly).
    static let saveAudioSettleSeconds: Double = 0.15
    /// Maximum time `saveReplay` waits for previously rotated segments to finish writing before
    /// exporting what is already on disk.
    static let saveFinishingTimeoutSeconds: Double = 1.0
    /// How long before a segment join the next segment's writer is prepared.
    static let spareLeadSeconds: Double = 1.0

    /// Per-reason count of video frames dropped since the last `start()`.
    public struct DropCounts: Sendable, Equatable {
        public var backlogCap: Int = 0
        public var sparePreparing: Int = 0
        public var sinkNotReady: Int = 0
        public var encoderBackpressure: Int = 0
        public var writerMismatch: Int = 0
        public var nonMonotonicPTS: Int = 0
        public var gpuFailed: Int = 0

        public var total: Int {
            backlogCap + sparePreparing + sinkNotReady + encoderBackpressure
                + writerMismatch + nonMonotonicPTS + gpuFailed
        }
    }

    enum DropReason: Sendable {
        case backlogCap
        case sparePreparing
        case sinkNotReady
        case encoderBackpressure
        case writerMismatch
        case nonMonotonicPTS
        case gpuFailed
    }

    struct FastState: Sendable {
        var isArmed = false
        var isSavePending = false
        var pendingVideoFrames = 0
        var ingressGeneration: UInt64 = 0
        var includeAudio = true
        var includeEffects = false
        var drops = DropCounts()
        /// Test-only delay (seconds) applied to non-save segment finish callbacks; 0 in production.
        var testFinishDelaySeconds: Double = 0
    }

    struct CompletedSegment: Sendable {
        let url: URL
        /// Capture-clock time of the segment's first frame (audio is placed against this).
        let startPTS: CMTime
        let duration: CMTime
        var durationSeconds: Double { CMTimeGetSeconds(duration) }
    }

    /// Encoder settings taken from the first real frame (size, color tags, bit depth), so the
    /// replay matches the live signal instead of a guessed format.
    struct SourceVideoFormat {
        let width: Int
        let height: Int
        let colorProperties: [String: String]?
        let isTenBit: Bool
    }

    /// Everything needed to build one segment writer, captured on `writerQueue`.
    struct SegmentSpec: Sendable {
        let url: URL
        let generation: UInt64
        let includeEffects: Bool
        let videoSettings: UncheckedSendableBox<[String: Any]>
        let pixelFormat: OSType
        let width: Int
        let height: Int
    }

    /// A segment writer with its video input attached; `startWriting` has already run when it was
    /// prepared ahead of time. Its session starts on its first frame.
    struct PreparedSegment: Sendable {
        let writer: UncheckedSendableBox<AVAssetWriter>
        let url: URL
        let generation: UInt64
        let videoSink: UncheckedSendableBox<(any SampleBufferSink)?>
        let pixelSink: UncheckedSendableBox<(any PixelBufferSink)?>
    }

    /// Lifecycle state for a single segment writer from activation through GPU drain & finalization.
    /// Accessed exclusively on `writerQueue`.
    final class ActiveSegment {
        let writer: AVAssetWriter
        let url: URL
        let generation: UInt64
        let videoSink: (any SampleBufferSink)?
        let pixelSink: (any PixelBufferSink)?
        var startPTS: CMTime = .invalid
        var lastVideoPTS: CMTime = .invalid
        var lastVideoDuration: CMTime = CMTime(value: 1, timescale: 60)
        var lastSubmittedPTS: CMTime = .invalid
        var lastSubmittedDuration: CMTime = CMTime(value: 1, timescale: 60)
        var inFlightGPUFrames: Int = 0
        var isCancelled: Bool = false
        var finishID: UInt64?
        var isSaveRotation: Bool = false
        var pendingFinalization: (boundary: CMTime, completions: [@Sendable () -> Void])?

        init(from prepared: PreparedSegment) {
            self.writer = prepared.writer.value
            self.url = prepared.url
            self.generation = prepared.generation
            self.videoSink = prepared.videoSink.value
            self.pixelSink = prepared.pixelSink.value
        }
    }

    struct FinishingWaiter {
        let id: UUID
        let targetIDs: Set<UInt64>
        let callback: @Sendable (UInt64) -> Void
    }

    /// All mutable state owned exclusively by `writerQueue`.
    final class WriterState {
        var sessionDir: URL?
        var activeSegment: ActiveSegment?
        /// Rotated segments waiting for in-flight GPU frames to land before finishing.
        var drainingSegments: [ActiveSegment] = []
        /// IDs of every rotated segment from rotation until its `finishWriting` callback (or cancel)
        /// completes on `writerQueue`.
        var inFlightFinishingIDs: Set<UInt64> = []
        var nextFinishID: UInt64 = 0
        var finishingWaiters: [FinishingWaiter] = []
        var segmentIndex: Int = 0
        var completedSegments: [CompletedSegment] = []
        var sourceFormat: SourceVideoFormat?
        /// Private copies of recent capture audio (already on the video clock), oldest first.
        var audioHistory: [CMSampleBuffer] = []

        var targetDurationSeconds: Int = 30
        var bitrateMbps: Int = 20
        var codec: RecordingCodec = .h264
        var hasAudio: Bool = true
        var includeEffects: Bool = false
        var processedWidth: Int = 1920
        var processedHeight: Int = 1080
        var colorSpaceMode: ColorSpaceMode = .auto
        var hdrSignalDetected: Bool = false
        var detectedHDRMode: ColorSpaceMode?
        var displayP3SignalDetected: Bool = false
        var isSavingReplay = false
        var consecutiveSegmentFailures = 0
        var hasSweptStaleDirectories = false
        /// Incremented on every teardown so in-flight segment finalizers or settle timers from a
        /// previous session cannot leak deleted segment URLs or state into a newer session.
        var sessionGeneration: UInt64 = 0
        /// The next segment's writer, already started, ready to take over at the next join.
        var spareSegment: PreparedSegment?
        var isPreparingSpare = false

        deinit {
            if let dir = sessionDir {
                try? FileManager.default.removeItem(at: dir)
            }
        }
    }

    static var audioSettings: [String: Any] {
        [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 320_000
        ]
    }

    let fastState = OSAllocatedUnfairLock(initialState: FastState())
    let writerQueue: DispatchQueue
    let writerState: QueueIsolated<WriterState>
    /// Creates and starts the next segment's writer off `writerQueue`, so starting an encoder
    /// (~10–200 ms) never stalls frame ingest at a segment join.
    let segmentPrepQueue = DispatchQueue(
        label: "com.prism.replay.segment-prep",
        qos: .userInitiated,
        autoreleaseFrequency: .workItem
    )
    let segmentDurationSeconds: Double
    let audioIssueLock = OSAllocatedUnfairLock<String?>(initialState: nil)
    private let errorHandlerLock = OSAllocatedUnfairLock<(@Sendable (String) -> Void)?>(initialState: nil)
    public var onReplayError: (@Sendable (String) -> Void)? {
        get { errorHandlerLock.withLock { $0 } }
        set { errorHandlerLock.withLock { $0 = newValue } }
    }
    private let activeExports = DispatchGroup()
    private let activeExportCountLock = OSAllocatedUnfairLock(initialState: 0)

    public var isArmed: Bool {
        fastState.withLock { $0.isArmed }
    }

    /// Snapshot of video frame drops by reason since the current replay session started.
    public var dropCounts: DropCounts {
        fastState.withLock { $0.drops }
    }

    /// Test-only hook: delays non-save segment `finishWriting` completion callbacks on `writerQueue`
    /// so tests can deterministically exercise the R7 finishing-segment race and timeout path.
    /// Always 0 in production.
    var testFinishDelaySeconds: Double {
        get { fastState.withLock { $0.testFinishDelaySeconds } }
        set { fastState.withLock { $0.testFinishDelaySeconds = max(0, newValue) } }
    }

    public var usesProcessedVideoFrames: Bool {
        fastState.withLock { $0.includeEffects }
    }

    /// Why the most recent saved replay has no audio (nil when it has audio or audio is off).
    /// Set before the save's completion runs.
    public var lastSaveAudioIssue: String? {
        audioIssueLock.withLock { $0 }
    }

    /// True while an Instant Replay snapshot/export is in progress.
    public var hasActiveExport: Bool {
        activeExportCountLock.withLock { $0 > 0 }
    }

    /// Test helper: true once an active or pre-warmed spare segment is ready to accept frames.
    var hasPreparedSegment: Bool {
        writerState.sync { $0.activeSegment != nil || $0.spareSegment != nil }
    }

    /// Test helper: true while a pre-warmed spare segment is staged for the next rotation.
    var hasSpareSegment: Bool {
        writerState.sync { $0.spareSegment != nil }
    }

    /// Test helper: true when no raw or processed video frames are pending in the replay backlog.
    var hasNoPendingFrames: Bool {
        fastState.withLock { $0.pendingVideoFrames == 0 }
    }

    /// Test helper: awaits until all work currently enqueued on `writerQueue` has executed.
    func drainWriterQueue() async {
        await withCheckedContinuation { cont in
            writerQueue.async {
                cont.resume()
            }
        }
    }

    func noteDrop(_ reason: DropReason) {
        fastState.withLock { state in
            switch reason {
            case .backlogCap: state.drops.backlogCap += 1
            case .sparePreparing: state.drops.sparePreparing += 1
            case .sinkNotReady: state.drops.sinkNotReady += 1
            case .encoderBackpressure: state.drops.encoderBackpressure += 1
            case .writerMismatch: state.drops.writerMismatch += 1
            case .nonMonotonicPTS: state.drops.nonMonotonicPTS += 1
            case .gpuFailed: state.drops.gpuFailed += 1
            }
        }
    }

    /// Invokes `completion` once all in-flight replay exports have finished.
    public func whenIdle(completion: @escaping @Sendable () -> Void) {
        activeExports.notify(queue: writerQueue) {
            completion()
        }
    }

    public init(segmentDurationSeconds: Double = ReplayBufferManager.defaultSegmentDurationSeconds) {
        self.segmentDurationSeconds = max(1.0, segmentDurationSeconds)
        // Same priority as the regular recorder's write queue: at `.utility` the writer fell behind
        // under load and the small frame backlog overflowed, dropping frames from saved replays.
        let queue = DispatchQueue(
            label: "com.prism.replay.writer",
            qos: .userInitiated,
            autoreleaseFrequency: .workItem
        )
        self.writerQueue = queue
        self.writerState = QueueIsolated(queue: queue, initialState: WriterState())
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
        detectedHDRMode: ColorSpaceMode? = nil,
        displayP3SignalDetected: Bool = false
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
            state.isSavePending = false
            state.ingressGeneration &+= 1
            state.pendingVideoFrames = 0
            state.includeAudio = includeAudio
            state.includeEffects = useProcessed
            state.drops = DropCounts()
        }

        writerState.async { [weak self] state in
            guard let self else { return }
            self.teardownLocked(removeDirectory: true, state: state)
            if !state.hasSweptStaleDirectories {
                state.hasSweptStaleDirectories = true
                Self.sweepStaleReplayDirectories(excluding: nil)
            }

            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("PrismReplay", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            do {
                try FileManager.default.createDirectory(
                    at: dir,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                let pidURL = dir.appendingPathComponent("owner.pid")
                try? "\(ProcessInfo.processInfo.processIdentifier)".write(to: pidURL, atomically: true, encoding: .utf8)
            } catch {
                PrismLog.replay.error(
                    "Instant Replay failed to create session directory: error=\(error.localizedDescription, privacy: .private) path=\(dir.path, privacy: .private)"
                )
                self.fastState.withLock { $0.isArmed = false }
                self.onReplayError?("Instant Replay could not start: \(error.localizedDescription)")
                return
            }

            state.sessionDir = dir
            state.consecutiveSegmentFailures = 0
            state.hasAudio = includeAudio
            state.includeEffects = useProcessed
            state.processedWidth = outWidth
            state.processedHeight = outHeight
            state.colorSpaceMode = config.colorSpaceMode
            state.hdrSignalDetected = hdrSignalDetected
            state.detectedHDRMode = detectedHDRMode
            state.displayP3SignalDetected = displayP3SignalDetected
            state.targetDurationSeconds = clampedDuration
            state.bitrateMbps = selectedBitrate
            state.codec = selectedCodec
            state.segmentIndex = 0
            state.completedSegments.removeAll()
            state.sourceFormat = nil
            PrismLog.replay.info(
                "Instant Replay started: codec=\(selectedCodec.rawValue, privacy: .public) \(outWidth)x\(outHeight) bitrate=\(selectedBitrate)Mbps duration=\(clampedDuration)s processed=\(useProcessed) audio=\(includeAudio)"
            )
            // With effects on, the output size is known now: start the first segment's encoder
            // before frames arrive. Raw mode needs the first frame's format, so it opens then.
            self.prepareSpareSegmentLocked(state: state)
        }
    }

    /// Stops admitting new video/audio frames into the current buffer WITHOUT tearing down the
    /// session directory or cancelling an in-flight `saveReplay`. Call `stop()` once the save completes.
    public func disarmIngress() {
        fastState.withLock { state in
            state.isArmed = false
        }
    }

    /// Disarms the rolling buffer and removes temporary segment files.
    public func stop(completion: (@Sendable () -> Void)? = nil) {
        fastState.withLock { state in
            state.isArmed = false
            state.isSavePending = false
            state.ingressGeneration &+= 1
            state.pendingVideoFrames = 0
        }
        writerState.async { [weak self] state in
            if state.sessionDir != nil {
                PrismLog.replay.info("Instant Replay stopped")
            }
            self?.teardownLocked(removeDirectory: true, state: state)
            completion?()
        }
    }

    /// Non-blocking video frame ingress from `videoQueue` (bounded backlog; drops excess frames).
    public func appendVideoSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        let admittedGen = fastState.withLock { state -> UInt64? in
            guard state.isArmed else { return nil }
            guard state.pendingVideoFrames < Self.maxPendingVideoFrames else {
                state.drops.backlogCap += 1
                return nil
            }
            state.pendingVideoFrames += 1
            return state.ingressGeneration
        }
        guard let admittedGen else { return }

        let boxedSample = UncheckedSendableBox(sampleBuffer)
        writerState.async { [weak self] state in
            guard let self else { return }
            defer {
                self.fastState.withLock { state in
                    if state.ingressGeneration == admittedGen {
                        state.pendingVideoFrames = max(0, state.pendingVideoFrames - 1)
                    }
                }
            }
            guard self.fastState.withLock({ $0.isArmed && $0.ingressGeneration == admittedGen }) else { return }
            self.handleVideoSampleLocked(boxedSample.value, state: state)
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

        let admittedGen = fastState.withLock { state -> UInt64? in
            guard state.isArmed, state.includeEffects else { return nil }
            guard state.pendingVideoFrames < Self.maxPendingProcessedFrames else {
                state.drops.backlogCap += 1
                return nil
            }
            state.pendingVideoFrames += 1
            return state.ingressGeneration
        }
        guard let admittedGen else { return }

        let boxedSource = UncheckedSendableBox(srcPixelBuffer)
        writerState.async { [weak self] state in
            guard let self else { return }
            var handedToGPU = false
            defer {
                if !handedToGPU {
                    self.fastState.withLock { state in
                        if state.ingressGeneration == admittedGen {
                            state.pendingVideoFrames = max(0, state.pendingVideoFrames - 1)
                        }
                    }
                }
            }
            guard self.fastState.withLock({ $0.isArmed && $0.includeEffects && $0.ingressGeneration == admittedGen }) else { return }
            handedToGPU = self.handleProcessedVideoSampleLocked(
                source: boxedSource.value,
                pts: pts,
                duration: duration,
                renderer: renderer,
                ingressGeneration: admittedGen,
                state: state
            )
        }
    }

    /// Non-blocking audio sample ingress from `audioQueue` (timestamps already on the video clock).
    public func appendAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        let shouldAccept = fastState.withLock { $0.isArmed && $0.includeAudio }
        guard shouldAccept else { return }

        // Copy the PCM now so capture buffers are never held for up to a minute.
        guard let copy = Self.deepCopyPCM(sampleBuffer) else { return }
        let boxedCopy = UncheckedSendableBox(copy)
        writerState.async { [weak self] state in
            guard let self, self.fastState.withLock({ $0.isArmed }) else { return }
            self.appendAudioHistoryLocked(boxedCopy.value, state: state)
        }
    }

    /// Finalizes the active segment and saves the most recent buffered clip (`durationSeconds`)
    /// into `outputDirectory`: video by passthrough, audio encoded once as one continuous track.
    public func saveReplay(
        to outputDirectory: URL,
        completion: @escaping @Sendable (Result<URL, Error>) -> Void
    ) {
        let canSave = fastState.withLock { state -> Bool in
            guard state.isArmed, !state.isSavePending else { return false }
            state.isSavePending = true
            return true
        }
        guard canSave else {
            let err = NSError(
                domain: "Prism.ReplayBuffer",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Instant Replay buffer is not active or already saving."]
            )
            completion(.failure(err))
            return
        }

        let countLock = activeExportCountLock
        let exportsGroup = activeExports
        let fastLock = fastState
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
            fastLock.withLock { $0.isSavePending = false }
            countLock.withLock { $0 = max(0, $0 - 1) }
            exportsGroup.leave()
            completion(result)
        }

        writerState.async { [weak self] state in
            guard let self else {
                finish(.failure(NSError(
                    domain: "Prism.ReplayBuffer",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Instant Replay buffer was released."]
                )))
                return
            }
            guard !state.isSavingReplay, state.sessionDir != nil else {
                let err = NSError(
                    domain: "Prism.ReplayBuffer",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Instant Replay buffer is not active or already saving."]
                )
                finish(.failure(err))
                return
            }

            state.isSavingReplay = true
            let saveGen = state.sessionGeneration
            // Finalize the current in-progress segment so the saved clip reaches "right now".
            // Include any frames already submitted to the GPU so the save tail is not cut off.
            let boundary: CMTime
            if let seg = state.activeSegment {
                if seg.lastSubmittedPTS.isValid && (!seg.lastVideoPTS.isValid || seg.lastSubmittedPTS >= seg.lastVideoPTS) {
                    boundary = CMTimeAdd(seg.lastSubmittedPTS, seg.lastSubmittedDuration)
                } else if seg.lastVideoPTS.isValid {
                    boundary = CMTimeAdd(seg.lastVideoPTS, seg.lastVideoDuration)
                } else {
                    boundary = .invalid
                }
            } else {
                boundary = .invalid
            }
            self.rotateActiveSegmentLocked(boundary: boundary, isSaveRotation: true, completion: nil, state: state)
            let pendingSegmentIDs = state.inFlightFinishingIDs
            self.waitForFinishingSegmentsLocked(
                pendingSegmentIDs,
                timeoutSeconds: Self.saveFinishingTimeoutSeconds,
                state: state
            ) { [weak self] currentGen in
                guard let self else {
                    finish(.failure(NSError(
                        domain: "Prism.ReplayBuffer",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "Instant Replay buffer was released."]
                    )))
                    return
                }
                guard currentGen == saveGen else {
                    finish(.failure(NSError(
                        domain: "Prism.ReplayBuffer",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "Instant Replay was stopped before saving completed."]
                    )))
                    return
                }
                // Give audio that is still in flight a moment to arrive before taking the snapshot.
                self.writerState.asyncAfter(deadline: .now() + Self.saveAudioSettleSeconds) { [weak self] state in
                    guard let self else {
                        finish(.failure(NSError(
                            domain: "Prism.ReplayBuffer",
                            code: 1,
                            userInfo: [NSLocalizedDescriptionKey: "Instant Replay buffer was released."]
                        )))
                        return
                    }
                    guard state.sessionGeneration == saveGen else {
                        finish(.failure(NSError(
                            domain: "Prism.ReplayBuffer",
                            code: 1,
                            userInfo: [NSLocalizedDescriptionKey: "Instant Replay was stopped before saving completed."]
                        )))
                        return
                    }
                    self.exportSnapshotLocked(to: outputDirectory, state: state, completion: finish)
                }
            }
        }
    }
}

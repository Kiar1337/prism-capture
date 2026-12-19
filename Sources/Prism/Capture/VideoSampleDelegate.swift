import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import os

/// Hot-path `AVCaptureVideoDataOutputSampleBufferDelegate` decoupled from `CaptureEngine`.
///
/// Hands frames immediately to a dedicated `.userInteractive` Metal render thread via a 1-slot
/// latest-frame mailbox so `videoQueue` never stalls on GPU encoding or `CAMetalLayer.nextDrawable()`.
///
/// Synchronization:
/// - `controlState` (`OSAllocatedUnfairLock<ControlState>`): guards freeze state, pending
///   screenshot/overscan requests, and startup blank-frame inspection count.
/// - `mailbox` (`OSAllocatedUnfairLock<UncheckedSendableBox<CVPixelBuffer>?>`): 1-slot latest-frame
///   handoff from `videoQueue` to `renderQueue`.
/// - Immutable after `init`: `sessionBox`, `renderer`, `latencyTracker`, `recordingManager`,
///   `replayBufferManager`, `ciContext`, `snapshotQueue`, `renderQueue`, `renderTrigger`.
final class VideoSampleDelegate: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, Sendable {
    private struct ScreenshotRequest: Sendable {
        let includeEffects: Bool
        let completion: @Sendable (CGImage?) -> Void
    }

    private struct OverscanRequest: Sendable {
        let aspectOverride: AspectRatioOverride
        let completion: @Sendable ((Float, Float)?) -> Void
    }

    private struct ControlState: Sendable {
        var isFrozen = false
        var needsFreezePixelBuffer = false
        var frozenPixelBuffer: UncheckedSendableBox<CVPixelBuffer>?
        var pendingScreenshots: [ScreenshotRequest] = []
        var pendingOverscanRequests: [OverscanRequest] = []
        var startupFramesToInspect = 0
    }

    private let sessionBox: WeakBox<AVCaptureSession>
    private let renderer: MetalRenderer?
    private let latencyTracker: LatencyTracker
    private let recordingManager: RecordingManager
    private let replayBufferManager: ReplayBufferManager?

    private let controlState = OSAllocatedUnfairLock(initialState: ControlState())
    private let ciContext = UncheckedSendableBox(CIContext(options: [.cacheIntermediates: false]))
    private let snapshotQueue = DispatchQueue(
        label: "com.prism.capture.snapshot-convert",
        qos: .utility,
        autoreleaseFrequency: .workItem
    )

    // Decoupled Metal render thread + 1-slot latest-frame mailbox so AVFoundation capture ingest
    // (videoQueue) never stalls on Metal encoding or WindowServer nextDrawable(), while ensuring
    // at most 1 unconsumed frame (zero queue buildup; stale frames are immediately superseded).
    private let renderQueue = DispatchQueue(
        label: "com.prism.metal.render",
        qos: .userInteractive,
        autoreleaseFrequency: .workItem
    )
    private let renderTrigger: DispatchSourceUserDataAdd
    private let mailbox = OSAllocatedUnfairLock<UncheckedSendableBox<CVPixelBuffer>?>(initialState: nil)

    init(
        session: AVCaptureSession,
        renderer: MetalRenderer?,
        latencyTracker: LatencyTracker,
        recordingManager: RecordingManager,
        replayBufferManager: ReplayBufferManager? = nil
    ) {
        self.sessionBox = WeakBox(session)
        self.renderer = renderer
        self.latencyTracker = latencyTracker
        self.recordingManager = recordingManager
        self.replayBufferManager = replayBufferManager
        self.renderTrigger = DispatchSource.makeUserDataAddSource(queue: renderQueue)
        super.init()
        self.renderTrigger.setEventHandler { [weak self] in
            self?.drainLatestRenderFrame()
        }
        self.renderTrigger.resume()
    }

    deinit {
        renderTrigger.cancel()
    }

    private func enqueueLatestForRender(_ pixelBuffer: CVPixelBuffer) {
        let boxed = UncheckedSendableBox(pixelBuffer)
        let superseded = mailbox.withLock { pending -> Bool in
            let wasPresent = (pending != nil)
            pending = boxed
            return wasPresent
        }
        if superseded {
            latencyTracker.recordMailboxSuperseded()
        }
        renderTrigger.add(data: 1)
    }

    private func clearPendingRenderFrame() {
        mailbox.withLock { $0 = nil }
    }

    private func drainLatestRenderFrame() {
        let boxed = mailbox.withLock { pending -> UncheckedSendableBox<CVPixelBuffer>? in
            let current = pending
            pending = nil
            return current
        }
        guard let buffer = boxed?.value else { return }
        let tracker = latencyTracker
        renderer?.render(pixelBuffer: buffer) { gpuDuration in
            tracker.recordRenderDuration(gpuDuration)
        }
    }

    func armStartupBlankFilter() {
        controlState.withLock { $0.startupFramesToInspect = 10 }
    }

    func setFrozen(_ frozen: Bool) {
        controlState.withLock { state in
            state.isFrozen = frozen
            if frozen {
                state.needsFreezePixelBuffer = true
            } else {
                state.needsFreezePixelBuffer = false
                state.frozenPixelBuffer = nil
            }
        }
        if frozen {
            clearPendingRenderFrame()
        }
    }

    func cancelPendingScreenshots() {
        clearPendingRenderFrame()
        let (requests, overscanReqs) = controlState.withLock { state -> ([ScreenshotRequest], [OverscanRequest]) in
            let sReqs = state.pendingScreenshots
            let oReqs = state.pendingOverscanRequests
            state.pendingScreenshots.removeAll()
            state.pendingOverscanRequests.removeAll()
            state.frozenPixelBuffer = nil
            state.needsFreezePixelBuffer = false
            return (sReqs, oReqs)
        }
        for req in requests {
            req.completion(nil)
        }
        for req in overscanReqs {
            req.completion(nil)
        }
    }

    func requestOverscanDetection(
        aspectOverride: AspectRatioOverride,
        _ completion: @escaping @Sendable ((Float, Float)?) -> Void
    ) {
        let frozenBox: UncheckedSendableBox<CVPixelBuffer>? = controlState.withLock { state in
            if state.isFrozen, let frozen = state.frozenPixelBuffer {
                return frozen
            }
            state.pendingOverscanRequests.append(OverscanRequest(aspectOverride: aspectOverride, completion: completion))
            return nil
        }
        if let frozenBox {
            snapshotQueue.async {
                completion(CaptureEngine.detectOverscanTrim(in: frozenBox.value, aspectOverride: aspectOverride))
            }
        }
    }

    func requestSnapshot(includeEffects: Bool, _ completion: @escaping @Sendable (CGImage?) -> Void) {
        let frozenBox: UncheckedSendableBox<CVPixelBuffer>? = controlState.withLock { state in
            if state.isFrozen, let frozen = state.frozenPixelBuffer {
                return frozen
            }
            state.pendingScreenshots.append(ScreenshotRequest(includeEffects: includeEffects, completion: completion))
            return nil
        }
        if let frozenBox {
            let context = self.ciContext
            let renderer = self.renderer
            snapshotQueue.async {
                completion(Self.renderCGImage(from: frozenBox.value, includeEffects: includeEffects, renderer: renderer, ciContext: context.value))
            }
        }
    }

    private static func renderCGImage(
        from pixelBuffer: CVPixelBuffer,
        includeEffects: Bool,
        renderer: MetalRenderer?,
        ciContext: CIContext
    ) -> CGImage? {
        if includeEffects, let processed = renderer?.renderSnapshotCGImage(pixelBuffer: pixelBuffer) {
            return processed
        }
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        return ciContext.createCGImage(ciImage, from: ciImage.extent)
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        // Sample the session's synchronizationClock (same CMClock domain as sampleBuffer PTS)
        // so crystal rate differences between USB capture audio/video clocks and host time
        // never cause Pipe latency to drift upward over multi-minute sessions.
        let activeClock = sessionBox.value?.synchronizationClock ?? CMClockGetHostTimeClock()
        let arrivalHostTime = CMClockGetTime(activeClock)
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        // Single unfair-lock acquisition for all hot-path state flags.
        let boxedPixelBuffer = UncheckedSendableBox(pixelBuffer)
        let (inspectStartup, frozen, captureFreezeFrame, screenshotRequests, overscanRequests) = controlState.withLock {
            state -> (Bool, Bool, Bool, [ScreenshotRequest], [OverscanRequest]) in
            let inspect = state.startupFramesToInspect > 0
            let isFrozen = state.isFrozen
            let captureFreeze = state.needsFreezePixelBuffer
            if captureFreeze {
                state.needsFreezePixelBuffer = false
            }
            let sReqs: [ScreenshotRequest]
            if state.pendingScreenshots.isEmpty {
                sReqs = []
            } else {
                sReqs = state.pendingScreenshots
                state.pendingScreenshots.removeAll(keepingCapacity: true)
            }
            let oReqs: [OverscanRequest]
            if state.pendingOverscanRequests.isEmpty {
                oReqs = []
            } else {
                oReqs = state.pendingOverscanRequests
                state.pendingOverscanRequests.removeAll(keepingCapacity: true)
            }
            if captureFreeze && isFrozen {
                state.frozenPixelBuffer = boxedPixelBuffer
            }
            return (inspect, isFrozen, captureFreeze, sReqs, oReqs)
        }

        if inspectStartup {
            if CaptureEngine.isUninitializedYUVFrame(pixelBuffer) {
                controlState.withLock { $0.startupFramesToInspect = max(0, $0.startupFramesToInspect - 1) }
                return
            } else {
                controlState.withLock { $0.startupFramesToInspect = 0 }
            }
        }

        // Hand off immediately to the dedicated Metal render thread via a 1-slot latest-frame
        // mailbox so AVFoundation capture ingest never blocks on GPU encoding or nextDrawable().
        if !frozen {
            enqueueLatestForRender(pixelBuffer)
        }

        if recordingManager.usesProcessedVideoFrames {
            recordingManager.appendProcessedVideoFrame(sampleBuffer: sampleBuffer, renderer: renderer)
        } else {
            recordingManager.appendVideoSampleBuffer(sampleBuffer)
        }

        if let replay = replayBufferManager, replay.isArmed {
            if replay.usesProcessedVideoFrames {
                replay.appendProcessedVideoFrame(sampleBuffer: sampleBuffer, renderer: renderer)
            } else {
                replay.appendVideoSampleBuffer(sampleBuffer)
            }
        }

        if !overscanRequests.isEmpty {
            snapshotQueue.async {
                for req in overscanRequests {
                    req.completion(CaptureEngine.detectOverscanTrim(in: boxedPixelBuffer.value, aspectOverride: req.aspectOverride))
                }
            }
        }

        if captureFreezeFrame || !screenshotRequests.isEmpty {
            let context = self.ciContext
            let renderer = self.renderer
            snapshotQueue.async { [weak self] in
                var lateFreezeRequests: [ScreenshotRequest] = []
                if captureFreezeFrame, let self {
                    lateFreezeRequests = self.controlState.withLock { state in
                        guard state.isFrozen else { return [] }
                        let pending = state.pendingScreenshots
                        state.pendingScreenshots.removeAll()
                        return pending
                    }
                }
                let allRequests = screenshotRequests + lateFreezeRequests
                guard !allRequests.isEmpty else { return }

                var cachedRaw: CGImage?
                var cachedProcessed: CGImage?
                for req in allRequests {
                    if req.includeEffects {
                        if cachedProcessed == nil {
                            cachedProcessed = Self.renderCGImage(
                                from: boxedPixelBuffer.value,
                                includeEffects: true,
                                renderer: renderer,
                                ciContext: context.value
                            )
                        }
                        req.completion(cachedProcessed)
                    } else {
                        if cachedRaw == nil {
                            cachedRaw = Self.renderCGImage(
                                from: boxedPixelBuffer.value,
                                includeEffects: false,
                                renderer: renderer,
                                ciContext: context.value
                            )
                        }
                        req.completion(cachedRaw)
                    }
                }
            }
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        latencyTracker.recordFrame(
            presentationTime: pts,
            renderDurationSeconds: nil,
            width: width,
            height: height,
            pixelFormat: pixelFormat,
            hostTime: arrivalHostTime
        )
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didDrop sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        latencyTracker.recordDroppedFrame()
    }
}

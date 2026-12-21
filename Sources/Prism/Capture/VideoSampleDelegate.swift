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
        var freezeGeneration: UInt64 = 0
        var lastRenderedPixelBuffer: UncheckedSendableBox<CVPixelBuffer>?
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
        guard let boxed else { return }
        let shouldRender = controlState.withLock { state -> Bool in
            guard !state.isFrozen else { return false }
            state.lastRenderedPixelBuffer = boxed
            return true
        }
        guard shouldRender else { return }
        let buffer = boxed.value
        let tracker = latencyTracker
        renderer?.render(pixelBuffer: buffer) { gpuDuration in
            tracker.recordRenderDuration(gpuDuration)
        }
    }

    /// Deep-copies a capture-pool `CVPixelBuffer` (and its color attachments) into a standalone
    /// buffer so holding a frozen frame never pins an `AVCaptureVideoDataOutput` pool IOSurface.
    private static func copyPixelBuffer(_ source: CVPixelBuffer) -> CVPixelBuffer? {
        let width = CVPixelBufferGetWidth(source)
        let height = CVPixelBufferGetHeight(source)
        let pixelFormat = CVPixelBufferGetPixelFormatType(source)
        let attrs: [String: Any] = [
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        var copyOut: CVPixelBuffer?
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, pixelFormat, attrs as CFDictionary, &copyOut) == kCVReturnSuccess,
              let dst = copyOut else {
            return nil
        }

        CVPixelBufferLockBaseAddress(source, .readOnly)
        CVPixelBufferLockBaseAddress(dst, [])
        defer {
            CVPixelBufferUnlockBaseAddress(dst, [])
            CVPixelBufferUnlockBaseAddress(source, .readOnly)
        }

        let planeCount = CVPixelBufferGetPlaneCount(source)
        if planeCount == 0 {
            guard let srcBase = CVPixelBufferGetBaseAddress(source),
                  let dstBase = CVPixelBufferGetBaseAddress(dst) else {
                return nil
            }
            let srcStride = CVPixelBufferGetBytesPerRow(source)
            let dstStride = CVPixelBufferGetBytesPerRow(dst)
            let copyBytes = min(srcStride, dstStride)
            for row in 0..<height {
                memcpy(dstBase.advanced(by: row * dstStride), srcBase.advanced(by: row * srcStride), copyBytes)
            }
        } else {
            for plane in 0..<planeCount {
                guard let srcBase = CVPixelBufferGetBaseAddressOfPlane(source, plane),
                      let dstBase = CVPixelBufferGetBaseAddressOfPlane(dst, plane) else {
                    return nil
                }
                let srcStride = CVPixelBufferGetBytesPerRowOfPlane(source, plane)
                let dstStride = CVPixelBufferGetBytesPerRowOfPlane(dst, plane)
                let planeHeight = min(CVPixelBufferGetHeightOfPlane(source, plane), CVPixelBufferGetHeightOfPlane(dst, plane))
                let copyBytes = min(srcStride, dstStride)
                for row in 0..<planeHeight {
                    memcpy(dstBase.advanced(by: row * dstStride), srcBase.advanced(by: row * srcStride), copyBytes)
                }
            }
        }

        CVBufferPropagateAttachments(source, dst)
        return dst
    }

    /// Test helper: awaits until any queued render work on `renderQueue` has completed.
    func drainRenderQueue() async {
        await withCheckedContinuation { cont in
            renderQueue.async { cont.resume() }
        }
    }

    /// Test helper: awaits until any queued snapshot/freeze copy work on `snapshotQueue` has completed.
    func drainSnapshotQueue() async {
        await withCheckedContinuation { cont in
            snapshotQueue.async { cont.resume() }
        }
    }

    /// Test helpers for verifying off-pool freeze-frame handoff.
    var hasLastRenderedPixelBuffer: Bool {
        controlState.withLock { $0.lastRenderedPixelBuffer != nil }
    }

    var frozenPixelBufferIdentity: ObjectIdentifier? {
        controlState.withLock { $0.frozenPixelBuffer.map { ObjectIdentifier($0.value) } }
    }

    func seedLastRenderedPixelBufferForTesting(_ buffer: CVPixelBuffer) {
        let boxed = UncheckedSendableBox(buffer)
        controlState.withLock { $0.lastRenderedPixelBuffer = boxed }
    }

    func enqueueAndDrainForTesting(_ buffer: CVPixelBuffer) {
        let boxed = UncheckedSendableBox(buffer)
        mailbox.withLock { $0 = boxed }
        drainLatestRenderFrame()
    }

    func armStartupBlankFilter() {
        controlState.withLock { $0.startupFramesToInspect = 10 }
    }

    func setFrozen(_ frozen: Bool) {
        if frozen {
            // Stop any unrendered frame from replacing what is already on screen.
            clearPendingRenderFrame()
        }
        let copyJob: (buffer: UncheckedSendableBox<CVPixelBuffer>, generation: UInt64)? = controlState.withLock { state in
            state.isFrozen = frozen
            state.freezeGeneration &+= 1
            if frozen {
                if let lastRendered = state.lastRenderedPixelBuffer {
                    state.lastRenderedPixelBuffer = nil
                    state.frozenPixelBuffer = lastRendered
                    state.needsFreezePixelBuffer = false
                    return (lastRendered, state.freezeGeneration)
                } else {
                    state.lastRenderedPixelBuffer = nil
                    state.needsFreezePixelBuffer = true
                    return nil
                }
            } else {
                state.needsFreezePixelBuffer = false
                state.frozenPixelBuffer = nil
                return nil
            }
        }
        if let copyJob {
            // Immediately replace the pool-backed reference with an off-pool copy so freezing
            // indefinitely never starves AVFoundation's capture buffer pool.
            snapshotQueue.async { [weak self] in
                guard let self else { return }
                let boxedCopy = Self.copyPixelBuffer(copyJob.buffer.value).map(UncheckedSendableBox.init)
                self.controlState.withLock { state in
                    if state.isFrozen && state.freezeGeneration == copyJob.generation {
                        // Replace with off-pool copy, or drop the pool reference if allocation failed
                        // so a failed copy never pins an AVFoundation capture-pool buffer indefinitely.
                        state.frozenPixelBuffer = boxedCopy
                    }
                }
            }
        }
    }

    func cancelPendingScreenshots() {
        clearPendingRenderFrame()
        let (requests, overscanReqs) = controlState.withLock { state -> ([ScreenshotRequest], [OverscanRequest]) in
            let sReqs = state.pendingScreenshots
            let oReqs = state.pendingOverscanRequests
            state.pendingScreenshots.removeAll()
            state.pendingOverscanRequests.removeAll()
            state.lastRenderedPixelBuffer = nil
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
        if let hdrColorSpace = rawHDRColorSpace(for: pixelBuffer) {
            return ciContext.createCGImage(
                ciImage,
                from: ciImage.extent,
                format: .RGBA16,
                colorSpace: hdrColorSpace
            )
        }
        return ciContext.createCGImage(ciImage, from: ciImage.extent)
    }

    private static func rawHDRColorSpace(for pixelBuffer: CVPixelBuffer) -> CGColorSpace? {
        guard let transfer = CVBufferCopyAttachment(
            pixelBuffer,
            kCVImageBufferTransferFunctionKey,
            nil
        ) else {
            return nil
        }
        if CFEqual(transfer, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ) {
            return CGColorSpace(name: CGColorSpace.itur_2100_PQ)
        }
        if CFEqual(transfer, kCVImageBufferTransferFunction_ITU_R_2100_HLG) {
            return CGColorSpace(name: CGColorSpace.itur_2100_HLG)
        }
        return nil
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

        // Filter uninitialized startup frames BEFORE consuming pending screenshot/overscan requests
        // or updating frozen/rendered buffers, so requests are never silently dropped on a blank frame.
        let inspectStartup = controlState.withLock { $0.startupFramesToInspect > 0 }
        if inspectStartup {
            if CaptureEngine.isUninitializedYUVFrame(pixelBuffer) {
                controlState.withLock { $0.startupFramesToInspect = max(0, $0.startupFramesToInspect - 1) }
                return
            } else {
                controlState.withLock { $0.startupFramesToInspect = 0 }
            }
        }

        // Single unfair-lock acquisition for all hot-path state flags.
        let boxedPixelBuffer = UncheckedSendableBox(pixelBuffer)
        let (frozen, captureFreezeFrame, freezeGen, screenshotRequests, overscanRequests) = controlState.withLock {
            state -> (Bool, Bool, UInt64, [ScreenshotRequest], [OverscanRequest]) in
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
            return (isFrozen, captureFreeze, state.freezeGeneration, sReqs, oReqs)
        }

        if captureFreezeFrame && frozen {
            snapshotQueue.async { [weak self] in
                guard let self else { return }
                let boxedCopy = Self.copyPixelBuffer(boxedPixelBuffer.value).map(UncheckedSendableBox.init)
                self.controlState.withLock { state in
                    if state.isFrozen && state.freezeGeneration == freezeGen {
                        // Replace with off-pool copy, or release the pool buffer if copying failed.
                        state.frozenPixelBuffer = boxedCopy
                    }
                }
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

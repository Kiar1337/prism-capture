import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import os
import QuartzCore

/// Hot-path `AVCaptureVideoDataOutputSampleBufferDelegate` decoupled from `CaptureEngine`.
///
/// Hands frames immediately to a dedicated `.userInteractive` Metal render thread via a 1-slot
/// latest-frame mailbox so `videoQueue` never stalls on GPU encoding or `CAMetalLayer.nextDrawable()`.
///
/// Synchronization:
/// - `controlState` (`OSAllocatedUnfairLock<ControlState>`): guards freeze state, pending
///   screenshot/overscan requests, and startup blank-frame inspection count.
/// - `mailbox` (`OSAllocatedUnfairLock<MailboxSlot?>`): 1-slot latest-frame
///   handoff from `videoQueue` to `renderQueue`.
/// - Immutable after `init`: `sessionBox`, `renderer`, `latencyTracker`, `recordingManager`,
///   `replayBufferManager`, `ciContext`, `snapshotQueue`, `renderQueue`, `renderTrigger`.
final class VideoSampleDelegate: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, Sendable {
    private struct ScreenshotRequest: Sendable {
        let includeEffects: Bool
        let forceSDR: Bool
        let includeHDRPair: Bool
        /// Only a small picture of about this size is needed.
        var smallSize: CGSize?
        let completion: @Sendable (CGImage?, CGImage?) -> Void
    }

    private struct OverscanRequest: Sendable {
        let aspectOverride: AspectRatioOverride
        let completion: @Sendable ((Float, Float)?) -> Void
    }

    private struct MailboxSlot: Sendable {
        let pixelBuffer: UncheckedSendableBox<CVPixelBuffer>
        let arrivalMediaTime: Double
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
        var latencyProbe: LatencyLoopbackProbe?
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
    private let mailbox = OSAllocatedUnfairLock<MailboxSlot?>(initialState: nil)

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

    func setLatencyLoopbackProbe(_ probe: LatencyLoopbackProbe?) {
        controlState.withLock { $0.latencyProbe = probe }
    }

    private func enqueueLatestForRender(_ pixelBuffer: CVPixelBuffer, arrivalMediaTime: Double) {
        let boxed = UncheckedSendableBox(pixelBuffer)
        let superseded = mailbox.withLock { pending -> Bool in
            let wasPresent = (pending != nil)
            pending = MailboxSlot(pixelBuffer: boxed, arrivalMediaTime: arrivalMediaTime)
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
        let taken = mailbox.withLock { pending -> MailboxSlot? in
            let current = pending
            pending = nil
            return current
        }
        guard let slot = taken else { return }
        let (shouldRender, probe) = controlState.withLock { state -> (Bool, LatencyLoopbackProbe?) in
            guard !state.isFrozen else { return (false, nil) }
            state.lastRenderedPixelBuffer = slot.pixelBuffer
            return (true, state.latencyProbe)
        }
        guard shouldRender else { return }
        let buffer = slot.pixelBuffer.value
        let tracker = latencyTracker
        renderer?.render(
            pixelBuffer: buffer,
            arrivalMediaTime: slot.arrivalMediaTime,
            onGPUCompleted: { gpuDuration in
                tracker.recordRenderDuration(gpuDuration)
            },
            onPresented: { presentedTime, arrivalTime in
                if let screenMs = tracker.recordScreenPresentation(presentedTime: presentedTime, arrivalTime: arrivalTime) {
                    probe?.recordPreviewPresentation(
                        presentedTime: presentedTime,
                        arrivalTime: arrivalTime,
                        screenLatencyMs: screenMs
                    )
                }
            }
        )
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
        lastRenderedPixelBufferIdentity != nil
    }

    var lastRenderedPixelBufferIdentity: ObjectIdentifier? {
        controlState.withLock { $0.lastRenderedPixelBuffer.map { ObjectIdentifier($0.value) } }
    }

    /// Test helper: runs `body` while the render thread takes no frames, as if it were still busy.
    func withRenderingHeldForTesting(_ body: () throws -> Void) rethrows {
        renderTrigger.suspend()
        defer { renderTrigger.resume() }
        try body()
    }

    var frozenPixelBufferIdentity: ObjectIdentifier? {
        controlState.withLock { $0.frozenPixelBuffer.map { ObjectIdentifier($0.value) } }
    }

    func seedLastRenderedPixelBufferForTesting(_ buffer: CVPixelBuffer) {
        let boxed = UncheckedSendableBox(buffer)
        controlState.withLock { $0.lastRenderedPixelBuffer = boxed }
    }

    func enqueueForTesting(_ buffer: CVPixelBuffer, arrivalMediaTime: Double = CACurrentMediaTime()) {
        enqueueLatestForRender(buffer, arrivalMediaTime: arrivalMediaTime)
    }

    func enqueueAndDrainForTesting(_ buffer: CVPixelBuffer) {
        let boxed = UncheckedSendableBox(buffer)
        let slot = MailboxSlot(pixelBuffer: boxed, arrivalMediaTime: CACurrentMediaTime())
        mailbox.withLock { $0 = slot }
        drainLatestRenderFrame()
    }

    /// Stops frame delivery before the session is reconfigured, so frames the old source sends
    /// until `commitConfiguration()` never reach the pipeline. Pair with `attachForNewSource`.
    nonisolated static func detach(from output: AVCaptureVideoDataOutput) {
        output.setSampleBufferDelegate(nil, queue: nil)
    }

    /// Discards whatever the old source left behind, then resumes frame delivery. Call on the session
    /// queue once the new configuration is committed, with delivery stopped by `detach(from:)`.
    func attachForNewSource(to output: AVCaptureVideoDataOutput, queue: DispatchQueue) {
        // Wait only for a frame callback that is already running. Never wait for `renderQueue`:
        // it can block in `nextDrawable()` while the window is hidden.
        queue.sync {}
        clearPendingRenderFrame()
        latencyTracker.reset()
        armStartupBlankFilter()
        renderer?.resetColorDetection()
        // An old frame may still be rendering and would use up that reset. Queue another one behind
        // it; new frames render after it because `renderQueue` is serial.
        renderQueue.async { [renderer] in
            renderer?.resetColorDetection()
        }
        output.setSampleBufferDelegate(self, queue: queue)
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
            state.latencyProbe = nil
            return (sReqs, oReqs)
        }
        for req in requests {
            req.completion(nil, nil)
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

    func requestSnapshot(includeEffects: Bool, forceSDR: Bool = false, _ completion: @escaping @Sendable (CGImage?) -> Void) {
        let frozenBox: UncheckedSendableBox<CVPixelBuffer>? = controlState.withLock { state in
            if state.isFrozen, let frozen = state.frozenPixelBuffer {
                return frozen
            }
            state.pendingScreenshots.append(
                ScreenshotRequest(
                    includeEffects: includeEffects,
                    forceSDR: forceSDR,
                    includeHDRPair: false,
                    completion: { primary, _ in completion(primary) }
                )
            )
            return nil
        }
        if let frozenBox {
            let context = self.ciContext
            let renderer = self.renderer
            snapshotQueue.async {
                completion(
                    Self.renderCGImage(
                        from: frozenBox.value,
                        includeEffects: includeEffects,
                        forceSDR: forceSDR,
                        renderer: renderer,
                        ciContext: context.value
                    )
                )
            }
        }
    }

    /// A small SDR picture without effects that covers `size` (in pixels), made from the next frame.
    func requestSmallPicture(covering size: CGSize, _ completion: @escaping @Sendable (CGImage?) -> Void) {
        let frozenBox: UncheckedSendableBox<CVPixelBuffer>? = controlState.withLock { state in
            if state.isFrozen, let frozen = state.frozenPixelBuffer {
                return frozen
            }
            state.pendingScreenshots.append(
                ScreenshotRequest(
                    includeEffects: false,
                    forceSDR: true,
                    includeHDRPair: false,
                    smallSize: size,
                    completion: { picture, _ in completion(picture) }
                )
            )
            return nil
        }
        if let frozenBox {
            let context = self.ciContext
            let renderer = self.renderer
            snapshotQueue.async {
                completion(Self.renderSmallPicture(
                    from: frozenBox.value, covering: size, renderer: renderer, ciContext: context.value
                ))
            }
        }
    }

    private static func renderSmallPicture(
        from pixelBuffer: CVPixelBuffer,
        covering size: CGSize,
        renderer: MetalRenderer?,
        ciContext: CIContext
    ) -> CGImage? {
        guard (renderer?.resolvedSnapshotHDRTransfer(for: pixelBuffer) ?? 0) == 0 else {
            // HDR has to be tone-mapped, which the screenshot path does.
            return renderCGImage(from: pixelBuffer, includeEffects: false, forceSDR: true, renderer: renderer, ciContext: ciContext)
        }
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        guard image.extent.width > 0, image.extent.height > 0 else { return nil }
        let scale = min(1, max(size.width / image.extent.width, size.height / image.extent.height))
        let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale), highQualityDownsample: true)
        return ciContext.createCGImage(small, from: small.extent.integral)
    }

    func requestClipboardSnapshot(
        includeEffects: Bool,
        isHDRCapture: Bool,
        _ completion: @escaping @Sendable (_ sdrImage: CGImage?, _ hdrImage: CGImage?) -> Void
    ) {
        let frozenBox: UncheckedSendableBox<CVPixelBuffer>? = controlState.withLock { state in
            if state.isFrozen, let frozen = state.frozenPixelBuffer {
                return frozen
            }
            state.pendingScreenshots.append(
                ScreenshotRequest(
                    includeEffects: includeEffects,
                    forceSDR: true,
                    includeHDRPair: isHDRCapture,
                    completion: completion
                )
            )
            return nil
        }
        if let frozenBox {
            let context = self.ciContext
            let renderer = self.renderer
            snapshotQueue.async {
                let sdr = Self.renderCGImage(
                    from: frozenBox.value,
                    includeEffects: includeEffects,
                    forceSDR: true,
                    renderer: renderer,
                    ciContext: context.value
                )
                let hdr = isHDRCapture
                    ? Self.renderCGImage(
                        from: frozenBox.value,
                        includeEffects: includeEffects,
                        forceSDR: false,
                        renderer: renderer,
                        ciContext: context.value
                    )
                    : nil
                completion(sdr, hdr)
            }
        }
    }

    static func renderCGImage(
        from pixelBuffer: CVPixelBuffer,
        includeEffects: Bool,
        forceSDR: Bool = false,
        renderer: MetalRenderer?,
        ciContext: CIContext
    ) -> CGImage? {
        if includeEffects, let processed = renderer?.renderSnapshotCGImage(pixelBuffer: pixelBuffer, forceSDR: forceSDR) {
            return processed
        }
        let resolvedTransfer: UInt32 = renderer?.resolvedSnapshotHDRTransfer(for: pixelBuffer)
            ?? (rawHDRColorSpace(for: pixelBuffer) != nil ? 1 : 0)
        let isHDRSignal = (resolvedTransfer != 0)
        if isHDRSignal, let renderer {
            if forceSDR, let toneMapped = renderer.renderSnapshotCGImage(pixelBuffer: pixelBuffer, forceSDR: true, bypassEffects: true) {
                return toneMapped
            }
            // Untagged buffer with forced HDR10/HLG: CoreImage would interpret raw PQ/HLG codes as SDR.
            if !forceSDR, rawHDRColorSpace(for: pixelBuffer) == nil,
               let hdrSnapshot = renderer.renderSnapshotCGImage(pixelBuffer: pixelBuffer, forceSDR: false, bypassEffects: true) {
                return hdrSnapshot
            }
        }
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        if !forceSDR, let hdrColorSpace = rawHDRColorSpace(for: pixelBuffer) {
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
        let arrivalMediaTime = CACurrentMediaTime()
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
        let (frozen, captureFreezeFrame, freezeGen, screenshotRequests, overscanRequests, latencyProbe) = controlState.withLock {
            state -> (Bool, Bool, UInt64, [ScreenshotRequest], [OverscanRequest], LatencyLoopbackProbe?) in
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
            return (isFrozen, captureFreeze, state.freezeGeneration, sReqs, oReqs, state.latencyProbe)
        }

        if let latencyProbe {
            latencyProbe.processVideoFrame(pixelBuffer: pixelBuffer, arrivalMediaTime: arrivalMediaTime)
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
            enqueueLatestForRender(pixelBuffer, arrivalMediaTime: arrivalMediaTime)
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

                struct RenderCacheKey: Hashable {
                    let includeEffects: Bool
                    let forceSDR: Bool
                }
                var cache: [RenderCacheKey: CGImage] = [:]
                func image(includeEffects: Bool, forceSDR: Bool) -> CGImage? {
                    let key = RenderCacheKey(includeEffects: includeEffects, forceSDR: forceSDR)
                    if let hit = cache[key] { return hit }
                    let rendered = Self.renderCGImage(
                        from: boxedPixelBuffer.value,
                        includeEffects: includeEffects,
                        forceSDR: forceSDR,
                        renderer: renderer,
                        ciContext: context.value
                    )
                    if let rendered { cache[key] = rendered }
                    return rendered
                }
                for req in allRequests {
                    if let size = req.smallSize {
                        req.completion(Self.renderSmallPicture(
                            from: boxedPixelBuffer.value, covering: size, renderer: renderer, ciContext: context.value
                        ), nil)
                        continue
                    }
                    let primary = image(includeEffects: req.includeEffects, forceSDR: req.forceSDR)
                    let hdr = req.includeHDRPair ? image(includeEffects: req.includeEffects, forceSDR: false) : nil
                    req.completion(primary, hdr)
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

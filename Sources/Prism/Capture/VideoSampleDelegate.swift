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
/// - `stateLock` (`OSAllocatedUnfairLock`): guards `isFrozen`, `needsFreezePixelBuffer`,
///   `frozenPixelBuffer`, `pendingScreenshots`, `pendingOverscanRequests`, `startupFramesToInspect`.
/// - `mailboxLock` (`OSAllocatedUnfairLock`): guards `pendingRenderBuffer` (written on `videoQueue`,
///   consumed on `renderQueue`).
/// - Immutable after `init`: `session`, `renderer`, `latencyTracker`, `recordingManager`,
///   `replayBufferManager`, `ciContext`, `snapshotQueue`, `renderQueue`, `renderTrigger`.
final class VideoSampleDelegate: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private struct ScreenshotRequest {
        let includeEffects: Bool
        let completion: @Sendable (CGImage?) -> Void
    }

    private struct OverscanRequest {
        let aspectOverride: AspectRatioOverride
        let completion: @Sendable ((Float, Float)?) -> Void
    }

    private weak var session: AVCaptureSession?
    private let renderer: MetalRenderer?
    private let latencyTracker: LatencyTracker
    private let recordingManager: RecordingManager
    private let replayBufferManager: ReplayBufferManager?

    private let stateLock = OSAllocatedUnfairLock()
    private var isFrozen = false
    private var needsFreezePixelBuffer = false
    private var frozenPixelBuffer: CVPixelBuffer?
    private var pendingScreenshots: [ScreenshotRequest] = []
    private var pendingOverscanRequests: [OverscanRequest] = []
    private var startupFramesToInspect = 0
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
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
    private let mailboxLock = OSAllocatedUnfairLock()
    private var pendingRenderBuffer: CVPixelBuffer?

    init(
        session: AVCaptureSession,
        renderer: MetalRenderer?,
        latencyTracker: LatencyTracker,
        recordingManager: RecordingManager,
        replayBufferManager: ReplayBufferManager? = nil
    ) {
        self.session = session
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
        mailboxLock.lock()
        let superseded = (pendingRenderBuffer != nil)
        pendingRenderBuffer = pixelBuffer
        mailboxLock.unlock()
        if superseded {
            latencyTracker.recordMailboxSuperseded()
        }
        renderTrigger.add(data: 1)
    }

    private func clearPendingRenderFrame() {
        mailboxLock.lock()
        pendingRenderBuffer = nil
        mailboxLock.unlock()
    }

    private func drainLatestRenderFrame() {
        mailboxLock.lock()
        let buffer = pendingRenderBuffer
        pendingRenderBuffer = nil
        mailboxLock.unlock()
        guard let buffer else { return }
        let tracker = latencyTracker
        renderer?.render(pixelBuffer: buffer) { gpuDuration in
            tracker.recordRenderDuration(gpuDuration)
        }
    }

    func armStartupBlankFilter() {
        stateLock.lock()
        startupFramesToInspect = 10
        stateLock.unlock()
    }

    func setFrozen(_ frozen: Bool) {
        stateLock.lock()
        isFrozen = frozen
        if frozen {
            needsFreezePixelBuffer = true
        } else {
            needsFreezePixelBuffer = false
            frozenPixelBuffer = nil
        }
        stateLock.unlock()
        if frozen {
            clearPendingRenderFrame()
        }
    }

    func cancelPendingScreenshots() {
        clearPendingRenderFrame()
        stateLock.lock()
        let requests = pendingScreenshots
        let overscanReqs = pendingOverscanRequests
        pendingScreenshots.removeAll()
        pendingOverscanRequests.removeAll()
        frozenPixelBuffer = nil
        needsFreezePixelBuffer = false
        stateLock.unlock()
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
        stateLock.lock()
        if isFrozen, let frozenPixelBuffer {
            stateLock.unlock()
            nonisolated(unsafe) let buffer = frozenPixelBuffer
            snapshotQueue.async {
                completion(CaptureEngine.detectOverscanTrim(in: buffer, aspectOverride: aspectOverride))
            }
            return
        }
        pendingOverscanRequests.append(OverscanRequest(aspectOverride: aspectOverride, completion: completion))
        stateLock.unlock()
    }

    func requestSnapshot(includeEffects: Bool, _ completion: @escaping @Sendable (CGImage?) -> Void) {
        stateLock.lock()
        if isFrozen, let frozenPixelBuffer {
            stateLock.unlock()
            nonisolated(unsafe) let buffer = frozenPixelBuffer
            let context = self.ciContext
            let renderer = self.renderer
            snapshotQueue.async {
                completion(Self.renderCGImage(from: buffer, includeEffects: includeEffects, renderer: renderer, ciContext: context))
            }
            return
        }
        pendingScreenshots.append(ScreenshotRequest(includeEffects: includeEffects, completion: completion))
        stateLock.unlock()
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
        let activeClock = session?.synchronizationClock ?? CMClockGetHostTimeClock()
        let arrivalHostTime = CMClockGetTime(activeClock)
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        // Single unfair-lock acquisition for all hot-path state flags.
        stateLock.lock()
        let inspectStartup = startupFramesToInspect > 0
        let frozen = isFrozen
        let captureFreezeFrame = needsFreezePixelBuffer
        if captureFreezeFrame {
            needsFreezePixelBuffer = false
        }
        let screenshotRequests: [ScreenshotRequest]
        if pendingScreenshots.isEmpty {
            screenshotRequests = []
        } else {
            screenshotRequests = pendingScreenshots
            pendingScreenshots.removeAll(keepingCapacity: true)
        }
        let overscanRequests: [OverscanRequest]
        if pendingOverscanRequests.isEmpty {
            overscanRequests = []
        } else {
            overscanRequests = pendingOverscanRequests
            pendingOverscanRequests.removeAll(keepingCapacity: true)
        }
        if captureFreezeFrame && frozen {
            frozenPixelBuffer = pixelBuffer
        }
        stateLock.unlock()

        if inspectStartup {
            if CaptureEngine.isUninitializedYUVFrame(pixelBuffer) {
                stateLock.lock()
                startupFramesToInspect = max(0, startupFramesToInspect - 1)
                stateLock.unlock()
                return
            } else {
                stateLock.lock()
                startupFramesToInspect = 0
                stateLock.unlock()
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
            nonisolated(unsafe) let analysisBuffer = pixelBuffer
            snapshotQueue.async {
                for req in overscanRequests {
                    req.completion(CaptureEngine.detectOverscanTrim(in: analysisBuffer, aspectOverride: req.aspectOverride))
                }
            }
        }

        if captureFreezeFrame || !screenshotRequests.isEmpty {
            nonisolated(unsafe) let snapshotBuffer = pixelBuffer
            let context = self.ciContext
            let renderer = self.renderer
            snapshotQueue.async { [weak self] in
                var lateFreezeRequests: [ScreenshotRequest] = []
                if captureFreezeFrame, let self {
                    self.stateLock.lock()
                    if self.isFrozen {
                        lateFreezeRequests = self.pendingScreenshots
                        self.pendingScreenshots.removeAll()
                    }
                    self.stateLock.unlock()
                }
                let allRequests = screenshotRequests + lateFreezeRequests
                guard !allRequests.isEmpty else { return }

                var cachedRaw: CGImage?
                var cachedProcessed: CGImage?
                for req in allRequests {
                    if req.includeEffects {
                        if cachedProcessed == nil {
                            cachedProcessed = Self.renderCGImage(
                                from: snapshotBuffer,
                                includeEffects: true,
                                renderer: renderer,
                                ciContext: context
                            )
                        }
                        req.completion(cachedProcessed)
                    } else {
                        if cachedRaw == nil {
                            cachedRaw = Self.renderCGImage(
                                from: snapshotBuffer,
                                includeEffects: false,
                                renderer: renderer,
                                ciContext: context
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

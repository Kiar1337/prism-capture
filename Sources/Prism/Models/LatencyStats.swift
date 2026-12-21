import CoreMedia
import Foundation
import os

public struct LatencySnapshot: Sendable, Equatable {
    public var fps: Double = 0
    public var targetFPS: Double = 0
    public var frameIntervalMs: Double = 0
    public var maxIntervalMs: Double = 0
    public var renderTimeMs: Double = 0
    public var peakRenderTimeMs: Double = 0
    public var deliveryLatencyMs: Double = 0
    public var instantDeliveryLatencyMs: Double = 0
    public var peakDeliveryLatencyMs: Double = 0
    public var droppedFrames: Int = 0
    public var mailboxSupersededFrames: Int = 0
    public var vsyncSkippedFrames: Int = 0
    /// Preview frames the renderer gave up on (GPU still busy with 2 frames, or no drawable).
    public var renderSkippedFrames: Int = 0
    public var totalFrames: Int = 0
    public var activeResolution: String = "—"
    public var activePixelFormat: String = "—"
    public var renderPathLabel: String = "—"
    public var isMetalFXActive: Bool = false

    /// Percentage of captured frames trimmed by the VSync anti-buildup guard.
    public var vsyncSkipPercent: Double {
        guard totalFrames > 0, vsyncSkippedFrames > 0 else { return 0 }
        return min(100.0, (Double(vsyncSkippedFrames) / Double(totalFrames)) * 100.0)
    }

    public init(
        fps: Double = 0,
        targetFPS: Double = 0,
        frameIntervalMs: Double = 0,
        maxIntervalMs: Double = 0,
        renderTimeMs: Double = 0,
        peakRenderTimeMs: Double = 0,
        deliveryLatencyMs: Double = 0,
        instantDeliveryLatencyMs: Double = 0,
        peakDeliveryLatencyMs: Double = 0,
        droppedFrames: Int = 0,
        mailboxSupersededFrames: Int = 0,
        vsyncSkippedFrames: Int = 0,
        renderSkippedFrames: Int = 0,
        totalFrames: Int = 0,
        activeResolution: String = "—",
        activePixelFormat: String = "—",
        renderPathLabel: String = "—",
        isMetalFXActive: Bool = false
    ) {
        self.fps = fps
        self.targetFPS = targetFPS
        self.frameIntervalMs = frameIntervalMs
        self.maxIntervalMs = maxIntervalMs
        self.renderTimeMs = renderTimeMs
        self.peakRenderTimeMs = peakRenderTimeMs
        self.deliveryLatencyMs = deliveryLatencyMs
        self.instantDeliveryLatencyMs = instantDeliveryLatencyMs
        self.peakDeliveryLatencyMs = peakDeliveryLatencyMs
        self.droppedFrames = droppedFrames
        self.mailboxSupersededFrames = mailboxSupersededFrames
        self.vsyncSkippedFrames = vsyncSkippedFrames
        self.renderSkippedFrames = renderSkippedFrames
        self.totalFrames = totalFrames
        self.activeResolution = activeResolution
        self.activePixelFormat = activePixelFormat
        self.renderPathLabel = renderPathLabel
        self.isMetalFXActive = isMetalFXActive
    }
}

/// Thread-safe, low-overhead latency & frame-rate tracker updated on the capture/render queue.
public final class LatencyTracker: Sendable {
    private struct State {
        var lastFrameHostSeconds: Double = 0
        var lastFrameWallUptimeNs: UInt64 = 0
        var peakWindowStartSeconds: Double = 0
        var smoothedFPS: Double = 0
        var targetFPS: Double = 0
        var smoothedIntervalMs: Double = 0
        var maxIntervalMs: Double = 0
        var smoothedRenderMs: Double = 0
        var peakRenderMs: Double = 0
        var smoothedDeliveryMs: Double = 0
        var instantDeliveryMs: Double = 0
        var peakDeliveryMs: Double = 0
        var droppedFrames: Int = 0
        var mailboxSupersededFrames: Int = 0
        var vsyncSkippedFrames: Int = 0
        var renderSkippedFrames: Int = 0
        var totalFrames: Int = 0
        var lastWidth: Int = 0
        var lastHeight: Int = 0
        var lastPixelFormat: OSType = 0
        var resolution: String = "—"
        var pixelFormat: String = "—"
        var renderPathLabel: String = "—"
        var isMetalFXActive: Bool = false
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    public func setTargetFPS(_ targetFPS: Double) {
        lock.withLock { state in
            state.targetFPS = targetFPS
        }
    }

    public func recordFrame(
        presentationTime: CMTime,
        renderDurationSeconds: Double?,
        width: Int,
        height: Int,
        pixelFormat: OSType,
        hostTime: CMTime? = nil
    ) {
        let nowHost = hostTime ?? CMClockGetTime(CMClockGetHostTimeClock())
        let nowSeconds = CMTimeGetSeconds(nowHost)
        let ptsSeconds = CMTimeGetSeconds(presentationTime)

        let rawDeliveryMs: Double?
        if presentationTime.isValid, presentationTime.isNumeric, nowSeconds > ptsSeconds {
            let deltaMs = (nowSeconds - ptsSeconds) * 1000.0
            // Ignore nonsensical deltas (e.g. if device clock isn't synced to host time)
            rawDeliveryMs = (deltaMs >= 0 && deltaMs < 1000.0) ? deltaMs : nil
        } else {
            rawDeliveryMs = nil
        }

        let renderMs = renderDurationSeconds.map { max(0, $0 * 1000.0) }

        lock.withLock { state in
            state.totalFrames += 1
            if state.lastWidth != width || state.lastHeight != height {
                state.lastWidth = width
                state.lastHeight = height
                state.resolution = "\(width)×\(height)"
            }
            if state.lastPixelFormat != pixelFormat {
                state.lastPixelFormat = pixelFormat
                state.pixelFormat = PixelFormatClassifier.fourCCString(pixelFormat)
            }

            if state.peakWindowStartSeconds == 0 || (nowSeconds - state.peakWindowStartSeconds) >= 3.0 {
                state.peakWindowStartSeconds = nowSeconds
                state.maxIntervalMs = 0
                state.peakDeliveryMs = 0
                state.peakRenderMs = 0
            }

            if state.lastFrameHostSeconds > 0 {
                let delta = nowSeconds - state.lastFrameHostSeconds
                if delta > 0.0005 && delta < 2.0 {
                    let instantIntervalMs = delta * 1000.0
                    let alpha = 0.15
                    state.smoothedIntervalMs = state.smoothedIntervalMs == 0
                        ? instantIntervalMs
                        : state.smoothedIntervalMs * (1.0 - alpha) + instantIntervalMs * alpha
                    state.smoothedFPS = state.smoothedIntervalMs > 0 ? (1000.0 / state.smoothedIntervalMs) : 0
                    if instantIntervalMs > state.maxIntervalMs {
                        state.maxIntervalMs = instantIntervalMs
                    }
                }
            }
            state.lastFrameHostSeconds = nowSeconds
            state.lastFrameWallUptimeNs = DispatchTime.now().uptimeNanoseconds

            let alpha = 0.2
            if let renderMs {
                state.smoothedRenderMs = state.smoothedRenderMs == 0
                    ? renderMs
                    : state.smoothedRenderMs * (1.0 - alpha) + renderMs * alpha
                if renderMs > state.peakRenderMs {
                    state.peakRenderMs = renderMs
                }
            }

            if let deliveryMs = rawDeliveryMs {
                state.instantDeliveryMs = deliveryMs
                state.smoothedDeliveryMs = state.smoothedDeliveryMs == 0
                    ? deliveryMs
                    : state.smoothedDeliveryMs * (1.0 - alpha) + deliveryMs * alpha
                if deliveryMs > state.peakDeliveryMs {
                    state.peakDeliveryMs = deliveryMs
                }
            }
        }
    }

    public func recordRenderDuration(_ durationSeconds: Double) {
        guard durationSeconds.isFinite, durationSeconds >= 0, durationSeconds < 1.0 else { return }
        let renderMs = durationSeconds * 1000.0
        lock.withLock { state in
            let alpha = 0.2
            state.smoothedRenderMs = state.smoothedRenderMs == 0
                ? renderMs
                : state.smoothedRenderMs * (1.0 - alpha) + renderMs * alpha
            if renderMs > state.peakRenderMs {
                state.peakRenderMs = renderMs
            }
        }
    }

    public func recordDroppedFrame() {
        lock.withLock { state in
            state.droppedFrames += 1
        }
    }

    public func recordMailboxSuperseded() {
        lock.withLock { state in
            state.mailboxSupersededFrames += 1
        }
    }

    public func updateRendererDiagnostics(vsyncSkips: Int, renderSkips: Int, pathLabel: String, metalFXActive: Bool = false) {
        lock.withLock { state in
            state.vsyncSkippedFrames = vsyncSkips
            state.renderSkippedFrames = renderSkips
            state.renderPathLabel = pathLabel
            state.isMetalFXActive = metalFXActive
        }
    }

    public func reset() {
        lock.withLock { state in
            state = State()
        }
    }

    public func activeDimensions() -> (width: Int, height: Int)? {
        lock.withLock { state in
            guard state.lastWidth > 0, state.lastHeight > 0 else { return nil }
            return (state.lastWidth, state.lastHeight)
        }
    }

    public func snapshot(nowUptimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds) -> LatencySnapshot {
        lock.withLock { state in
            let isStale = state.lastFrameWallUptimeNs > 0
                && nowUptimeNs > state.lastFrameWallUptimeNs
                && (nowUptimeNs - state.lastFrameWallUptimeNs) > 1_500_000_000
            return LatencySnapshot(
                fps: isStale ? 0 : state.smoothedFPS,
                targetFPS: state.targetFPS,
                frameIntervalMs: isStale ? 0 : state.smoothedIntervalMs,
                maxIntervalMs: state.maxIntervalMs,
                renderTimeMs: state.smoothedRenderMs,
                peakRenderTimeMs: state.peakRenderMs,
                deliveryLatencyMs: state.smoothedDeliveryMs,
                instantDeliveryLatencyMs: state.instantDeliveryMs,
                peakDeliveryLatencyMs: state.peakDeliveryMs,
                droppedFrames: state.droppedFrames,
                mailboxSupersededFrames: state.mailboxSupersededFrames,
                vsyncSkippedFrames: state.vsyncSkippedFrames,
                renderSkippedFrames: state.renderSkippedFrames,
                totalFrames: state.totalFrames,
                activeResolution: state.resolution,
                activePixelFormat: state.pixelFormat,
                renderPathLabel: state.renderPathLabel,
                isMetalFXActive: state.isMetalFXActive
            )
        }
    }
}

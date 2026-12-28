import Foundation

/// Tracks sustained low-FPS throttling and frame-drop surges over sliding windows
/// to decide when `CaptureEngine` should step down to a lower-bandwidth video format.
public struct BandwidthMonitor: Sendable {
    private static let maxFallbackAttempts = 2
    /// Wait before evaluating so initial capture startup doesn't trigger a spurious fallback.
    private static let warmupSeconds: TimeInterval = 2.0
    private static let minHighFPSTarget: Double = 45.0
    private static let minFramesBeforeLowFPSCheck = 60
    /// Capture rate below 72% of target FPS counts as sustained throttling.
    private static let lowFPSRatioThreshold: Double = 0.72
    /// Drops observed within this window count as fresh bottleneck evidence.
    private static let recentDropWindowSeconds: TimeInterval = 1.5
    /// Peak frame interval exceeding 1.45× average indicates irregular/jittery pacing.
    private static let irregularIntervalMultiplier: Double = 1.45
    /// Consecutive 10 Hz ticks (3.5 s) of low FPS before stepping down format.
    private static let lowFPSConsecutiveTickThreshold = 35
    private static let dropWindowDurationSeconds: TimeInterval = 3.0
    private static let dropSliceSeconds: TimeInterval = 0.5
    /// Minimum dropped frames and drop fraction within one 3 s window to trigger fallback.
    private static let dropCountThreshold = 12
    private static let dropRatioThreshold: Double = 0.12
    /// Drops must span at least 4 of 6 half-second slices so a single CPU spike is ignored.
    private static let dropSpreadSliceThreshold = 4

    private var sessionStartDate: Date?
    private var lowFPSConsecutiveTicks = 0
    private var lowFPSLastDropCount: Int?
    private var lowFPSLastDropDate: Date?
    private var dropWindowStartDate: Date?
    private var dropWindowStartDrops = 0
    private var dropWindowStartFrames = 0
    private var dropWindowLastDrops = 0
    /// One bit per half second of the window in which frames were dropped.
    private var dropWindowSlices: UInt8 = 0
    public private(set) var autoFallbackAttempts = 0

    public init() {}

    /// Resets the sliding FPS/drop observation windows without clearing the fallback attempt counter.
    public mutating func resetWindow(now: Date = Date()) {
        sessionStartDate = now
        lowFPSConsecutiveTicks = 0
        lowFPSLastDropCount = nil
        lowFPSLastDropDate = nil
        dropWindowStartDate = nil
        dropWindowStartDrops = 0
        dropWindowStartFrames = 0
        dropWindowLastDrops = 0
        dropWindowSlices = 0
    }

    /// Resets both the fallback attempt counter and the sliding observation windows.
    public mutating func resetAll(now: Date = Date()) {
        autoFallbackAttempts = 0
        resetWindow(now: now)
    }

    /// Evaluates the latest telemetry snapshot and returns a human-readable fallback reason
    /// when sustained USB/bandwidth throttling is detected, or `nil` when healthy.
    public mutating func evaluate(
        snapshot s: LatencySnapshot,
        connectionKind: VideoConnectionKind?,
        estimatedFormatMbps: Double? = nil,
        usbLink: USBLinkInfo? = nil,
        now: Date = Date()
    ) -> String? {
        guard autoFallbackAttempts < Self.maxFallbackAttempts,
              let start = sessionStartDate,
              now.timeIntervalSince(start) >= Self.warmupSeconds else {
            return nil
        }

        // Check sustained FPS throttling (< 72% of target for 3.5 seconds).
        // Skip built-in, Continuity, and virtual cameras because they legitimately lower FPS
        // in low light or match their host app's render cadence rather than hitting USB bandwidth limits.
        // Also require concrete bottleneck evidence (recent dropped frames within 1.5 s, irregular/jittery
        // intervals, or a format too big for the USB link) so a healthy 24/30 fps source inside a
        // 60 fps UVC mode on a fast link is never mistakenly downgraded — even after an isolated drop or
        // brief burst whose 3.0 s peak-interval window clears before the 3.5 s threshold.
        let allowLowFPSFallback = connectionKind != .builtInCamera
            && connectionKind != .continuityCamera
            && connectionKind != .virtualCamera
        if allowLowFPSFallback,
           s.targetFPS >= Self.minHighFPSTarget,
           s.totalFrames > Self.minFramesBeforeLowFPSCheck,
           s.fps > 0,
           s.fps < (s.targetFPS * Self.lowFPSRatioThreshold) {
            if let last = lowFPSLastDropCount, s.droppedFrames > last {
                lowFPSLastDropDate = now
            }
            lowFPSLastDropCount = s.droppedFrames
            let hasNewDrops = lowFPSLastDropDate.map { now.timeIntervalSince($0) < Self.recentDropWindowSeconds } ?? false
            let hasIrregularIntervals = s.frameIntervalMs > 0
                && s.maxIntervalMs > (s.frameIntervalMs * Self.irregularIntervalMultiplier)
            let exceedsLink: Bool = {
                guard let est = estimatedFormatMbps, let link = usbLink, link.speedTier != .unknown else {
                    return false
                }
                return est >= link.usablePayloadMbps
            }()
            if hasNewDrops || hasIrregularIntervals || exceedsLink {
                lowFPSConsecutiveTicks += 1
            } else {
                lowFPSConsecutiveTicks = 0
            }
        } else {
            lowFPSConsecutiveTicks = 0
            lowFPSLastDropCount = nil
            lowFPSLastDropDate = nil
        }

        if lowFPSConsecutiveTicks >= Self.lowFPSConsecutiveTickThreshold {
            return String(format: "Low capture rate (%.1f / %.0f FPS)", s.fps, s.targetFPS)
        }

        // Check sustained drop surge over a 3.0-second sliding window. The drops must be spread over at
        // least 4 of its 6 half seconds: one hiccup of a busy Mac loses many frames at once, and a
        // lighter format wouldn't help with that.
        if let wStart = dropWindowStartDate {
            if s.droppedFrames > dropWindowLastDrops {
                let slice = min(max(Int(now.timeIntervalSince(wStart) / Self.dropSliceSeconds), 0), 7)
                dropWindowSlices |= 1 << UInt8(slice)
            }
            dropWindowLastDrops = s.droppedFrames
            if now.timeIntervalSince(wStart) >= Self.dropWindowDurationSeconds {
                let deltaDrops = s.droppedFrames - dropWindowStartDrops
                let deltaFrames = s.totalFrames - dropWindowStartFrames
                let totalInWindow = deltaDrops + deltaFrames
                let dropRatio = totalInWindow > 0 ? Double(deltaDrops) / Double(totalInWindow) : 0
                if deltaDrops >= Self.dropCountThreshold
                    && dropRatio > Self.dropRatioThreshold
                    && dropWindowSlices.nonzeroBitCount >= Self.dropSpreadSliceThreshold {
                    return "\(deltaDrops) dropped frames detected"
                }
                dropWindowStartDate = now
                dropWindowStartDrops = s.droppedFrames
                dropWindowStartFrames = s.totalFrames
                dropWindowSlices = 0
            }
        } else {
            dropWindowStartDate = now
            dropWindowStartDrops = s.droppedFrames
            dropWindowStartFrames = s.totalFrames
            dropWindowLastDrops = s.droppedFrames
            dropWindowSlices = 0
        }

        return nil
    }

    /// Keeps the limit of two steps when a card that was briefly unplugged resumes.
    mutating func restoreFallbackAttempts(_ count: Int) {
        autoFallbackAttempts = count
    }

    /// Records that a fallback format switch was applied and returns the updated attempt count.
    @discardableResult
    public mutating func recordFallbackAttempt() -> Int {
        autoFallbackAttempts += 1
        return autoFallbackAttempts
    }
}

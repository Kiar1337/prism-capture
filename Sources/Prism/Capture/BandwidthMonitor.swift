import Foundation

/// Tracks sustained low-FPS throttling and frame-drop surges over sliding windows
/// to decide when `CaptureEngine` should step down to a lower-bandwidth video format.
public struct BandwidthMonitor: Sendable {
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
        guard autoFallbackAttempts < 2,
              let start = sessionStartDate,
              now.timeIntervalSince(start) >= 2.0 else {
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
        if allowLowFPSFallback, s.targetFPS >= 45, s.totalFrames > 60, s.fps > 0, s.fps < (s.targetFPS * 0.72) {
            if let last = lowFPSLastDropCount, s.droppedFrames > last {
                lowFPSLastDropDate = now
            }
            lowFPSLastDropCount = s.droppedFrames
            let hasNewDrops = lowFPSLastDropDate.map { now.timeIntervalSince($0) < 1.5 } ?? false
            let hasIrregularIntervals = s.frameIntervalMs > 0
                && s.maxIntervalMs > (s.frameIntervalMs * 1.45)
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

        if lowFPSConsecutiveTicks >= 35 {
            return String(format: "Low capture rate (%.1f / %.0f FPS)", s.fps, s.targetFPS)
        }

        // Check sustained drop surge over a 3.0-second sliding window. The drops must be spread over at
        // least 4 of its 6 half seconds: one hiccup of a busy Mac loses many frames at once, and a
        // lighter format wouldn't help with that.
        if let wStart = dropWindowStartDate {
            if s.droppedFrames > dropWindowLastDrops {
                let slice = min(max(Int(now.timeIntervalSince(wStart) / 0.5), 0), 7)
                dropWindowSlices |= 1 << UInt8(slice)
            }
            dropWindowLastDrops = s.droppedFrames
            if now.timeIntervalSince(wStart) >= 3.0 {
                let deltaDrops = s.droppedFrames - dropWindowStartDrops
                let deltaFrames = s.totalFrames - dropWindowStartFrames
                let totalInWindow = deltaDrops + deltaFrames
                let dropRatio = totalInWindow > 0 ? Double(deltaDrops) / Double(totalInWindow) : 0
                if deltaDrops >= 12 && dropRatio > 0.12 && dropWindowSlices.nonzeroBitCount >= 4 {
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

import Foundation

/// Tracks sustained low-FPS throttling and frame-drop surges over sliding windows
/// to decide when `CaptureEngine` should step down to a lower-bandwidth video format.
public struct BandwidthMonitor: Sendable {
    private var sessionStartDate: Date?
    private var lowFPSConsecutiveTicks = 0
    private var dropWindowStartDate: Date?
    private var dropWindowStartDrops = 0
    private var dropWindowStartFrames = 0
    public private(set) var autoFallbackAttempts = 0

    public init() {}

    /// Resets the sliding FPS/drop observation windows without clearing the fallback attempt counter.
    public mutating func resetWindow(now: Date = Date()) {
        sessionStartDate = now
        lowFPSConsecutiveTicks = 0
        dropWindowStartDate = nil
        dropWindowStartDrops = 0
        dropWindowStartFrames = 0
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
        now: Date = Date()
    ) -> String? {
        guard autoFallbackAttempts < 2,
              let start = sessionStartDate,
              now.timeIntervalSince(start) >= 2.0 else {
            return nil
        }

        // Check sustained FPS throttling (< 72% of target for 3.0 seconds).
        // Skip built-in, Continuity, and virtual cameras because they legitimately lower FPS
        // in low light or match their host app's render cadence rather than hitting USB bandwidth limits.
        let allowLowFPSFallback = connectionKind != .builtInCamera
            && connectionKind != .continuityCamera
            && connectionKind != .virtualCamera
        if allowLowFPSFallback, s.targetFPS >= 45, s.totalFrames > 60, s.fps > 0, s.fps < (s.targetFPS * 0.72) {
            lowFPSConsecutiveTicks += 1
        } else {
            lowFPSConsecutiveTicks = 0
        }

        if lowFPSConsecutiveTicks >= 30 {
            return String(format: "Low capture rate (%.1f / %.0f FPS)", s.fps, s.targetFPS)
        }

        // Check sustained drop surge over a 3.0-second sliding window
        if let wStart = dropWindowStartDate {
            if now.timeIntervalSince(wStart) >= 3.0 {
                let deltaDrops = s.droppedFrames - dropWindowStartDrops
                let deltaFrames = s.totalFrames - dropWindowStartFrames
                let totalInWindow = deltaDrops + deltaFrames
                let dropRatio = totalInWindow > 0 ? Double(deltaDrops) / Double(totalInWindow) : 0
                if deltaDrops >= 12 && dropRatio > 0.12 {
                    return "\(deltaDrops) dropped frames detected"
                }
                dropWindowStartDate = now
                dropWindowStartDrops = s.droppedFrames
                dropWindowStartFrames = s.totalFrames
            }
        } else {
            dropWindowStartDate = now
            dropWindowStartDrops = s.droppedFrames
            dropWindowStartFrames = s.totalFrames
        }

        return nil
    }

    /// Records that a fallback format switch was applied and returns the updated attempt count.
    @discardableResult
    public mutating func recordFallbackAttempt() -> Int {
        autoFallbackAttempts += 1
        return autoFallbackAttempts
    }
}

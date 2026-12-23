import Foundation

/// Non-real-time adaptive ring-buffer target controller (runs once per second off the RT thread).
///
/// Lowers the ring-buffer target by 128 frames after 60 consecutive clean seconds (zero underruns,
/// zero rewinds, and light drift-drop activity), never going below `max(2 * observedDeviceQuantum, 512)`.
/// On any underrun, restores the `1536/1920` defaults immediately and enters a 5-minute cooldown.
public struct AdaptiveAudioLatencyController: Sendable {
    public struct Targets: Equatable, Sendable {
        public let targetClampFrames: Int
        public let maxClampFrames: Int

        public init(targetClampFrames: Int, maxClampFrames: Int) {
            self.targetClampFrames = targetClampFrames
            self.maxClampFrames = maxClampFrames
        }
    }

    public enum Action: Equatable, Sendable {
        case updateTargets(Targets)
        case restoreDefaultDueToUnderrun(Targets)
    }

    public static let defaultTargetFrames = AudioRingBuffer.defaultTargetClampFrames // 1536
    public static let defaultMaxFrames = AudioRingBuffer.defaultMaxBufferedFrames    // 1920
    public static let headroomFrames = AudioRingBuffer.defaultClampHeadroomFrames    // 384
    public static let stepDownFrames = 128
    public static let minAbsoluteFloorFrames = 512
    public static let stableWindowSeconds = 60
    public static let underrunCooldownSeconds = 300
    public static let maxDriftDropsPerWindow: UInt64 = 2

    public static var defaultTargets: Targets {
        Targets(targetClampFrames: defaultTargetFrames, maxClampFrames: defaultMaxFrames)
    }

    public private(set) var isEnabled = false
    public private(set) var currentTargetFrames = defaultTargetFrames
    public private(set) var currentMaxFrames = defaultMaxFrames
    public private(set) var cleanSeconds = 0
    public private(set) var cooldownRemainingSeconds = 0

    private var windowDriftDrops: UInt64 = 0
    private var hasBaseline = false
    private var lastUnderruns: UInt64 = 0
    private var lastRewinds: UInt64 = 0
    private var lastDriftDrops: UInt64 = 0

    public init() {}

    public static func floorFrames(observedDeviceQuantum: Int) -> Int {
        max(2 * max(observedDeviceQuantum, 0), minAbsoluteFloorFrames)
    }

    @discardableResult
    public mutating func setEnabled(
        _ enabled: Bool,
        currentDiagnostics diag: AudioRingBuffer.Diagnostics
    ) -> Targets? {
        isEnabled = enabled
        captureBaseline(diag)
        cleanSeconds = 0
        windowDriftDrops = 0
        if !enabled {
            cooldownRemainingSeconds = 0
            currentTargetFrames = Self.defaultTargetFrames
            currentMaxFrames = Self.defaultMaxFrames
            return Self.defaultTargets
        }
        return nil
    }

    @discardableResult
    public mutating func resetForRouteChange(
        currentDiagnostics diag: AudioRingBuffer.Diagnostics
    ) -> Targets {
        currentTargetFrames = Self.defaultTargetFrames
        currentMaxFrames = Self.defaultMaxFrames
        cleanSeconds = 0
        windowDriftDrops = 0
        cooldownRemainingSeconds = 0
        captureBaseline(diag)
        return Self.defaultTargets
    }

    public mutating func tick(
        diagnostics diag: AudioRingBuffer.Diagnostics,
        isRunning: Bool
    ) -> Action? {
        guard isEnabled else { return nil }
        guard isRunning, diag.observedDeviceQuantum > 0 else {
            captureBaseline(diag)
            cleanSeconds = 0
            windowDriftDrops = 0
            return nil
        }
        guard hasBaseline else {
            captureBaseline(diag)
            return nil
        }

        let deltaUnderruns = Self.delta(cur: diag.underruns, last: lastUnderruns)
        let deltaRewinds = Self.delta(cur: diag.rewindCount, last: lastRewinds)
        let deltaDriftDrops = Self.delta(cur: diag.driftDrops, last: lastDriftDrops)
        captureBaseline(diag)

        if deltaUnderruns > 0 {
            let wasLowered = (currentTargetFrames < Self.defaultTargetFrames || currentMaxFrames < Self.defaultMaxFrames)
            cleanSeconds = 0
            windowDriftDrops = 0
            cooldownRemainingSeconds = Self.underrunCooldownSeconds
            currentTargetFrames = Self.defaultTargetFrames
            currentMaxFrames = Self.defaultMaxFrames
            return wasLowered ? .restoreDefaultDueToUnderrun(Self.defaultTargets) : nil
        }

        if cooldownRemainingSeconds > 0 {
            cooldownRemainingSeconds -= 1
            cleanSeconds = 0
            windowDriftDrops = 0
            return nil
        }

        let floor = min(Self.floorFrames(observedDeviceQuantum: diag.observedDeviceQuantum), Self.defaultTargetFrames)
        if currentTargetFrames < floor {
            currentTargetFrames = floor
            currentMaxFrames = min(Self.defaultMaxFrames, floor + Self.headroomFrames)
            cleanSeconds = 0
            windowDriftDrops = 0
            return .updateTargets(Targets(targetClampFrames: currentTargetFrames, maxClampFrames: currentMaxFrames))
        }

        windowDriftDrops += deltaDriftDrops
        if deltaRewinds > 0 || windowDriftDrops > Self.maxDriftDropsPerWindow {
            cleanSeconds = 0
            windowDriftDrops = 0
            return nil
        }

        guard currentTargetFrames > floor else {
            cleanSeconds = 0
            return nil
        }

        cleanSeconds += 1
        guard cleanSeconds >= Self.stableWindowSeconds else {
            return nil
        }

        cleanSeconds = 0
        windowDriftDrops = 0
        let nextTarget = max(currentTargetFrames - Self.stepDownFrames, floor)
        let nextMax = nextTarget + Self.headroomFrames
        guard nextTarget != currentTargetFrames || nextMax != currentMaxFrames else {
            return nil
        }
        currentTargetFrames = nextTarget
        currentMaxFrames = nextMax
        return .updateTargets(Targets(targetClampFrames: nextTarget, maxClampFrames: nextMax))
    }

    private mutating func captureBaseline(_ diag: AudioRingBuffer.Diagnostics) {
        hasBaseline = true
        lastUnderruns = diag.underruns
        lastRewinds = diag.rewindCount
        lastDriftDrops = diag.driftDrops
    }

    private static func delta(cur: UInt64, last: UInt64) -> UInt64 {
        cur >= last ? (cur - last) : cur
    }
}

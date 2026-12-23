import Foundation

/// Non-real-time adaptive ring-buffer target controller (runs once per second off the RT thread).
///
/// Goes straight to the floor (see `floorFrames`) after `initialSettleSeconds` clean seconds on a new
/// route. On any underrun, or repeated rewinds within a minute, restores the `1536/1920` defaults
/// immediately and enters a 5-minute cooldown; after that it only steps down by 128 frames per 60
/// clean seconds.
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
    public static let minReserveFrames = 256
    public static let stableWindowSeconds = 60
    public static let initialSettleSeconds = 3
    /// One rewind now and then is normal clock drift; more than this per minute means the target is too low.
    public static let maxRewindsPerWindow: UInt64 = 2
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

    /// False once this route has had trouble: from then on the target only moves down in small steps.
    public private(set) var canJumpToFloor = true

    private var windowDriftDrops: UInt64 = 0
    private var windowRewinds: UInt64 = 0
    private var windowRewindSeconds = 0
    private var hasBaseline = false
    private var lastUnderruns: UInt64 = 0
    private var lastRewinds: UInt64 = 0
    private var lastDriftDrops: UInt64 = 0

    public init() {}

    /// Lowest safe fill right after a write: the piece that just arrived, plus one output read in
    /// reserve (at least 256 frames, ~5 ms at 48 kHz) for a piece that arrives late.
    public static func floorFrames(observedDeviceQuantum: Int, captureChunkFrames: Int = 0) -> Int {
        let quantum = max(observedDeviceQuantum, 0)
        // Rounded up so cards that alternate between e.g. 470 and 471 frames keep one steady floor.
        let chunk = captureChunkFrames > 0 ? (captureChunkFrames + 63) / 64 * 64 : quantum
        return max(chunk + max(quantum, minReserveFrames), minAbsoluteFloorFrames)
    }

    @discardableResult
    public mutating func setEnabled(
        _ enabled: Bool,
        currentDiagnostics diag: AudioRingBuffer.Diagnostics
    ) -> Targets? {
        isEnabled = enabled
        captureBaseline(diag)
        cleanSeconds = 0
        resetWindows()
        canJumpToFloor = true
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
        resetWindows()
        canJumpToFloor = true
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

        let wasLowered = (currentTargetFrames < Self.defaultTargetFrames || currentMaxFrames < Self.defaultMaxFrames)
        windowRewindSeconds += 1
        if windowRewindSeconds > Self.stableWindowSeconds {
            windowRewindSeconds = 1
            windowRewinds = 0
        }
        windowRewinds += deltaRewinds
        if deltaUnderruns > 0, !wasLowered, canJumpToFloor {
            // A hiccup while the route is still starting: wait for it to settle, no cooldown.
            cleanSeconds = 0
            resetWindows()
            return nil
        }
        if deltaUnderruns > 0 || (wasLowered && windowRewinds > Self.maxRewindsPerWindow) {
            cleanSeconds = 0
            resetWindows()
            canJumpToFloor = false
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

        // Everything here is in 48 kHz frames, so 96 and 192 kHz keep the same length of sound in reserve.
        let scale = max(diag.rateScale, 1)
        let floor = min(
            Self.floorFrames(
                observedDeviceQuantum: (diag.observedDeviceQuantum + scale - 1) / scale,
                captureChunkFrames: (diag.captureChunkFrames + scale - 1) / scale
            ),
            Self.defaultTargetFrames
        )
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
        guard cleanSeconds >= (canJumpToFloor ? Self.initialSettleSeconds : Self.stableWindowSeconds) else {
            return nil
        }

        cleanSeconds = 0
        resetWindows()
        let nextTarget = canJumpToFloor ? floor : max(currentTargetFrames - Self.stepDownFrames, floor)
        let nextMax = nextTarget + Self.headroomFrames
        guard nextTarget != currentTargetFrames || nextMax != currentMaxFrames else {
            return nil
        }
        currentTargetFrames = nextTarget
        currentMaxFrames = nextMax
        return .updateTargets(Targets(targetClampFrames: nextTarget, maxClampFrames: nextMax))
    }

    private mutating func resetWindows() {
        windowDriftDrops = 0
        windowRewinds = 0
        windowRewindSeconds = 0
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

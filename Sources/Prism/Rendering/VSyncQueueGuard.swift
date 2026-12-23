import Foundation

/// Keeps VSync frames from waiting in line for an extra display refresh.
///
/// With VSync on, finished frames queue up and the display shows one per refresh. A source slightly
/// faster than the display makes every frame wait a little longer than the last, until a whole frame is
/// in line. This guard predicts when a new frame would be shown and leaves it out once it would wait one
/// refresh more than needed, so the delay stays within about one refresh of the lowest the route allows.
///
/// How early a frame must be ready differs between full screen and a window, and with GPU load. The guard
/// starts low and learns it: if leaving a frame out made the display miss a refresh, it allows a bit more.
struct VSyncQueueGuard: Sendable {
    /// Spare time for frames that arrive a little early or late.
    static let marginSeconds = 0.002
    static let initialFloorSeconds = 0.006
    /// Must be above what macOS ever needs. In a window it sometimes holds every frame one refresh longer
    /// (18 ms becomes 34 at 60 Hz, for new windows too; going to full screen and back can end it).
    /// With a lower limit every trim then fails and only makes the picture stutter.
    static let maxFloorSeconds = 0.045
    private static let floorStep = 0.003
    /// Frames shown after a trim during which a missed refresh counts as caused by it.
    private static let watchFrames = 60
    /// How fast the learned time goes down again, in case conditions improved (a lighter effect, say).
    private static let relaxationPerSecond = 0.001 / 60
    /// macOS shows frames later than usual during the full-screen animation and right after a resize.
    /// Nothing is learned from that time; only the limit of 3 waiting frames applies.
    static let settleSeconds = 2.0
    /// A source slower than the display goes over the limit now and then but catches up by itself.
    private static let lateFramesBeforeTrim = 8

    /// Frames handed to the display that it has not shown yet.
    private(set) var pending = 0
    /// Shortest delay from arrival to display that has proved possible.
    private(set) var floorSeconds = initialFloorSeconds
    /// Learned from the times frames were shown; 0 until known.
    private(set) var refreshSeconds = 0.0

    /// Arrival times of the latest frames handed over. The display shows them in order, so the ones after
    /// the last shown frame are still waiting; counting them again each time can't drift.
    private var recentArrivals = SIMD4<Double>(repeating: 0)
    private var lastCommit = 0.0
    private var lastShown = 0.0
    private var lastDelay = 0.0
    private var framesToWatch = 0
    private var floorChangedAt = 0.0
    private var startedAt = 0.0
    private var oddIntervals = 0
    private var lateFrames = 0

    /// More frames than this block the renderer while it waits for a free buffer. That is 3, unless every
    /// frame needs over two refreshes anyway; the display system has then already returned the oldest buffer.
    private var waitingLimit: Int {
        guard refreshSeconds > 0 else { return 3 }
        let refreshes = (floorSeconds + refreshSeconds + Self.marginSeconds) / refreshSeconds
        return min(max(Int(refreshes.rounded(.up)), 3), 4)
    }

    /// True if a frame that arrived at `arrival` should be left out.
    mutating func shouldTrim(arrival: Double, now: Double) -> Bool {
        if startedAt == 0 { startedAt = now }
        if pending > 0, now - lastCommit > 0.25 {
            // The display stopped reporting (for example the window was hidden).
            pending = 0
            lastShown = 0
        }
        let hasSettled = now - startedAt >= Self.settleSeconds
        if pending >= waitingLimit {
            if hasSettled { framesToWatch = Self.watchFrames }
            return true
        }
        guard hasSettled else { return false }
        guard pending > 0, lastShown > 0, refreshSeconds > 0 else { return false }

        let expectedDelay = lastShown + Double(pending + 1) * refreshSeconds - arrival
        guard expectedDelay > floorSeconds + refreshSeconds + Self.marginSeconds else {
            lateFrames = max(0, lateFrames - 1)
            return false
        }
        lateFrames = min(lateFrames + 1, Self.lateFramesBeforeTrim)
        guard lateFrames == Self.lateFramesBeforeTrim else { return false }
        framesToWatch = Self.watchFrames
        return true
    }

    mutating func didCommit(arrival: Double, now: Double) {
        recentArrivals = SIMD4(recentArrivals.y, recentArrivals.z, recentArrivals.w, arrival)
        pending = min(pending + 1, 4)
        lastCommit = now
    }

    /// `shownAt` is 0 when the frame never reached the display.
    mutating func didShow(arrival: Double, shownAt: Double) {
        pending = 0
        for index in recentArrivals.indices where recentArrivals[index] > arrival {
            pending += 1
        }
        guard shownAt > 0, shownAt.isFinite, shownAt > arrival else { return }
        defer {
            lastShown = max(lastShown, shownAt)
            lastDelay = shownAt - arrival
        }
        guard lastShown > 0, shownAt > lastShown else { return }
        let interval = shownAt - lastShown
        learnRefresh(from: interval)

        guard framesToWatch > 0 else { return }
        framesToWatch -= 1
        let delay = shownAt - arrival
        if interval > refreshSeconds * 1.5, delay > lastDelay - refreshSeconds * 0.5 {
            // The display had nothing to show: the trim left too little time.
            floorSeconds = min(max(floorSeconds, min(delay - refreshSeconds, floorSeconds + Self.floorStep)), Self.maxFloorSeconds)
            floorChangedAt = shownAt
            framesToWatch = 0
        } else if framesToWatch == 0 {
            // The trim worked, so try a little less next time. Going by time rather than by trims matters
            // when the clocks almost match and trims are minutes apart.
            let relaxation = min((shownAt - floorChangedAt) * Self.relaxationPerSecond, Self.floorStep)
            if relaxation >= 0.0005 {
                floorSeconds = max(Self.initialFloorSeconds, floorSeconds - relaxation)
                floorChangedAt = shownAt
            }
        }
    }

    private mutating func learnRefresh(from interval: Double) {
        guard interval > 0.003, interval < 0.1 else { return }
        if refreshSeconds == 0 || interval < refreshSeconds * 0.75 {
            refreshSeconds = interval
            oddIntervals = 0
        } else if abs(interval - refreshSeconds) < refreshSeconds * 0.1 {
            refreshSeconds += (interval - refreshSeconds) * 0.05
            oddIntervals = 0
        } else {
            // A display that switched to a slower refresh never matches again.
            oddIntervals += 1
            if oddIntervals >= 120 {
                refreshSeconds = interval
                oddIntervals = 0
            }
        }
    }
}

import Foundation

/// Notes when the VSync delay stays about one refresh higher than it was, and what happened just before.
///
/// macOS sometimes holds the frames of a window one refresh longer. This only watches, for the diagnostics
/// report; it changes nothing about how frames are shown. It keeps no names of other apps or devices.
struct DisplayDelayLog: Sendable {
    enum Event: Sendable, Equatable {
        case captureStarted
        case vsync(on: Bool)
        case displayChanged
        case sizeChanged
        case fullScreen(entered: Bool)
        case appActive(Bool)
        case windowVisible(Bool)
        case frameGap(seconds: Double)
        case rendererBusy

        /// Only the latest event of each kind is kept.
        fileprivate var kind: Int {
            switch self {
            case .captureStarted: 0
            case .vsync: 1
            case .displayChanged: 2
            case .sizeChanged: 3
            case .fullScreen: 4
            case .appActive: 5
            case .windowVisible: 6
            case .frameGap: 7
            case .rendererBusy: 8
            }
        }

        var text: String {
            switch self {
            case .captureStarted: "capture started"
            case .vsync(let isOn): isOn ? "VSync switched on" : "VSync switched off"
            case .displayChanged: "moved to another display"
            case .sizeChanged: "picture size changed"
            case .fullScreen(let entered): entered ? "entered full screen" : "left full screen"
            case .appActive(let isActive): isActive ? "Prism became active" : "another app became active"
            case .windowVisible(let isVisible): isVisible ? "window visible again" : "window hidden or covered"
            case .frameGap(let seconds): String(format: "no frames for %.0f ms", seconds * 1000)
            case .rendererBusy: "GPU busy, frame left out"
            }
        }
    }

    struct Note: Sendable, Equatable {
        let time: Double
        let event: Event
    }

    /// One stretch of time with a raised delay. Times are media times, delays are in seconds.
    struct Rise: Sendable, Equatable {
        let time: Double
        let leastBefore: Double
        var highest: Double
        let notesBefore: [Note]
        var endedAt: Double?
        /// How often it went up again soon after it ended.
        var returns = 0
    }

    static let maxRises = 10
    /// A frame that comes later than this after the last one counts as a gap (a 24 fps source takes 42 ms).
    static let gapSeconds = 0.08
    /// Same as in `VSyncQueueGuard`: delays right after a change say little.
    private static let settleSeconds = VSyncQueueGuard.settleSeconds
    /// How long the delay must stay raised, or normal again, before it counts.
    private static let confirmSeconds = 1.0
    /// The same for a delay that is only just above the normal range.
    private static let slightRiseSeconds = 20.0
    /// A rise this soon after the last one continues it. When frames need only part of a refresh more (a busy
    /// GPU, say), the top of every normal climb is over the limit, and each would count as a rise.
    private static let returnSeconds = 120.0
    /// A sudden step older than this did not cause the rise.
    private static let stepMemorySeconds = 90.0

    private(set) var notes: [Note] = []
    private(set) var rises: [Rise] = []
    private(set) var totalRises = 0
    /// Since the last start, size change or display change.
    private(set) var least = Double.infinity
    private(set) var highest = 0.0

    private var startedAt = 0.0
    private var lastArrival = 0.0
    private var lastDelay = 0.0
    private var raisedSince = 0.0
    private var farRaisedSince = 0.0
    private var normalSince = 0.0
    /// A rise after a restart is a new one.
    private var hasRestarted = false
    private var step: (time: Double, notes: [Note])?

    private var isRaised: Bool { rises.last.map { $0.endedAt == nil } ?? false }

    mutating func note(_ event: Event, at time: Double) {
        notes.removeAll { $0.event.kind == event.kind }
        notes.append(Note(time: time, event: event))
    }

    /// Starts over after something that changes how long frames take.
    mutating func restart(_ event: Event, at time: Double) {
        note(event, at: time)
        endRise(at: time)
        // Switching VSync off and on can itself bring the slow state, so the delay before it stays the yardstick.
        if case .vsync = event {} else {
            least = .infinity
            highest = 0
        }
        hasRestarted = true
        startedAt = 0
        lastArrival = 0
        lastDelay = 0
        raisedSince = 0
        farRaisedSince = 0
        step = nil
    }

    mutating func didArrive(at arrival: Double) {
        if lastArrival > 0, arrival - lastArrival > Self.gapSeconds {
            note(.frameGap(seconds: arrival - lastArrival), at: arrival)
        }
        lastArrival = arrival
    }

    /// `shownAt` is 0 when the frame never reached the display.
    mutating func didShow(arrival: Double, shownAt: Double, refresh: Double) {
        let delay = shownAt - arrival
        guard refresh > 0, shownAt > 0, delay.isFinite, delay > 0 else { return }
        if startedAt == 0 { startedAt = shownAt }
        if lastDelay > 0, delay - lastDelay > refresh * 0.6 {
            step = (shownAt, notes)
        }
        lastDelay = delay
        guard shownAt - startedAt >= Self.settleSeconds else { return }
        least = min(least, delay)
        highest = max(highest, delay)

        if isRaised {
            rises[rises.count - 1].highest = max(rises[rises.count - 1].highest, delay)
            guard delay < least + refresh else {
                normalSince = 0
                return
            }
            if normalSince == 0 { normalSince = shownAt }
            if shownAt - normalSince >= Self.confirmSeconds { endRise(at: normalSince) }
            return
        }

        // With VSync on, a delay up to one refresh above the least is normal. Just above it, only time can tell.
        guard delay > least + refresh * 1.15 else {
            raisedSince = 0
            farRaisedSince = 0
            return
        }
        if raisedSince == 0 { raisedSince = shownAt }
        if delay <= least + refresh * 1.4 {
            farRaisedSince = 0
        } else if farRaisedSince == 0 {
            farRaisedSince = shownAt
        }
        let isFarRaised = farRaisedSince > 0 && shownAt - farRaisedSince >= Self.confirmSeconds
        guard isFarRaised || shownAt - raisedSince >= Self.slightRiseSeconds else { return }
        farRaisedSince = 0
        if let ended = rises.last?.endedAt, raisedSince - ended < Self.returnSeconds, !hasRestarted {
            rises[rises.count - 1].endedAt = nil
            rises[rises.count - 1].returns += 1
            rises[rises.count - 1].highest = max(rises[rises.count - 1].highest, delay)
            raisedSince = 0
            normalSince = 0
            return
        }
        hasRestarted = false
        // The step up came first; the delay may take a while to climb over the limit after it.
        let cause = step.flatMap { raisedSince - $0.time < Self.stepMemorySeconds ? $0 : nil }
        rises.append(Rise(
            time: cause?.time ?? raisedSince,
            leastBefore: least,
            highest: delay,
            notesBefore: cause?.notes ?? notes
        ))
        if rises.count > Self.maxRises { rises.removeFirst() }
        totalRises += 1
        raisedSince = 0
        normalSince = 0
    }

    private mutating func endRise(at time: Double) {
        if isRaised { rises[rises.count - 1].endedAt = time }
        normalSince = 0
    }

    /// Lines for the diagnostics report. `now` is the media time at `date`.
    func reportLines(now: Double, date: Date = Date(), timeZone: TimeZone = .current) -> [String] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "HH:mm:ss"
        func clock(_ time: Double) -> String { formatter.string(from: date.addingTimeInterval(time - now)) }
        func span(_ seconds: Double) -> String {
            seconds < 120 ? String(format: "%.0f s", max(0, seconds)) : String(format: "%.0f min", seconds / 60)
        }

        var lines: [String] = []
        lines.append(least.isFinite
            ? String(format: "- Range since the last start, size or display change: %.1f to %.1f ms", least * 1000, highest * 1000)
            : "- Range: not measured (needs VSync on and a running source)")
        lines.append("- Raised by about a refresh: \(totalRises == 0 ? "never" : "\(totalRises)×")")
        for rise in rises.reversed() {
            let length = rise.endedAt.map { "for \(span($0 - rise.time))" } ?? "still raised after \(span(now - rise.time))"
            let returns = rise.returns > 0 ? ", on and off (\(rise.returns)× back)" : ""
            lines.append("  - \(clock(rise.time)): " + String(
                format: "up to %.1f ms, least before %.1f ms, ", rise.highest * 1000, rise.leastBefore * 1000
            ) + length + returns)
            for note in rise.notesBefore.reversed() {
                lines.append("    - \(span(rise.time - note.time)) before: \(note.event.text)")
            }
        }
        if !notes.isEmpty {
            lines.append("- Latest events: " + notes.reversed().map { "\(clock($0.time)) \($0.event.text)" }.joined(separator: ", "))
        }
        return lines
    }
}

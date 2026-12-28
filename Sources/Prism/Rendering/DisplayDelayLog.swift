import Foundation

/// Notes when the VSync delay stays about one refresh higher than it was, and what happened around that time.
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
        case hdr(on: Bool)
        case effectsChanged
        case recording(started: Bool)
        case instantReplay(started: Bool)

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
            case .hdr: 9
            case .effectsChanged: 10
            case .recording: 11
            case .instantReplay: 12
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
            case .hdr(let isOn): isOn ? "HDR picture on" : "HDR picture off"
            case .effectsChanged: "effects changed"
            case .recording(let started): started ? "recording started" : "recording stopped"
            case .instantReplay(let started): started ? "Instant Replay started" : "Instant Replay stopped"
            }
        }
    }

    struct Note: Sendable, Equatable {
        let time: Double
        let event: Event
    }

    /// How long the frames of a rise took, in a fixed amount of memory.
    struct Delays: Sendable, Equatable {
        private(set) var highest = 0.0
        private(set) var veryLateFrames = 0
        /// Frames for each 2 ms of delay; the last one also counts everything above.
        private var counts = SIMD64<UInt32>(repeating: 0)
        private static let binSeconds = 0.002

        var frames: Int { counts.indices.reduce(0) { $0 + Int(counts[$1]) } }

        /// The middle value, to within 1 ms.
        var typical: Double {
            let half = (frames + 1) / 2
            var counted = 0
            for index in counts.indices {
                counted += Int(counts[index])
                if counted >= half { return min((Double(index) + 0.5) * Self.binSeconds, highest) }
            }
            return highest
        }

        mutating func add(_ delay: Double, isVeryLate: Bool) {
            highest = max(highest, delay)
            if isVeryLate { veryLateFrames += 1 }
            counts[Int(min(delay / Self.binSeconds, 63))] &+= 1
        }

        mutating func add(_ other: Delays) {
            highest = max(highest, other.highest)
            veryLateFrames += other.veryLateFrames
            counts &+= other.counts
        }
    }

    /// One stretch of time with a raised delay. Times are media times, delays are in seconds.
    struct Rise: Sendable, Equatable {
        let time: Double
        let leastBefore: Double
        /// Two refreshes above the least. Frames that take longer are very late.
        let veryLateAbove: Double
        var delays: Delays
        let notesBefore: [Note]
        /// The latest events when the delay was normal again, also those from before the rise.
        var notesAtEnd: [Note] = []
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
    /// The longest time between low delays in a sweep that still counts as normal.
    private static let sweepSeconds = 3.0
    private static let lateFrameSeconds = 0.25
    /// As `confirmSeconds`, for a delay that is only just above the normal range.
    private static let slightRiseSeconds = 20.0
    /// A rise this soon after the last one continues it. When frames need only part of a refresh more (a busy
    /// GPU, say), the top of every normal climb is over the limit, and each would count as a rise.
    private static let returnSeconds = 120.0
    /// A sudden step older than this did not cause the rise.
    private static let stepMemorySeconds = 90.0
    /// The report leaves out events longer than this before a rise, and before its end.
    private static let reportedSecondsBefore = 60.0
    private static let reportedSecondsBeforeEnd = 10.0
    private static let reportedNotes = 8

    // Threshold ratios (in display refreshes) for rise and recovery detection.
    private static let stepRefreshRatio = 0.6
    private static let lowDelayRefreshRatio = 0.7
    private static let farRiseRefreshRatio = 1.4
    private static let slightRiseRefreshRatio = 1.15
    private static let unstableEndConfirmFactor = 1.5
    private static let veryLateRefreshRatio = 2.0
    private static let lowFramesToClearSweep = 3

    private struct PendingRise: Sendable {
        var raisedSince = 0.0
        var farRaisedSince = 0.0
        /// Far up at least every few seconds and not low in between.
        var sweepRaisedSince = 0.0
        var hasSwept = false
        var lastFar = 0.0
        /// Low ones in a row.
        var lowFrames = 0
        var lastStepUp = 0.0
        var normalSince = 0.0
        /// The latest frames well below and above the limit during a rise.
        var lastLow = 0.0
        var lastHigh = 0.0
        /// Frames since `raisedSince`, for the rise they may turn out to belong to.
        var raisedDelays = Delays()
        var step: (time: Double, notes: [Note])?
    }

    private(set) var notes: [Note] = []
    private(set) var rises: [Rise] = []
    private(set) var totalRises = 0
    /// Since the last start, size change or display change.
    private(set) var least = Double.infinity
    private(set) var highest = 0.0

    private var startedAt = 0.0
    private var lastArrival = 0.0
    private var lastDelay = 0.0
    private var pending = PendingRise()
    /// A rise after a restart is a new one.
    private var hasRestarted = false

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
        pending = PendingRise()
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
        // Once the delay is up, it may jump about; only the first step says when that began.
        if lastDelay > 0, delay - lastDelay > refresh * Self.stepRefreshRatio {
            if pending.farRaisedSince == 0, pending.sweepRaisedSince == 0, !isRaised {
                pending.step = (shownAt, notes)
            }
            pending.lastStepUp = shownAt
        }
        // Falling back right after a step up was a late frame, not a sweep.
        let isSweepOver = lastDelay - delay > refresh * Self.stepRefreshRatio
            && shownAt - pending.lastStepUp > Self.lateFrameSeconds
        lastDelay = delay
        guard shownAt - startedAt >= Self.settleSeconds else { return }
        least = min(least, delay)
        highest = max(highest, delay)

        if isRaised {
            updateActiveRise(delay: delay, shownAt: shownAt, refresh: refresh)
        } else {
            detectRise(delay: delay, shownAt: shownAt, refresh: refresh, isSweepOver: isSweepOver)
        }
    }

    private mutating func updateActiveRise(delay: Double, shownAt: Double, refresh: Double) {
        let lastIndex = rises.count - 1
        rises[lastIndex].delays.add(delay, isVeryLate: delay > rises[lastIndex].veryLateAbove)
        // A fast source makes the delay sweep up by a refresh and back every second or two, over the limit each time
        // if frames now need a few ms more (an HDR picture, say). Low delays that keep coming back end the rise too.
        if delay < least + refresh * Self.lowDelayRefreshRatio { pending.lastLow = shownAt }
        guard delay < least + refresh else {
            pending.lastHigh = shownAt
            if shownAt - pending.lastLow > Self.sweepSeconds { pending.normalSince = 0 }
            return
        }
        if pending.normalSince == 0 {
            pending.normalSince = shownAt
            rises[lastIndex].notesAtEnd = notes
        }
        let isEnough = pending.lastHigh < pending.normalSince
            ? shownAt - pending.normalSince >= Self.confirmSeconds
            : shownAt - pending.normalSince >= Self.confirmSeconds * Self.unstableEndConfirmFactor && pending.lastLow == shownAt
        if isEnough { endRise(at: pending.normalSince) }
    }

    private mutating func detectRise(delay: Double, shownAt: Double, refresh: Double, isSweepOver: Bool) {
        // With VSync on, a delay up to one refresh above the least is normal. Just above it, only time can tell.
        // A fast source makes it sweep up by a refresh and back all the time, so there it is raised if it goes far up again
        // after a sweep without having been low. A few low frames in a row, because a single one says little.
        let isFar = delay > least + refresh * Self.farRiseRefreshRatio
        pending.lowFrames = delay < least + refresh * Self.lowDelayRefreshRatio ? pending.lowFrames + 1 : 0
        if pending.lowFrames >= Self.lowFramesToClearSweep || shownAt - pending.lastFar > Self.sweepSeconds {
            pending.sweepRaisedSince = 0
        }
        if pending.raisedSince == 0, pending.sweepRaisedSince == 0 { pending.raisedDelays = Delays() }
        if isFar {
            pending.lastFar = shownAt
            if pending.farRaisedSince == 0 { pending.farRaisedSince = shownAt }
            if pending.sweepRaisedSince == 0 {
                pending.sweepRaisedSince = shownAt
                pending.hasSwept = false
            }
        } else {
            pending.farRaisedSince = 0
        }
        if isSweepOver { pending.hasSwept = true }
        if delay <= least + refresh * Self.slightRiseRefreshRatio {
            pending.raisedSince = 0
        } else if pending.raisedSince == 0 {
            pending.raisedSince = shownAt
        }
        guard pending.raisedSince > 0 || pending.sweepRaisedSince > 0 else { return }
        let veryLateAbove = least + refresh * Self.veryLateRefreshRatio
        pending.raisedDelays.add(delay, isVeryLate: delay > veryLateAbove)
        guard pending.raisedSince > 0 else { return }
        let isSweepRaised = isFar && pending.hasSwept && shownAt - pending.sweepRaisedSince >= Self.confirmSeconds
        let isFarRaised = isFar && shownAt - pending.farRaisedSince >= Self.confirmSeconds
        guard isSweepRaised || isFarRaised || shownAt - pending.raisedSince >= Self.slightRiseSeconds else { return }
        let began = pending.sweepRaisedSince > 0 ? min(pending.raisedSince, pending.sweepRaisedSince) : pending.raisedSince
        pending.farRaisedSince = 0
        pending.sweepRaisedSince = 0
        if let ended = rises.last?.endedAt, began - ended < Self.returnSeconds, !hasRestarted {
            rises[rises.count - 1].endedAt = nil
            rises[rises.count - 1].returns += 1
            rises[rises.count - 1].delays.add(pending.raisedDelays)
            pending.raisedSince = 0
            pending.normalSince = 0
            return
        }
        hasRestarted = false
        // The step up came first; the delay may take a while to climb over the limit after it.
        let cause = pending.step.flatMap { began - $0.time < Self.stepMemorySeconds ? $0 : nil }
        let time = cause?.time ?? began
        rises.append(Rise(
            time: time,
            leastBefore: least,
            veryLateAbove: veryLateAbove,
            delays: pending.raisedDelays,
            notesBefore: (cause?.notes ?? notes).filter { $0.time <= time }
        ))
        if rises.count > Self.maxRises { rises.removeFirst() }
        totalRises += 1
        pending.raisedSince = 0
        pending.normalSince = 0
    }

    private mutating func endRise(at time: Double) {
        if isRaised {
            rises[rises.count - 1].endedAt = time
            // Otherwise they were kept when the delay became normal.
            if pending.normalSince != time { rises[rises.count - 1].notesAtEnd = notes }
        }
        pending.normalSince = 0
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
        func list(_ notes: [Note], _ detail: (Note) -> String) -> String {
            notes.isEmpty ? "nothing noted" : notes.map { "\($0.event.text) (\(detail($0)))" }.joined(separator: ", ")
        }
        for rise in rises.reversed() {
            let length = rise.endedAt.map { "for \(span($0 - rise.time))" } ?? "still raised after \(span(now - rise.time))"
            let returns = rise.returns > 0 ? ", on and off (\(rise.returns)× back)" : ""
            let late = rise.delays.veryLateFrames
            lines.append("  - \(clock(rise.time)): " + String(
                format: "up to %.1f ms, typically %.0f ms, ", rise.delays.highest * 1000, rise.delays.typical * 1000
            ) + (late == 0 ? "" : String(
                format: "%d of %d frames above %.0f ms, ", late, rise.delays.frames, rise.veryLateAbove * 1000
            )) + String(format: "least before %.1f ms, ", rise.leastBefore * 1000) + length + returns)

            let before = rise.notesBefore.filter { rise.time - $0.time <= Self.reportedSecondsBefore }
            lines.append("    - Before: " + list(before) { span(rise.time - $0.time) })
            var during = (rise.endedAt == nil ? notes : rise.notesAtEnd).filter { $0.time > rise.time }
            var atEnd: [Note] = []
            if let end = rise.endedAt {
                atEnd = during.filter { $0.time <= end && end - $0.time <= Self.reportedSecondsBeforeEnd }
                during.removeAll { $0.time > end || end - $0.time <= Self.reportedSecondsBeforeEnd }
            }
            if !during.isEmpty {
                lines.append("    - During: " + list(during) { "after \(span($0.time - rise.time))" })
            }
            if let end = rise.endedAt {
                lines.append("    - Just before the end: " + list(atEnd) { span(end - $0.time) })
            }
        }
        if !notes.isEmpty {
            lines.append("- Latest events: " + notes.suffix(Self.reportedNotes).reversed().map { "\(clock($0.time)) \($0.event.text)" }.joined(separator: ", "))
        }
        return lines
    }
}

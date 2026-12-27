import Foundation

/// Keeps VSync frames from waiting in line for an extra display refresh.
///
/// With VSync on, finished frames queue up and the display shows one per refresh. A source slightly
/// faster than the display makes every frame wait a little longer than the last, until a whole frame is
/// in line. This guard predicts when a new frame would be shown and leaves it out once it would wait one
/// refresh more than needed, so the delay stays within about one refresh of the lowest the route allows.
///
/// How early a frame must be ready changes: full screen and windows differ, and macOS sometimes holds every
/// frame one refresh longer for a while. `PresentProbe` measures it a few times a second without touching the
/// picture, so a frame is only left out when the ones after it will still be in time. Without measurements the
/// guard learns the time from its own misses instead, which costs a repeated frame each.
///
/// macOS holds frames longer when one picture too many waits in its own line, which all windows share. That line only gets
/// shorter in a refresh for which nothing on the screen changes, and a source at the display's rate leaves none. So the
/// guard leaves out one frame, with no probe around it (`clearSharedLine`). If something else is animating it can't
/// help, so the next try then comes much later.
struct VSyncQueueGuard: Sendable {
    /// Spare time for frames that arrive a little early or late.
    static let marginSeconds = 0.002
    /// Less is enough with measurements, where even the earliest of many frames has to be over the limit.
    private static let measuredMarginSeconds = 0.001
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
    /// With measurements there is no hurry, so every one of up to this many frames in a row must be over the
    /// limit: fewer if the source is so fast that the delay would go up by more than `creepSeconds` meanwhile.
    private static let steadyFramesBeforeTrim = 45
    private static let creepSeconds = 0.001
    /// How long to wait for the first measurements before learning from misses.
    private static let measuringPatience = 6.0

    /// Video frames need a little more time than the tiny probe frames (16 against 19 ms, ShadowCast 2 in a window).
    private static let initialExtraSeconds = 0.003
    private static let maxExtraSeconds = 0.010
    private static let extraStep = 0.0015
    /// How long the higher time is kept after macOS needed longer, doubled each time it happens again soon.
    private static let longestHold = 300.0
    private static let relapseSeconds = 900.0

    /// After repeated frames closer together than this, one refresh stays in reserve so that the next one isn't seen.
    /// If they are rarer, the lowest delay is worth more.
    private static let frequentStallSeconds = 60.0
    /// How long. Probes come more often then, so if none was late for this long, it should be over. If it wasn't, the next
    /// time is longer, because each end costs a repeated frame.
    private static let reserveSeconds = 120.0
    private static let longerReserveSeconds = 300.0

    /// How long macOS must have needed longer before a frame is left out for it.
    private static let lateBeforeClearing = 1.5
    /// The next try comes soon after one that helped, as that rarely costs a repeated frame. One that didn't always does.
    /// Doubled when macOS needs longer again right away, so that a macOS that keeps changing isn't chased.
    private static let waitAfterSuccess = 10.0
    private static let longestWaitAfterSuccess = 300.0
    private static let relapseAfterClearing = 60.0
    private static let firstWaitAfterFailure = 60.0
    private static let longestWaitAfterFailure = 3600.0
    /// Switching the layer between SDR and HDR often leaves a picture too many in macOS's line. If the first try fails
    /// (something else may still be animating, such as the menu used for it), the next ones come soon, for this long.
    private static let quickWaitsAfterSwitch = [4.0, 8, 16]
    private static let quickTriesSeconds = 60.0

    /// Leaving out a frame that only repeats another, without a shorter delay, isn't tried again for this long. macOS then
    /// may need longer than the probes have shown so far. One failure can be bad luck, so the first wait is short, but it grows fast.
    private static let firstWaitAfterUselessTrim = 0.3
    private static let longestWaitAfterUselessTrim = 8.0
    private static let calmAfterUselessTrim = 3.0

    /// With this many frames unheard of, something is wrong with the display, not with the messages.
    private static let mostUnheard = 7

    /// Frames handed to the display that it has not shown yet, as far as heard.
    private(set) var pending = 0
    /// Shortest delay from arrival to display that is possible, as far as known.
    private(set) var floorSeconds = initialFloorSeconds
    /// Learned from the times frames were shown; 0 until known.
    private(set) var refreshSeconds = 0.0

    /// Arrival times of the latest frames handed over. The display shows them in order, so the ones after
    /// the last shown frame are still waiting; counting them again each time can't drift.
    private var recentArrivals = SIMD8<Double>(repeating: 0)
    private var lastCommit = 0.0
    private var lastShown = 0.0
    private var lastDelay = 0.0
    private var framesToWatch = 0
    private var floorChangedAt = 0.0
    private var startedAt = 0.0
    private var oddIntervals = 0
    private var lateFrames = 0
    private var hasJustDiscarded = false
    private var lastArrival = 0.0
    /// Average time between the source's frames; 0 until known.
    private var arrivalInterval = 0.0
    private var countingSince = 0.0
    private var arrivalsCounted = 0

    private var leadTime = DisplayLeadTime()
    private var nextProbeAt = 0.0
    private(set) var extraSeconds = initialExtraSeconds
    /// What was needed before starting over.
    private var assumedSeconds = 0.0
    private var extraChangedAt = 0.0
    private var tightTrims = 0.0
    private var lastTrim = -Double.infinity
    /// Also counts a frame that `missesDeadline` left out.
    private var lastLeftOut = -Double.infinity
    private var uselessTrimAt = -Double.infinity
    private var waitAfterUselessTrim = 0.0
    private var floorAtTrim = 0.0
    /// What macOS needed when it last needed longer. Used until `heldUntil`, so a macOS that goes back and
    /// forth gets one steady, slightly higher delay instead of a hitch every time.
    private var heldSeconds = 0.0
    private var heldSince = 0.0
    /// `heldSeconds` comes from a repeated frame, not from measurements.
    private var isHeldTimeGuessed = false
    private var lastStall = -Double.infinity
    private var reserveLength = 0.0
    /// A frame was repeated although one refresh was in reserve. When macOS shows nothing at all for a refresh, no reserve
    /// can hide it, and it would only add delay.
    private var reserveFailedAt = -Double.infinity
    private var heldUntil = 0.0
    private var holdSeconds = DisplayLeadTime.window
    private var isSlow = false
    private var clearing = Clearing()
    private(set) var formatSwitchedAt = -Double.infinity
    private var cameDownAt = -Double.infinity

    /// Leaving out a frame to shorten macOS's own line (see the type's description).
    private struct Clearing: Sendable {
        /// Since when probes have been late all the time; 0 if they aren't.
        var lateSince = 0.0
        /// When to leave out the frame; 0 if not planned.
        var plannedAt = 0.0
        var lastAt = -Double.infinity
        /// A trim or a repeated frame has to be over first.
        var notBefore = 0.0
        var isWaitingForResult = false
        var failures = 0
        var quickTriesUntil = -Double.infinity
        var quickFailures = 0
        var wait = 0.0
        var waitIfHelped = 0.0
        /// No probes until then, and repeated frames say nothing about macOS.
        var quietUntil = 0.0
    }

    /// A source clearly faster than the display needs frames left out all the time. The next one is there before
    /// the refresh, so learning from misses costs nothing and gets a little lower.
    private var isFastSource: Bool { arrivalInterval > 0 && arrivalInterval < refreshSeconds * 0.985 }

    /// macOS needs clearly longer right now than at its best.
    ///
    /// The time varies by some tenths of a millisecond, so a probe sent close to the limit can come late at any time, and
    /// `needed` is then far too high for a moment. Only one sent clearly earlier that comes late too is proof.
    private var needsLonger: Bool { leadTime.tooShort > leadTime.best + refreshSeconds * 0.4 }
    private var neededLonger = false

    /// macOS started to need longer after the latest trim.
    private var hasRisenSinceTrim: Bool { floorSeconds > floorAtTrim + refreshSeconds * 0.4 }

    private var steadyFrames: Int {
        let creepPerFrame = max(refreshSeconds - arrivalInterval, Self.creepSeconds / Double(Self.steadyFramesBeforeTrim))
        return max(Int(Self.creepSeconds / creepPerFrame), Self.lateFramesBeforeTrim)
    }

    func isMeasuring(at now: Double) -> Bool { !isFastSource && leadTime.isKnown(at: now) }

    /// More frames than this block the renderer while it waits for a free buffer. That is 3, unless every
    /// frame needs over two refreshes anyway; the display system has then already returned the oldest buffer.
    private func waitingLimit(for level: Double, spare: Double) -> Int {
        guard refreshSeconds > 0 else { return 3 }
        return min(max(Int(((level + refreshSeconds + spare) / refreshSeconds).rounded(.up)), 3), 4)
    }

    /// True if a frame that arrived at `arrival` should be left out.
    mutating func shouldTrim(arrival: Double, now: Double) -> Bool {
        if startedAt == 0 { startedAt = now }
        learnArrivalInterval(arrival)
        if pending > 0, now - lastCommit > 0.25 {
            // The display stopped reporting (for example the window was hidden).
            pending = 0
            lastShown = 0
        }
        let hasSettled = now - startedAt >= Self.settleSeconds
        let isMeasured = isMeasuring(at: now)
        var level = floorSeconds
        if isMeasured {
            level = measuredLevel(at: now)
        } else if !isFastSource, now - startedAt < Self.measuringPatience {
            level = max(floorSeconds, assumedSeconds)
        }
        // The message that a frame was shown sometimes comes a refresh or two late. Such frames aren't in line any more.
        let shownUnheard = isMeasured && lastShown > 0 ? max(Int((now - lastShown) / refreshSeconds - 0.25), 0) : 0
        if pending >= Self.mostUnheard || pending - shownUnheard >= waitingLimit(for: level, spare: isMeasured ? 0.004 : Self.marginSeconds) {
            if hasSettled { didTrim(at: now) }
            return true
        }
        guard hasSettled, pending > 0, lastShown > 0, refreshSeconds > 0 else { return false }
        guard isMeasured || isFastSource || now - startedAt >= Self.measuringPatience else { return false }

        let needed = isMeasured ? steadyFrames : Self.lateFramesBeforeTrim
        let expectedDelay = lastShown + Double(pending + 1) * refreshSeconds - arrival
        // Right after a disturbance `floorSeconds` and `extraSeconds` can be too high for this.
        let longestWithoutExtraFrame = min(floorSeconds, leadTime.best + refreshSeconds + Self.initialExtraSeconds) + refreshSeconds
        if isMeasured, clearSharedLine(at: now, isOwnLineShort: expectedDelay < longestWithoutExtraFrame) { return true }
        if isMeasured, now < uselessTrimAt + waitAfterUselessTrim {
            lateFrames = 0
            return false
        }
        if isMeasured, expectedDelay > latestDelay(for: level) {
            // Far too late, so there is no need to wait and see. Leaving it out still leaves half a refresh of spare time.
            lateFrames = 0
            didTrim(at: now)
            return true
        }
        guard expectedDelay > level + refreshSeconds + (isMeasured ? Self.measuredMarginSeconds : Self.marginSeconds) else {
            lateFrames = isMeasured ? 0 : max(0, lateFrames - 1)
            return false
        }
        lateFrames = min(lateFrames + 1, needed)
        guard lateFrames >= needed else { return false }
        if isMeasured { lateFrames = 0 }
        didTrim(at: now)
        return true
    }

    private func measuredLevel(at now: Double) -> Double { max(floorSeconds, now < heldUntil ? heldSeconds : 0) }

    /// Asked again right before a frame that `shouldTrim` let through is handed over: preparing it can take long, for example
    /// while macOS is stuck and has no free buffer. Once handed over, nothing can take it back (macOS shows it even if a newer
    /// one covers it). Never discards two in a row, so a slow GPU can't freeze the picture.
    mutating func missesDeadline(arrival: Double, now: Double) -> Bool {
        guard !hasJustDiscarded, startedAt > 0, now - startedAt >= Self.settleSeconds, lastShown > 0, isMeasuring(at: now),
              leadTime.best.isFinite, now >= uselessTrimAt + waitAfterUselessTrim else {
            hasJustDiscarded = false
            return false
        }
        let inLine = lastShown + Double(pending + 1) * refreshSeconds
        let soonest = now + leadTime.best
        hasJustDiscarded = max(inLine, soonest) - arrival > latestDelay(for: measuredLevel(at: now))
        if hasJustDiscarded { lastLeftOut = now }
        return hasJustDiscarded
    }

    /// No frame is handed over that would be shown later than this. It is about 60 ms at most at 60 Hz, unless probes
    /// have proven that macOS needs so long that leaving out a frame would only repeat another.
    private func latestDelay(for level: Double) -> Double {
        let usual = max(floorSeconds + refreshSeconds * 1.5, level + refreshSeconds * 1.25)
        let proven = leadTime.tooShort + extraSeconds + refreshSeconds * 1.25
        return min(usual, max(leadTime.best + Self.initialExtraSeconds + refreshSeconds * 2.5, proven))
    }

    /// The most a repeated frame can prove: macOS needed one refresh longer than at its best. The rest of that frame's delay
    /// is time it waited in line behind other frames.
    private var longestTimeAfterHiccup: Double { leadTime.best + refreshSeconds + Self.initialExtraSeconds }

    /// True for the one frame to leave out. Only if none of this source's own frames is waiting too long: otherwise the
    /// next of those fills the refresh.
    private mutating func clearSharedLine(at now: Double, isOwnLineShort: Bool) -> Bool {
        if clearing.plannedAt > 0 {
            guard now >= clearing.plannedAt else { return false }
            clearing.plannedAt = 0
            guard isOwnLineShort, now >= clearing.notBefore else { return false }
            let isRelapse = now - clearing.lastAt < Self.relapseAfterClearing + clearing.waitIfHelped
            clearing.waitIfHelped = isRelapse
                ? min(max(clearing.waitIfHelped, Self.waitAfterSuccess) * 2, Self.longestWaitAfterSuccess) : Self.waitAfterSuccess
            clearing.lastAt = now
            clearing.isWaitingForResult = true
            clearing.lateSince = 0
            clearing.quietUntil = now + 5 * refreshSeconds
            lateFrames = 0
            leadTime.forgetSamples()
            return true
        }
        guard !clearing.isWaitingForResult, clearing.lateSince > 0, now - clearing.lateSince > Self.lateBeforeClearing, isOwnLineShort,
              now >= clearing.notBefore, now - clearing.lastAt > clearing.wait else { return false }
        // Probes already on their way are shown first.
        clearing.plannedAt = now + 4 * refreshSeconds
        clearing.quietUntil = now + 9 * refreshSeconds
        return false
    }

    private mutating func learnFromClearing(sentAt: Double) {
        // A picture too many costs a whole refresh. Less than that has other causes, which leaving out a frame can't change.
        let isLate = leadTime.isAlwaysLate && leadTime.tooShort > leadTime.best + refreshSeconds * 0.75
        if leadTime.wasQuick {
            clearing.lateSince = 0
        } else if isLate, clearing.lateSince == 0 {
            clearing.lateSince = sentAt
        }
        guard clearing.isWaitingForResult, leadTime.isAlwaysLate || leadTime.wasQuick else { return }
        clearing.isWaitingForResult = false
        if leadTime.wasQuick {
            clearing.failures = 0
            clearing.wait = clearing.waitIfHelped
            // What was held for macOS isn't needed any more.
            heldUntil = min(heldUntil, sentAt)
            holdSeconds = DisplayLeadTime.window
            isSlow = false
            neededLonger = false
        } else if sentAt < clearing.quickTriesUntil, clearing.quickFailures < Self.quickWaitsAfterSwitch.count {
            clearing.wait = Self.quickWaitsAfterSwitch[clearing.quickFailures]
            clearing.quickFailures += 1
        } else {
            clearing.wait = min(Self.firstWaitAfterFailure * pow(10, Double(clearing.failures)), Self.longestWaitAfterFailure)
            clearing.failures = min(clearing.failures + 1, 8)
        }
    }

    private mutating func didTrim(at now: Double) {
        framesToWatch = Self.watchFrames
        lastTrim = now
        lastLeftOut = now
        clearing.notBefore = now + 1
        floorAtTrim = floorSeconds
        if isSlow, !needsLonger {
            cameDownAt = now
            isSlow = false
        }
    }

    /// After a change that can change how early frames must be ready, such as a new window size: measures again.
    /// Until then the last known time still limits the waiting frames, so that a macOS that needs longer right now
    /// doesn't cost repeated frames.
    mutating func startOver(sameSource: Bool) {
        var fresh = VSyncQueueGuard()
        fresh.assumedSeconds = max(floorSeconds, startedAt > 0 ? 0 : assumedSeconds)
        if sameSource {
            fresh.arrivalInterval = arrivalInterval
            fresh.clearing.lastAt = clearing.lastAt
            fresh.clearing.wait = clearing.wait
            fresh.clearing.waitIfHelped = clearing.waitIfHelped
            fresh.clearing.failures = clearing.failures
        }
        self = fresh
    }

    /// The layer's pixel format changed (SDR to HDR or back). What was learned still holds, but macOS repeats a frame or two
    /// meanwhile and is then often slow. Earlier tries to clear its line say nothing about that.
    mutating func didSwitchFormat(at now: Double) {
        formatSwitchedAt = now
        framesToWatch = 0
        let quietUntil = clearing.quietUntil
        clearing = Clearing()
        clearing.notBefore = now + 1
        clearing.quietUntil = quietUntil
        clearing.quickTriesUntil = now + Self.quickTriesSeconds
    }

    /// After VSync was switched off and on: nothing is in line any more, but what was learned still holds.
    mutating func restartQueue() {
        pending = 0
        recentArrivals = SIMD8(repeating: 0)
        lastCommit = 0
        lastShown = 0
        lastDelay = 0
        framesToWatch = 0
        startedAt = 0
        lateFrames = 0
        lastArrival = 0
        arrivalsCounted = 0
        nextProbeAt = 0
        // Switching can make macOS need longer, so measure again before relying on it.
        leadTime.forgetSamples()
        clearing.lateSince = 0
        clearing.plannedAt = 0
        clearing.isWaitingForResult = false
        lastTrim = -Double.infinity
        hasJustDiscarded = false
        lastLeftOut = -Double.infinity
        uselessTrimAt = -Double.infinity
        waitAfterUselessTrim = 0
    }

    mutating func didCommit(arrival: Double, now: Double) {
        for index in 0..<7 { recentArrivals[index] = recentArrivals[index + 1] }
        recentArrivals[7] = arrival
        pending = min(pending + 1, 8)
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

        let delay = shownAt - arrival
        // The display had nothing to show, and not because the source paused.
        let missedRefresh = interval > refreshSeconds * 1.5 && delay > lastDelay - refreshSeconds * 0.5
        if shownAt < clearing.quietUntil {
            return
        } else if isMeasuring(at: shownAt) {
            learnFromFrame(delay: delay, shownAt: shownAt, missedRefresh: missedRefresh)
        } else if framesToWatch > 0 {
            learnFromTrim(delay: delay, shownAt: shownAt, missedRefresh: missedRefresh)
        }
    }

    // MARK: - Measured

    /// When to send the next probe frame, if one is due.
    mutating func nextProbe(now: Double) -> Double? {
        guard lastShown > 0, refreshSeconds > 0, arrivalInterval > 0, !isFastSource, now >= nextProbeAt, now >= clearing.quietUntil else { return nil }
        let isWatching = leadTime.hasGuess || (isHeldTimeGuessed && now < heldUntil)
        nextProbeAt = now + (isMeasuring(at: now) && !isWatching ? 0.25 : 0.1)
        let lead = leadTime.nextLeadToTry(refresh: refreshSeconds, isWatching: isWatching)
        let refreshes = ((now + lead - lastShown) / refreshSeconds).rounded(.up)
        return lastShown + refreshes * refreshSeconds - lead
    }

    mutating func didProbe(sentAt: Double, shownAt: Double) {
        // One handed over before starting over (a VSync switch or a new window size) says nothing about the time after it.
        guard startedAt > 0, sentAt >= startedAt else { return }
        guard refreshSeconds > 0, !isFastSource, shownAt > sentAt, shownAt - sentAt < 0.25 else { return }
        learnLeadTime(sentAt: sentAt, delay: shownAt - sentAt)
    }

    private mutating func learnLeadTime(sentAt: Double, delay: Double, isGuess: Bool = false) {
        leadTime.add(sentAt: sentAt, delay: delay, refresh: refreshSeconds, isGuess: isGuess)
        learnFromClearing(sentAt: sentAt)
        guard let needed = leadTime.needed, leadTime.isKnown(at: sentAt) else { return }
        if isHeldTimeGuessed, sentAt < heldUntil, leadTime.wasLate {
            heldUntil = max(heldUntil, sentAt + reserveLength)
        }
        floorSeconds = min(needed + extraSeconds, Self.maxFloorSeconds)
        defer { neededLonger = needsLonger }
        if needsLonger, !neededLonger {
            if sentAt - cameDownAt < Self.relapseSeconds {
                holdSeconds = min(holdSeconds * 2, Self.longestHold)
            } else if sentAt > heldUntil + Self.relapseSeconds {
                holdSeconds = max(DisplayLeadTime.window, holdSeconds / 2)
            }
            isSlow = true
        }
        if isSlow, needsLonger {
            holdMeasuredTime(at: sentAt)
            heldUntil = max(heldUntil, sentAt + holdSeconds - DisplayLeadTime.window)
        }
    }

    /// The longest time measured lately counts, so slow ups and downs don't cost a repeated frame each.
    private mutating func holdMeasuredTime(at time: Double) {
        // While macOS needs longer all the time, the measured time is right. If only single refreshes are
        // late, the probes rarely see it and what a repeated frame showed counts (see `learnFromStall`).
        let isReplaceable = isHeldTimeGuessed && leadTime.isAlwaysLate && hasRisenSinceTrim
        guard isReplaceable || time >= heldUntil || time - heldSince > holdSeconds
            || (!isHeldTimeGuessed && leadTime.isPrecise && floorSeconds >= heldSeconds) else { return }
        if isReplaceable {
            // Not single late refreshes: macOS had just started to need longer.
            heldUntil = time
        }
        heldSeconds = floorSeconds
        heldSince = time
        isHeldTimeGuessed = false
    }

    private mutating func learnFromFrame(delay: Double, shownAt: Double, missedRefresh: Bool) {
        if missedRefresh { clearing.notBefore = shownAt + 1 }
        // The gap that a left-out frame leaves reaches the display within a few refreshes.
        if missedRefresh, shownAt - lastLeftOut < 5 * refreshSeconds, delay > floorSeconds + refreshSeconds {
            let isRelapse = shownAt - uselessTrimAt < waitAfterUselessTrim + Self.calmAfterUselessTrim
            waitAfterUselessTrim = isRelapse ? min(waitAfterUselessTrim * 4, Self.longestWaitAfterUselessTrim) : Self.firstWaitAfterUselessTrim
            uselessTrimAt = shownAt
        }
        let floorBeforeStall = floorSeconds
        if missedRefresh, delay - refreshSeconds > floorSeconds + 0.001 {
            // macOS needed longer than measured; the video shows it too.
            learnLeadTime(sentAt: shownAt - delay, delay: min(delay - extraSeconds, leadTime.best + refreshSeconds + 0.002), isGuess: true)
        }
        // Frames repeated by a switch of the format aren't hiccups: they need no refresh in reserve.
        if missedRefresh, shownAt - formatSwitchedAt > Self.settleSeconds {
            if shownAt - lastTrim < 60, leadTime.isAlwaysLate, !hasRisenSinceTrim,
               delay - refreshSeconds < floorBeforeStall + 0.002 { // Otherwise it had time to spare: a hiccup.
                needMoreSpareTime(at: shownAt)
            }
            learnFromStall(delay: delay, shownAt: shownAt, floorBefore: floorBeforeStall)
        }
        if extraChangedAt == 0 { extraChangedAt = shownAt }
        if extraSeconds > Self.initialExtraSeconds, shownAt - extraChangedAt > 600 {
            extraSeconds = max(Self.initialExtraSeconds, extraSeconds - 0.0005)
            extraChangedAt = shownAt
        }
        guard framesToWatch > 0 else { return }
        framesToWatch -= 1
        if missedRefresh {
            needMoreSpareTime(at: shownAt)
        } else if framesToWatch == 0 {
            tightTrims = max(0, tightTrims - 0.25)
        }
    }

    /// Decides whether to keep one refresh in reserve, by how often frames are repeated and whether a reserve helped.
    private mutating func learnFromStall(delay: Double, shownAt: Double, floorBefore: Double) {
        let endedTooSoon = reserveLength > 0 && shownAt > heldUntil && shownAt - heldUntil < Self.frequentStallSeconds
        let isFrequent = endedTooSoon || shownAt - lastStall < Self.frequentStallSeconds
        lastStall = shownAt
        // How long the frame had already waited at the refresh that it missed.
        let waited = delay - refreshSeconds
        let target = leadTime.best.isFinite ? longestTimeAfterHiccup : floorBefore + refreshSeconds
        if waited > max(floorBefore + refreshSeconds, target + 0.003) {
            reserveFailedAt = shownAt
            if isHeldTimeGuessed { heldUntil = min(heldUntil, shownAt) }
        }
        guard isFrequent, shownAt - reserveFailedAt > Self.relapseSeconds else { return }
        reserveLength = endedTooSoon ? Self.longerReserveSeconds : max(reserveLength, Self.reserveSeconds)
        heldUntil = max(heldUntil, shownAt + reserveLength)
        heldSince = shownAt
        isHeldTimeGuessed = true
        heldSeconds = min(max(floorSeconds, target), Self.maxFloorSeconds)
    }

    /// A repeated frame after a trim can also be a hiccup of macOS at that moment. Only when it happens after more than about
    /// one in five trims, the trims leave too little time.
    private mutating func needMoreSpareTime(at time: Double) {
        framesToWatch = 0
        tightTrims += 1
        guard tightTrims >= 2 else { return }
        tightTrims = 0
        extraSeconds = min(extraSeconds + Self.extraStep, Self.maxExtraSeconds)
        extraChangedAt = time
    }

    // MARK: - Without measurements

    private mutating func learnFromTrim(delay: Double, shownAt: Double, missedRefresh: Bool) {
        framesToWatch -= 1
        if missedRefresh {
            // The trim left too little time.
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

    /// Single frames arrive several milliseconds early or late, so only the average over many of them says something.
    private mutating func learnArrivalInterval(_ arrival: Double) {
        defer { lastArrival = arrival }
        guard arrivalsCounted > 0, arrival > lastArrival, arrival - lastArrival < 0.1 else {
            countingSince = arrival
            arrivalsCounted = 1
            return
        }
        let elapsed = arrival - countingSince
        guard elapsed >= (arrivalInterval == 0 ? 0.5 : 1) else {
            arrivalsCounted += 1
            return
        }
        let average = elapsed / Double(arrivalsCounted)
        arrivalInterval = arrivalInterval == 0 ? average : arrivalInterval + (average - arrivalInterval) * 0.3
        countingSince = arrival
        arrivalsCounted = 1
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

/// How long before a refresh a frame must be handed over to be shown at it, from the times probe frames were shown.
///
/// A probe frame sent `lead` before a refresh either makes it (macOS needs at most that) or is shown one
/// refresh later (macOS needs more). Trying times close to the limit finds it to within about 1 ms.
struct DisplayLeadTime: Sendable {
    /// The longest time needed within these seconds counts, so a single good moment doesn't.
    static let window = 8.0
    private static let samplesNeeded = 8
    /// Probes leave up to about 0.5 ms late.
    private static let spare = 0.0008

    private var samples: [(sentAt: Double, delay: Double, isGuess: Bool)] = []
    /// A repeated video frame counts as a sample too, but only until this many probes in a row were quick.
    private static let quickProbesToForgetGuess = 4
    private(set) var hasGuess = false
    private var quickInARow = 0
    private var tries = 0
    private(set) var needed: Double?
    /// More than this was needed at some point within the window.
    private(set) var tooShort = 0.0
    /// Shortest time that was enough since the start; shows quickly when macOS has recovered.
    private(set) var best = Double.infinity
    /// Probes in a row for which the shortest time wasn't enough.
    private var failedInARow = 0
    var isAlwaysLate: Bool { failedInARow >= 3 }
    /// The latest probe was handed over in time but shown a refresh late.
    private(set) var wasLate = false
    /// The latest probe was shown after about the shortest time ever seen.
    private(set) var wasQuick = false
    /// Known to within about 1 ms.
    var isPrecise: Bool { needed.map { $0 - tooShort < 0.0015 } ?? false }

    func isKnown(at now: Double) -> Bool {
        guard needed != nil, samples.count >= Self.samplesNeeded, let last = samples.last else { return false }
        return now - last.sentAt < 3
    }

    mutating func forgetSamples() {
        samples.removeAll(keepingCapacity: true)
        failedInARow = 0
        needed = nil
        tooShort = 0
    }

    /// While `isWatching`, most tries only look for late refreshes.
    mutating func nextLeadToTry(refresh: Double, isWatching: Bool) -> Double {
        tries += 1
        guard let needed, samples.count >= Self.samplesNeeded else {
            return refresh * (0.5 + Double(tries % 8) / 8)
        }
        if isWatching, tries % 4 != 0 { return min(best, needed) + 0.002 }
        switch tries % 3 {
        case 0: return min(best, needed) + Self.spare
        case 1: return needed + Self.spare
        default: return needed - tooShort > 0.001 ? (needed + tooShort) / 2 : needed - 0.001
        }
    }

    mutating func add(sentAt: Double, delay: Double, refresh: Double, isGuess: Bool = false) {
        wasLate = delay > best + refresh + 0.0015 && delay < best + refresh * 1.5
        wasQuick = best.isFinite && delay < best + 0.0015
        samples.append((sentAt, delay, isGuess))
        quickInARow = wasQuick ? quickInARow + 1 : 0
        if quickInARow >= Self.quickProbesToForgetGuess, hasGuess { samples.removeAll { $0.isGuess } }
        if wasQuick {
            failedInARow = 0
        } else if delay > best + refresh * 0.9, delay < best + refresh + 0.0015 {
            failedInARow = min(failedInARow + 1, 3)
        }
        samples.removeAll { $0.sentAt < sentAt - Self.window }
        hasGuess = samples.contains { $0.isGuess }
        tooShort = (samples.lazy.map(\.delay).max() ?? 0) - refresh
        let limit = tooShort
        needed = samples.lazy.map(\.delay).filter { $0 > limit + 0.0001 }.min()
        if let needed, samples.count >= Self.samplesNeeded * 2 { best = min(best, needed) }
    }
}

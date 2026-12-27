import CoreVideo
import Foundation
import Metal
import QuartzCore
import Testing
@testable import Prism

/// Runs long simulations on a thread of their own. On Swift's shared threads they keep all other tests waiting, on a Mac with
/// few cores for up to a minute.
@globalActor
actor SimulationActor {
    static let shared = SimulationActor()
    private let queue = DispatchSerialQueue(label: "com.prism.tests.simulations")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
}

// One at a time: the simulations take all cores otherwise, and tests with a time limit run at the same time.
@SimulationActor
@Suite("VSync frame queue", .serialized)
struct VSyncQueueGuardTests {
    struct Result {
        var delaysMs: [Double] = []
        var shownTimes: [Double] = []
        var repeatTimes: [Double] = []
        var trims = 0
        /// Without the first seconds, in which the guard learns the lead time.
        var trimsAfterLearning = 0
        var repeats = 0
        var floorMs = 0.0
        var delayLog = DisplayDelayLog()

        func percentile(_ fraction: Double) -> Double {
            let sorted = delaysMs.sorted()
            return sorted[min(sorted.count - 1, Int(Double(sorted.count) * fraction))]
        }

        func middle(from start: Double, to end: Double) -> Double {
            let part = zip(shownTimes, delaysMs).filter { $0.0 >= start && $0.0 < end }.map(\.1).sorted()
            return part.isEmpty ? 0 : part[part.count / 2]
        }
    }

    struct SeededRandom {
        var state: UInt64
        mutating func next() -> Double {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return Double(state % 1_000_000) / 1_000_000
        }
    }

    /// A display that shows queued frames in order, one per refresh, if they arrived `leadMs` before it.
    /// Probe frames need `probeSavesMs` less, as measured with a ShadowCast 2; nil means nothing can be measured.
    static func simulate(sourceHz: Double, leadMs: Double, seconds: Double, stallAt: Double? = nil,
                         slowLeadMs: Double? = nil, slowFrom: Double = 0, slowUntil: Double = 0,
                         slowPeriod: Double = .infinity, lateShare: Double = 0,
                         probeSavesMs: Double? = 3, jitterMs: Double = 0,
                         startOverAt: [Double] = [], swingMs: Double = 0, lateMessageShare: Double = 0,
                         variationMs: Double = 0,
                         seed: UInt64 = 88_172_645_463_325_252) -> Result {
        let refresh = 1 / 60.0
        var queueGuard = VSyncQueueGuard()
        var result = Result()
        var queue: [Double] = []
        var frame = 0
        var arrival = 1.0
        var tick = 1.05
        var hasStalled = false
        var probeSentAt: Double?
        var random = SeededRandom(state: seed)
        var probeRandom = SeededRandom(state: 1_234_567_891_011)
        var restarts = startOverAt
        var messages: [(arrival: Double, shownAt: Double, heardAt: Double)] = []
        while tick < seconds {
            if let next = restarts.first, tick >= next {
                restarts.removeFirst()
                queueGuard.startOver(sameSource: true)
            }
            while let message = messages.first, message.heardAt <= min(arrival, tick) {
                messages.removeFirst()
                queueGuard.didShow(arrival: message.arrival, shownAt: message.shownAt)
            }
            if arrival < tick {
                result.delayLog.didArrive(at: arrival)
                if queueGuard.shouldTrim(arrival: arrival, now: arrival) || queue.count >= 4 {
                    result.trims += 1
                    if arrival > 5 { result.trimsAfterLearning += 1 }
                } else {
                    queue.append(arrival)
                    queueGuard.didCommit(arrival: arrival, now: arrival)
                    if probeSavesMs != nil, let time = queueGuard.nextProbe(now: arrival) {
                        // They leave a little late.
                        probeSentAt = time + 0.0002 + probeRandom.next() * 0.0003
                    }
                }
                frame += 1
                // Frames reach Prism up to 1.5 ms late, in a fixed uneven pattern.
                arrival = 1 + Double(frame) / sourceHz + Double(frame * 7 % 16) / 10_000
                if jitterMs > 0 { arrival += random.next() * jitterMs / 1000 }
            } else {
                // With a period, every other stretch of that length is slow.
                let isSlow = tick >= slowFrom && tick < slowUntil && Int((tick - slowFrom) / slowPeriod) % 2 == 0
                let isLate = lateShare > 0 && random.next() < lateShare
                var lead = (isSlow || isLate ? slowLeadMs ?? leadMs : leadMs) + swingMs * sin(tick / 9)
                if variationMs > 0 { lead += probeRandom.next() * variationMs }
                if let sentAt = probeSentAt, let probeSavesMs, sentAt + (lead - probeSavesMs) / 1000 <= tick {
                    queueGuard.didProbe(sentAt: sentAt, shownAt: tick)
                    probeSentAt = nil
                }
                if let first = queue.first, first + lead / 1000 <= tick {
                    queue.removeFirst()
                    if tick > 5 { result.delaysMs.append((tick - first) * 1000); result.shownTimes.append(tick) }
                    if lateMessageShare > 0 {
                        let wait = random.next() < lateMessageShare ? 0.012 + random.next() * 0.03 : 0.0005
                        messages.append((first, tick, tick + wait))
                    } else {
                        queueGuard.didShow(arrival: first, shownAt: tick)
                    }
                    result.delayLog.didShow(arrival: first, shownAt: tick, refresh: queueGuard.refreshSeconds)
                } else if tick > 1.5 {
                    result.repeatTimes.append(tick)
                    if tick > 5 { result.repeats += 1 }
                }
                tick += refresh
                if let stallAt, !hasStalled, tick >= stallAt {
                    hasStalled = true
                    tick += refresh * 24
                }
            }
        }
        result.floorMs = queueGuard.floorSeconds * 1000
        return result
    }

    @Test("A source slightly faster than the display never waits more than about one extra refresh", arguments: [
        (60.02, 6.0), (60.3, 6.0), (60.6, 6.0), (60.3, 18.0), (60.6, 18.0)
    ])
    func fastSourceStaysLow(sourceHz: Double, leadMs: Double) {
        let result = Self.simulate(sourceHz: sourceHz, leadMs: leadMs, seconds: 125)
        #expect(result.percentile(0.95) < leadMs + 16.7 + 5)
        // One frame has to go per lap; only learning the lead time may cost a few more.
        let surplus = (sourceHz - 60) * 125
        #expect(Double(result.trims) <= surplus + 12)
        #expect(result.repeats <= 8)
    }

    @Test("Sources no faster than the display are left alone", arguments: [24.0, 30, 50, 59.7])
    func slowSourceIsNotTrimmed(sourceHz: Double) {
        let result = Self.simulate(sourceHz: sourceHz, leadMs: 18, seconds: 125)
        #expect(result.trims <= 6)
        #expect(result.percentile(0.95) < 18 + 16.7 + 5)
    }

    @Test("Frames that piled up during a stall are gone right after it")
    func recoversFromStall() {
        let result = Self.simulate(sourceHz: 60.0, leadMs: 6, seconds: 40, stallAt: 20)
        #expect(result.delaysMs.suffix(600).max() ?? 100 < 6 + 16.7 + 5)
    }

    @Test("When macOS holds frames one refresh longer, trimming doesn't make the picture stutter", arguments: [59.94, 60.02, 60.3])
    func slowCompositor(sourceHz: Double) {
        let result = Self.simulate(sourceHz: sourceHz, leadMs: 34.5, seconds: 125)
        let lapsEachWay = abs(sourceHz - 60) * 125
        #expect(Double(result.repeats) <= lapsEachWay + 4)
        #expect(Double(result.trimsAfterLearning) <= lapsEachWay + 5)
    }

    @Test("The full-screen animation doesn't leave the delay high")
    func forgetsSlowStart() {
        let result = Self.simulate(sourceHz: 60.02, leadMs: 6, seconds: 180, slowLeadMs: 23, slowUntil: 2.5)
        #expect(result.floorMs < 10)
        #expect(result.delaysMs.suffix(6000).max() ?? 100 < 6 + 16.7 + 7)
    }

    @Test("Without measurements, the delay still comes down within minutes when frames get ready sooner again")
    func relaxesOverTime() {
        // Trims are 50 s apart here.
        let result = Self.simulate(
            sourceHz: 60.02, leadMs: 6, seconds: 1500, slowLeadMs: 20, slowUntil: 120, probeSavesMs: nil
        )
        #expect(result.floorMs < 9)
        #expect(result.repeats < 25)
    }

    @Test("Without measurements, it learns from its own misses", arguments: [(60.02, 6.0), (60.3, 18), (60.02, 34.5)])
    func worksWithoutMeasurements(sourceHz: Double, leadMs: Double) {
        let result = Self.simulate(sourceHz: sourceHz, leadMs: leadMs, seconds: 125, probeSavesMs: nil)
        #expect(result.percentile(0.95) < leadMs + 16.7 + 5)
        #expect(result.repeats <= 12)
    }

    @Test("In normal conditions no frame is repeated, whatever the source's exact rate", arguments: [
        60.0, 60.0002, 60.002, 60.005, 60.02, 60.1, 60.3
    ])
    func neverRepeats(sourceHz: Double) {
        let result = Self.simulate(sourceHz: sourceHz, leadMs: 18, seconds: 1800)
        #expect(result.repeats == 0)
        #expect(Double(result.trims) <= (sourceHz - 60) * 1800 + 2)
        #expect(result.percentile(0.95) < 18 + 16.7 + 5)
    }

    @Test("Starting over with uneven arrivals repeats nothing either")
    func steadyFromTheStart() {
        for seed in 1...40 as ClosedRange<UInt64> {
            let result = Self.simulate(sourceHz: 60.02, leadMs: 18, seconds: 25, jitterMs: 4, seed: seed * 7_919)
            #expect(result.repeatTimes.isEmpty)
        }
    }

    @Test("Starting over while macOS holds frames longer doesn't start new tries", arguments: [60.0, 60.02, 60.1])
    func startsOverWhileSlow(sourceHz: Double) {
        let restarts = stride(from: 60.0, to: 200, by: 9.3).map { $0 }
        let result = Self.simulate(
            sourceHz: sourceHz, leadMs: 18, seconds: 220, slowLeadMs: 34.5, slowFrom: 30, slowUntil: 1000, startOverAt: restarts
        )
        // At most the second try to clear macOS's line, a minute after the first.
        #expect(result.repeatTimes.filter { $0 > 55 }.count <= 1)
        #expect(result.percentile(0.95) < 34.5 + 16.7 + 7)
    }

    @Test("After macOS held frames longer, the delay is back within 20 seconds, whatever the source's exact rate", arguments: [
        59.9998, 60.0, 60.0002, 60.002, 60.005, 60.02, 60.1, 60.3
    ], [27.0, 300])
    func recoversAfterSlowState(sourceHz: Double, slowSeconds: Double) {
        let end = 100 + slowSeconds
        let result = Self.simulate(
            sourceHz: sourceHz, leadMs: 18, seconds: end + 200, slowLeadMs: 34.5, slowFrom: 100, slowUntil: end
        )
        let after = zip(result.shownTimes, result.delaysMs).filter { $0.0 > end + 20 }.map(\.1)
        #expect(after.max() ?? 100 < 18 + 16.7 + 7)
        // One repeat when macOS starts to need longer can't be avoided. Two more are tries to clear its line.
        #expect(result.repeats <= 4)
    }

    @Test("While macOS keeps holding frames longer, only a few tries to clear its line are made", arguments: [60.0, 60.02, 60.3])
    func fewTriesWhileSlow(sourceHz: Double) {
        let result = Self.simulate(
            sourceHz: sourceHz, leadMs: 18, seconds: 3700, slowLeadMs: 34.5, slowFrom: 100, slowUntil: 4000
        )
        // Three tries in the first hour, then one an hour.
        #expect(result.repeats <= 5)
    }

    @Test("When macOS keeps switching between normal and slow, the picture stays steady", arguments: [
        60.0, 60.0005, 60.005, 60.02, 60.3
    ], [20.0, 60, 240])
    func backAndForth(sourceHz: Double, period: Double) {
        let result = Self.simulate(
            sourceHz: sourceHz, leadMs: 18, seconds: 3700, slowLeadMs: 34.5, slowFrom: 100, slowUntil: 4000, slowPeriod: period
        )
        // It was 20 to 44 an hour when the guard had to risk frames to find out.
        #expect(result.repeats <= 11)
        #expect(result.delaysMs.max() ?? 100 < 34.5 + 2 * 16.7 + 5)
    }

    @Test("When a strained macOS misses single refreshes, trims don't add more", arguments: [60.0, 60.005, 60.02])
    func strain(sourceHz: Double) {
        let result = Self.simulate(sourceHz: sourceHz, leadMs: 18, seconds: 3700, slowLeadMs: 34, lateShare: 0.005)
        #expect(result.repeats <= 8)
    }

    @Test("When macOS needs more and less time bit by bit, the picture stays steady", arguments: [
        (60.0, 4.0), (60.0005, 0), (60.0005, 0.5), (60.005, 0.5)
    ])
    func slowSwings(sourceHz: Double, jitterMs: Double) {
        let result = Self.simulate(sourceHz: sourceHz, leadMs: 24, seconds: 3700, jitterMs: jitterMs, swingMs: 6)
        #expect(result.repeats <= 8)
    }

    @Test("Small variations in the time macOS needs don't look like a slow macOS", arguments: [60.005, 60.02], [0.4, 1.0])
    func smallVariations(sourceHz: Double, variationMs: Double) {
        let result = Self.simulate(sourceHz: sourceHz, leadMs: 18, seconds: 1800, variationMs: variationMs)
        #expect(result.repeats == 0)
        // One refresh over the time needed. It was up to 45 ms and more when they did.
        #expect(result.percentile(0.95) < 18 + 16.7 + 4)
    }

    @Test("A trim that was too tight while macOS is slow isn't tried again and again", arguments: [60.0, 60.02])
    func tightTrimWhileSlow(sourceHz: Double) {
        let result = Self.simulate(
            sourceHz: sourceHz, leadMs: 18, seconds: 3700, slowLeadMs: 28, slowFrom: 100, slowUntil: 4000, jitterMs: 4
        )
        #expect(result.repeats <= 8)
    }

    /// macOS as measured with a small program: the app's own line, then one shared by all windows. The shared one gets
    /// longer when macOS misses a refresh and only gets shorter in a refresh for which nothing on the screen changes.
    /// The other window, if any, is busy from `busyFrom` to `busyUntil`.
    static func simulateSharedLine(sourceHz: Double, seconds: Double, hiccupsAt: [Double], isOtherWindowBusy: Bool,
                                   busyFrom: Double = 0, busyUntil: Double = .infinity, formatSwitchesAt: [Double] = []) -> Result {
        struct Picture {
            var video: Double?
            var probe: Double?
        }
        let refresh = 1 / 60.0
        var queueGuard = VSyncQueueGuard()
        var result = Result()
        var own: [Double] = []
        var shared: [Picture] = []
        var plannedProbe: Double?
        var hiccups = hiccupsAt
        var switches = formatSwitchesAt
        var frame = 0
        var arrival = 1.0
        var tick = 1.05
        while tick < seconds {
            if let next = switches.first, tick >= next {
                switches.removeFirst()
                queueGuard.didSwitchFormat(at: tick)
            }
            while arrival <= tick - 0.018 {
                if queueGuard.shouldTrim(arrival: arrival, now: arrival) {
                    result.trims += 1
                } else if own.count < 4 {
                    own.append(arrival)
                    queueGuard.didCommit(arrival: arrival, now: arrival)
                    if plannedProbe == nil, let time = queueGuard.nextProbe(now: arrival) { plannedProbe = time + 0.0004 }
                }
                frame += 1
                arrival = 1 + Double(frame) / sourceHz + Double(frame * 7 % 16) / 10_000
            }
            if shared.count < 2 {
                var picture = Picture()
                if !own.isEmpty { picture.video = own.removeFirst() }
                if let time = plannedProbe, time <= tick - 0.015 {
                    picture.probe = time
                    plannedProbe = nil
                }
                let isBusy = isOtherWindowBusy && tick >= busyFrom && tick < busyUntil
                if picture.video != nil || picture.probe != nil || isBusy { shared.append(picture) }
            }
            if let next = hiccups.first, tick >= next {
                hiccups.removeFirst()
            } else {
                let picture = shared.isEmpty ? Picture() : shared.removeFirst()
                if let probe = picture.probe { queueGuard.didProbe(sentAt: probe, shownAt: tick) }
                if let video = picture.video {
                    if tick > 5 { result.delaysMs.append((tick - video) * 1000); result.shownTimes.append(tick) }
                    queueGuard.didShow(arrival: video, shownAt: tick)
                    result.delayLog.didShow(arrival: video, shownAt: tick, refresh: queueGuard.refreshSeconds)
                } else if tick > 5 {
                    result.repeats += 1
                }
            }
            tick += refresh
        }
        return result
    }

    @Test("A picture too many in macOS's own line is gone within half a minute", arguments: [60.0, 60.005, 60.02, 60.1])
    func clearsSharedLine(sourceHz: Double) {
        let result = Self.simulateSharedLine(sourceHz: sourceHz, seconds: 1000, hiccupsAt: [100, 500], isOtherWindowBusy: false)
        // Without the free refresh it stays one refresh higher until the end.
        #expect(result.middle(from: 130, to: 500) < 18 + 16.7 + 2)
        #expect(result.middle(from: 530, to: 1000) < 18 + 16.7 + 2)
        #expect(result.repeats <= 4)
    }

    /// As seen live in full screen at 60.6 Hz: macOS misses one or two refreshes when the layer switches to HDR or back.
    static func simulateFormatSwitches(sourceHz: Double, seconds: Double, at switches: [Double], busySeconds: Double,
                                       missedRefreshes: Int = 2, isTold: Bool = true) -> Result {
        simulateSharedLine(
            sourceHz: sourceHz, seconds: seconds,
            hiccupsAt: switches.flatMap { Array(repeating: $0 + 0.05, count: missedRefreshes) }, isOtherWindowBusy: true,
            busyFrom: switches.last ?? 0, busyUntil: (switches.last ?? 0) + busySeconds, formatSwitchesAt: isTold ? switches : []
        )
    }

    @Test("After a switch to HDR with a menu still open, the delay is low again soon after the menu is gone", arguments: [
        60.0, 60.005, 60.02, 60.1, 60.3, 60.6
    ], [100.0, 103.3, 107.9])
    func formatSwitchWithMenu(sourceHz: Double, start: Double) {
        let result = Self.simulateFormatSwitches(sourceHz: sourceHz, seconds: start + 200, at: [start], busySeconds: 8)
        // It stayed a refresh higher for 62 seconds in real use.
        #expect(result.middle(from: start + 30, to: start + 60) < 18 + 16.7 + 2)
        #expect(result.repeats <= 6)
    }

    @Test("Switching to HDR and back within a minute keeps no refresh in reserve", arguments: [60.0, 60.02, 60.3, 60.6])
    func formatSwitchBack(sourceHz: Double) {
        let result = Self.simulateFormatSwitches(sourceHz: sourceHz, seconds: 260, at: [100, 149.6], busySeconds: 0, missedRefreshes: 1)
        #expect(result.middle(from: 170, to: 260) < 18 + 16.7 + 2)
    }

    @Test("If macOS stays slow after a switch to HDR, only a few more tries are made", arguments: [60.0, 60.02, 60.1, 60.6])
    func formatSwitchWhileBusy(sourceHz: Double) {
        let result = Self.simulateFormatSwitches(sourceHz: sourceHz, seconds: 3700, at: [100], busySeconds: 1e9)
        let without = Self.simulateFormatSwitches(sourceHz: sourceHz, seconds: 3700, at: [100], busySeconds: 1e9, isTold: false)
        #expect(result.repeats <= without.repeats + 4)
    }

    @Test("The renderer tells the guard when the layer switches between SDR and HDR, but not about the first frame")
    func rendererReportsFormatSwitch() throws {
        let renderer = try #require(MetalRenderer(useDefaultArchive: false))
        let layer = CAMetalLayer()
        layer.drawableSize = CGSize(width: 32, height: 32)
        renderer.attach(metalLayer: layer)
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(
            kCFAllocatorDefault, 32, 32, kCVPixelFormatType_32BGRA, [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &buffer
        )
        let frame = try #require(buffer)
        func switchedAt() -> Double { renderer.presentStateLock.withLock { $0.queue.formatSwitchedAt } }
        renderer.render(pixelBuffer: frame)
        #expect(switchedAt() == -.infinity)
        layer.pixelFormat = .rgba16Float
        renderer.render(pixelBuffer: frame)
        let first = switchedAt()
        #expect(first > 0)
        renderer.render(pixelBuffer: frame)
        #expect(switchedAt() == first)
    }

    @Test("If another window keeps macOS's line full, the tries soon stop", arguments: [60.0, 60.005, 60.02, 60.1])
    func busyOtherWindow(sourceHz: Double) {
        let result = Self.simulateSharedLine(sourceHz: sourceHz, seconds: 3700, hiccupsAt: [100], isOtherWindowBusy: true)
        #expect(result.repeats <= 5)
    }

    @Test("Very late frames stay rare, even with a slow macOS and hiccups", arguments: [60.0, 60.005, 60.02, 60.1], [false, true])
    func noVeryLateFrames(sourceHz: Double, isOtherWindowBusy: Bool) {
        let result = Self.simulateSharedLine(
            sourceHz: sourceHz, seconds: 3700, hiccupsAt: stride(from: 100.0, to: 3700, by: 287).map { $0 }, isOtherWindowBusy: isOtherWindowBusy
        )
        // It was up to 36,000 an hour. A few frames already in line when macOS stalls can't be taken back.
        #expect(result.delaysMs.filter { $0 > 60 }.count <= 200)
    }

    @Test("After a single late refresh, the delay is low again within seconds", arguments: [60.0, 60.005, 60.02])
    func singleStall(sourceHz: Double) {
        let result = Self.simulate(sourceHz: sourceHz, leadMs: 18, seconds: 160, slowLeadMs: 36, slowFrom: 100, slowUntil: 100.0168)
        // It stayed a refresh higher for 8 seconds and more. Now it takes 1 to 5.
        let after = zip(result.shownTimes, result.delaysMs).filter { $0.0 > 106 }.map(\.1)
        #expect(after.max() ?? 100 < 18 + 16.7 + 5)
        #expect(result.repeats <= 1)
    }

    @Test("If macOS needs two refreshes longer for a moment, frames aren't left out over and over", arguments: [
        (60.0, 50.0), (60.0, 52), (60.005, 48), (60.1, 46), (60.1, 48)
    ])
    func brieflyVerySlow(sourceHz: Double, slowLeadMs: Double) {
        let result = Self.simulate(sourceHz: sourceHz, leadMs: 18, seconds: 160, slowLeadMs: slowLeadMs, slowFrom: 107.1, slowUntil: 109.1)
        // It was up to 23, and ten within a second live, because every try to shorten the line failed and was made again.
        // From about 50 ms on, some rates still repeat more: the line then fills all buffers, so a frame must be left out.
        #expect(result.repeats <= 5)
        #expect(result.middle(from: 120, to: 160) < 18 + 16.7 + 5)
    }

    @Test("Hearing late that a frame was shown doesn't leave out frames", arguments: [60.0, 60.02])
    func lateMessages(sourceHz: Double) {
        let result = Self.simulate(sourceHz: sourceHz, leadMs: 18, seconds: 1200, lateMessageShare: 0.01)
        #expect(result.repeats <= 1)
        #expect(result.trims <= Int((sourceHz - 60) * 1200) + 4)
    }

    @Test("Switching VSync off and on empties the queue and measures again")
    func restartKeepsRefresh() {
        var queueGuard = VSyncQueueGuard()
        for index in 0..<400 {
            let arrival = 1 + Double(index) / 60
            queueGuard.didCommit(arrival: arrival, now: arrival)
            _ = queueGuard.shouldTrim(arrival: arrival, now: arrival)
            queueGuard.didShow(arrival: arrival, shownAt: arrival + 0.02)
            if let time = queueGuard.nextProbe(now: arrival) { queueGuard.didProbe(sentAt: time, shownAt: time + 0.018) }
        }
        #expect(queueGuard.isMeasuring(at: 7.7))
        queueGuard.didCommit(arrival: 8, now: 8)
        #expect(queueGuard.pending == 1)
        let refresh = queueGuard.refreshSeconds
        queueGuard.restartQueue()
        #expect(queueGuard.pending == 0)
        #expect(queueGuard.refreshSeconds == refresh)
        #expect(!queueGuard.isMeasuring(at: 8))
        // Probes handed over before the switch say nothing about the time after it, even if they are heard of later.
        for _ in 0..<8 { queueGuard.didProbe(sentAt: 7.99, shownAt: 8.03) }
        #expect(!queueGuard.isMeasuring(at: 8.1))
        let trimmed = queueGuard.shouldTrim(arrival: 9, now: 9)
        #expect(!trimmed)
        for _ in 0..<8 { queueGuard.didProbe(sentAt: 8.98, shownAt: 9.01) }
        #expect(!queueGuard.isMeasuring(at: 9.1))
        for _ in 0..<8 { queueGuard.didProbe(sentAt: 9.05, shownAt: 9.07) }
        #expect(queueGuard.isMeasuring(at: 9.1))
    }

    @Test("A frame that got too old while it was prepared isn't handed over, but never two in a row")
    func discardsStaleFrames() {
        var queueGuard = VSyncQueueGuard()
        let refresh = 1 / 60.0
        var arrival = 0.0
        for index in 60..<900 {
            let shownAt = Double(index) * refresh
            arrival = shownAt - 0.022
            _ = queueGuard.shouldTrim(arrival: arrival, now: arrival)
            // Not in the first seconds either, while little is measured.
            let isDiscarded = queueGuard.missesDeadline(arrival: arrival, now: arrival + 0.003)
            #expect(!isDiscarded)
            queueGuard.didCommit(arrival: arrival, now: arrival)
            if let sentAt = queueGuard.nextProbe(now: arrival) {
                queueGuard.didProbe(sentAt: sentAt, shownAt: ((sentAt + 0.015) / refresh).rounded(.up) * refresh)
            }
            queueGuard.didShow(arrival: arrival, shownAt: shownAt)
        }
        #expect(queueGuard.isMeasuring(at: arrival))
        arrival += refresh
        let isLateDiscarded = queueGuard.missesDeadline(arrival: arrival, now: arrival + 0.035)
        let isNextDiscarded = queueGuard.missesDeadline(arrival: arrival, now: arrival + 0.035)
        let isThirdDiscarded = queueGuard.missesDeadline(arrival: arrival, now: arrival + 0.035)
        #expect(isLateDiscarded && !isNextDiscarded && isThirdDiscarded)
    }

    @Test("Probe times that make no sense are ignored")
    func ignoresOddProbes() {
        var queueGuard = VSyncQueueGuard()
        queueGuard.didProbe(sentAt: 1, shownAt: 1.02)
        for index in 0..<120 {
            let arrival = 1 + Double(index) / 60
            _ = queueGuard.shouldTrim(arrival: arrival, now: arrival)
            queueGuard.didCommit(arrival: arrival, now: arrival)
            queueGuard.didShow(arrival: arrival, shownAt: arrival + 0.02)
            for shownAt in [0, -1, .nan, .infinity, arrival - 1, arrival + 3] {
                queueGuard.didProbe(sentAt: arrival, shownAt: shownAt)
            }
        }
        #expect(!queueGuard.isMeasuring(at: 3))
        #expect(queueGuard.floorSeconds == VSyncQueueGuard.initialFloorSeconds)
    }

    @MainActor
    @Test("The probe is part of the video layer as soon as the view has its renderer")
    func probeIsPlaced() throws {
        let renderer = try #require(MetalRenderer())
        let view = MetalCaptureNSView()
        view.renderer = renderer
        let probeLayer = try #require(renderer.presentProbe?.layer)
        #expect(probeLayer.superlayer === view.layer)
        // SwiftUI can make a new view for the same renderer; the probe moves along.
        let next = MetalCaptureNSView()
        next.renderer = renderer
        #expect(probeLayer.superlayer === next.layer)
        #expect(view.layer?.sublayers?.contains(probeLayer) != true)
        // Without VSync nothing is measured, so nothing needs to lie over the video.
        next.setVSync(false)
        #expect(probeLayer.isHidden && next.metalLayer?.displaySyncEnabled == false)
        next.setVSync(true)
        #expect(!probeLayer.isHidden && next.metalLayer?.displaySyncEnabled == true)
    }

    @Test("A probe frame is handed over at the wanted moment and never piles up")
    func probeTiming() async throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let probe = try #require(PresentProbe(device: device))
        #expect(!probe.layer.isOpaque)
        let start = CACurrentMediaTime()
        for _ in 0..<50 { probe.send(at: start + 0.03, refresh: 1 / 60.0) { _, _ in } }
        // Handing over 50 frames never blocks the caller.
        #expect(CACurrentMediaTime() - start < 0.03)
    }

    @Test("A 120 fps source on a 60 Hz display shows the newest frames")
    func doubleRateSource() {
        let result = Self.simulate(sourceHz: 120, leadMs: 6, seconds: 30)
        #expect(result.percentile(0.95) < 6 + 16.7 + 5)
        #expect(result.repeats <= 3)
    }

    @Test("Frames that are never shown don't block the preview")
    func hiddenWindowRecovers() {
        var queueGuard = VSyncQueueGuard()
        for index in 0..<3 {
            let time = 1 + Double(index) / 60
            let trimmed = queueGuard.shouldTrim(arrival: time, now: time)
            #expect(!trimmed)
            queueGuard.didCommit(arrival: time, now: time)
        }
        let trimmedWhileFull = queueGuard.shouldTrim(arrival: 1.05, now: 1.05)
        #expect(trimmedWhileFull)
        let trimmedLater = queueGuard.shouldTrim(arrival: 1.4, now: 1.4)
        #expect(!trimmedLater)
        queueGuard.didCommit(arrival: 1.4, now: 1.4)
        queueGuard.didShow(arrival: 1.4, shownAt: 0)
        #expect(queueGuard.pending == 0)
    }
}

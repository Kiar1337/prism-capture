import Foundation
import Testing
@testable import Prism

@Suite("VSync frame queue")
struct VSyncQueueGuardTests {
    struct Result {
        var delaysMs: [Double] = []
        var trims = 0
        /// Without the first seconds, in which the guard learns the lead time.
        var trimsAfterLearning = 0
        var repeats = 0
        var floorMs = 0.0

        func percentile(_ fraction: Double) -> Double {
            let sorted = delaysMs.sorted()
            return sorted[min(sorted.count - 1, Int(Double(sorted.count) * fraction))]
        }
    }

    /// A display that shows queued frames in order, one per refresh, if they arrived `leadMs` before it.
    static func simulate(sourceHz: Double, leadMs: Double, seconds: Double, stallAt: Double? = nil,
                         slowLeadMs: Double? = nil, slowUntil: Double = 0) -> Result {
        let refresh = 1 / 60.0
        var queueGuard = VSyncQueueGuard()
        var result = Result()
        var queue: [Double] = []
        var frame = 0
        var arrival = 1.0
        var tick = 1.05
        var hasStalled = false
        while tick < seconds {
            if arrival < tick {
                if queueGuard.shouldTrim(arrival: arrival, now: arrival) || queue.count >= 4 {
                    result.trims += 1
                    if arrival > 5 { result.trimsAfterLearning += 1 }
                } else {
                    queue.append(arrival)
                    queueGuard.didCommit(arrival: arrival, now: arrival)
                }
                frame += 1
                // Frames reach Prism up to 1.5 ms late, in a fixed uneven pattern.
                arrival = 1 + Double(frame) / sourceHz + Double(frame * 7 % 16) / 10_000
            } else {
                let lead = tick < slowUntil ? slowLeadMs ?? leadMs : leadMs
                if let first = queue.first, first + lead / 1000 <= tick {
                    queue.removeFirst()
                    if tick > 5 { result.delaysMs.append((tick - first) * 1000) }
                    queueGuard.didShow(arrival: first, shownAt: tick)
                } else if tick > 5 {
                    result.repeats += 1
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

    @Test("When frames get ready sooner again, the delay comes down within minutes")
    func relaxesOverTime() {
        // Trims are 50 s apart here.
        let result = Self.simulate(sourceHz: 60.02, leadMs: 6, seconds: 1500, slowLeadMs: 20, slowUntil: 120)
        #expect(result.floorMs < 9)
        #expect(result.repeats < 25)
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

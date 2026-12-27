import Foundation
import Testing
@testable import Prism

@SimulationActor
@Suite("Screen delay log")
struct DisplayDelayLogTests {
    /// Frames shown with the given delays, one per 60 Hz refresh.
    private static func show(_ delaysMs: [Double], from start: Double, in log: inout DisplayDelayLog) {
        for (index, delay) in delaysMs.enumerated() {
            let shownAt = start + Double(index) / 60
            log.didShow(arrival: shownAt - delay / 1000, shownAt: shownAt, refresh: 1 / 60)
        }
    }

    @Test("The normal climb and reset of the delay isn't noted", arguments: [24.0, 50, 59.94, 59.99, 60.02, 60.3, 120], [6.0, 18, 22])
    func normalPlayIsQuiet(sourceHz: Double, leadMs: Double) {
        let log = VSyncQueueGuardTests.simulate(sourceHz: sourceHz, leadMs: leadMs, seconds: 200).delayLog
        #expect(log.totalRises == 0)
        #expect(log.least < (leadMs + 17) / 1000)
    }

    @Test("Frames held one refresh longer are noted with the time it began", arguments: [59.94, 60.02, 60.1])
    func notesSlowState(sourceHz: Double) throws {
        let log = VSyncQueueGuardTests.simulate(
            sourceHz: sourceHz, leadMs: 18, seconds: 200, slowLeadMs: 34.5, slowFrom: 100, slowUntil: 1000
        ).delayLog
        let rise = try #require(log.rises.first)
        #expect(log.totalRises == 1)
        #expect(rise.endedAt == nil)
        #expect(rise.leastBefore >= 0.018 && rise.leastBefore < 0.022)
        #expect(rise.time >= 99.9 && rise.time < 118)
    }

    @Test("A rise lists what happened before it, not after it, and ends when the delay is normal again")
    func listsEventsBefore() throws {
        var log = DisplayDelayLog()
        log.restart(.captureStarted, at: 10)
        Self.show(Array(repeating: 20, count: 600), from: 10, in: &log)
        log.note(.vsync(on: false), at: 18)
        log.note(.vsync(on: true), at: 19)
        Self.show(Array(repeating: 45, count: 30), from: 20, in: &log)
        log.note(.appActive(false), at: 20.5)
        #expect(log.rises.isEmpty)
        Self.show(Array(repeating: 45, count: 270), from: 20.5, in: &log)
        #expect(log.rises.first?.endedAt == nil)
        Self.show(Array(repeating: 21, count: 120), from: 25, in: &log)

        let rise = try #require(log.rises.first)
        #expect(log.totalRises == 1)
        #expect(rise.time == 20)
        #expect(rise.endedAt == 25)
        #expect(rise.notesBefore.map(\.event) == [.captureStarted, .vsync(on: true)])

        let utc = try #require(TimeZone(identifier: "UTC"))
        let lines = log.reportLines(now: 60, date: Date(timeIntervalSince1970: 60), timeZone: utc)
        #expect(lines == [
            "- Range since the last start, size or display change: 20.0 to 45.0 ms",
            "- Raised by about a refresh: 1×",
            "  - 00:00:20: up to 45.0 ms, least before 20.0 ms, for 5 s",
            "    - 1 s before: VSync switched on",
            "    - 10 s before: capture started",
            "- Latest events: 00:00:20 another app became active, 00:00:19 VSync switched on, 00:00:10 capture started"
        ])
    }

    @Test("A delay that stays only just above the normal range is noted after a while")
    func notesSlightRise() throws {
        var log = DisplayDelayLog()
        // Measured with a ShadowCast 2: 20.7 ms at best, usually 25.7, and 42.4 while macOS held frames longer.
        Self.show([20.7] + Array(repeating: 25.7, count: 300), from: 10, in: &log)
        Self.show([20.7] + Array(repeating: 25.7, count: 300), from: 15.1, in: &log)
        Self.show(Array(repeating: 42.4, count: 900), from: 20.2, in: &log)
        #expect(log.rises.isEmpty)
        Self.show(Array(repeating: 42.4, count: 600), from: 35.2, in: &log)
        #expect(log.totalRises == 1)
        #expect(try #require(log.rises.first).time == 20.2)
    }

    @Test("A size change ends a rise and starts over")
    func restartEndsRise() {
        var log = DisplayDelayLog()
        Self.show(Array(repeating: 20, count: 300) + Array(repeating: 45, count: 120), from: 10, in: &log)
        #expect(log.totalRises == 1)
        log.restart(.sizeChanged, at: 18)
        #expect(log.rises.first?.endedAt == 18)
        Self.show(Array(repeating: 45, count: 600), from: 18, in: &log)
        #expect(log.totalRises == 1)
        #expect(log.reportLines(now: 30).first == "- Range since the last start, size or display change: 45.0 to 45.0 ms")
    }

    @Test("A slow state that a VSync switch brings is noted")
    func vsyncSwitchKeepsYardstick() throws {
        var log = DisplayDelayLog()
        Self.show(Array(repeating: 20, count: 300), from: 10, in: &log)
        log.restart(.vsync(on: false), at: 16)
        log.restart(.vsync(on: true), at: 17)
        Self.show(Array(repeating: 45, count: 300), from: 17.1, in: &log)
        let rise = try #require(log.rises.first)
        #expect(log.totalRises == 1)
        #expect(abs(rise.leastBefore - 0.020) < 0.0001)
        #expect(rise.notesBefore.map(\.event) == [.vsync(on: true)])
    }

    @Test("A delay that goes up and down is one rise, not many")
    func mergesReturns() throws {
        var log = DisplayDelayLog()
        for round in 0..<3 {
            Self.show(Array(repeating: 20, count: 240) + Array(repeating: 45, count: 90), from: 10 + Double(round) * 6, in: &log)
        }
        #expect(log.totalRises == 1)
        #expect(try #require(log.rises.first).returns == 2)
        #expect(log.reportLines(now: 30).contains { $0.hasSuffix("on and off (2× back)") })
    }

    @Test("Frames that need half a refresh more for good don't fill the log", arguments: [60.02, 60.1, 60.3])
    func partialRiseStaysQuiet(sourceHz: Double) {
        let log = VSyncQueueGuardTests.simulate(
            sourceHz: sourceHz, leadMs: 18, seconds: 1900, slowLeadMs: 27, slowFrom: 100, slowUntil: 2000
        ).delayLog
        #expect(log.totalRises <= 2)
    }

    @Test("Gaps in the frames are noted, frames never shown are ignored, and the lists stay short")
    func gapsAndLimits() {
        var log = DisplayDelayLog()
        log.didArrive(at: 1)
        log.didArrive(at: 1.042)
        #expect(log.notes.isEmpty)
        log.didArrive(at: 1.2)
        #expect(log.notes.first?.event.text == "no frames for 158 ms")
        log.didShow(arrival: 1.2, shownAt: 0, refresh: 1 / 60)
        #expect(log.least == .infinity)
        for round in 0..<14 {
            Self.show(
                Array(repeating: 20, count: 240) + Array(repeating: 45, count: 90) + Array(repeating: 20, count: 90),
                from: 10 + Double(round) * 200, in: &log
            )
            log.note(.rendererBusy, at: 15 + Double(round) * 200)
        }
        #expect(log.totalRises == 14)
        #expect(log.rises.count == DisplayDelayLog.maxRises)
        #expect(log.notes.count == 2)
    }
}

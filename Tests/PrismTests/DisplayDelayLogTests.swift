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
            "  - 00:00:20: up to 45.0 ms, typically 45 ms, least before 20.0 ms, for 5 s",
            "    - Before: capture started (10 s), VSync switched on (1 s)",
            "    - Just before the end: another app became active (4 s)",
            "- Latest events: 00:00:20 another app became active, 00:00:19 VSync switched on, 00:00:10 capture started"
        ])
    }

    /// What a user's report could not explain: the HDR layer came one second before the delay went up.
    private static func hdrRise(endingWith last: DisplayDelayLog.Event? = nil) -> DisplayDelayLog {
        var log = DisplayDelayLog()
        log.restart(.captureStarted, at: 10)
        log.note(.fullScreen(entered: true), at: 12)
        show(Array(repeating: 21.5, count: 5400), from: 10, in: &log)
        log.note(.hdr(on: true), at: 99)
        log.note(.instantReplay(started: true), at: 99.9)
        // One very late frame soon after; the rise still began at 100.
        show(Array(repeating: 52.5, count: 30) + [85.8] + Array(repeating: 52.5, count: 149), from: 100, in: &log)
        log.note(.recording(started: true), at: 103)
        show(Array(repeating: 52.5, count: 300), from: 103, in: &log)
        log.note(.effectsChanged, at: 108)
        show(Array(repeating: 52.5, count: 3240), from: 108, in: &log)
        if let last { log.note(last, at: 161) }
        show(Array(repeating: 24.5, count: 30), from: 162, in: &log)
        // Too late to have ended it.
        log.note(.recording(started: false), at: 162.4)
        show(Array(repeating: 24.5, count: 90), from: 162.5, in: &log)
        return log
    }

    @Test("The report tells one very late frame from a high delay, and lists HDR, recording, replay and effects")
    func explainsRise() throws {
        let utc = try #require(TimeZone(identifier: "UTC"))
        let date = Date(timeIntervalSince1970: 200)
        #expect(Self.hdrRise().reportLines(now: 200, date: date, timeZone: utc) == [
            "- Range since the last start, size or display change: 21.5 to 85.8 ms",
            "- Raised by about a refresh: 1×",
            "  - 00:01:40: up to 85.8 ms, typically 53 ms, 1 of 3781 frames above 55 ms, least before 21.5 ms, for 62 s",
            "    - Before: HDR picture on (1 s), Instant Replay started (0 s)",
            "    - During: recording started (after 3 s), effects changed (after 8 s)",
            "    - Just before the end: nothing noted",
            "- Latest events: 00:02:42 recording stopped, 00:01:48 effects changed, 00:01:39 Instant Replay started, "
                + "00:01:39 HDR picture on, 00:00:12 entered full screen, 00:00:10 capture started"
        ])
        let lines = Self.hdrRise(endingWith: .hdr(on: false)).reportLines(now: 200, date: date, timeZone: utc)
        #expect(lines.contains("    - Just before the end: HDR picture off (1 s)"))
        #expect(lines.contains("    - Before: HDR picture on (1 s), Instant Replay started (0 s)"))
    }

    /// A 60.6 fps source: the delay goes up by 21 ms and back every 1.67 s, as measured with a ShadowCast 2 in full screen.
    private static func sweep(floorMs: Double, seconds: Double, from start: Double, in log: inout DisplayDelayLog) {
        show((0..<Int(seconds * 60)).map { index in
            floorMs + ((start + Double(index) / 60) / 1.67).truncatingRemainder(dividingBy: 1) * 20 + Double(index * 7 % 11) / 10
        }, from: start, in: &log)
    }

    @Test("A rise ends although the HDR picture needs a few ms more and a fast source sweeps over the limit", arguments: [0.0, 3, 6])
    func endsDespiteSweep(extraMs: Double) throws {
        var log = DisplayDelayLog()
        log.restart(.captureStarted, at: 1)
        Self.sweep(floorMs: 19.4, seconds: 20, from: 1, in: &log)
        #expect(log.totalRises == 0)
        log.note(.hdr(on: true), at: 21)
        Self.sweep(floorMs: 42.5, seconds: 4, from: 21, in: &log)
        Self.sweep(floorMs: 19.4 + extraMs, seconds: 53, from: 25, in: &log)
        let rise = try #require(log.rises.first)
        #expect(log.totalRises == 1 && rise.returns == 0)
        let end = try #require(rise.endedAt)
        #expect(abs(rise.time - 21) < 1)
        #expect(end - rise.time > 3 && end - rise.time < 5.7)
        #expect(rise.notesBefore.map(\.event) == [.captureStarted, .hdr(on: true)])
    }

    @Test("A sweep whose lowest delay stays high, and single low frames, don't end a rise")
    func sweepStaysRaised() throws {
        var log = DisplayDelayLog()
        Self.sweep(floorMs: 19.4, seconds: 20, from: 1, in: &log)
        Self.show(Array(repeating: 45, count: 120), from: 21, in: &log)
        // The lowest seen while macOS held frames longer was 14.7 ms above the least.
        for round in 0..<6 {
            Self.sweep(floorMs: 34.1, seconds: 5, from: 23 + Double(round) * 5, in: &log)
            log.didShow(arrival: 28 + Double(round) * 5 - 0.021, shownAt: 28 + Double(round) * 5, refresh: 1 / 60)
        }
        let rise = try #require(log.rises.first)
        #expect(log.totalRises == 1 && rise.returns == 0 && rise.endedAt == nil)
    }

    @Test("Rises of 4 s are found with a fast source too, also a second one", arguments: [60.3, 60.6, 60.8], [100.0, 100.4, 100.8, 101.2, 101.6])
    func findsShortRises(sourceHz: Double, from start: Double) throws {
        var log = VSyncQueueGuardTests.simulate(
            sourceHz: sourceHz, leadMs: 18, seconds: 130, slowLeadMs: 34.5, slowFrom: start, slowUntil: start + 4
        ).delayLog
        #expect(log.totalRises == 1)
        #expect(abs(try #require(log.rises.first).time - start) < 1)

        // Up for 4 s after a switch to HDR, and again after the switch back, as measured in full screen.
        log = DisplayDelayLog()
        Self.sweep(floorMs: 19.4, seconds: 20, from: start, in: &log)
        Self.sweep(floorMs: 35.1, seconds: 4, from: start + 20, in: &log)
        Self.sweep(floorMs: 22.4, seconds: 45, from: start + 24, in: &log)
        #expect(log.totalRises == 1 && log.rises.first?.returns == 0 && log.rises.first?.endedAt != nil)
        Self.sweep(floorMs: 35.1, seconds: 4, from: start + 69, in: &log)
        #expect(log.totalRises == 1 && log.rises.first?.returns == 1)
    }

    @Test("Normal sweeps of a fast source aren't rises, also with a slightly higher floor and late frames", arguments: [0.0, 3, 6])
    func fastSweepsStayQuiet(extraMs: Double) {
        var log = DisplayDelayLog()
        Self.sweep(floorMs: 19.4, seconds: 20, from: 1, in: &log)
        for minute in 0..<30 {
            let start = 21 + Double(minute) * 60.1
            Self.sweep(floorMs: 19.4 + extraMs, seconds: 60, from: start, in: &log)
            log.didShow(arrival: start + 60 - 0.055, shownAt: start + 60, refresh: 1 / 60)
        }
        #expect(log.totalRises == 0)
    }

    @Test("A single low frame doesn't hide a rise or move its beginning")
    func singleLowFrame() throws {
        var log = DisplayDelayLog()
        Self.sweep(floorMs: 19.4, seconds: 20, from: 1, in: &log)
        Self.show([45, 45, 45, 45, 45, 21], from: 21, in: &log)
        Self.sweep(floorMs: 35.1, seconds: 4, from: 21.1, in: &log)
        #expect(log.totalRises == 1)
        #expect(try #require(log.rises.first).time < 21.05)
    }

    @Test("Many very late frames count, also in the first second and after the delay came back")
    func countsVeryLateFrames() throws {
        var log = DisplayDelayLog()
        Self.show(Array(repeating: 20, count: 240) + Array(repeating: 70, count: 120), from: 10, in: &log)
        #expect(log.rises.first?.delays.veryLateFrames == 120)
        #expect(log.rises.first?.delays.frames == 120)
        #expect(log.reportLines(now: 16).contains { $0.contains("typically 70 ms, 120 of 120 frames above 53 ms") })
        // Up again soon: the same rise, so its frames count together.
        Self.show(Array(repeating: 20, count: 120) + Array(repeating: 45, count: 600), from: 16, in: &log)
        let rise = try #require(log.rises.first)
        #expect(log.totalRises == 1 && rise.returns == 1)
        #expect(rise.delays.veryLateFrames == 120)
        #expect(abs(rise.delays.typical - 0.045) < 0.0011)
        #expect(rise.delays.highest > 0.0699)
    }

    @Test("The middle delay is right to 1 ms, whatever the delays are")
    func typicalDelay() {
        var delays = DisplayDelayLog.Delays()
        #expect(delays.typical == 0 && delays.frames == 0)
        for delay in [0.030, 0.0312, 0.0517, 0.090, 5e300] { delays.add(delay, isVeryLate: delay > 0.06) }
        #expect(abs(delays.typical - 0.0517) <= 0.001)
        #expect(delays.frames == 5 && delays.veryLateFrames == 2)
        #expect(delays.highest == 5e300)
    }

    @Test("Old events aren't listed as causes, and the list of the latest events stays short")
    func leavesOutOldEvents() {
        var log = DisplayDelayLog()
        log.restart(.captureStarted, at: 10)
        Self.show(Array(repeating: 20, count: 6000) + Array(repeating: 45, count: 120), from: 10, in: &log)
        for (index, event) in [
            DisplayDelayLog.Event.vsync(on: true), .displayChanged, .sizeChanged, .fullScreen(entered: true), .appActive(true),
            .windowVisible(true), .rendererBusy, .hdr(on: true), .effectsChanged, .recording(started: true)
        ].enumerated() {
            log.note(event, at: 113 + Double(index))
        }
        let lines = log.reportLines(now: 125)
        #expect(lines.contains("    - Before: nothing noted"))
        #expect(lines.last?.components(separatedBy: ", ").filter { $0.contains(":") }.count == 8)
        #expect(lines.last?.contains("display") == false)
    }

    @Test("HDR, recording, Instant Replay and changes of effects in use reach the log")
    @MainActor
    func appNotesEvents() throws {
        let engine = CaptureEngine()
        let renderer = try #require(engine.renderer)
        func events() -> [DisplayDelayLog.Event] {
            renderer.presentStateLock.withLock { st in
                defer { st.delayLog = DisplayDelayLog() }
                return st.delayLog.notes.map(\.event)
            }
        }
        _ = events()

        engine.isRecording = true
        engine.isRecording = true
        #expect(events() == [.recording(started: true)])
        engine.isRecording = false
        #expect(events() == [.recording(started: false)])
        engine.isReplayBufferActive = false
        #expect(events().isEmpty)
        engine.isReplayBufferActive = true
        #expect(events() == [.instantReplay(started: true)])
        // A restart.
        engine.isReplayBufferActive = true
        #expect(events() == [.instantReplay(started: true)])
        engine.isReplayBufferActive = false
        #expect(events() == [.instantReplay(started: false)])

        let view = MetalCaptureNSView()
        view.renderer = renderer
        let layer = try #require(view.metalLayer)
        var display = DisplaySettings()
        display.colorSpaceMode = .hlg
        MetalVideoView(renderer: renderer, display: display).configureColorLayer(layer, in: view)
        #expect(events() == [.hdr(on: true)])
        MetalVideoView(renderer: renderer, display: display).configureColorLayer(layer, in: view)
        #expect(events().isEmpty)
        display.colorSpaceMode = .auto
        MetalVideoView(renderer: renderer, display: display).configureColorLayer(layer, in: view)
        #expect(events() == [.hdr(on: false)])

        renderer.apply(display, edrHeadroom: 1)
        display.overscanX = 0.05
        display.effects.scanlineIntensity = 0.2
        renderer.apply(display, edrHeadroom: 1)
        #expect(events().isEmpty)
        display.effects.crtScanlinesEnabled = true
        renderer.apply(display, edrHeadroom: 1)
        #expect(events() == [.effectsChanged])
        renderer.apply(display, edrHeadroom: 1)
        #expect(events().isEmpty)
        for step in 1...50 {
            display.effects.scanlineIntensity = 0.2 + Float(step) / 100
            renderer.apply(display, edrHeadroom: 1)
        }
        #expect(events() == [.effectsChanged])
        display.effects.crtScanlinesEnabled = false
        renderer.setEffectSettings(display.effects)
        #expect(events() == [.effectsChanged])
    }

    @Test("Each effect's own settings count as a change while it is on, and only then", arguments: EffectKind.allCases)
    func effectChanges(kind: EffectKind) {
        var changed = EffectSettings()
        changed.scanlineIntensity = 0.1; changed.phosphorIntensity = 0.1; changed.lcdGridIntensity = 0.1
        changed.monochromeIntensity = 0.1; changed.vividIntensity = 0.1; changed.pictureGamma = 1.2
        changed.rotationQuarterTurns = 1; changed.ghostingIntensity = 0.1; changed.customCubeIntensity = 0.1
        changed.customMetalIntensity = 0.1
        #expect(!changed.changesPicture(from: EffectSettings()))
        var before = EffectSettings()
        before.setEnabled(kind, true)
        #expect(before.changesPicture(from: EffectSettings()))
        changed.setEnabled(kind, true)
        #expect(changed.changesPicture(from: before))
        before = changed
        changed.customCubeLUTBookmark = Data([1])
        #expect(!changed.changesPicture(from: before))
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
        #expect(log.reportLines(now: 18).contains("    - Just before the end: picture size changed (0 s)"))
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

import CoreGraphics
import CoreVideo
import os
import SwiftUI
import Testing
@testable import Prism

extension PrismTests {
    @Test("Home fits every window size: nothing is cut off and the picture stays 16:9")
    func homeLayoutFits() {
        for hasBanner in [false, true] {
            for size in [(640, 360), (700, 600), (890, 720), (900, 500), (1280, 540), (1280, 720), (1920, 1080), (3840, 1600)] {
                let window = CGSize(width: size.0, height: size.1)
                let layout = HomeLayout(window: window, hasBanner: hasBanner)
                #expect(layout.width <= window.width - 40)
                let banner = hasBanner ? HomeLayout.bannerHeight + layout.spacing : 0
                let height = layout.headerHeight + layout.spacing + banner + layout.cardHeight
                #expect(height <= window.height - HomeLayout.edge * 2 + 1, "\(size) banner \(hasBanner)")
                #expect(abs(layout.pictureSize.width / layout.pictureSize.height - 16 / 9) < 0.02)
                #expect((272...400).contains(layout.listWidth))
                #expect(layout.pictureSize.width >= 220)
            }
        }
        #expect(HomeLayout(window: CGSize(width: 899, height: 720)).isSmall)
        #expect(!HomeLayout(window: CGSize(width: 900, height: 500)).isSmall)
    }

    @Test("Typed effect values are read, limited to the slider's range, and ignored if they aren't numbers")
    func effectValueFormat() {
        #expect(EffectValueFormat.percent.text(0.7) == "70")
        #expect(EffectValueFormat.percent.text(-0.125) == "-13" || EffectValueFormat.percent.text(-0.125) == "-12")
        #expect(EffectValueFormat.decimal.text(1) == "1.00")
        #expect(EffectValueFormat.percent.value(from: " 35 % ", in: 0...1) == 0.35)
        #expect(EffectValueFormat.percent.value(from: "250", in: 0...1) == 1)
        #expect(EffectValueFormat.percent.value(from: "-80", in: -0.5...0.5) == -0.5)
        #expect(EffectValueFormat.decimal.value(from: "1,25", in: 0.6...1.6) == 1.25)
        for text in ["", "abc", "nan", "inf", "1.2.3"] {
            #expect(EffectValueFormat.decimal.value(from: text, in: 0.6...1.6) == nil)
        }
    }

    @Test("Removing effects keeps their settings and files")
    func removedEffectsKeepSettings() {
        var effects = EffectSettings()
        effects.customCubeEnabled = true
        effects.customCubeLUTPath = "Look.cube"
        effects.customCubeIntensity = 0.4
        effects.clearAll()
        #expect(!effects.hasAnyEffect)
        #expect(effects.customCubeLUTPath == "Look.cube")
        effects.setEnabled(.customCubeLUT, true)
        #expect(effects.customCubeIntensity == 0.4)
    }

    @Test("Show Original leaves the filters out of the preview only, and keeps Rotate & Flip")
    func showOriginalIsPreviewOnly() throws {
        let renderer = try #require(MetalRenderer())
        var effects = EffectSettings()
        effects.transformEnabled = true
        effects.rotationQuarterTurns = 1
        #expect(!effects.hasAnyFilter)
        for kind in EffectKind.allCases { effects.setEnabled(kind, true) }
        #expect(effects.hasAnyFilter)
        renderer.setEffectSettings(effects)
        #expect(renderer.previewFrameConfig().display.effects == effects)

        renderer.setShowsOriginal(true)
        let shown = renderer.previewFrameConfig().display.effects
        #expect(shown.activeKinds == [.transform])
        #expect(shown.rotationQuarterTurns == 1)
        #expect(shown.totalAddedFrames == 0)
        // Recordings, replays and screenshots read this one.
        #expect(renderer.captureFrameConfig().display.effects == effects)

        renderer.setShowsOriginal(false)
        #expect(renderer.previewFrameConfig().display.effects == effects)
    }

    @Test("Every effect has a picture, also without a frame from the game")
    func effectPictures() throws {
        func bytes(_ image: CGImage) -> Data? { image.dataProvider?.data as Data? }
        let context = try #require(CGContext(
            data: nil, width: 640, height: 480, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let black = try #require(context.makeImage())
        for y in 0..<48 {
            for x in 0..<64 {
                context.setFillColor(CGColor(red: CGFloat(x) / 64, green: CGFloat(y) / 48, blue: 0.4, alpha: 1))
                context.fill(CGRect(x: x * 10, y: y * 10, width: 10, height: 10))
            }
        }
        let game = try #require(context.makeImage())

        let fallback = EffectPictures(frame: nil), dark = EffectPictures(frame: black), real = EffectPictures(frame: game)
        let plain = try #require(real[.customMetalShader].flatMap(bytes))
        for kind in EffectKind.allCases {
            let picture = try #require(real[kind])
            #expect(picture.width == EffectPictures.width && picture.height == EffectPictures.height)
            let data = try #require(bytes(picture))
            if kind != .customMetalShader { #expect(data != plain, "\(kind) looks like the original") }
            // A black frame would hide the effects, so the drawn picture is used.
            #expect(dark[kind].flatMap(bytes) == fallback[kind].flatMap(bytes))
            #expect(data != fallback[kind].flatMap(bytes))
        }
    }

    @Test("The badge changes once a minute, because each change on the screen can hold back a game frame")
    @MainActor
    func badgeChangesOnceAMinute() {
        let engine = CaptureEngine()
        let changes = OSAllocatedUnfairLock(initialState: 0)
        var seen = -1
        for tick in 0...3000 {
            if changes.withLock({ $0 }) != seen {
                seen = changes.withLock { $0 }
                withObservationTracking { _ = engine.recordingMinutes } onChange: { changes.withLock { $0 += 1 } }
            }
            engine.recordingDuration = Double(tick) / 10
        }
        #expect(engine.recordingMinutes == 5)
        #expect(changes.withLock { $0 } == 5)
        #expect([0, 1, 59, 60, 135].map(RecordingTime.text) == ["<1 min", "1 min", "59 min", "1 h 0 min", "2 h 15 min"])
    }

    @Test("The HUD's numbers change together once a second, however often new ones arrive")
    @MainActor
    func hudUpdatesOnceASecond() {
        #expect(HUDAlerts.checkInterval * Double(HUDSampler.checksPerUpdate) == 1)
        let engine = CaptureEngine()
        var sampler = HUDSampler()
        var shown: [HUDReadings] = []
        for check in 1...20 {
            engine.stats.fps = Double(check)
            engine.recordingDroppedFrames = check
            if let update = sampler.check(engine) { shown.append(update) }
        }
        #expect(shown.map(\.stats.fps) == stride(from: 2.0, through: 20, by: 2).map { $0 })
        #expect(shown.map(\.recordingDropped) == Array(stride(from: 2, through: 20, by: 2)))
    }

    @Test("A lasting problem still turns red after 5 seconds")
    @MainActor
    func hudTurnsRedOnTime() {
        let engine = CaptureEngine()
        engine.stats.fps = 60
        engine.stats.targetFPS = 60
        engine.stats.frameIntervalMs = 16.7
        engine.stats.deliveryLatencyMs = 200
        var sampler = HUDSampler()
        let red = (1...12).compactMap { _ in sampler.check(engine)?.red.contains(.picture) }
        #expect(red == [false, false, false, false, true, true])
    }

    @Test("The control bar shows the recording time in seconds")
    @MainActor
    func recordingTimeText() {
        #expect(RecordingDurationLabel.text(for: 0) == "00:00")
        #expect(RecordingDurationLabel.text(for: 761.9) == "12:41")
        #expect(RecordingDurationLabel.text(for: 6000) == "100:00")
        #expect(RecordingDurationLabel.text(for: -1) == "00:00")
    }

    @Test("Debug HUD lists only the counters that happened")
    func hudCounters() {
        #expect(HUDCounter.skippedFrames(LatencySnapshot()).isEmpty)
        #expect(HUDCounter.soundProblems(.init()).isEmpty)

        var stats = LatencySnapshot()
        stats.renderSkippedFrames = 3
        #expect(HUDCounter.skippedFrames(stats).map(\.title) == ["Render Skips"])

        let sound = HUDCounter.soundProblems(.init(underruns: 2, driftDrops: 7))
        #expect(sound.map(\.title) == ["Underruns", "Drift Trims"])
        #expect(sound.map(\.value) == ["2", "7"])
    }

    @Test("HUD numbers turn red only after 5 seconds of a really bad state and recover by themselves")
    func hudAlertsNeedLastingProblems() {
        var good = LatencySnapshot()
        good.targetFPS = 60
        good.fps = 60
        good.deliveryLatencyMs = 18
        good.screenLatencyMs = 41 // normal with VSync on
        var bad = good
        bad.fps = 40
        bad.frameIntervalMs = 25
        bad.maxIntervalMs = 50 // frames get lost on the way
        bad.screenLatencyMs = 90

        var alerts = HUDAlerts()
        func run(_ s: LatencySnapshot, checks: Int, dropped: Int = 5, recordingDropped: Int = 0) {
            var s = s
            s.droppedFrames = dropped
            for _ in 0..<checks {
                alerts.check(stats: s, soundDelayMs: 21, soundBreaks: 0, recordingDropped: recordingDropped)
            }
        }
        run(good, checks: 40)
        #expect(alerts.red.isEmpty)
        run(bad, checks: 9) // 4.5 s
        #expect(alerts.red.isEmpty)
        run(bad, checks: 1)
        #expect(alerts.red == [.frameRate, .picture])
        run(good, checks: 5)
        #expect(alerts.red.isEmpty)

        // One burst of drops stays normal; drops that keep coming turn red.
        run(good, checks: 20, dropped: 9)
        #expect(alerts.red.isEmpty)
        for total in 10..<30 {
            run(good, checks: 1, dropped: total)
        }
        #expect(alerts.red == [.dropped])

        // Back at zero it is normal at once, and recording drops never color the main number.
        run(good, checks: 1, dropped: 0)
        #expect(alerts.red.isEmpty)
        for total in 1..<20 {
            run(good, checks: 1, dropped: 0, recordingDropped: total)
        }
        #expect(alerts.red == [.recordingDropped])

        // A healthy 60 fps source in a 120 fps format is not a problem; no frames at all is one.
        var half = LatencySnapshot()
        half.targetFPS = 120
        half.fps = 60
        half.frameIntervalMs = 16.7
        half.maxIntervalMs = 17.5
        run(half, checks: 40, dropped: 0)
        #expect(alerts.red.isEmpty)
        half.fps = 0
        half.frameIntervalMs = 0
        run(half, checks: 10, dropped: 0)
        #expect(alerts.red == [.frameRate])
        run(good, checks: 10, dropped: 0)

        // One lost frame now and then (every 2.5 s) isn't really bad.
        for check in 0..<120 {
            run(good, checks: 1, dropped: 1 + check / 5)
        }
        #expect(alerts.red.isEmpty)

        var sound = HUDAlerts()
        for total in 0..<20 {
            sound.check(stats: good, soundDelayMs: 21, soundBreaks: UInt64(total), recordingDropped: 0)
        }
        #expect(sound.red == [.sound])
    }
}

import CoreAudio
import CoreMedia
import CoreVideo
import Foundation
import Testing
@testable import Prism

extension PrismTests {
    @Test("LatencyTracker records frames, drops, and resets cleanly")
    func latencyTrackerMetrics() {
        let tracker = LatencyTracker()
        let now = CMClockGetTime(CMClockGetHostTimeClock())

        tracker.recordFrame(
            presentationTime: now,
            renderDurationSeconds: 0.0008,
            width: 1920,
            height: 1080,
            pixelFormat: kCVPixelFormatType_422YpCbCr8
        )
        tracker.recordDroppedFrame()

        let snap = tracker.snapshot()
        #expect(snap.totalFrames == 1)
        #expect(snap.droppedFrames == 1)
        #expect(snap.activeResolution == "1920×1080")
        #expect(snap.activePixelFormat == "2vuy")
        #expect(snap.renderTimeMs > 0)

        tracker.reset()
        let cleared = tracker.snapshot()
        #expect(cleared.totalFrames == 0)
        #expect(cleared.droppedFrames == 0)
        #expect(cleared.activeResolution == "—")
        #expect(cleared.vsyncSkipPercent == 0)

        let paced = LatencySnapshot(vsyncSkippedFrames: 100, totalFrames: 10_000)
        #expect(abs(paced.vsyncSkipPercent - 1.0) < 0.001)
    }

    @MainActor
    @Test("CaptureProfileStore persists, sorts connected devices first, and deletes profiles")
    func captureProfileStorePersistence() {
        let suiteName = "com.prism.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = CaptureProfileStore(defaults: defaults)
        let offline = SavedCaptureProfile(
            name: "PS2 Retro",
            deviceID: "dev-offline",
            deviceName: "AV Grabber",
            formatID: "fmt-480i",
            formatSummary: "720×480 • 60 fps • 2vuy",
            audioDeviceID: nil,
            volume: 1.0,
            scalingMode: .fit,
            aspectRatioOverride: .ratio4x3,
            deinterlaceMode: .bob,
            scalingFilter: .pixel,
            colorRangeOverride: .limited,
            vsyncEnabled: false
        )
        let online = SavedCaptureProfile(
            name: "Switch 1080p60",
            deviceID: "dev-online",
            deviceName: "ShadowCast 2",
            formatID: "fmt-1080p60",
            formatSummary: "1920×1080 • 60 fps • 2vuy",
            audioDeviceID: "aud-online",
            volume: 1.25,
            scalingMode: .fill,
            aspectRatioOverride: .ratio16x9,
            deinterlaceMode: .off,
            scalingFilter: .bicubic,
            colorRangeOverride: .full,
            vsyncEnabled: true
        )

        store.save(offline)
        store.save(online)

        let reloaded = CaptureProfileStore(defaults: defaults)
        #expect(reloaded.profiles.count == 2)

        let sorted = reloaded.filteredProfiles(connectedDeviceIDs: ["dev-online"])
        #expect(sorted.first?.id == online.id)
        #expect(sorted.last?.id == offline.id)

        reloaded.delete(id: offline.id)
        #expect(reloaded.profiles.count == 1)
        #expect(reloaded.profiles.first?.id == online.id)
    }

    @Test("CubeLUTParser parses valid 3D LUTs and EffectPreset reports latency accurately")
    func cubeLUTAndEffectPresets() throws {
        let cubeText = """
        # Sample 2x2x2 identity LUT
        TITLE "Test LUT"
        LUT_3D_SIZE 2
        0.0 0.0 0.0
        1.0 0.0 0.0
        0.0 1.0 0.0
        1.0 1.0 0.0
        0.0 0.0 1.0
        1.0 0.0 1.0
        0.0 1.0 1.0
        1.0 1.0 1.0
        """
        let parsed = try CubeLUTParser.parse(string: cubeText)
        #expect(parsed.size == 2)
        #expect(parsed.rgba16FloatData.count == 8 * 4)

        #expect(!EffectKind.crtScanlines.hasAddedLatency)
        #expect(EffectKind.crtScanlines.frameLatencyDescription == "Frame Latency: 0 frames")
        #expect(EffectKind.customCubeLUT.frameLatencyDescription == "Frame Latency: 0 frames")
        #expect(EffectKind.lcdGhosting.hasAddedLatency)
        #expect(EffectKind.lcdGhosting.frameLatencyDescription == "Frame Latency: +1 frame")

        var effects = EffectSettings()
        #expect(effects.frameLatencyDescription == "Frame Latency: 0 frames")
        effects.crtScanlinesEnabled = true
        effects.crtPhosphorEnabled = true
        #expect(effects.activeKinds.count == 2)
        #expect(effects.totalAddedFrames == 0)
        effects.lcdGhostingEnabled = true
        #expect(effects.frameLatencyDescription == "Frame Latency: +1 frame")
        effects.clearAll()
        #expect(!effects.hasAnyEffect)
    }

    @Test("CaptureProfileStore keeps readable presets and preserves unreadable ones across saves")
    @MainActor
    func captureProfileStoreToleratesUnreadableEntries() throws {
        let suiteName = "com.prism.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let goodID = UUID()
        let futureID = UUID()
        let stored: [[String: Any]] = [
            ["id": goodID.uuidString, "name": "Good", "deviceID": "dev-a", "deviceName": "Card A",
             "formatSummary": "1080p60", "volume": 1.0, "scalingMode": "Fit", "aspectRatioOverride": "Auto",
             "deinterlaceMode": 0, "scalingFilter": 0, "colorRangeOverride": 0, "vsyncEnabled": false,
             "createdAt": 0],
            // A newer app's value for one setting must only reset that setting.
            ["id": futureID.uuidString, "name": "Future", "deviceID": "dev-b", "deviceName": "Card B",
             "scalingMode": "SomeFutureMode"],
            // Missing identity fields: unreadable, but must survive a save.
            ["name": "Broken"]
        ]
        defaults.set(try JSONSerialization.data(withJSONObject: stored), forKey: "prism.savedCaptureProfiles")

        let store = CaptureProfileStore(defaults: defaults)
        #expect(store.profiles.map(\.id) == [goodID, futureID])
        #expect(store.profiles.last?.display.scalingMode == .fit)

        store.rename(id: goodID, to: "Renamed")
        let raw = try #require(defaults.data(forKey: "prism.savedCaptureProfiles"))
        let reloaded = try #require(try JSONSerialization.jsonObject(with: raw) as? [[String: Any]])
        #expect(reloaded.count == 3)
        #expect(reloaded.contains { ($0["name"] as? String) == "Broken" })
        #expect(CaptureProfileStore(defaults: defaults).profiles.first?.name == "Renamed")
    }

    @Test("DisplaySettings keeps the flat JSON layout of existing preferences and presets")
    func displaySettingsFlatJSONCompatibility() throws {
        // Preferences as saved by versions before DisplaySettings existed.
        let legacy = #"{"showHUD":false,"scalingMode":"Fill","aspectRatioOverride":"4:3","overscanX":0.02,"vsyncEnabled":true,"effectSettings":{"crtScanlinesEnabled":true}}"#
        let prefs = try JSONDecoder().decode(AppPreferences.self, from: Data(legacy.utf8))
        #expect(prefs.showHUD == false)
        #expect(prefs.display.scalingMode == .fill)
        #expect(prefs.display.aspectRatioOverride == .ratio4x3)
        #expect(abs(prefs.display.overscanX - 0.02) < 0.0001)
        #expect(prefs.display.vsyncEnabled)
        #expect(prefs.display.effects.crtScanlinesEnabled)

        // Encoding writes the same top-level keys back (no nested "display" object).
        let encoded = try JSONEncoder().encode(prefs)
        let object = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(object["display"] == nil)
        #expect(object["scalingMode"] as? String == "Fill")
        #expect(object["effectSettings"] != nil)
        #expect(try JSONDecoder().decode(AppPreferences.self, from: encoded) == prefs)
    }

    @Test("Presets pick the right card when two identical capture cards are connected")
    @MainActor
    func presetMatchingDisambiguatesIdenticalCards() {
        func card(_ id: String) -> VideoDeviceOption {
            VideoDeviceOption(id: id, localizedName: "Cam Link 4K", manufacturer: "Elgato",
                              isExternal: true, usbLink: nil, formats: [])
        }
        // Saved on port 0x14210000; that card has since moved to the neighbouring port 0x14220000.
        let nearby = card("0x142200000fd9007b")
        let otherBus = card("0x011000000fd9007b")
        let profile = SavedCaptureProfile(
            name: "Left card", deviceID: "0x142100000fd9007b", deviceName: "Cam Link 4K",
            formatID: nil, formatSummary: "1080p60", audioDeviceID: nil, volume: 1,
            scalingMode: .fit, aspectRatioOverride: .auto, deinterlaceMode: .off,
            scalingFilter: .bicubic, colorRangeOverride: .auto, vsyncEnabled: false
        )
        #expect(CaptureProfileStore.matchingDevice(for: profile, in: [otherBus, nearby])?.id == nearby.id)
        #expect(CaptureProfileStore.matchingDevice(for: profile, in: [otherBus])?.id == otherBus.id)
    }

    @Test("Presets remember whether Prism picked the format; older presets count as chosen")
    func presetFormatChoice() throws {
        let profile = SavedCaptureProfile(
            name: "Console", deviceID: "card", deviceName: "Card", formatID: "1080p60",
            isFormatAutomatic: true, formatSummary: "1080p60", audioDeviceID: nil, volume: 1,
            display: DisplaySettings()
        )
        let data = try JSONEncoder().encode(profile)
        #expect(try JSONDecoder().decode(SavedCaptureProfile.self, from: data).isFormatAutomatic)

        var older = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        older["isFormatAutomatic"] = nil
        let olderData = try JSONSerialization.data(withJSONObject: older)
        let decoded = try JSONDecoder().decode(SavedCaptureProfile.self, from: olderData)
        #expect(!decoded.isFormatAutomatic)
        #expect(decoded.formatID == "1080p60")
    }

    @Test("LatencyTracker preserves smoothed GPU render time when skipped frames pass nil")
    func latencyTrackerIgnoresNilRenderDuration() {
        let tracker = LatencyTracker()
        tracker.setTargetFPS(60)

        tracker.recordFrame(
            presentationTime: CMTime(value: 1, timescale: 60),
            renderDurationSeconds: 0.002,
            width: 1920,
            height: 1080,
            pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        )
        let initialRenderMs = tracker.snapshot().renderTimeMs
        #expect(abs(initialRenderMs - 2.0) < 0.01)

        // Skipped frames (nil render duration) must not pull renderTimeMs toward zero
        for i in 2...10 {
            tracker.recordFrame(
                presentationTime: CMTime(value: CMTimeValue(i), timescale: 60),
                renderDurationSeconds: nil,
                width: 1920,
                height: 1080,
                pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            )
        }
        #expect(abs(tracker.snapshot().renderTimeMs - 2.0) < 0.01)
    }

    @Test("AppPreferencesStore round-trips preferences and decodes empty JSON safely")
    func appPreferencesStorePersistence() throws {
        let suiteName = "com.prism.prefs.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var prefs = AppPreferences()
        prefs.showHUD = false
        prefs.alwaysOnTop = true
        prefs.startInFullScreen = true
        prefs.preventDisplaySleep = false
        prefs.autoBandwidthAdaptation = false
        prefs.volume = 1.5
        prefs.isMuted = true
        prefs.selectedOutputDeviceID = "out-dac"
        prefs.display.scalingMode = .fill
        prefs.display.aspectRatioOverride = .ratio4x3
        prefs.display.deinterlaceMode = .bob
        prefs.display.scalingFilter = .pixel
        prefs.display.colorRangeOverride = .full
        prefs.display.colorSpaceMode = .hdr10PQ
        prefs.display.compositeFilter = .strong
        prefs.display.vsyncEnabled = true
        prefs.display.effects.crtScanlinesEnabled = true
        prefs.display.effects.customCubeEnabled = true
        prefs.display.effects.customCubeLUTPath = "/tmp/test.cube"
        prefs.recordingConfig = RecordingConfig(
            codec: .hevc,
            bitrate: .custom,
            customBitrateMbps: 45,
            includeAudio: false,
            colorSpaceMode: .hdr10PQ,
            screenshotFormat: .heic,
            customDirectory: URL(fileURLWithPath: "/tmp/Captures")
        )

        AppPreferencesStore.save(prefs, to: defaults)
        let loaded = AppPreferencesStore.load(from: defaults)
        #expect(loaded == prefs)

        // Verify AVIF screenshot format round-trips cleanly
        let avifConfig = RecordingConfig(screenshotFormat: .avif)
        let avifData = try JSONEncoder().encode(avifConfig)
        let avifDecoded = try JSONDecoder().decode(RecordingConfig.self, from: avifData)
        #expect(avifDecoded.screenshotFormat == .avif)

        // Legacy / partial JSON must decode safely with defaults
        let emptyDecoded = try JSONDecoder().decode(AppPreferences.self, from: Data("{}".utf8))
        #expect(emptyDecoded == AppPreferences())
        #expect(emptyDecoded.preventDisplaySleep == true)
        #expect(emptyDecoded.startInFullScreen == false)

        let awakeOpts = CaptureEngine.activityOptions(preventDisplaySleep: true)
        #expect(awakeOpts.contains(.idleDisplaySleepDisabled))
        #expect(awakeOpts.contains(.latencyCritical))

        let sleepAllowedOpts = CaptureEngine.activityOptions(preventDisplaySleep: false)
        #expect(!sleepAllowedOpts.contains(.idleDisplaySleepDisabled))
        #expect(sleepAllowedOpts.contains(.latencyCritical))
    }

    @MainActor
    @Test("CaptureProfileStore renames profiles and persists effects & audio routing")
    func captureProfileRenameAndEffectsPersistence() {
        let suiteName = "com.prism.profile.rename.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var effects = EffectSettings()
        effects.crtScanlinesEnabled = true
        effects.crtPhosphorEnabled = true
        effects.vividEnabled = true

        let profile = SavedCaptureProfile(
            name: "Original Name",
            deviceID: "dev-1",
            deviceName: "Capture Card",
            formatID: "fmt-1",
            formatSummary: "1920×1080 • 60 fps • 2vuy",
            audioDeviceID: "aud-in",
            audioOutputDeviceID: "aud-out",
            volume: 0.75,
            isMuted: true,
            scalingMode: .fit,
            aspectRatioOverride: .ratio4x3,
            deinterlaceMode: .off,
            scalingFilter: .pixel,
            colorRangeOverride: .limited,
            effectSettings: effects,
            vsyncEnabled: false
        )

        #expect(profile.settingsTags.contains("CRT Scanlines"))
        #expect(profile.settingsTags.contains("+1 effects"))
        #expect(profile.settingsTags.contains("Muted"))

        let store = CaptureProfileStore(defaults: defaults)
        store.save(profile)
        store.rename(id: profile.id, to: "   ") // ignored
        #expect(store.profiles.first?.name == "Original Name")
        store.rename(id: profile.id, to: "  SNES Setup  ")

        let reloaded = CaptureProfileStore(defaults: defaults)
        #expect(reloaded.profiles.first?.name == "SNES Setup")
        #expect(reloaded.profiles.first?.audioOutputDeviceID == "aud-out")
        #expect(reloaded.profiles.first?.isMuted == true)
        #expect(reloaded.profiles.first?.display.effects == effects)

        // Search & Ready filter behavior
        let second = SavedCaptureProfile(
            name: "PS5 HDR Capture",
            deviceID: "dev-offline",
            deviceName: "Cam Link",
            formatID: "fmt-4k",
            formatSummary: "3840×2160 • 60 fps • yuvs",
            audioDeviceID: nil,
            volume: 1.0,
            scalingMode: .fill,
            aspectRatioOverride: .auto,
            deinterlaceMode: .off,
            scalingFilter: .bicubic,
            colorRangeOverride: .auto,
            colorSpaceMode: .hdr10PQ,
            vsyncEnabled: false
        )
        reloaded.save(second)

        #expect(reloaded.filteredProfiles(connectedDeviceIDs: ["dev-1"], searchText: "snes").count == 1)
        #expect(reloaded.filteredProfiles(connectedDeviceIDs: ["dev-1"], searchText: "hdr10").first?.id == second.id)
        #expect(reloaded.filteredProfiles(connectedDeviceIDs: ["dev-1"], connectedOnly: true).map(\.id) == [profile.id])
    }

    @Test("CubeLUTParser handles UTF-8 BOM, inline comments, and rejects corrupt data safely")
    func cubeLUTParserEdgeCases() throws {
        let bomAndComments = "\u{FEFF}# Header comment\r\nLUT_3D_SIZE 2 # size comment\r\n" +
            "0.0 0.0 0.0 # black\r\n" +
            "1.0 0.0 0.0\r\n" +
            "0.0 1.0 0.0\r\n" +
            "1.0 1.0 0.0\r\n" +
            "0.0 0.0 1.0\r\n" +
            "1.0 0.0 1.0\r\n" +
            "0.0 1.0 1.0\r\n" +
            "1.0 1.0 1.0\r\n"
        let parsed = try CubeLUTParser.parse(string: bomAndComments)
        #expect(parsed.size == 2)
        #expect(parsed.rgba16FloatData.count == 32)

        let nanLUT = "LUT_3D_SIZE 2\n0 0 0\nNaN 0 0\n0 1 0\n1 1 0\n0 0 1\n1 0 1\n0 1 1\n1 1 1\n"
        #expect(throws: CubeLUTError.self) {
            _ = try CubeLUTParser.parse(string: nanLUT)
        }

        let oversizedLUT = "LUT_3D_SIZE 256\n0 0 0\n"
        #expect(throws: CubeLUTError.self) {
            _ = try CubeLUTParser.parse(string: oversizedLUT)
        }
    }

    @MainActor
    @Test("CaptureProfileStore matches USB devices moved across ports by localizedName and format summary")
    func profilePortRelocationMatching() {
        let relocatedFormat = VideoFormatOption(
            id: "1-1920x1080-2vuy-60-raw",
            formatIndex: 1,
            width: 1920,
            height: 1080,
            mediaSubType: kCVPixelFormatType_422YpCbCr8,
            pixelFormatName: "2vuy",
            maxFPS: 60,
            minFPS: 60
        )
        let relocatedDevice = VideoDeviceOption(
            id: "0x0210000012345678",
            localizedName: "ShadowCast 2",
            manufacturer: "Genki",
            isExternal: true,
            usbLink: USBLinkInfo.from(rawSpeed: 4),
            formats: [relocatedFormat]
        )

        let profile = SavedCaptureProfile(
            name: "Switch Setup",
            deviceID: "0x0110000012345678",
            deviceName: "ShadowCast 2",
            formatID: "0-1920x1080-2vuy-60-raw",
            formatSummary: relocatedFormat.displayName,
            audioDeviceID: nil,
            volume: 1.0,
            scalingMode: .fit,
            aspectRatioOverride: .auto,
            deinterlaceMode: .off,
            scalingFilter: .bicubic,
            colorRangeOverride: .auto,
            vsyncEnabled: false
        )

        let matched = CaptureProfileStore.matchingDevice(for: profile, in: [relocatedDevice])
        #expect(matched?.id == relocatedDevice.id)
        #expect(CaptureProfileStore.matchingFormatID(for: profile, on: relocatedDevice) == relocatedFormat.id)

        let suiteName = "com.prism.reloc.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = CaptureProfileStore(defaults: defaults)
        store.save(profile)
        let ready = store.filteredProfiles(connectedDevices: [relocatedDevice], connectedOnly: true)
        #expect(ready.count == 1)
    }

    @MainActor
    @Test("LatencyTracker reports live delivered dimensions and audio matching uses word-boundary mic filtering")
    func liveDimensionsAndMicWordBoundary() {
        let tracker = LatencyTracker()
        #expect(tracker.activeDimensions() == nil)
        tracker.recordFrame(
            presentationTime: CMTime(value: 1, timescale: 60),
            renderDurationSeconds: nil,
            width: 1280,
            height: 720,
            pixelFormat: kCVPixelFormatType_422YpCbCr8_yuvs,
            hostTime: CMTime(value: 1, timescale: 60)
        )
        let dims = tracker.activeDimensions()
        #expect(dims?.width == 1280)
        #expect(dims?.height == 720)
        tracker.reset()
        #expect(tracker.activeDimensions() == nil)

        // "Dynamic" contains "mic" as a substring and must NOT be excluded as a microphone.
        let video = VideoDeviceOption(
            id: "0x1100000012345678",
            localizedName: "Dynamic HDMI Capture",
            manufacturer: "Generic",
            isExternal: true,
            usbLink: nil,
            formats: []
        )
        let dynamicAudio = AudioDeviceOption(
            id: "AppleUSBAudioEngine:Generic:Dynamic HDMI Capture:11000000:1",
            localizedName: "Dynamic HDMI Capture",
            manufacturer: "Generic"
        )
        let usbMic = AudioDeviceOption(
            id: "AppleUSBAudioEngine:Generic:Dynamic USB Mic:22000000:1",
            localizedName: "Dynamic USB Mic",
            manufacturer: "Generic"
        )
        let matched = CaptureEngine.matchAudioDevice(for: video, in: [usbMic, dynamicAudio])
        #expect(matched?.id == dynamicAudio.id)

        // Even if only the USB Mic is present, it must still be rejected.
        let rejected = CaptureEngine.matchAudioDevice(for: video, in: [usbMic])
        #expect(rejected == nil)
    }

    @MainActor
    @Test("CaptureNotice queue preserves notices across subsystems and ranks by severity")
    func structuredNoticesPreserveAcrossSubsystems() {
        let engine = CaptureEngine()
        #expect(engine.activeNotice == nil)

        engine.postNotice("Replay warning", source: .replay, severity: .warning)
        engine.postNotice("Capture failed", source: .capture, severity: .error)
        #expect(engine.notices.count == 2)
        #expect(engine.activeNotice?.source == .capture)
        #expect(engine.activeNotice?.message == "Capture failed")

        // Clearing capture notices on session start must NOT erase replay/effects notices.
        engine.clearNotices(for: .capture)
        #expect(engine.notices.count == 1)
        #expect(engine.activeNotice?.source == .replay)
        #expect(engine.activeNotice?.message == "Replay warning")

        if let top = engine.activeNotice {
            engine.dismissNotice(id: top.id)
        }
        #expect(engine.notices.isEmpty)
        #expect(engine.activeNotice == nil)
    }

    @MainActor
    @Test("CaptureProfileStore migrates legacy UserDefaults to atomic versioned JSON and resolves security bookmarks")
    func atomicProfileStoreMigrationAndBookmarks() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrismPersistenceTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Seed a legacy UserDefaults suite with a valid preset
        let suiteName = "com.prism.test.migration.\(UUID().uuidString)"
        let legacyDefaults = UserDefaults(suiteName: suiteName)!
        defer { legacyDefaults.removePersistentDomain(forName: suiteName) }

        let legacyStore = CaptureProfileStore(defaults: legacyDefaults)
        let profile = SavedCaptureProfile(
            name: "Retro CRT",
            deviceID: "0x1100000012345678",
            deviceName: "USB Capture",
            formatID: "0-720x480",
            formatSummary: "720x480 @ 60fps",
            audioDeviceID: nil,
            volume: 1.0,
            scalingMode: .integer,
            aspectRatioOverride: .ratio4x3,
            deinterlaceMode: .off,
            scalingFilter: .pixel,
            colorRangeOverride: .auto,
            vsyncEnabled: false
        )
        legacyStore.save(profile)

        // 2. Open file-backed store pointing at new JSON file + legacyDefaults -> migrates automatically
        let jsonURL = tempDir.appendingPathComponent("profiles.json")
        let migratedStore = CaptureProfileStore(storageURL: jsonURL, legacyDefaults: legacyDefaults)
        #expect(migratedStore.profiles.count == 1)
        #expect(migratedStore.profiles.first?.name == "Retro CRT")
        #expect(FileManager.default.fileExists(atPath: jsonURL.path))

        // Verify versioned JSON envelope on disk
        let diskData = try Data(contentsOf: jsonURL)
        let diskJSON = try JSONSerialization.jsonObject(with: diskData) as? [String: Any]
        #expect(diskJSON?["schemaVersion"] as? Int == CaptureProfileStore.currentSchemaVersion)

        // Reload from disk without legacyDefaults
        let reloadedStore = CaptureProfileStore(storageURL: jsonURL, legacyDefaults: nil)
        #expect(reloadedStore.profiles.count == 1)
        #expect(reloadedStore.profiles.first?.id == profile.id)

        // 3. SecurityBookmark round-trip + fallback
        let cubeURL = tempDir.appendingPathComponent("sample.cube")
        try "LUT_3D_SIZE 2\n0 0 0\n".write(to: cubeURL, atomically: true, encoding: .utf8)
        let bookmark = SecurityBookmark.create(for: cubeURL)
        #expect(bookmark != nil)
        let resolved = try SecurityBookmark.withAccessedURL(bookmark: bookmark, fallbackPath: nil) { url in
            try String(contentsOf: url, encoding: .utf8)
        }
        #expect(resolved?.value.contains("LUT_3D_SIZE 2") == true)

        let fallback = try SecurityBookmark.withAccessedURL(bookmark: nil, fallbackPath: cubeURL.path) { url in
            try String(contentsOf: url, encoding: .utf8)
        }
        #expect(fallback?.value.contains("LUT_3D_SIZE 2") == true)
    }

    @Test("Stress & edge cases: LUT Latin-1/degenerate domains, invalid custom shaders, corrupt JSON, and compensator toggle")
    @MainActor
    func stressParsersCorruptStateAndCompensatorToggle() throws {
        // 1. Latin-1 .cube file (common in Windows/Resolve LUT packs with © comment) + degenerate DOMAIN_MIN == DOMAIN_MAX
        let latin1Cube = "# Created \u{00A9} Test Pack\nLUT_3D_SIZE 2\nDOMAIN_MIN 0.5 0.5 0.5\nDOMAIN_MAX 0.5 0.5 0.5\n"
            + "0 0 0\n1 0 0\n0 1 0\n1 1 0\n0 0 1\n1 0 1\n0 1 1\n1 1 1\n"
        let latin1URL = FileManager.default.temporaryDirectory.appendingPathComponent("latin1-\(UUID().uuidString).cube")
        try latin1Cube.write(to: latin1URL, atomically: true, encoding: .isoLatin1)
        defer { try? FileManager.default.removeItem(at: latin1URL) }

        let parsedLatin1 = try CubeLUTParser.parse(url: latin1URL)
        #expect(parsedLatin1.size == 2)
        let renderer = try #require(MetalRenderer())
        try renderer.loadCubeLUT(url: latin1URL) // degenerate domain span must not produce NaN/Inf invRange

        // 2. Broken / missing-entrypoint .metal shaders throw cleanly without breaking subsequent renders
        let badMetalURL = FileManager.default.temporaryDirectory.appendingPathComponent("bad-\(UUID().uuidString).metal")
        try "this is not valid metal syntax {{{".write(to: badMetalURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: badMetalURL) }
        #expect(throws: Error.self) {
            try renderer.loadCustomMetalShader(url: badMetalURL)
        }

        let wrongEntryURL = FileManager.default.temporaryDirectory.appendingPathComponent("wrong-\(UUID().uuidString).metal")
        try "#include <metal_stdlib>\nusing namespace metal;\nfragment float4 wrongName() { return float4(1); }".write(to: wrongEntryURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: wrongEntryURL) }
        #expect(throws: Error.self) {
            try renderer.loadCustomMetalShader(url: wrongEntryURL)
        }

        // 3. Corrupt AppPreferences JSON recovers cleanly and preserves a backup key
        let suiteName = "com.prism.battle.prefs.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(Data("{{{not json at all".utf8), forKey: AppPreferencesStore.storageKey)
        let recovered = AppPreferencesStore.load(from: defaults)
        #expect(recovered == AppPreferences())

        // 4. Future/unknown enum values in AppPreferences keep all other fields intact
        let futureJSON = """
        {
          "showHUD": false,
          "autoBandwidthAdaptation": false,
          "scalingMode": "FutureWarp9000",
          "colorSpaceMode": 999,
          "replayBufferSeconds": 999
        }
        """
        defaults.set(Data(futureJSON.utf8), forKey: AppPreferencesStore.storageKey)
        let partial = AppPreferencesStore.load(from: defaults)
        #expect(partial.showHUD == false)
        #expect(partial.autoBandwidthAdaptation == false)
        #expect(partial.display.scalingMode == .fit)
        #expect(partial.display.colorSpaceMode == .auto)
        #expect(partial.replayBufferSeconds == 30)

        // 5. All-black overscan buffer & tiny buffer return nil instead of false crop
        var blackBuf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA, nil, &blackBuf) == kCVReturnSuccess)
        let black = try #require(blackBuf)
        CVPixelBufferLockBaseAddress(black, [])
        if let base = CVPixelBufferGetBaseAddress(black) {
            memset(base, 0, CVPixelBufferGetBytesPerRow(black) * 64)
        }
        CVPixelBufferUnlockBaseAddress(black, [])
        #expect(CaptureEngine.detectOverscanTrim(in: black, aspectOverride: .anamorphic16x9) == nil)

        // 6. Automatic Latency Compensator toggle cleanly updates state without crashing
        let engine = CaptureEngine()
        #expect(engine.autoBandwidthAdaptation == true)
        engine.autoBandwidthAdaptation = false
        #expect(engine.bottleneckStatusMessage == nil)
        engine.autoBandwidthAdaptation = true
        #expect(engine.autoBandwidthAdaptation == true)
    }

    @Test("Persisted JSON floats and ints are clamped and normalized on decode")
    func persistedSettingsClampOutOfRangeValues() throws {
        let json = """
        {
            "overscanX": 9.0,
            "overscanY": -2.0,
            "sharpness": 5.0,
            "volume": 9.0,
            "audioDelayMs": 999,
            "effectSettings": {
                "scanlineIntensity": 40.0,
                "pictureGamma": -1.0,
                "pictureBrightness": 5.0,
                "pictureContrast": 0.1,
                "pictureSaturation": 10.0,
                "rotationQuarterTurns": 5
            }
        }
        """.data(using: .utf8)!

        let prefs = try JSONDecoder().decode(AppPreferences.self, from: json)
        #expect(prefs.display.overscanX == 0.15)
        #expect(prefs.display.overscanY == 0.0)
        #expect(prefs.display.sharpness == 1.0)
        #expect(prefs.volume == 2.0)
        #expect(prefs.audioDelayMs == 250)
        #expect(prefs.display.effects.scanlineIntensity == 1.0)
        #expect(prefs.display.effects.pictureGamma == 0.6)
        #expect(prefs.display.effects.pictureBrightness == 0.5)
        #expect(prefs.display.effects.pictureContrast == 0.5)
        #expect(prefs.display.effects.pictureSaturation == 2.0)
        #expect(prefs.display.effects.rotationQuarterTurns == 1)
    }

    @Test("Hidden video sources persist ID+name, default empty on older JSON, and filter UI lists without touching engine devices")
    @MainActor
    func hiddenVideoSourcesPersistenceAndFiltering() throws {
        // Older JSON without hiddenVideoSources decodes safely to empty.
        let legacy = try JSONDecoder().decode(AppPreferences.self, from: Data("{}".utf8))
        #expect(legacy.hiddenVideoSources.isEmpty)

        var prefs = AppPreferences()
        prefs.hiddenVideoSources = [
            HiddenVideoSource(id: "webcam-1", name: "FaceTime HD Camera"),
            HiddenVideoSource(id: "unplugged-2", name: "Old USB Dongle")
        ]
        let roundTripped = try JSONDecoder().decode(AppPreferences.self, from: try JSONEncoder().encode(prefs))
        #expect(roundTripped.hiddenVideoSources == prefs.hiddenVideoSources)

        let model = SettingsModel(preferences: roundTripped)
        let connected = [
            VideoDeviceOption(id: "webcam-1", localizedName: "FaceTime HD Camera", manufacturer: "Apple", isExternal: false, usbLink: nil, formats: []),
            VideoDeviceOption(id: "elgato-1", localizedName: "Cam Link 4K", manufacturer: "Elgato", isExternal: true, usbLink: nil, formats: [])
        ]
        let visible = model.visibleVideoDevices(from: connected)
        #expect(visible.map(\.id) == ["elgato-1"])
        #expect(VideoDeviceOption.preferredDefault(from: visible)?.id == "elgato-1")

        // Unhiding removes from hidden list; unplugged hidden source remains stored until explicitly shown.
        model.setVideoSourceHidden(false, id: "webcam-1", name: "FaceTime HD Camera")
        #expect(model.visibleVideoDevices(from: connected).map(\.id) == ["webcam-1", "elgato-1"])
        #expect(model.hiddenVideoSources == [HiddenVideoSource(id: "unplugged-2", name: "Old USB Dongle")])
    }

    @Test("Start in full screen applies only to captures the user starts, and survives the settings model")
    @MainActor
    func startInFullScreenPolicy() {
        func enters(_ enabled: Bool, was: Bool, now: Bool, reconnect: Bool = false, full: Bool = false) -> Bool {
            WindowChromeAccessor.shouldEnterFullScreen(
                enabled: enabled, wasCapturing: was, isCapturing: now, isReconnect: reconnect, isFullScreen: full
            )
        }
        #expect(enters(true, was: false, now: true))
        #expect(!enters(false, was: false, now: true))
        #expect(!enters(true, was: true, now: true))
        #expect(!enters(true, was: true, now: false))
        #expect(!enters(true, was: false, now: true, reconnect: true))
        #expect(!enters(true, was: false, now: true, full: true))

        var prefs = AppPreferences()
        prefs.startInFullScreen = true
        let model = SettingsModel(preferences: prefs)
        #expect(model.startInFullScreen)
        #expect(model.preferences(with: CaptureEngine()).startInFullScreen)
    }

    @Test("CaptureProfileStore preserves newer schemaVersion files read-only instead of downgrading to v1")
    @MainActor
    func profileStoreDoesNotDowngradeNewerSchemaVersion() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-schema-v2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("profiles.json")
        let futureJSON = """
        {
          "schemaVersion": 2,
          "profiles": []
        }
        """
        try futureJSON.write(to: fileURL, atomically: true, encoding: .utf8)

        let store = CaptureProfileStore(storageURL: fileURL)
        var reportedMessage: String?
        store.onPersistenceError = { reportedMessage = $0 }
        store.save(SavedCaptureProfile(
            name: "Should Not Overwrite",
            deviceID: "dev",
            deviceName: "Dev",
            formatID: nil,
            formatSummary: "Default",
            audioDeviceID: nil,
            volume: 1.0,
            display: DisplaySettings()
        ))

        let onDisk = try String(contentsOf: fileURL, encoding: .utf8)
        #expect(onDisk.contains("\"schemaVersion\": 2"))
        #expect(reportedMessage != nil)
    }

    @Test("LatencyTracker computes unbiased FPS from smoothed interval and drops to 0 when frames stop")
    func latencyTrackerJitterUnbiasedAndStaleZeroing() {
        let tracker = LatencyTracker()
        // Alternating 10 ms and 30 ms intervals -> true average rate is 50 fps (20 ms average interval),
        // whereas averaging 1/dt would inflate it to 66.7 fps.
        var t = 10.0
        for i in 0..<80 {
            let dt = (i % 2 == 0) ? 0.010 : 0.030
            t += dt
            tracker.recordFrame(
                presentationTime: CMTime(seconds: t, preferredTimescale: 1000),
                renderDurationSeconds: nil,
                width: 1920,
                height: 1080,
                pixelFormat: kCVPixelFormatType_32BGRA,
                hostTime: CMTime(seconds: t, preferredTimescale: 1000)
            )
        }
        let liveSnap = tracker.snapshot()
        #expect(abs(liveSnap.fps - 50.0) < 3.0, "Expected unbiased ~50 fps under jitter, got \(liveSnap.fps)")

        // Two seconds later with no new frames -> FPS drops to 0.
        let staleSnap = tracker.snapshot(nowUptimeNs: DispatchTime.now().uptimeNanoseconds + 2_000_000_000)
        #expect(staleSnap.fps == 0)
    }

    @Test("postNotice preserves unread higher-severity notices from the same subsystem")
    @MainActor
    func postNoticeDoesNotEraseUnreadErrorWithInfo() {
        let engine = CaptureEngine()
        engine.postNotice("Disk write failed.", source: .recording, severity: .error)
        engine.postNotice("Restarted recording.", source: .recording, severity: .info)

        #expect(engine.notices.contains { $0.severity == .error && $0.message == "Disk write failed." })
        #expect(engine.activeNotice?.severity == .error)
    }

    @Test("RecordingConfig rejects non-file URLs in customDirectory on assignment and decode")
    func recordingConfigRejectsNonFileURLs() throws {
        var config = RecordingConfig(customDirectory: URL(string: "https://example.com/captures"))
        #expect(config.customDirectory == nil)
        #expect(config.effectiveDirectory == RecordingManager.defaultCaptureDirectory)

        config.customDirectory = URL(string: "https://example.com/other")
        #expect(config.customDirectory == nil)

        let json = Data(#"{"customDirectory":"https://example.com/remote"}"#.utf8)
        let decoded = try JSONDecoder().decode(RecordingConfig.self, from: json)
        #expect(decoded.customDirectory == nil)
        #expect(decoded.effectiveDirectory == RecordingManager.defaultCaptureDirectory)
    }

    @Test("Preferences saved with the removed display-link option still load and drop its key")
    func removedDisplayLinkKeyIsIgnored() throws {
        let saved = try JSONDecoder().decode(
            AppPreferences.self,
            from: Data(#"{"useMetalDisplayLink":true,"vsyncEnabled":true,"sharpness":0.5}"#.utf8)
        )
        #expect(saved.display.vsyncEnabled)
        #expect(saved.display.sharpness == 0.5)

        let encoded = try JSONEncoder().encode(saved)
        let dict = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(dict["useMetalDisplayLink"] == nil)
        #expect(dict["vsyncEnabled"] as? Bool == true)
    }
}

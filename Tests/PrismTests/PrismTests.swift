import AppKit
import AVFoundation
import CoreAudio
import CoreMedia
import CoreVideo
import Testing
import UniformTypeIdentifiers
@testable import Prism

@Suite("Prism Capture Core Tests", .timeLimit(.minutes(1)))
struct PrismTests {
    @Test("FourCC formatting and native pixel format preference")
    func pixelFormatSelection() {
        #expect(PixelFormatClassifier.fourCCString(kCVPixelFormatType_422YpCbCr8) == "2vuy")
        #expect(PixelFormatClassifier.fourCCString(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) == "420v")

        let available: [OSType] = [
            kCVPixelFormatType_32BGRA,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelFormatType_422YpCbCr8
        ]

        // Should keep native 2vuy when supported
        let pickedNative = PixelFormatClassifier.preferredPixelFormat(
            nativeSubType: kCVPixelFormatType_422YpCbCr8,
            available: available
        )
        #expect(pickedNative == kCVPixelFormatType_422YpCbCr8)

        // When native is compressed (e.g. MJPEG 'dmb1'), should pick NV12 (420v) over 2vuy
        let pickedFallback = PixelFormatClassifier.preferredPixelFormat(
            nativeSubType: 0x646D6231,
            available: available
        )
        #expect(pickedFallback == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
    }

    @Test("Lowest-latency format picker prefers 60fps uncompressed")
    @MainActor
    func formatPickerPrefersHighFPSUncompressed() {
        let formats = [
            VideoFormatOption(
                id: "4k30",
                formatIndex: 0,
                width: 3840,
                height: 2160,
                mediaSubType: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                pixelFormatName: "420v",
                maxFPS: 30,
                minFPS: 30
            ),
            VideoFormatOption(
                id: "1080p60-420v-mjpeg",
                formatIndex: 1,
                width: 1920,
                height: 1080,
                mediaSubType: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                pixelFormatName: "420v",
                maxFPS: 60,
                minFPS: 60,
                isDecompressedFromCompressed: true
            ),
            VideoFormatOption(
                id: "1080p60-2vuy",
                formatIndex: 2,
                width: 1920,
                height: 1080,
                mediaSubType: kCVPixelFormatType_422YpCbCr8,
                pixelFormatName: "2vuy",
                maxFPS: 60,
                minFPS: 60
            )
        ]

        let best = CaptureEngine.pickLowestLatencyFormat(from: formats)
        #expect(best?.id == "1080p60-2vuy")
        #expect(formats[1].displayName == "1920×1080 • 60 fps • MJPEG")
    }

    @Test("Audio device auto-matching pairs USB-C capture card audio")
    @MainActor
    func audioDeviceMatching() {
        let video = VideoDeviceOption(
            id: "cam-link-video",
            localizedName: "Elgato Cam Link 4K",
            manufacturer: "Elgato",
            isExternal: true,
            usbLink: USBLinkInfo.from(rawSpeed: 3),
            formats: []
        )
        let audioDevices = [
            AudioDeviceOption(id: "builtin-mic", localizedName: "MacBook Pro Microphone", manufacturer: "Apple"),
            AudioDeviceOption(id: "cam-link-audio", localizedName: "Cam Link 4K Audio", manufacturer: "Elgato")
        ]

        let matched = CaptureEngine.matchAudioDevice(for: video, in: audioDevices)
        #expect(matched?.id == "cam-link-audio")
    }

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
    }

    @Test("Aspect ratio override adjusts NDC scaling")
    func aspectRatioOverrideScaling() {
        let autoScale = MetalRenderer.computeAspectScale(
            videoWidth: 1280,
            videoHeight: 720,
            viewWidth: 1920,
            viewHeight: 1080,
            mode: .fit,
            aspectOverride: .auto
        )
        #expect(abs(autoScale.x - 1.0) < 0.001)
        #expect(abs(autoScale.y - 1.0) < 0.001)

        let forced4x3 = MetalRenderer.computeAspectScale(
            videoWidth: 1280,
            videoHeight: 720,
            viewWidth: 1920,
            viewHeight: 1080,
            mode: .fit,
            aspectOverride: .ratio4x3
        )
        // 4:3 inside 16:9 should letterbox horizontally (x = (4/3)/(16/9) = 0.75)
        #expect(abs(forced4x3.x - 0.75) < 0.001)
        #expect(abs(forced4x3.y - 1.0) < 0.001)
    }

    @Test("AudioRingBuffer clamps drift and reads stereo frames cleanly")
    func audioRingBufferDriftClamping() {
        let ring = AudioRingBuffer(
            capacityFrames: 2048,
            prebufferFrames: 10,
            maxBufferedFrames: 512,
            targetClampFrames: 128
        )
        let inputFrames = 600
        let interleaved = (0..<(inputFrames * 2)).map { Float($0 % 2 == 0 ? 0.5 : -0.5) }

        interleaved.withUnsafeBufferPointer { ptr in
            ring.writeInterleavedStereo(from: ptr.baseAddress!, frameCount: inputFrames)
        }

        // Since 600 > maxBufferedFrames (512), it should clamp down to 128 frames
        #expect(ring.bufferedFrames == 128)

        var left = [Float](repeating: 0, count: 64)
        var right = [Float](repeating: 0, count: 64)
        let peak = left.withUnsafeMutableBufferPointer { lPtr in
            right.withUnsafeMutableBufferPointer { rPtr in
                ring.readNonInterleaved(
                    left: lPtr.baseAddress!,
                    right: rPtr.baseAddress!,
                    frameCount: 64,
                    gain: 1.0
                )
            }
        }

        #expect(ring.bufferedFrames == 64)
        #expect(abs(peak - 0.5) < 0.001)
        #expect(abs(left[0] - 0.5) < 0.001) // Crossfaded drift clamp preserves continuous amplitude without dipping to silence
        #expect(abs(left[32] - 0.5) < 0.001)
        #expect(abs(right[32] + 0.5) < 0.001)
    }

    @Test("USBLinkInspector parses AVCaptureDevice uniqueID and speed tiers")
    func usbLinkParsingAndSpeedTiers() {
        let parsed = USBLinkInspector.parseAVCaptureUniqueID("0x14200000046d085e")
        #expect(parsed?.locationID == 0x14200000)
        #expect(parsed?.vendorID == 0x046d)
        #expect(parsed?.productID == 0x085e)
        #expect(USBLinkInspector.parseAVCaptureUniqueID("FaceTimeHD") == nil)

        let usb2 = USBLinkInfo.from(rawSpeed: 2)
        #expect(usb2.isBottleneckedFor1080p60)
        #expect(usb2.label == "USB 2.0 • 480 Mbps")

        let usb3 = USBLinkInfo.from(rawSpeed: 3)
        #expect(!usb3.isBottleneckedFor1080p60)
        #expect(usb3.label == "USB 3.0 • 5 Gbps")
    }

    @Test("RecordingManager generates valid timestamped MP4 and MOV output URLs")
    func recordingOutputURL() {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrismRecordingTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mp4 = RecordingManager.makeOutputURL(
            directory: tempDir,
            codec: .h264,
            date: Date(timeIntervalSince1970: 1_700_000_000)
        )
        #expect(mp4.pathExtension == "mp4")
        #expect(mp4.lastPathComponent.hasPrefix("Prism_"))
        #expect(FileManager.default.fileExists(atPath: tempDir.path))

        FileManager.default.createFile(atPath: mp4.path, contents: Data())
        let mp4Next = RecordingManager.makeOutputURL(
            directory: tempDir,
            codec: .h264,
            date: Date(timeIntervalSince1970: 1_700_000_000)
        )
        #expect(mp4Next != mp4)
        #expect(mp4Next.lastPathComponent.hasSuffix("-2.mp4"))

        let mov = RecordingManager.makeOutputURL(
            directory: tempDir,
            codec: .proRes422,
            date: Date(timeIntervalSince1970: 1_700_000_000)
        )
        #expect(mov.pathExtension == "mov")

        var config = RecordingConfig(codec: .hevc, bitrate: .custom, customBitrateMbps: 999)
        #expect(config.effectiveBitrateMbps == RecordingConfig.maxBitrateMbps)
        config.customBitrateMbps = 0
        #expect(config.effectiveBitrateMbps == RecordingConfig.minBitrateMbps)
        config.customBitrateMbps = 42
        #expect(config.effectiveBitsPerSecond == 42_000_000)
    }

    @Test("MetalRenderer compiles Shaders.metal and accepts quality options")
    func metalRendererCompilesShaders() {
        let renderer = MetalRenderer()
        #expect(renderer != nil)
        renderer?.setScalingFilter(.bicubic)
        renderer?.setScalingFilter(.pixel)
        renderer?.setScalingFilter(.metalFX)
        renderer?.setColorRangeOverride(.limited)
        renderer?.setColorRangeOverride(.full)
        for mode in ColorSpaceMode.allCases {
            renderer?.setColorSpaceMode(mode)
        }
        renderer?.setEDRHeadroom(2.0)
        renderer?.setCompositeFilter(.mild)
        renderer?.setCompositeFilter(.strong)
        #expect(ScalingFilter.allCases.count == 4)
        #expect(ColorRangeOverride.allCases.count == 3)
        #expect(ColorSpaceMode.allCases.count == 7)
        #expect(CompositeFilterMode.allCases.count == 3)
    }

    @MainActor
    @Test("Bottleneck adaptation respects USB link budget and steps down cleanly")
    func bandwidthBottleneckSelectionAndFallback() {
        let raw1080 = VideoFormatOption(
            id: "1080p60-yuvs",
            formatIndex: 0,
            width: 1920,
            height: 1080,
            mediaSubType: kCVPixelFormatType_422YpCbCr8_yuvs,
            pixelFormatName: "yuvs",
            maxFPS: 60,
            minFPS: 60
        )
        let mjpeg1080 = VideoFormatOption(
            id: "1080p60-420v-mjpeg",
            formatIndex: 1,
            width: 1920,
            height: 1080,
            mediaSubType: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            pixelFormatName: "420v",
            maxFPS: 60,
            minFPS: 60,
            isDecompressedFromCompressed: true
        )
        let raw720 = VideoFormatOption(
            id: "720p60-yuvs",
            formatIndex: 2,
            width: 1280,
            height: 720,
            mediaSubType: kCVPixelFormatType_422YpCbCr8_yuvs,
            pixelFormatName: "yuvs",
            maxFPS: 60,
            minFPS: 60
        )

        let formats = [raw1080, mjpeg1080, raw720]
        let usb2 = USBLinkInfo.from(rawSpeed: 2) // 480 Mbps (~320 Mbps payload ceiling)
        let usb3 = USBLinkInfo.from(rawSpeed: 4) // 10 Gbps

        // USB 3.1 chooses raw 1080p60 yuvs
        let chosenUSB3 = CaptureEngine.pickLowestLatencyFormat(from: formats, usbLink: usb3)
        #expect(chosenUSB3?.id == raw1080.id)

        // USB 2.0 avoids choking on 1.99 Gbps yuvs and selects 1080p60 MJPEG (~186 Mbps)
        let chosenUSB2 = CaptureEngine.pickLowestLatencyFormat(from: formats, usbLink: usb2)
        #expect(chosenUSB2?.id == mjpeg1080.id)

        // Failsafe manual override ignores link budget when respectLinkBudget == false
        let forced = CaptureEngine.pickLowestLatencyFormat(from: formats, usbLink: usb2, respectLinkBudget: false)
        #expect(forced?.id == raw1080.id)

        // Live runtime bottleneck fallback steps down from raw 1080p60 yuvs -> 1080p60 MJPEG
        let fallback = CaptureEngine.pickBottleneckFallbackFormat(from: formats, current: raw1080)
        #expect(fallback?.id == mjpeg1080.id)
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
        #expect(parsed.rgba8Data.count == 8 * 4)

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

    @Test("Generic compressed codec labels, bandwidth scaling, and v210 10-bit fallback")
    func genericCompressedAndTenBitDetection() {
        let mjpegFmt = VideoFormatOption(
            id: "mjpeg",
            formatIndex: 0,
            width: 1920,
            height: 1080,
            mediaSubType: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            pixelFormatName: "420v",
            maxFPS: 60,
            minFPS: 60,
            isDecompressedFromCompressed: true,
            decompressedSourceFourCC: "dmb1"
        )
        let h264Fmt = VideoFormatOption(
            id: "avc1",
            formatIndex: 1,
            width: 1920,
            height: 1080,
            mediaSubType: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            pixelFormatName: "420v",
            maxFPS: 60,
            minFPS: 60,
            isDecompressedFromCompressed: true,
            decompressedSourceFourCC: "avc1"
        )
        let hevcFmt = VideoFormatOption(
            id: "hvc1",
            formatIndex: 2,
            width: 1920,
            height: 1080,
            mediaSubType: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            pixelFormatName: "420v",
            maxFPS: 60,
            minFPS: 60,
            isDecompressedFromCompressed: true,
            decompressedSourceFourCC: "hvc1"
        )

        #expect(mjpegFmt.compressedCodecLabel == "MJPEG")
        #expect(h264Fmt.compressedCodecLabel == "H.264")
        #expect(hevcFmt.compressedCodecLabel == "HEVC")
        #expect(mjpegFmt.shortResolutionLabel == "1080p")
        #expect(mjpegFmt.codecOrPixelLabel == "MJPEG")
        #expect(mjpegFmt.displayName == "1920×1080 • 60 fps • MJPEG")
        #expect(h264Fmt.displayName == "1920×1080 • 60 fps • H.264")
        #expect(hevcFmt.displayName == "1920×1080 • 60 fps • HEVC")
        let nearWholeFPS = VideoFormatOption(
            id: "uvc60",
            formatIndex: 3,
            width: 1920,
            height: 1080,
            mediaSubType: kCVPixelFormatType_422YpCbCr8_yuvs,
            pixelFormatName: "yuvs",
            maxFPS: 60.00024,
            minFPS: 60.0
        )
        #expect(nearWholeFPS.displayName == "1920×1080 • 60 fps • yuvs")
        let ntscFPS = VideoFormatOption(
            id: "ntsc60",
            formatIndex: 4,
            width: 1920,
            height: 1080,
            mediaSubType: kCVPixelFormatType_422YpCbCr8_yuvs,
            pixelFormatName: "yuvs",
            maxFPS: 59.94,
            minFPS: 59.94
        )
        #expect(ntscFPS.displayName == "1920×1080 • 59.94 fps • yuvs")
        #expect(mjpegFmt.estimatedBandwidthMbps > h264Fmt.estimatedBandwidthMbps)
        #expect(h264Fmt.estimatedBandwidthMbps > hevcFmt.estimatedBandwidthMbps)

        // v210 10-bit format should prefer 10-bit bi-planar zero-copy output over 8-bit formats
        #expect(PixelFormatClassifier.is10BitFormat(kCVPixelFormatType_422YpCbCr10))
        let pickedTenBit = PixelFormatClassifier.preferredPixelFormat(
            nativeSubType: kCVPixelFormatType_422YpCbCr10,
            available: [
                kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
                kCVPixelFormatType_32BGRA
            ]
        )
        #expect(pickedTenBit == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange)
    }

    @Test("RecordingConfig color properties resolve HDR10, HLG, Display P3, and Auto modes")
    func recordingColorPropertiesResolution() {
        var config = RecordingConfig(codec: .hevc, colorSpaceMode: .hdr10PQ)
        #expect(config.colorSpaceMode == .hdr10PQ)

        let pqProps = RecordingManager.videoColorProperties(for: .hdr10PQ, hdrSignalDetected: false)
        #expect(pqProps[AVVideoColorPrimariesKey] as? String == AVVideoColorPrimaries_ITU_R_2020)
        #expect(pqProps[AVVideoTransferFunctionKey] as? String == AVVideoTransferFunction_SMPTE_ST_2084_PQ)
        #expect(pqProps[AVVideoYCbCrMatrixKey] as? String == AVVideoYCbCrMatrix_ITU_R_2020)

        let hlgProps = RecordingManager.videoColorProperties(for: .hlg, hdrSignalDetected: false)
        #expect(hlgProps[AVVideoTransferFunctionKey] as? String == AVVideoTransferFunction_ITU_R_2100_HLG)

        let p3Props = RecordingManager.videoColorProperties(for: .displayP3, hdrSignalDetected: false)
        #expect(p3Props[AVVideoColorPrimariesKey] as? String == AVVideoColorPrimaries_P3_D65)

        let autoHDR = RecordingManager.videoColorProperties(for: .auto, hdrSignalDetected: true)
        #expect(autoHDR[AVVideoTransferFunctionKey] as? String == AVVideoTransferFunction_SMPTE_ST_2084_PQ)

        let autoSDR = RecordingManager.videoColorProperties(for: .auto, hdrSignalDetected: false)
        #expect(autoSDR[AVVideoColorPrimariesKey] as? String == AVVideoColorPrimaries_ITU_R_709_2)
        config.colorSpaceMode = .auto
        #expect(config.colorSpaceMode == .auto)
    }

    @Test("Audio auto-matching excludes USB headsets/microphones and matches card vendor")
    @MainActor
    func audioDeviceMatchingSafety() {
        let genericCapture = VideoDeviceOption(
            id: "vid-1",
            localizedName: "UltraHD Video Grabber",
            manufacturer: "Elgato Systems",
            isExternal: true,
            usbLink: USBLinkInfo(speedTier: .superSpeed, label: "USB 3.0", isBottleneckedFor1080p60: false),
            formats: []
        )

        let usbHeadset = AudioDeviceOption(
            id: "aud-headset",
            localizedName: "USB Gaming Headset Microphone",
            manufacturer: "Logitech"
        )
        let vendorAudio = AudioDeviceOption(
            id: "aud-elgato",
            localizedName: "Digital HDMI Input",
            manufacturer: "Elgato Systems"
        )

        let matched = CaptureEngine.matchAudioDevice(for: genericCapture, in: [usbHeadset, vendorAudio])
        #expect(matched?.id == "aud-elgato")

        // When only a USB headset/mic exists, generic external video fallback must not latch onto it
        let noMatch = CaptureEngine.matchAudioDevice(for: genericCapture, in: [usbHeadset])
        #expect(noMatch == nil)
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

    @Test("HDR processed recording frames are BT.2020 PQ code values and tagged as such")
    func hdrProcessedRecordingFramesArePQ() throws {
        let renderer = try #require(MetalRenderer())
        renderer.setEffectSettings(EffectSettings())

        let attrs = [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        var srcBuf: CVPixelBuffer?
        var dstBuf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 32, 32, kCVPixelFormatType_32BGRA, attrs, &srcBuf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 32, 32, kCVPixelFormatType_64RGBAHalf, attrs, &dstBuf) == kCVReturnSuccess)
        let src = try #require(srcBuf)
        let dst = try #require(dstBuf)

        // SDR white source: should land at 203 nits, which is PQ code value ~0.5806.
        CVPixelBufferLockBaseAddress(src, [])
        let srcBase = try #require(CVPixelBufferGetBaseAddress(src)).assumingMemoryBound(to: UInt8.self)
        memset(srcBase, 255, CVPixelBufferGetBytesPerRow(src) * 32)
        CVPixelBufferUnlockBaseAddress(src, [])

        #expect(renderer.renderOffscreenPixelBuffer(source: src, destination: dst))

        CVPixelBufferLockBaseAddress(dst, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(dst, .readOnly) }
        let base = try #require(CVPixelBufferGetBaseAddress(dst))
        let row = base.advanced(by: 16 * CVPixelBufferGetBytesPerRow(dst)).assumingMemoryBound(to: Float16.self)
        let pixel = row.advanced(by: 16 * 4)
        for channel in 0..<3 {
            #expect(abs(Float(pixel[channel]) - 0.5806) < 0.01)
        }

        let transfer = CVBufferCopyAttachment(dst, kCVImageBufferTransferFunctionKey, nil)
        #expect(transfer.map { CFEqual($0, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ) } == true)
        let primaries = CVBufferCopyAttachment(dst, kCVImageBufferColorPrimariesKey, nil)
        #expect(primaries.map { CFEqual($0, kCVImageBufferColorPrimaries_ITU_R_2020) } == true)
    }

    @Test("Recording color tags follow the detected HDR transfer in Auto mode")
    func recordingTagsFollowDetectedTransfer() {
        let hlg = RecordingManager.videoColorProperties(for: .auto, hdrSignalDetected: true, detectedHDRMode: .hlg)
        #expect(hlg[AVVideoTransferFunctionKey] as? String == AVVideoTransferFunction_ITU_R_2100_HLG)
        let unknown = RecordingManager.videoColorProperties(for: .auto, hdrSignalDetected: true, detectedHDRMode: nil)
        #expect(unknown[AVVideoTransferFunctionKey] as? String == AVVideoTransferFunction_SMPTE_ST_2084_PQ)
        let sdr = RecordingManager.videoColorProperties(for: .auto, hdrSignalDetected: false, detectedHDRMode: .hlg)
        #expect(sdr[AVVideoTransferFunctionKey] as? String == AVVideoTransferFunction_ITU_R_709_2)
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

    @Test("Audio auto-matching prefers the same USB device and never a same-brand microphone")
    @MainActor
    func audioMatchingPrefersSameUSBDevice() {
        let camLink = VideoDeviceOption(
            id: "0x142000000fd9007b",
            localizedName: "Elgato Cam Link 4K",
            manufacturer: "Elgato",
            isExternal: true,
            usbLink: nil,
            formats: []
        )
        let wave = AudioDeviceOption(id: "AppleUSBAudioEngine:Elgato:Wave:3:0x21100000:1", localizedName: "Elgato Wave:3", manufacturer: "Elgato")
        let brandMic = AudioDeviceOption(id: "brand-mic", localizedName: "Elgato Microphone", manufacturer: "Elgato")
        let cardAudio = AudioDeviceOption(id: "AppleUSBAudioEngine:Elgato:Cam Link 4K:0x14200000:2", localizedName: "Cam Link 4K", manufacturer: "Elgato")

        // Same locationID wins even though the microphones are listed first.
        #expect(CaptureEngine.matchAudioDevice(for: camLink, in: [wave, brandMic, cardAudio])?.id == cardAudio.id)
        // With only microphones from the same brand, nothing is matched.
        #expect(CaptureEngine.matchAudioDevice(for: camLink, in: [wave, brandMic]) == nil)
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

    @Test("All UI SF Symbol names resolve to valid system symbols on macOS")
    func uiSFSymbolsExist() {
        let symbols = [
            "cable.connector",
            "camera",
            "arrow.clockwise",
            "rectangle.grid.1x2",
            "bolt.badge.clock.fill",
            "bolt.slash",
            "display.2",
            "arrow.counterclockwise",
            "exclamationmark.triangle.fill",
            "speaker.slash.fill",
            "speaker.wave.2.fill",
            "chevron.up.chevron.down",
            "slider.horizontal.3",
            "wand.and.stars",
            "stop.circle.fill",
            "record.circle",
            "gauge.with.dots.needle.67percent",
            "gauge.with.dots.needle.0percent",
            "pin.fill",
            "pin",
            "bolt.horizontal.circle.fill",
            "bookmark",
            "checkmark.circle.fill",
            "folder",
            "xmark.circle.fill",
            "video.badge.plus",
            "speedometer",
            "film",
            "play.fill",
            "triangle.fill",
            "sun.max",
            "moon",
            "circle.lefthalf.filled",
            "bookmark.fill",
            "trash",
            "video.slash.fill",
            "pause.circle.fill",
            "ellipsis.circle",
            "pencil",
            "doc",
            "circle",
            "display",
            "iphone",
            "sparkles.tv",
            "magnifyingglass",
            "house",
            "checkmark",
            "gearshape",
            "folder.fill",
            "crop",
            "chevron.up",
            "chevron.down",
            "viewfinder"
        ]
        for name in symbols {
            #expect(NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil, "Missing SF Symbol: \(name)")
        }

        let usbDev = VideoDeviceOption(
            id: "usb-1",
            localizedName: "ShadowCast 2",
            manufacturer: "Genki",
            isExternal: true,
            usbLink: USBLinkInfo(speedTier: .superSpeed, label: "USB 3.1 • 10 Gbps", isBottleneckedFor1080p60: false),
            formats: []
        )
        let continuityDev = VideoDeviceOption(
            id: "iphone-1",
            localizedName: "User's iPhone Camera",
            manufacturer: "Apple Inc.",
            isExternal: false,
            connectionKind: .continuityCamera,
            usbLink: nil,
            formats: []
        )
        let virtualDev = VideoDeviceOption(
            id: "obs-1",
            localizedName: "OBS Virtual Camera",
            manufacturer: "OBS",
            isExternal: true,
            usbLink: nil,
            formats: []
        )
        let builtInDev = VideoDeviceOption(
            id: "facetime-1",
            localizedName: "FaceTime HD Camera",
            manufacturer: "Apple Inc.",
            isExternal: false,
            usbLink: nil,
            formats: []
        )
        #expect(usbDev.connectionSubtitle == "USB 3.1 • 10 Gbps")
        #expect(continuityDev.connectionSubtitle == "Continuity Camera")
        #expect(virtualDev.connectionSubtitle == "Virtual Camera")
        #expect(builtInDev.connectionSubtitle == "Built-in Camera")
    }

    @Test("AppPreferencesStore round-trips preferences and decodes empty JSON safely")
    func appPreferencesStorePersistence() throws {
        let suiteName = "com.prism.prefs.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var prefs = AppPreferences()
        prefs.showHUD = false
        prefs.alwaysOnTop = true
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

        // Legacy / partial JSON must decode safely with defaults
        let emptyDecoded = try JSONDecoder().decode(AppPreferences.self, from: Data("{}".utf8))
        #expect(emptyDecoded == AppPreferences())
        #expect(emptyDecoded.preventDisplaySleep == true)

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

    @Test("Screenshot URL generator deduplicates filenames and writes valid PNG and JPEG images")
    func screenshotURLAndPNGWriting() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-shot-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        #expect(ScreenshotFormat.png.fileExtension == "png")
        #expect(ScreenshotFormat.jpeg.fileExtension == "jpg")
        #expect(ScreenshotFormat.heic.fileExtension == "heic")
        #expect(ScreenshotFormat.heic.utTypeIdentifier == UTType.heic.identifier as CFString)

        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
        let firstURL = RecordingManager.makeCaptureURL(
            directory: tempDir,
            prefix: "Prism",
            fileExtension: ScreenshotFormat.png.fileExtension,
            date: fixedDate
        )
        #expect(firstURL.pathExtension == "png")

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let pixels: [UInt8] = Array(repeating: 255, count: 8 * 8 * 4)
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        let cgImage = CGImage(
            width: 8,
            height: 8,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: 8 * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )!

        let okPNG = CaptureEngine.writeScreenshot(cgImage: cgImage, format: .png, to: firstURL)
        #expect(okPNG)
        let pngData = try Data(contentsOf: firstURL)
        #expect(Array(pngData.prefix(4)) == [0x89, 0x50, 0x4E, 0x47])

        let jpgURL = RecordingManager.makeCaptureURL(
            directory: tempDir,
            prefix: "Prism",
            fileExtension: ScreenshotFormat.jpeg.fileExtension,
            date: fixedDate
        )
        #expect(CaptureEngine.writeScreenshot(cgImage: cgImage, format: .jpeg, to: jpgURL))
        let jpgData = try Data(contentsOf: jpgURL)
        #expect(Array(jpgData.prefix(2)) == [0xFF, 0xD8])

        let secondURL = RecordingManager.makeCaptureURL(
            directory: tempDir,
            prefix: "Prism",
            fileExtension: "png",
            date: fixedDate
        )
        #expect(secondURL != firstURL)
        #expect(secondURL.lastPathComponent.contains("-2.png"))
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
        #expect(parsed.rgba8Data.count == 32)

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

    @Test("MetalRenderer aspect scaling and RecordingManager handle degenerate inputs safely")
    func degenerateInputGuards() async {
        let zeroVideo = MetalRenderer.computeAspectScale(
            videoWidth: 0,
            videoHeight: 1080,
            viewWidth: 1920,
            viewHeight: 1080,
            mode: .fit
        )
        #expect(zeroVideo == SIMD2<Float>(1, 1))

        let zeroView = MetalRenderer.computeAspectScale(
            videoWidth: 1920,
            videoHeight: 1080,
            viewWidth: 0,
            viewHeight: 0,
            mode: .fill
        )
        #expect(zeroView == SIMD2<Float>(1, 1))

        // Invalid directory (pointing to a regular file) must fail cleanly without crashing
        let fileAsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-not-a-dir-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: fileAsDir.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: fileAsDir) }

        let manager = RecordingManager()
        let config = RecordingConfig(customDirectory: fileAsDir)
        let didFail: Bool = await withCheckedContinuation { continuation in
            manager.startRecording(width: 1920, height: 1080, hasAudio: false, config: config) { result in
                if case .failure = result {
                    continuation.resume(returning: true)
                } else {
                    continuation.resume(returning: false)
                }
            }
        }
        #expect(didFail)
    }

    @Test("MetalRenderer renders upright processed snapshots respecting effects and aspect overrides")
    func processedMetalSnapshotAndOrientation() throws {
        let renderer = try #require(MetalRenderer())

        var pixelBuffer: CVPixelBuffer?
        let width = 16
        let height = 16
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary,
            &pixelBuffer
        )
        #expect(status == kCVReturnSuccess)
        let buffer = try #require(pixelBuffer)

        CVPixelBufferLockBaseAddress(buffer, [])
        let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            let row = base.advanced(by: y * bytesPerRow)
            for x in 0..<width {
                let px = x * 4
                if y < height / 2 {
                    // BGRA pure red top half
                    row[px + 0] = 0
                    row[px + 1] = 0
                    row[px + 2] = 255
                    row[px + 3] = 255
                } else {
                    // BGRA pure blue bottom half
                    row[px + 0] = 255
                    row[px + 1] = 0
                    row[px + 2] = 0
                    row[px + 3] = 255
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])

        let snapshot = try #require(renderer.renderSnapshotCGImage(pixelBuffer: buffer))
        #expect(snapshot.width == width)
        #expect(snapshot.height == height)

        // Read back RGBA8 pixels from rendered CGImage to confirm upright vertical orientation
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let ctx = try #require(CGContext(
            data: &rgba,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.draw(snapshot, in: CGRect(x: 0, y: 0, width: width, height: height))

        // Row 2 (top half) should be predominantly red; row 13 (bottom half) should be blue
        let topIdx = (2 * width + 8) * 4
        #expect(rgba[topIdx + 0] > 180)
        #expect(rgba[topIdx + 2] < 60)

        let bottomIdx = (13 * width + 8) * 4
        #expect(rgba[bottomIdx + 2] > 180)
        #expect(rgba[bottomIdx + 0] < 60)

        // Aspect override must scale snapshot output width cleanly
        renderer.setAspectRatioOverride(.ratio4x3)
        let overridden = try #require(renderer.renderSnapshotCGImage(pixelBuffer: buffer))
        #expect(overridden.height == height)
        #expect(overridden.width == 21)

        // Enabling monochrome + CRT scanlines must apply both color conversion and 2x scanline resolution
        renderer.setAspectRatioOverride(.auto)
        var fx = EffectSettings()
        fx.monochromeEnabled = true
        fx.monochromeIntensity = 1.0
        fx.monochromeTint = 0.0
        fx.crtScanlinesEnabled = true
        fx.scanlineIntensity = 1.0
        fx.scanlineWeight = 1.0
        renderer.setEffectSettings(fx)

        let fxShot = try #require(renderer.renderSnapshotCGImage(pixelBuffer: buffer))
        #expect(fxShot.width == width * 2)
        #expect(fxShot.height == height * 2)

        var fxRGBA = [UInt8](repeating: 0, count: fxShot.width * fxShot.height * 4)
        let fxCtx = try #require(CGContext(
            data: &fxRGBA,
            width: fxShot.width,
            height: fxShot.height,
            bitsPerComponent: 8,
            bytesPerRow: fxShot.width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        fxCtx.draw(fxShot, in: CGRect(x: 0, y: 0, width: fxShot.width, height: fxShot.height))

        // Top region originally pure red -> monochrome must equalize R/G/B and scanlines must alternate rows
        let row0Idx = (2 * fxShot.width + 8) * 4
        let row1Idx = (3 * fxShot.width + 8) * 4
        #expect(abs(Int(fxRGBA[row0Idx + 0]) - Int(fxRGBA[row0Idx + 1])) < 20)
        #expect(abs(Int(fxRGBA[row0Idx + 1]) - Int(fxRGBA[row0Idx + 2])) < 20)
        #expect(abs(Int(fxRGBA[row0Idx + 0]) - Int(fxRGBA[row1Idx + 0])) > 20)
    }

    @Test("MetalRenderer renders processed offscreen video frames for recording with Nyquist scanlines")
    func processedOffscreenVideoFrameRendering() throws {
        let renderer = try #require(MetalRenderer())
        renderer.setAspectRatioOverride(.ratio4x3)

        let outSize = renderer.processedOutputSize(videoWidth: 64, videoHeight: 64)
        #expect(outSize.height == 64)
        #expect(outSize.width == 86) // 64 * 4/3 = 85.3 -> even-aligned 86

        var fx = EffectSettings()
        fx.monochromeEnabled = true
        fx.monochromeIntensity = 1.0
        fx.monochromeTint = 0.5 // Green P1 phosphor
        fx.crtScanlinesEnabled = true
        fx.scanlineIntensity = 1.0
        fx.scanlineWeight = 1.0
        renderer.setEffectSettings(fx)

        var srcBuf: CVPixelBuffer?
        var dstBuf: CVPixelBuffer?
        let attrs = [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA, attrs, &srcBuf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, outSize.width, outSize.height, kCVPixelFormatType_32BGRA, attrs, &dstBuf) == kCVReturnSuccess)
        let src = try #require(srcBuf)
        let dst = try #require(dstBuf)

        CVPixelBufferLockBaseAddress(src, [])
        let srcBase = try #require(CVPixelBufferGetBaseAddress(src)).assumingMemoryBound(to: UInt8.self)
        let srcStride = CVPixelBufferGetBytesPerRow(src)
        for y in 0..<64 {
            let row = srcBase.advanced(by: y * srcStride)
            for x in 0..<64 {
                let px = x * 4
                row[px + 0] = 220
                row[px + 1] = 220
                row[px + 2] = 220
                row[px + 3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(src, [])

        let ok = renderer.renderOffscreenPixelBuffer(source: src, destination: dst)
        #expect(ok)

        CVPixelBufferLockBaseAddress(dst, .readOnly)
        let dstBase = try #require(CVPixelBufferGetBaseAddress(dst)).assumingMemoryBound(to: UInt8.self)
        let dstStride = CVPixelBufferGetBytesPerRow(dst)
        let p0 = dstBase.advanced(by: 10 * dstStride + 40 * 4) // even row (BGRA)
        let p1 = dstBase.advanced(by: 11 * dstStride + 40 * 4) // odd row (BGRA)
        let g0 = Int(p0[1])
        let r0 = Int(p0[2])
        let g1 = Int(p1[1])
        let r1 = Int(p1[2])
        CVPixelBufferUnlockBaseAddress(dst, .readOnly)

        // Bright row must preserve green P1 phosphor dominance and contrast cleanly against adjacent dark scanline
        let brightG = max(g0, g1)
        let darkG = min(g0, g1)
        let brightR = (g0 >= g1) ? r0 : r1
        #expect(brightG > brightR + 40)
        #expect(brightG - darkG > 30)
    }

    @Test("RecordingManager disk-space thresholds and processed screenshot/recording defaults")
    func diskSpaceAndProcessedScreenshotConfig() throws {
        let h264Config = RecordingConfig(codec: .h264)
        let proResConfig = RecordingConfig(codec: .proRes422)
        #expect(RecordingManager.minimumRequiredRecordingBytes(for: h264Config) == 256 * 1024 * 1024)
        #expect(RecordingManager.minimumRequiredRecordingBytes(for: proResConfig) == 512 * 1024 * 1024)

        let tempDir = FileManager.default.temporaryDirectory
        #expect(RecordingManager.availableDiskSpaceBytes(at: tempDir) != nil)
        #expect(RecordingManager.hasSufficientDiskSpace(at: tempDir, minimumBytes: 1))
        #expect(!RecordingManager.hasSufficientDiskSpace(at: tempDir, minimumBytes: Int64.max))

        let decodedDefaults = try JSONDecoder().decode(RecordingConfig.self, from: Data("{}".utf8))
        #expect(decodedDefaults.includeEffectsInScreenshots == true)
        #expect(decodedDefaults.includeEffectsInRecordings == true)
    }

    @Test("Physical CRT optics model produces spatial halation, phosphor triad separation, and raster time life")
    func physicalCRTBeamHalationAndMaskOptics() throws {
        let renderer = try #require(MetalRenderer())
        var fx = EffectSettings()
        fx.crtScanlinesEnabled = true
        fx.scanlineIntensity = 0.85
        fx.scanlineWeight = 0.85
        fx.crtPhosphorEnabled = true
        fx.phosphorIntensity = 0.9
        fx.phosphorGlow = 1.0
        renderer.setEffectSettings(fx)

        let width = 32
        let height = 32
        let attrs = [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        var srcBuf: CVPixelBuffer?
        var dstT0Buf: CVPixelBuffer?
        var dstT1Buf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs, &srcBuf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, width * 2, height * 2, kCVPixelFormatType_32BGRA, attrs, &dstT0Buf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, width * 2, height * 2, kCVPixelFormatType_32BGRA, attrs, &dstT1Buf) == kCVReturnSuccess)
        let src = try #require(srcBuf)
        let dstT0 = try #require(dstT0Buf)
        let dstT1 = try #require(dstT1Buf)

        // Pure black frame with a bright white square [10..<22, 10..<22]
        CVPixelBufferLockBaseAddress(src, [])
        let srcBase = try #require(CVPixelBufferGetBaseAddress(src)).assumingMemoryBound(to: UInt8.self)
        let srcStride = CVPixelBufferGetBytesPerRow(src)
        for y in 0..<height {
            let row = srcBase.advanced(by: y * srcStride)
            for x in 0..<width {
                let isBright = (10..<22).contains(x) && (10..<22).contains(y)
                let val: UInt8 = isBright ? 245 : 0
                let px = x * 4
                row[px + 0] = val
                row[px + 1] = val
                row[px + 2] = val
                row[px + 3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(src, [])

        #expect(renderer.renderOffscreenPixelBuffer(source: src, destination: dstT0, presentationTime: .zero))
        #expect(renderer.renderOffscreenPixelBuffer(
            source: src,
            destination: dstT1,
            presentationTime: CMTime(seconds: 0.35, preferredTimescale: 600)
        ))

        CVPixelBufferLockBaseAddress(dstT0, .readOnly)
        CVPixelBufferLockBaseAddress(dstT1, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(dstT0, .readOnly)
            CVPixelBufferUnlockBaseAddress(dstT1, .readOnly)
        }
        let base0 = try #require(CVPixelBufferGetBaseAddress(dstT0)).assumingMemoryBound(to: UInt8.self)
        let base1 = try #require(CVPixelBufferGetBaseAddress(dstT1)).assumingMemoryBound(to: UInt8.self)
        let stride0 = CVPixelBufferGetBytesPerRow(dstT0)

        // 1. Spatial halation: a black border texel 1-2 source pixels outside the bright box (y=32, x=18 in 64x64)
        // receives warm phosphor scatter instead of staying pure 0.
        let haloPx = base0.advanced(by: 32 * stride0 + 18 * 4)
        #expect(max(haloPx[0], max(haloPx[1], haloPx[2])) > 5)

        // 2. Phosphor aperture grille triad separation inside bright square (y=32, cols 24..32)
        var maxChannelSpread = 0
        for x in 24..<32 {
            let p = base0.advanced(by: 32 * stride0 + x * 4)
            let mx = Int(max(p[0], max(p[1], p[2])))
            let mn = Int(min(p[0], min(p[1], p[2])))
            maxChannelSpread = max(maxChannelSpread, mx - mn)
        }
        #expect(maxChannelSpread > 20)

        // 3. Time modulation creates genuine subtle temporal variation across frames
        var totalDiff = 0
        for x in 24..<36 {
            let p0 = base0.advanced(by: 32 * stride0 + x * 4)
            let p1 = base1.advanced(by: 32 * stride0 + x * 4)
            totalDiff += abs(Int(p0[1]) - Int(p1[1]))
        }
        #expect(totalDiff > 0)
    }

    @Test("Two-pass LCD Ghosting executes on CAMetalLayer preview without exclusivity conflicts")
    func twoPassLCDGhostingOnCAMetalLayer() throws {
        let renderer = try #require(MetalRenderer())
        let layer = CAMetalLayer()
        layer.bounds = CGRect(x: 0, y: 0, width: 64, height: 64)
        layer.drawableSize = CGSize(width: 64, height: 64)
        renderer.attach(metalLayer: layer)

        var fx = EffectSettings()
        fx.lcdGhostingEnabled = true
        fx.ghostingIntensity = 0.85
        renderer.setEffectSettings(fx)

        var buf: CVPixelBuffer?
        let attrs = [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 32, 32, kCVPixelFormatType_32BGRA, attrs, &buf) == kCVReturnSuccess)
        let pixelBuffer = try #require(buf)

        // Render two consecutive frames through two-pass render(pixelBuffer:) to ensure no inout exclusivity trap
        let t1 = renderer.render(pixelBuffer: pixelBuffer)
        let t2 = renderer.render(pixelBuffer: pixelBuffer)
        #expect(t1 != nil)
        #expect(t2 != nil)
    }

    @Test("LCD Ghosting accumulates true multi-frame exponential persistence decay")
    func lcdGhostingExponentialPersistenceDecay() throws {
        let renderer = try #require(MetalRenderer())
        var fx = EffectSettings()
        fx.lcdGhostingEnabled = true
        fx.ghostingIntensity = 0.80
        renderer.setEffectSettings(fx)

        let attrs = [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        var whiteBuf: CVPixelBuffer?
        var blackBuf: CVPixelBuffer?
        var dst1Buf: CVPixelBuffer?
        var dst2Buf: CVPixelBuffer?
        var dst3Buf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 32, 32, kCVPixelFormatType_32BGRA, attrs, &whiteBuf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 32, 32, kCVPixelFormatType_32BGRA, attrs, &blackBuf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 32, 32, kCVPixelFormatType_32BGRA, attrs, &dst1Buf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 32, 32, kCVPixelFormatType_32BGRA, attrs, &dst2Buf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 32, 32, kCVPixelFormatType_32BGRA, attrs, &dst3Buf) == kCVReturnSuccess)

        let white = try #require(whiteBuf)
        let black = try #require(blackBuf)
        let dst1 = try #require(dst1Buf)
        let dst2 = try #require(dst2Buf)
        let dst3 = try #require(dst3Buf)

        func fillSolid(_ buffer: CVPixelBuffer, value: UInt8) throws {
            CVPixelBufferLockBaseAddress(buffer, [])
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            for y in 0..<32 {
                let row = base.advanced(by: y * stride)
                for x in 0..<32 {
                    let px = x * 4
                    row[px + 0] = value
                    row[px + 1] = value
                    row[px + 2] = value
                    row[px + 3] = 255
                }
            }
        }
        func readCenterGreen(_ buffer: CVPixelBuffer) throws -> Int {
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            return Int(base.advanced(by: 16 * stride + 16 * 4)[1])
        }

        try fillSolid(white, value: 240)
        try fillSolid(black, value: 0)

        // Frame 1: bright white; Frame 2 & Frame 3: pure black -> ghost tail must decay smoothly across BOTH black frames
        #expect(renderer.renderOffscreenPixelBuffer(source: white, destination: dst1))
        #expect(renderer.renderOffscreenPixelBuffer(source: black, destination: dst2))
        #expect(renderer.renderOffscreenPixelBuffer(source: black, destination: dst3))

        let g1 = try readCenterGreen(dst1)
        let g2 = try readCenterGreen(dst2)
        let g3 = try readCenterGreen(dst3)

        #expect(g1 > 200)
        #expect(g2 > 140)
        #expect(g3 > 90)
        #expect(g1 > g2 && g2 > g3)
    }

    @Test("Custom .metal shader chains cleanly with LCD Ghosting across offscreen frames")
    func customShaderChainsWithLCDGhosting() throws {
        let renderer = try #require(MetalRenderer())
        let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;
        struct VertexOut {
            float4 position [[position]];
            float2 texCoord;
        };
        fragment float4 fragmentCustomEffect(VertexOut in [[stage_in]],
                                             texture2d<float, access::sample> tex [[texture(0)]],
                                             constant float &intensity [[buffer(0)]]) {
            constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
            float3 c = tex.sample(s, in.texCoord).rgb;
            return float4(mix(c, 1.0 - c, clamp(intensity, 0.0, 1.0)), 1.0);
        }
        """
        let shaderURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-invert-\(UUID().uuidString).metal")
        try shaderSource.write(to: shaderURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: shaderURL) }

        try renderer.loadCustomMetalShader(url: shaderURL)
        var fx = EffectSettings()
        fx.customMetalEnabled = true
        fx.customMetalShaderPath = shaderURL.path
        fx.customMetalIntensity = 1.0
        fx.lcdGhostingEnabled = true
        fx.ghostingIntensity = 0.75
        renderer.setEffectSettings(fx)

        let attrs = [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        var blackBuf: CVPixelBuffer?
        var whiteBuf: CVPixelBuffer?
        var dst1Buf: CVPixelBuffer?
        var dst2Buf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, attrs, &blackBuf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, attrs, &whiteBuf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, attrs, &dst1Buf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, attrs, &dst2Buf) == kCVReturnSuccess)

        let black = try #require(blackBuf)
        let white = try #require(whiteBuf)
        let dst1 = try #require(dst1Buf)
        let dst2 = try #require(dst2Buf)

        func fillSolid(_ buffer: CVPixelBuffer, value: UInt8) throws {
            CVPixelBufferLockBaseAddress(buffer, [])
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            for y in 0..<16 {
                let row = base.advanced(by: y * stride)
                for x in 0..<16 {
                    row[x * 4 + 0] = value
                    row[x * 4 + 1] = value
                    row[x * 4 + 2] = value
                    row[x * 4 + 3] = 255
                }
            }
        }
        func readCenterGreen(_ buffer: CVPixelBuffer) throws -> Int {
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            return Int(base.advanced(by: 8 * CVPixelBufferGetBytesPerRow(buffer) + 8 * 4)[1])
        }

        try fillSolid(black, value: 0)
        try fillSolid(white, value: 255)

        // Frame 1 (black -> inverted white); Frame 2 (white -> inverted black blended with previous inverted white)
        #expect(renderer.renderOffscreenPixelBuffer(source: black, destination: dst1))
        #expect(renderer.renderOffscreenPixelBuffer(source: white, destination: dst2))

        let g1 = try readCenterGreen(dst1)
        let g2 = try readCenterGreen(dst2)
        #expect(g1 > 220)
        #expect(g2 > 120 && g2 < 230)
    }

    @Test("PCM audio conversion handles packed/container Int24, mono Int16, bounds checks, and big-endian rejection")
    func pcmAudioConversionFormatsAndBounds() {
        var out: [Float] = []

        // 1) Packed 24-bit little-endian interleaved stereo (-0.5 on L = -4194304 = 0xC00000, +0.25 on R = +2097152 = 0x200000)
        var packedBytes: [UInt8] = [
            0x00, 0x00, 0xC0, // L0
            0x00, 0x00, 0x20, // R0
            0x00, 0x00, 0x40, // L1 (+0.5)
            0xFF, 0xFF, 0x7F  // R1 (~+1.0)
        ]
        let packedASBD = AudioStreamBasicDescription(
            mSampleRate: 48000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 6,
            mFramesPerPacket: 1,
            mBytesPerFrame: 6,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 24,
            mReserved: 0
        )
        let okPacked = packedBytes.withUnsafeMutableBytes { raw -> Bool in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            )
            return withUnsafeMutablePointer(to: &list) { ptr in
                AudioEngine.convertPCMToStereoFloat(
                    abl: UnsafeMutableAudioBufferListPointer(ptr),
                    asbd: packedASBD,
                    frameCount: 2,
                    into: &out
                )
            }
        }
        #expect(okPacked)
        #expect(abs(out[0] - (-0.5)) < 0.001)
        #expect(abs(out[1] - 0.25) < 0.001)
        #expect(abs(out[2] - 0.5) < 0.001)
        #expect(out[3] > 0.999 && out[3] <= 1.0)

        // 2) Undersized buffer rejected safely without out-of-bounds read
        let rejectedShort = packedBytes.withUnsafeMutableBytes { raw -> Bool in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: 6, mData: raw.baseAddress)
            )
            return withUnsafeMutablePointer(to: &list) { ptr in
                AudioEngine.convertPCMToStereoFloat(
                    abl: UnsafeMutableAudioBufferListPointer(ptr),
                    asbd: packedASBD,
                    frameCount: 2,
                    into: &out
                )
            }
        }
        #expect(!rejectedShort)

        // 3) 24-bit aligned-low inside 32-bit container (mono -> stereo duplication)
        var int24Container: [Int32] = [-4_194_304, 2_097_152]
        let containerASBD = AudioStreamBasicDescription(
            mSampleRate: 48000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 24,
            mReserved: 0
        )
        let okContainer = int24Container.withUnsafeMutableBytes { raw -> Bool in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            )
            return withUnsafeMutablePointer(to: &list) { ptr in
                AudioEngine.convertPCMToStereoFloat(
                    abl: UnsafeMutableAudioBufferListPointer(ptr),
                    asbd: containerASBD,
                    frameCount: 2,
                    into: &out
                )
            }
        }
        #expect(okContainer)
        #expect(abs(out[0] - (-0.5)) < 0.001 && abs(out[1] - (-0.5)) < 0.001)
        #expect(abs(out[2] - 0.25) < 0.001 && abs(out[3] - 0.25) < 0.001)

        // 4) Big-endian LPCM rejected cleanly
        var bigEndianASBD = packedASBD
        bigEndianASBD.mFormatFlags |= kAudioFormatFlagIsBigEndian
        let okBE = packedBytes.withUnsafeMutableBytes { raw -> Bool in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            )
            return withUnsafeMutablePointer(to: &list) { ptr in
                AudioEngine.convertPCMToStereoFloat(
                    abl: UnsafeMutableAudioBufferListPointer(ptr),
                    asbd: bigEndianASBD,
                    frameCount: 2,
                    into: &out
                )
            }
        }
        #expect(!okBE)
    }

    @Test("Offscreen recording honors live 4:3 aspect pillarbox and resets ghosting across toggles")
    func offscreenRecordingAspectAndGhostingReset() throws {
        guard let renderer = MetalRenderer() else { return }
        renderer.setAspectRatioOverride(.ratio4x3)

        let attrs = [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        var whiteBuf: CVPixelBuffer?
        var blackBuf: CVPixelBuffer?
        var dstBuf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 128, 72, kCVPixelFormatType_32BGRA, attrs, &whiteBuf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 128, 72, kCVPixelFormatType_32BGRA, attrs, &blackBuf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 128, 72, kCVPixelFormatType_32BGRA, attrs, &dstBuf) == kCVReturnSuccess)

        let white = try #require(whiteBuf)
        let black = try #require(blackBuf)
        let dst = try #require(dstBuf)

        func fill(_ buffer: CVPixelBuffer, value: UInt8) throws {
            CVPixelBufferLockBaseAddress(buffer, [])
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            for y in 0..<72 {
                let row = base.advanced(by: y * stride)
                for x in 0..<128 {
                    row[x * 4 + 0] = value
                    row[x * 4 + 1] = value
                    row[x * 4 + 2] = value
                    row[x * 4 + 3] = 255
                }
            }
        }
        func readPixelGreen(_ buffer: CVPixelBuffer, x: Int, y: Int) throws -> Int {
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            return Int(base.advanced(by: y * CVPixelBufferGetBytesPerRow(buffer) + x * 4)[1])
        }

        try fill(white, value: 255)
        try fill(black, value: 0)

        var fx = EffectSettings()
        fx.lcdGhostingEnabled = true
        fx.ghostingIntensity = 0.85
        renderer.setEffectSettings(fx)

        // Frame 1 with 4:3 override on 128x72 (16:9) canvas: left margin (x=4) pillarboxed black, center (x=64) white
        #expect(renderer.renderOffscreenPixelBuffer(source: white, destination: dst))
        let leftBarG = try readPixelGreen(dst, x: 4, y: 36)
        let centerG = try readPixelGreen(dst, x: 64, y: 36)
        #expect(leftBarG < 5)
        #expect(centerG > 240)

        // Toggle ghosting off then back on: stale white history must be cleared before black frame renders
        fx.lcdGhostingEnabled = false
        renderer.setEffectSettings(fx)
        fx.lcdGhostingEnabled = true
        renderer.setEffectSettings(fx)

        #expect(renderer.renderOffscreenPixelBuffer(source: black, destination: dst))
        let blackAfterResetG = try readPixelGreen(dst, x: 64, y: 36)
        #expect(blackAfterResetG < 10)
    }

    @Test("RecordingManager idle shutdown and CaptureEngine termination helper complete cleanly")
    @MainActor
    func recordingAndTerminationSafety() async {
        #expect(RecordingManager.defaultCaptureDirectory.lastPathComponent == "Prism Capture")

        let manager = RecordingManager()
        #expect(!manager.hasActiveOrFinalizingRecording)

        let stoppedNil = await withCheckedContinuation { continuation in
            manager.stopRecording { url in
                continuation.resume(returning: url)
            }
        }
        #expect(stoppedNil == nil)

        await withCheckedContinuation { continuation in
            manager.whenIdle {
                continuation.resume()
            }
        }

        let engine = CaptureEngine()
        #expect(!engine.hasActiveOrFinalizingRecording)
        await withCheckedContinuation { continuation in
            engine.prepareForTermination(timeoutSeconds: 0.5) {
                continuation.resume()
            }
        }
    }

    @Test("Anamorphic 4:3-in-16:9 mode crops pillarbox bars and stretches active image to 16:9")
    func anamorphicPillarboxCropAndStretch() throws {
        #expect(AspectRatioOverride.standardCases == [.auto, .ratio4x3, .ratio16x9, .ratio16x10])
        #expect(abs((AspectRatioOverride.anamorphic16x9.numericRatio ?? 0) - (16.0 / 9.0)) < 0.0001)
        #expect(AspectRatioOverride.anamorphic16x9.uvCropOrigin == SIMD2<Float>(0.125, 0.0))
        #expect(AspectRatioOverride.anamorphic16x9.uvCropSize == SIMD2<Float>(0.75, 1.0))

        let trimmedCrop = AspectRatioOverride.anamorphic16x9.uvCrop(overscanX: 0.02, overscanY: 0.024)
        #expect(abs(trimmedCrop.origin.x - 0.140) < 0.0005)
        #expect(abs(trimmedCrop.origin.y - 0.024) < 0.0005)
        #expect(abs(trimmedCrop.size.x - 0.720) < 0.0005)
        #expect(abs(trimmedCrop.size.y - 0.952) < 0.0005)

        let autoOverscan = AspectRatioOverride.auto.uvCrop(overscanX: 0.03, overscanY: 0.02)
        #expect(autoOverscan.origin == SIMD2<Float>(0, 0))
        #expect(autoOverscan.size == SIMD2<Float>(1, 1))

        let scale16x9 = MetalRenderer.computeAspectScale(
            videoWidth: 1280,
            videoHeight: 720,
            viewWidth: 1920,
            viewHeight: 1080,
            mode: .fit,
            aspectOverride: .anamorphic16x9
        )
        #expect(abs(scale16x9.x - 1.0) < 0.001)
        #expect(abs(scale16x9.y - 1.0) < 0.001)

        // Default overscan is off (0, 0), and custom X/Y round-trips cleanly
        let defaultPrefs = AppPreferences()
        #expect(defaultPrefs.display.overscanX == 0)
        #expect(defaultPrefs.display.overscanY == 0)

        var prefs = AppPreferences()
        prefs.display.aspectRatioOverride = .anamorphic16x9
        prefs.display.overscanX = 0.020
        prefs.display.overscanY = 0.024
        let encoded = try JSONEncoder().encode(prefs)
        let decoded = try JSONDecoder().decode(AppPreferences.self, from: encoded)
        #expect(decoded.display.aspectRatioOverride == .anamorphic16x9)
        #expect(abs(decoded.display.overscanX - 0.020) < 0.0001)
        #expect(abs(decoded.display.overscanY - 0.024) < 0.0001)

        let renderer = try #require(MetalRenderer())
        renderer.setAspectRatioOverride(.anamorphic16x9)
        renderer.setOverscan(x: 0, y: 0)
        renderer.setScalingFilter(.pixel)

        let outSize = renderer.processedOutputSize(videoWidth: 1280, videoHeight: 720)
        #expect(outSize.width == 1280)
        #expect(outSize.height == 720)

        // 128x72 (16:9) buffer with 4:3 pillarboxed active area [16..<112]:
        // left bar [0..<16] black, left active [16..<64] red, right active [64..<112] green, right bar [112..<128] black
        let width = 128
        let height = 72
        let attrs = [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        var srcBuf: CVPixelBuffer?
        var dstBuf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs, &srcBuf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs, &dstBuf) == kCVReturnSuccess)
        let src = try #require(srcBuf)
        let dst = try #require(dstBuf)

        CVPixelBufferLockBaseAddress(src, [])
        let srcBase = try #require(CVPixelBufferGetBaseAddress(src)).assumingMemoryBound(to: UInt8.self)
        let srcStride = CVPixelBufferGetBytesPerRow(src)
        for y in 0..<height {
            let row = srcBase.advanced(by: y * srcStride)
            for x in 0..<width {
                let px = x * 4
                if x < 16 || x >= 112 {
                    row[px + 0] = 0
                    row[px + 1] = 0
                    row[px + 2] = 0
                    row[px + 3] = 255
                } else if x < 64 {
                    // BGRA pure red
                    row[px + 0] = 0
                    row[px + 1] = 0
                    row[px + 2] = 255
                    row[px + 3] = 255
                } else {
                    // BGRA pure green
                    row[px + 0] = 0
                    row[px + 1] = 255
                    row[px + 2] = 0
                    row[px + 3] = 255
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(src, [])

        // Snapshot path: 128x72 output must have red at far left (x=4) and green at far right (x=123)
        let snapshot = try #require(renderer.renderSnapshotCGImage(pixelBuffer: src))
        #expect(snapshot.width == width)
        #expect(snapshot.height == height)

        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let ctx = try #require(CGContext(
            data: &rgba,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.draw(snapshot, in: CGRect(x: 0, y: 0, width: width, height: height))

        let leftIdx = (36 * width + 4) * 4
        let rightIdx = (36 * width + 123) * 4
        #expect(rgba[leftIdx + 0] > 200 && rgba[leftIdx + 1] < 30)
        #expect(rgba[rightIdx + 1] > 200 && rgba[rightIdx + 0] < 30)

        // Offscreen recording path: same crop + stretch applied to destination CVPixelBuffer
        #expect(renderer.renderOffscreenPixelBuffer(source: src, destination: dst))
        CVPixelBufferLockBaseAddress(dst, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(dst, .readOnly) }
        let dstBase = try #require(CVPixelBufferGetBaseAddress(dst)).assumingMemoryBound(to: UInt8.self)
        let dstStride = CVPixelBufferGetBytesPerRow(dst)
        let recLeft = dstBase.advanced(by: 36 * dstStride + 4 * 4)
        let recRight = dstBase.advanced(by: 36 * dstStride + 123 * 4)
        // BGRA byte order: [B, G, R, A]
        #expect(recLeft[2] > 200 && recLeft[1] < 30)
        #expect(recRight[1] > 200 && recRight[2] < 30)
    }

    @Test("Startup YUV filter detects all-zero green-flash buffers and accepts valid black YUV frames")
    func uninitializedYUVStartupGreenFrameDetection() throws {
        var zeroYuvsBuf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_422YpCbCr8_yuvs, nil, &zeroYuvsBuf) == kCVReturnSuccess)
        let zeroYuvs = try #require(zeroYuvsBuf)

        CVPixelBufferLockBaseAddress(zeroYuvs, [])
        let base = try #require(CVPixelBufferGetBaseAddress(zeroYuvs)).assumingMemoryBound(to: UInt8.self)
        let bpr = CVPixelBufferGetBytesPerRow(zeroYuvs)
        memset(base, 0, bpr * 64)
        CVPixelBufferUnlockBaseAddress(zeroYuvs, [])

        // All-zero YUVS (Y=0, U=0, V=0 -> decodes to bright green) must be flagged as uninitialized
        #expect(CaptureEngine.isUninitializedYUVFrame(zeroYuvs))

        // Fill with valid video-range black: Y=16, U=128, V=128
        CVPixelBufferLockBaseAddress(zeroYuvs, [])
        for y in 0..<64 {
            let row = base.advanced(by: y * bpr)
            for x in 0..<(64 / 2) {
                row[x * 4 + 0] = 16
                row[x * 4 + 1] = 128
                row[x * 4 + 2] = 16
                row[x * 4 + 3] = 128
            }
        }
        CVPixelBufferUnlockBaseAddress(zeroYuvs, [])

        #expect(!CaptureEngine.isUninitializedYUVFrame(zeroYuvs))
    }

    @Test("Automatic black-bar overscan detection measures pillarbox/overscan edges and encodes clipboard PNG")
    func clipboardPNGAndAutomaticOverscanDetection() throws {
        // 1. 320x180 (16:9) YUVS frame with 4:3 pillarbox + ~2.2% overscan black bars:
        //    active X = [44..<275) (u = 0.1375..0.8594), active Y = [4..<176) (v = 0.0222..0.9778)
        let w = 320
        let h = 180
        var yuvsBuf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_422YpCbCr8_yuvs, nil, &yuvsBuf) == kCVReturnSuccess)
        let yuvs = try #require(yuvsBuf)

        CVPixelBufferLockBaseAddress(yuvs, [])
        let base = try #require(CVPixelBufferGetBaseAddress(yuvs)).assumingMemoryBound(to: UInt8.self)
        let bpr = CVPixelBufferGetBytesPerRow(yuvs)
        for y in 0..<h {
            let row = base.advanced(by: y * bpr)
            let activeY = (y >= 4 && y < 176)
            for x in 0..<(w / 2) {
                let px0 = x * 2
                let px1 = px0 + 1
                let y0: UInt8 = (activeY && px0 >= 44 && px0 < 275) ? 140 : 16
                let y1: UInt8 = (activeY && px1 >= 44 && px1 < 275) ? 140 : 16
                row[x * 4 + 0] = y0
                row[x * 4 + 1] = 128
                row[x * 4 + 2] = y1
                row[x * 4 + 3] = 128
            }
        }
        CVPixelBufferUnlockBaseAddress(yuvs, [])

        let detected = try #require(CaptureEngine.detectOverscanTrim(in: yuvs, aspectOverride: .anamorphic16x9))
        #expect(abs(detected.x - 0.021) < 0.005)
        #expect(abs(detected.y - 0.022) < 0.005)

        // 2. Pure black loading-screen frame must return nil (never over-crop)
        CVPixelBufferLockBaseAddress(yuvs, [])
        for y in 0..<h {
            let row = base.advanced(by: y * bpr)
            for x in 0..<(w / 2) {
                row[x * 4 + 0] = 16
                row[x * 4 + 1] = 128
                row[x * 4 + 2] = 16
                row[x * 4 + 3] = 128
            }
        }
        CVPixelBufferUnlockBaseAddress(yuvs, [])
        #expect(CaptureEngine.detectOverscanTrim(in: yuvs, aspectOverride: .anamorphic16x9) == nil)

        // 3. Clipboard PNG encoding produces valid PNG signature bytes
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let pixels = [UInt8](repeating: 255, count: 4 * 4 * 4)
        let provider = try #require(CGDataProvider(data: Data(pixels) as CFData))
        let img = try #require(CGImage(
            width: 4,
            height: 4,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: 16,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
        let png = try #require(CaptureEngine.encodePNGData(cgImage: img))
        #expect(Array(png.prefix(4)) == [0x89, 0x50, 0x4E, 0x47])
    }

    @Test("Zero-delay GPU Picture adjustments and 90-degree rotation transform render accurately")
    func zeroDelayPictureAndRotationTransform() throws {
        #expect(!EffectKind.picture.hasAddedLatency)
        #expect(!EffectKind.transform.hasAddedLatency)

        let renderer = try #require(MetalRenderer())
        renderer.setScalingFilter(.pixel)

        // Create 32x16 BGRA frame: top-left quadrant red (200, 40, 40), rest dark gray (60, 60, 60)
        let srcW = 32
        let srcH = 16
        let attrs = [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        var srcBuf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, srcW, srcH, kCVPixelFormatType_32BGRA, attrs, &srcBuf) == kCVReturnSuccess)
        let src = try #require(srcBuf)

        CVPixelBufferLockBaseAddress(src, [])
        let base = try #require(CVPixelBufferGetBaseAddress(src)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(src)
        for y in 0..<srcH {
            let row = base.advanced(by: y * stride)
            for x in 0..<srcW {
                let px = x * 4
                if x < srcW / 2 && y < srcH / 2 {
                    row[px + 0] = 40
                    row[px + 1] = 40
                    row[px + 2] = 200
                    row[px + 3] = 255
                } else {
                    row[px + 0] = 60
                    row[px + 1] = 60
                    row[px + 2] = 60
                    row[px + 3] = 255
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(src, [])

        // 1. Picture adjustments: brightness +0.25 and gamma 1.4 must lift dark gray (60 -> > 140)
        var fx = EffectSettings()
        fx.pictureEnabled = true
        fx.pictureBrightness = 0.25
        fx.pictureGamma = 1.4
        renderer.setEffectSettings(fx)

        let liftedShot = try #require(renderer.renderSnapshotCGImage(pixelBuffer: src))
        var liftedRGBA = [UInt8](repeating: 0, count: srcW * srcH * 4)
        let liftedCtx = try #require(CGContext(
            data: &liftedRGBA,
            width: srcW,
            height: srcH,
            bitsPerComponent: 8,
            bytesPerRow: srcW * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        liftedCtx.draw(liftedShot, in: CGRect(x: 0, y: 0, width: srcW, height: srcH))
        let darkPixelIdx = (12 * srcW + 24) * 4
        #expect(liftedRGBA[darkPixelIdx + 0] > 140)

        // 2. 90 deg CW rotation: 32x16 -> 16x32, top-left red quadrant rotates to top-right (x=12, y=4)
        fx.pictureEnabled = false
        fx.transformEnabled = true
        fx.rotationQuarterTurns = 1
        renderer.setEffectSettings(fx)

        let rotatedOutSize = renderer.processedOutputSize(videoWidth: 128, videoHeight: 72)
        #expect(rotatedOutSize.width == 72)
        #expect(rotatedOutSize.height == 128)

        let rotShot = try #require(renderer.renderSnapshotCGImage(pixelBuffer: src))
        #expect(rotShot.width == srcH)
        #expect(rotShot.height == srcW)

        var rotRGBA = [UInt8](repeating: 0, count: rotShot.width * rotShot.height * 4)
        let rotCtx = try #require(CGContext(
            data: &rotRGBA,
            width: rotShot.width,
            height: rotShot.height,
            bitsPerComponent: 8,
            bytesPerRow: rotShot.width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        rotCtx.draw(rotShot, in: CGRect(x: 0, y: 0, width: rotShot.width, height: rotShot.height))

        let topRightIdx = (4 * rotShot.width + 12) * 4
        let bottomLeftIdx = (24 * rotShot.width + 4) * 4
        #expect(rotRGBA[topRightIdx + 0] > 170 && rotRGBA[topRightIdx + 1] < 80)
        #expect(rotRGBA[bottomLeftIdx + 0] < 90)

        // 3. Codable round-trip
        let encoded = try JSONEncoder().encode(fx)
        let decoded = try JSONDecoder().decode(EffectSettings.self, from: encoded)
        #expect(decoded == fx)
    }

    @Test("Integer scaling locks exact pixel multiples and falls back cleanly below 1x")
    func integerScalingMath() {
        // 640x480 inside 1920x1080 -> max integer factor is 2x (1280x960)
        let scale2x = MetalRenderer.computeAspectScale(
            videoWidth: 640,
            videoHeight: 480,
            viewWidth: 1920,
            viewHeight: 1080,
            mode: .integer
        )
        #expect(abs(scale2x.x - (1280.0 / 1920.0)) < 0.0005)
        #expect(abs(scale2x.y - (960.0 / 1080.0)) < 0.0005)

        // 1920x1080 inside 1280x720 (< 1x) -> falls back cleanly to Fit (1.0, 1.0)
        let scaleFallback = MetalRenderer.computeAspectScale(
            videoWidth: 1920,
            videoHeight: 1080,
            viewWidth: 1280,
            viewHeight: 720,
            mode: .integer
        )
        #expect(abs(scaleFallback.x - 1.0) < 0.001)
        #expect(abs(scaleFallback.y - 1.0) < 0.001)
    }

    @Test("AudioRingBuffer honors configurable sync delay frames and persists audioDelayMs")
    func audioSyncDelayOffset() throws {
        let ring = AudioRingBuffer(
            capacityFrames: 8192,
            prebufferFrames: 64,
            maxBufferedFrames: 512,
            targetClampFrames: 128
        )
        ring.setDelayFrames(256) // effective prebuffer = 320 frames

        let chunk = [Float](repeating: 0.4, count: 128 * 2)
        chunk.withUnsafeBufferPointer { ptr in
            ring.writeInterleavedStereo(from: ptr.baseAddress!, frameCount: 128)
        }

        // Only 128 frames written (< 320 effective prebuffer) -> output stays silent while priming
        var left = [Float](repeating: 1, count: 64)
        var right = [Float](repeating: 1, count: 64)
        let silentPeak = left.withUnsafeMutableBufferPointer { lPtr in
            right.withUnsafeMutableBufferPointer { rPtr in
                ring.readNonInterleaved(left: lPtr.baseAddress!, right: rPtr.baseAddress!, frameCount: 64, gain: 1.0)
            }
        }
        #expect(silentPeak == 0)

        // Write 256 more frames (total 384 >= 320) -> now primed and plays smoothly
        chunk.withUnsafeBufferPointer { ptr in
            ring.writeInterleavedStereo(from: ptr.baseAddress!, frameCount: 128)
            ring.writeInterleavedStereo(from: ptr.baseAddress!, frameCount: 128)
        }
        let activePeak = left.withUnsafeMutableBufferPointer { lPtr in
            right.withUnsafeMutableBufferPointer { rPtr in
                ring.readNonInterleaved(left: lPtr.baseAddress!, right: rPtr.baseAddress!, frameCount: 64, gain: 1.0)
            }
        }
        #expect(abs(activePeak - 0.4) < 0.001)

        // Preferences persistence round-trip
        var prefs = AppPreferences()
        prefs.audioDelayMs = 45
        prefs.display.scalingMode = .integer
        let encoded = try JSONEncoder().encode(prefs)
        let decoded = try JSONDecoder().decode(AppPreferences.self, from: encoded)
        #expect(decoded.audioDelayMs == 45)
        #expect(decoded.display.scalingMode == .integer)
    }

    @Test("MetalRenderer uses triple-buffered CAMetalLayer and records true GPU completion times")
    func swapchainAndGPUTelemetryRegressionGuard() {
        let renderer = MetalRenderer()
        #expect(renderer != nil)
        let layer = CAMetalLayer()
        renderer?.attach(metalLayer: layer)
        #expect(layer.maximumDrawableCount == 3)
        #expect(layer.presentsWithTransaction == false)
        #expect(layer.framebufferOnly == true)

        let tracker = LatencyTracker()
        tracker.recordRenderDuration(0.00125) // 1.25 ms
        tracker.recordRenderDuration(-5.0)    // invalid, ignored
        tracker.recordRenderDuration(2.5)     // out-of-range, ignored
        let snap = tracker.snapshot()
        #expect(abs(snap.renderTimeMs - 1.25) < 0.001)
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

    @Test("ReplayBufferManager selects recent segments, deduplicates URLs, and saves valid MP4 replays")
    func replayBufferSegmentSelectionAndExport() async throws {
        // Pure segment selection
        #expect(ReplayBufferManager.selectRecentSegments(durations: [5, 5, 5, 5, 5, 5, 5], targetDurationSeconds: 15) == 4..<7)
        #expect(ReplayBufferManager.selectRecentSegments(durations: [5, 5, 2], targetDurationSeconds: 15) == 0..<3)
        #expect(ReplayBufferManager.selectRecentSegments(durations: [], targetDurationSeconds: 30) == 0..<0)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrismReplayTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let firstURL = ReplayBufferManager.makeReplayURL(in: tempDir, now: now)
        try Data().write(to: firstURL)
        let secondURL = ReplayBufferManager.makeReplayURL(in: tempDir, now: now)
        #expect(secondURL.lastPathComponent.contains("(2).mp4"))

        // End-to-end hardware-encoded rolling buffer + passthrough export
        let manager = ReplayBufferManager(segmentDurationSeconds: 1.0)
        var config = RecordingConfig()
        config.codec = .h264
        config.includeAudio = false
        manager.start(width: 320, height: 180, hasAudio: false, durationSeconds: 15, config: config)

        // Feed ~36 frames @ 30fps (1.2s) to cross one segment boundary and leave frames in the next
        for i in 0..<36 {
            var pb: CVPixelBuffer?
            let attrs: [String: Any] = [
                kCVPixelBufferWidthKey as String: 320,
                kCVPixelBufferHeightKey as String: 180,
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
            CVPixelBufferCreate(kCFAllocatorDefault, 320, 180, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
            guard let pixelBuffer = pb else { continue }
            var formatDesc: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &formatDesc)
            guard let desc = formatDesc else { continue }
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: 30),
                presentationTimeStamp: CMTime(value: CMTimeValue(i), timescale: 30),
                decodeTimeStamp: .invalid
            )
            var sb: CMSampleBuffer?
            CMSampleBufferCreateReadyWithImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pixelBuffer,
                formatDescription: desc,
                sampleTiming: &timing,
                sampleBufferOut: &sb
            )
            if let sb {
                manager.appendVideoSampleBuffer(sb)
            }
            try await Task.sleep(for: .milliseconds(12))
        }

        let exportDir = tempDir.appendingPathComponent("Exports", isDirectory: true)
        let savedURL: URL = try await withCheckedThrowingContinuation { cont in
            manager.saveReplay(to: exportDir) { result in
                cont.resume(with: result)
            }
        }
        #expect(FileManager.default.fileExists(atPath: savedURL.path))
        let asset = AVURLAsset(url: savedURL)
        let duration = try await asset.load(.duration)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        #expect(!tracks.isEmpty)
        #expect(CMTimeGetSeconds(duration) > 0.2)

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            manager.stop { cont.resume() }
        }
        #expect(manager.isArmed == false)
    }

    @Test("Instant Replay audio is one continuous track with no glitch at segment joins")
    func replayAudioHasNoTicksAtSegmentJoins() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrismReplayAudioTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1 s segments, so 3.2 s of input crosses three segment joins.
        let manager = ReplayBufferManager(segmentDurationSeconds: 1.0)
        var config = RecordingConfig()
        config.codec = .h264
        config.includeAudio = true
        manager.start(width: 320, height: 180, hasAudio: true, durationSeconds: 15, config: config)

        let sampleRate = 48_000.0
        let framesPerBuffer = 1024
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0
        )
        var audioFormat: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil,
                                       magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                       formatDescriptionOut: &audioFormat)
        let toneFormat = try #require(audioFormat)

        // A steady 440 Hz tone: any join glitch shows up as a sample-to-sample jump.
        func toneBuffer(startFrame: Int) -> CMSampleBuffer? {
            var samples = [Float](repeating: 0, count: framesPerBuffer * 2)
            for i in 0..<framesPerBuffer {
                let value = Float(0.5 * sin(2 * Double.pi * 440 * Double(startFrame + i) / sampleRate))
                samples[2 * i] = value
                samples[2 * i + 1] = value
            }
            let byteCount = samples.count * MemoryLayout<Float>.size
            var block: CMBlockBuffer?
            CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteCount,
                                               blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                               dataLength: byteCount, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
            guard let block else { return nil }
            samples.withUnsafeBytes { raw in
                _ = CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: byteCount)
            }
            var buffer: CMSampleBuffer?
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: toneFormat,
                sampleCount: framesPerBuffer,
                presentationTimeStamp: CMTime(value: CMTimeValue(startFrame), timescale: 48_000),
                packetDescriptions: nil, sampleBufferOut: &buffer
            )
            return buffer
        }

        var audioFrame = 0
        for i in 0..<96 { // 3.2 s at 30 fps
            let frameTime = CMTime(value: CMTimeValue(i), timescale: 30)
            while CMTime(value: CMTimeValue(audioFrame), timescale: 48_000) <= frameTime {
                if let tone = toneBuffer(startFrame: audioFrame) {
                    manager.appendAudioSampleBuffer(tone)
                }
                audioFrame += framesPerBuffer
            }
            var pb: CVPixelBuffer?
            let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
            CVPixelBufferCreate(kCFAllocatorDefault, 320, 180, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
            guard let pixelBuffer = pb else { continue }
            var formatDesc: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &formatDesc)
            guard let desc = formatDesc else { continue }
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30), presentationTimeStamp: frameTime, decodeTimeStamp: .invalid)
            var sb: CMSampleBuffer?
            CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer,
                                                     formatDescription: desc, sampleTiming: &timing, sampleBufferOut: &sb)
            if let sb {
                manager.appendVideoSampleBuffer(sb)
            }
            try await Task.sleep(for: .milliseconds(12))
        }

        let exportDir = tempDir.appendingPathComponent("Exports", isDirectory: true)
        let savedURL: URL = try await withCheckedThrowingContinuation { cont in
            manager.saveReplay(to: exportDir) { result in
                cont.resume(with: result)
            }
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            manager.stop { cont.resume() }
        }

        #expect(manager.lastSaveAudioIssue == nil, "audio was dropped: \(manager.lastSaveAudioIssue ?? "")")
        let asset = AVURLAsset(url: savedURL)
        let videoTrack = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let audioTrack = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        let videoSeconds = CMTimeGetSeconds(try await videoTrack.load(.timeRange).duration)
        let audioSeconds = CMTimeGetSeconds(try await audioTrack.load(.timeRange).duration)
        #expect(videoSeconds > 2.5)
        #expect(abs(audioSeconds - videoSeconds) < 0.1)

        // Decode the saved audio and look for jumps a smooth tone can't make.
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false
        ])
        reader.add(output)
        #expect(reader.startReading())
        var left: [Float] = []
        var channels = 2
        while let buffer = output.copyNextSampleBuffer() {
            if let desc = CMSampleBufferGetFormatDescription(buffer),
               let decoded = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee {
                channels = max(1, Int(decoded.mChannelsPerFrame))
            }
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            var length = 0
            var pointer: UnsafeMutablePointer<CChar>?
            guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &pointer) == kCMBlockBufferNoErr,
                  let pointer else { continue }
            let floats = UnsafeRawPointer(pointer).assumingMemoryBound(to: Float.self)
            for frame in 0..<(length / (4 * channels)) {
                left.append(floats[frame * channels])
            }
        }
        #expect(left.count > Int(sampleRate * 2.5))

        // A clean 0.5-amplitude 440 Hz tone changes by at most ~0.03 per sample. Skip the clip's
        // first and last 50 ms, where the encoder ramps in and out.
        let edge = Int(sampleRate * 0.05)
        var maxJump: Float = 0
        if left.count > 2 * edge + 1 {
            for i in (edge + 1)..<(left.count - edge) {
                maxJump = max(maxJump, abs(left[i] - left[i - 1]))
            }
        }
        #expect(maxJump < 0.1, "largest sample-to-sample jump \(maxJump) suggests a glitch at a segment join")
    }

    @Test("MetalFX spatial upscaling filter persists cleanly and renders upscaled frames on Apple Silicon")
    func metalFXSpatialUpscalingRendersCleanly() throws {
        var display = DisplaySettings()
        display.scalingFilter = .metalFX
        let data = try JSONEncoder().encode(display)
        let decoded = try JSONDecoder().decode(DisplaySettings.self, from: data)
        #expect(decoded.scalingFilter == .metalFX)

        guard let renderer = MetalRenderer(), renderer.isMetalFXSupported else {
            return
        }
        renderer.setScalingFilter(.metalFX)

        // Create a 320x180 BGRA source frame with a bright diagonal pattern and render to a 640x360 offscreen target.
        var srcPB: CVPixelBuffer?
        let srcAttrs: [String: Any] = [
            kCVPixelBufferWidthKey as String: 320,
            kCVPixelBufferHeightKey as String: 180,
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        CVPixelBufferCreate(kCFAllocatorDefault, 320, 180, kCVPixelFormatType_32BGRA, srcAttrs as CFDictionary, &srcPB)
        let src = try #require(srcPB)
        CVPixelBufferLockBaseAddress(src, [])
        if let base = CVPixelBufferGetBaseAddress(src) {
            let bpr = CVPixelBufferGetBytesPerRow(src)
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            for y in 0..<180 {
                let row = ptr.advanced(by: y * bpr)
                for x in 0..<320 {
                    let bright: UInt8 = (x > 80 && x < 240 && y > 40 && y < 140) ? 220 : 20
                    row[x * 4 + 0] = bright
                    row[x * 4 + 1] = bright
                    row[x * 4 + 2] = bright
                    row[x * 4 + 3] = 255
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(src, [])

        var dstPB: CVPixelBuffer?
        let dstAttrs: [String: Any] = [
            kCVPixelBufferWidthKey as String: 640,
            kCVPixelBufferHeightKey as String: 360,
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        CVPixelBufferCreate(kCFAllocatorDefault, 640, 360, kCVPixelFormatType_32BGRA, dstAttrs as CFDictionary, &dstPB)
        let dst = try #require(dstPB)

        let ok = renderer.renderOffscreenPixelBuffer(source: src, destination: dst, presentationTime: .zero)
        #expect(ok == true)

        CVPixelBufferLockBaseAddress(dst, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(dst, .readOnly) }
        let base = try #require(CVPixelBufferGetBaseAddress(dst))
        let bpr = CVPixelBufferGetBytesPerRow(dst)
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        let centerOffset = 180 * bpr + 320 * 4
        let centerLuma = Int(ptr[centerOffset + 1])
        let cornerOffset = 10 * bpr + 10 * 4
        let cornerLuma = Int(ptr[cornerOffset + 1])
        #expect(centerLuma > 180)
        #expect(cornerLuma < 50)
    }

    @Test("Custom .cube LUT honors DOMAIN_MIN and DOMAIN_MAX on GPU")
    func cubeLUTDomainMinMaxHonoredOnGPU() throws {
        let renderer = try #require(MetalRenderer())
        // 2x2x2 identity LUT with narrowed domain [0.25, 0.75]:
        // input 0.25 -> 0.0, input 0.75 -> 1.0 (contrast stretch proving domain bounds are applied).
        let cubeText = """
        TITLE "Narrowed Domain"
        LUT_3D_SIZE 2
        DOMAIN_MIN 0.25 0.25 0.25
        DOMAIN_MAX 0.75 0.75 0.75
        0.0 0.0 0.0
        1.0 0.0 0.0
        0.0 1.0 0.0
        1.0 1.0 0.0
        0.0 0.0 1.0
        1.0 0.0 1.0
        0.0 1.0 1.0
        1.0 1.0 1.0
        """
        let lutURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-domain-lut-\(UUID().uuidString).cube")
        try cubeText.write(to: lutURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: lutURL) }

        try renderer.loadCubeLUT(url: lutURL)
        var fx = EffectSettings()
        fx.customCubeEnabled = true
        fx.customCubeLUTPath = lutURL.path
        fx.customCubeIntensity = 1.0
        renderer.setEffectSettings(fx)

        let attrs = [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        var srcBuf: CVPixelBuffer?
        var dstBuf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, attrs, &srcBuf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, attrs, &dstBuf) == kCVReturnSuccess)
        let src = try #require(srcBuf)
        let dst = try #require(dstBuf)

        // Left half = ~0.25 (64/255) -> should map to ~0; right half = ~0.75 (192/255) -> should map to ~255.
        CVPixelBufferLockBaseAddress(src, [])
        let srcBase = try #require(CVPixelBufferGetBaseAddress(src)).assumingMemoryBound(to: UInt8.self)
        let srcStride = CVPixelBufferGetBytesPerRow(src)
        for y in 0..<16 {
            let row = srcBase.advanced(by: y * srcStride)
            for x in 0..<16 {
                let val: UInt8 = x < 8 ? 64 : 192
                row[x * 4 + 0] = val
                row[x * 4 + 1] = val
                row[x * 4 + 2] = val
                row[x * 4 + 3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(src, [])

        #expect(renderer.renderOffscreenPixelBuffer(source: src, destination: dst))

        CVPixelBufferLockBaseAddress(dst, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(dst, .readOnly) }
        let dstBase = try #require(CVPixelBufferGetBaseAddress(dst)).assumingMemoryBound(to: UInt8.self)
        let dstStride = CVPixelBufferGetBytesPerRow(dst)
        let leftG = Int(dstBase.advanced(by: 8 * dstStride + 3 * 4)[1])
        let rightG = Int(dstBase.advanced(by: 8 * dstStride + 12 * 4)[1])
        #expect(leftG < 12)
        #expect(rightG > 243)
    }

    @Test("Bicubic scaling clamps taps inside overscan crop bounds without black-bar edge bleed")
    func bicubicOverscanClampsWithoutEdgeBleed() throws {
        let renderer = try #require(MetalRenderer())
        renderer.setAspectRatioOverride(.anamorphic16x9)
        renderer.setOverscan(x: 0, y: 0)
        renderer.setScalingFilter(.bicubic)

        let width = 128
        let height = 72
        let attrs = [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        var srcBuf: CVPixelBuffer?
        var dstBuf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs, &srcBuf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs, &dstBuf) == kCVReturnSuccess)
        let src = try #require(srcBuf)
        let dst = try #require(dstBuf)

        // Black pillarbox bars [0..<16] & [112..<128], solid bright white [16..<112]
        CVPixelBufferLockBaseAddress(src, [])
        let srcBase = try #require(CVPixelBufferGetBaseAddress(src)).assumingMemoryBound(to: UInt8.self)
        let srcStride = CVPixelBufferGetBytesPerRow(src)
        for y in 0..<height {
            let row = srcBase.advanced(by: y * srcStride)
            for x in 0..<width {
                let val: UInt8 = (x >= 16 && x < 112) ? 240 : 0
                row[x * 4 + 0] = val
                row[x * 4 + 1] = val
                row[x * 4 + 2] = val
                row[x * 4 + 3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(src, [])

        #expect(renderer.renderOffscreenPixelBuffer(source: src, destination: dst))

        CVPixelBufferLockBaseAddress(dst, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(dst, .readOnly) }
        let dstBase = try #require(CVPixelBufferGetBaseAddress(dst)).assumingMemoryBound(to: UInt8.self)
        let dstStride = CVPixelBufferGetBytesPerRow(dst)
        let edgeLeftG = Int(dstBase.advanced(by: 36 * dstStride + 0 * 4)[1])
        let edgeRightG = Int(dstBase.advanced(by: 36 * dstStride + (width - 1) * 4)[1])
        #expect(edgeLeftG > 230)
        #expect(edgeRightG > 230)
    }

    // MARK: - Battle Tests (Extreme & Concurrent Edge Cases)

    @Test("Battle: AudioRingBuffer & PCM converter survive NaN/Inf poisoning, overflow frameCounts, and concurrent stress")
    func battleAudioPoisoningAndConcurrency() async {
        // 1. NaN, +Inf, -Inf, and huge amplitude samples at muted (0.0), unity (1.0), and 200% boost (2.0)
        let ring = AudioRingBuffer(capacityFrames: 4096, prebufferFrames: 64, maxBufferedFrames: 1024, targetClampFrames: 256)
        var poisoned = [Float](repeating: 0, count: 512 * 2)
        for i in 0..<512 {
            switch i % 6 {
            case 0: poisoned[i * 2] = .nan; poisoned[i * 2 + 1] = .signalingNaN
            case 1: poisoned[i * 2] = .infinity; poisoned[i * 2 + 1] = -.infinity
            case 2: poisoned[i * 2] = 1e20; poisoned[i * 2 + 1] = -1e20
            case 3: poisoned[i * 2] = .leastNonzeroMagnitude; poisoned[i * 2 + 1] = -.leastNonzeroMagnitude
            case 4: poisoned[i * 2] = 0.99; poisoned[i * 2 + 1] = -0.99
            default: poisoned[i * 2] = 0.5; poisoned[i * 2 + 1] = -0.5
            }
        }

        for gain: Float in [0.0, 1.0, 2.0] {
            ring.clear()
            poisoned.withUnsafeBufferPointer { ptr in
                ring.writeInterleavedStereo(from: ptr.baseAddress!, frameCount: 512)
            }
            var left = [Float](repeating: .nan, count: 256)
            var right = [Float](repeating: .nan, count: 256)
            let peak = ring.readNonInterleaved(left: &left, right: &right, frameCount: 256, gain: gain)
            #expect(peak.isFinite && peak >= 0 && peak <= 1.0)
            for i in 0..<256 {
                #expect(left[i].isFinite && abs(left[i]) <= 1.0)
                #expect(right[i].isFinite && abs(right[i]) <= 1.0)
            }
        }

        // 2. Degenerate ring buffer config clamps cleanly without crashing
        let tinyRing = AudioRingBuffer(capacityFrames: 0, prebufferFrames: 999, maxBufferedFrames: 999, targetClampFrames: 999)
        var oneFrame: [Float] = [0.5, -0.5]
        tinyRing.writeInterleavedStereo(from: &oneFrame, frameCount: 1)
        var outL: [Float] = [0]
        var outR: [Float] = [0]
        _ = tinyRing.readNonInterleaved(left: &outL, right: &outR, frameCount: 1, gain: 1.0)
        #expect(outL[0].isFinite && outR[0].isFinite)

        // 3. Malformed PCM inputs (overflowing frameCount, zero channels, truncated byte size) must not OOM or crash
        var tinyPCM: [Int16] = [100, -100, 200, -200]
        var dest: [Float] = []
        tinyPCM.withUnsafeMutableBytes { raw in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            )
            let abl = UnsafeMutableAudioBufferListPointer(&list)
            var asbd = AudioStreamBasicDescription(
                mSampleRate: 48000,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 4,
                mFramesPerPacket: 1,
                mBytesPerFrame: 4,
                mChannelsPerFrame: 2,
                mBitsPerChannel: 16,
                mReserved: 0
            )
            // Overflowing / absurd frameCount must fail bounds check BEFORE allocating `dest`
            #expect(!AudioEngine.convertPCMToStereoFloat(abl: abl, asbd: asbd, frameCount: Int.max / 2, into: &dest))
            #expect(dest.isEmpty)
            #expect(!AudioEngine.convertPCMToStereoFloat(abl: abl, asbd: asbd, frameCount: 100_000, into: &dest))
            #expect(dest.isEmpty)
            // Zero channels rejected
            asbd.mChannelsPerFrame = 0
            #expect(!AudioEngine.convertPCMToStereoFloat(abl: abl, asbd: asbd, frameCount: 1, into: &dest))
        }

        // 4. AudioEngine non-finite volume clamping
        let audioEngine = AudioEngine()
        audioEngine.volume = .nan
        #expect(audioEngine.volume == 1.0)
        audioEngine.volume = .infinity
        #expect(audioEngine.volume == 1.0)
        audioEngine.volume = -10.0
        #expect(audioEngine.volume == 0.0)
        audioEngine.volume = 5.0
        #expect(audioEngine.volume == 2.0)

        // 5. Concurrent writer + reader + delay-changer stress test
        let stressRing = AudioRingBuffer()
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                let chunk = [Float](repeating: 0.25, count: 256 * 2)
                for _ in 0..<400 {
                    chunk.withUnsafeBufferPointer { ptr in
                        stressRing.writeInterleavedStereo(from: ptr.baseAddress!, frameCount: 256)
                    }
                }
                return true
            }
            group.addTask {
                var l = [Float](repeating: 0, count: 256)
                var r = [Float](repeating: 0, count: 256)
                for i in 0..<400 {
                    let g: Float = (i % 7 == 0) ? 0.0 : 1.5
                    let p = stressRing.readNonInterleaved(left: &l, right: &r, frameCount: 256, gain: g)
                    if !p.isFinite { return false }
                }
                return true
            }
            group.addTask {
                for i in 0..<100 {
                    stressRing.setDelayFrames((i % 5) * 2400)
                    if i % 25 == 0 { stressRing.clear() }
                }
                return true
            }
            for await ok in group {
                #expect(ok)
            }
        }
    }

    @Test("Battle: MetalRenderer survives every pixel format, stacked effects, extreme dimensions, and concurrent paths")
    func battleMetalRendererFullPipelineChaos() async throws {
        let renderer = try #require(MetalRenderer())
        let attrs = [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary

        // Stack every built-in effect + custom LUT + custom Metal shader simultaneously
        let cubeText = """
        LUT_3D_SIZE 2
        DOMAIN_MIN 0.0 0.0 0.0
        DOMAIN_MAX 1.0 1.0 1.0
        0 0 0
        1 0 0
        0 1 0
        1 1 0
        0 0 1
        1 0 1
        0 1 1
        1 1 1
        """
        let lutURL = FileManager.default.temporaryDirectory.appendingPathComponent("battle-lut-\(UUID().uuidString).cube")
        try cubeText.write(to: lutURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: lutURL) }
        try renderer.loadCubeLUT(url: lutURL)

        let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;
        struct VertexOut { float4 position [[position]]; float2 texCoord; };
        struct CustomEffectUniforms { float intensity; float time; float2 resolution; };
        fragment float4 fragmentCustomEffect(
            VertexOut in [[stage_in]],
            texture2d<float> inputTex [[texture(0)]],
            constant CustomEffectUniforms& u [[buffer(0)]]
        ) {
            constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
            float4 c = inputTex.sample(s, in.texCoord);
            return float4(mix(c.rgb, c.bgr, clamp(u.intensity, 0.0, 1.0)), 1.0);
        }
        """
        let shaderURL = FileManager.default.temporaryDirectory.appendingPathComponent("battle-fx-\(UUID().uuidString).metal")
        try shaderSource.write(to: shaderURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: shaderURL) }
        try renderer.loadCustomMetalShader(url: shaderURL)

        var allEffects = EffectSettings()
        allEffects.crtScanlinesEnabled = true
        allEffects.crtPhosphorEnabled = true
        allEffects.lcdGridEnabled = true
        allEffects.monochromeEnabled = true
        allEffects.vividEnabled = true
        allEffects.pictureEnabled = true
        allEffects.pictureBrightness = 0.15
        allEffects.pictureContrast = 1.2
        allEffects.pictureGamma = 0.9
        allEffects.pictureSaturation = 1.3
        allEffects.transformEnabled = true
        allEffects.rotationQuarterTurns = 1
        allEffects.flipHorizontal = true
        allEffects.flipVertical = true
        allEffects.lcdGhostingEnabled = true
        allEffects.customCubeEnabled = true
        allEffects.customMetalEnabled = true

        let display = DisplaySettings(
            scalingMode: .fit,
            aspectRatioOverride: .anamorphic16x9,
            overscanX: 0.12,
            overscanY: 0.10,
            deinterlaceMode: .bob,
            scalingFilter: renderer.isMetalFXSupported ? .metalFX : .bicubic,
            colorRangeOverride: .auto,
            colorSpaceMode: .auto,
            compositeFilter: .strong,
            effects: allEffects,
            vsyncEnabled: false
        )
        renderer.apply(display, edrHeadroom: 2.0)

        // 1. Exercise every zero-copy pixel format through offscreen BGRA + HDR RGBA16F + snapshot
        var dstBGRA: CVPixelBuffer?
        var dstHDR: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 128, 72, kCVPixelFormatType_32BGRA, attrs, &dstBGRA) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 128, 72, kCVPixelFormatType_64RGBAHalf, attrs, &dstHDR) == kCVReturnSuccess)
        let sdrOut = try #require(dstBGRA)
        let hdrOut = try #require(dstHDR)

        for fmt in PixelFormatClassifier.zeroCopySupportedFormats {
            var srcBuf: CVPixelBuffer?
            let status = CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, fmt, attrs, &srcBuf)
            guard status == kCVReturnSuccess, let src = srcBuf else { continue }
            #expect(renderer.renderOffscreenPixelBuffer(source: src, destination: sdrOut))
            #expect(renderer.renderOffscreenPixelBuffer(source: src, destination: hdrOut))
            let snap = renderer.renderSnapshotCGImage(pixelBuffer: src)
            #expect(snap != nil)
        }

        // 2. Tiny (2x2) and anisotropic (64x64 -> 256x32) targets with MetalFX & every scaling mode
        var tinySrc: CVPixelBuffer?
        var anisoDst: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 2, 2, kCVPixelFormatType_32BGRA, attrs, &tinySrc) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 256, 32, kCVPixelFormatType_32BGRA, attrs, &anisoDst) == kCVReturnSuccess)
        #expect(renderer.renderOffscreenPixelBuffer(source: try #require(tinySrc), destination: try #require(anisoDst)))

        // 3. Concurrent recording + snapshot + live config mutation (separate CVMetalTextureCache per path)
        var sharedSrcBuf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs, &sharedSrcBuf) == kCVReturnSuccess)
        nonisolated(unsafe) let sharedSrc = try #require(sharedSrcBuf)
        nonisolated(unsafe) let concurrentDst = sdrOut

        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for _ in 0..<20 {
                    if !renderer.renderOffscreenPixelBuffer(source: sharedSrc, destination: concurrentDst) {
                        return false
                    }
                }
                return true
            }
            group.addTask {
                for _ in 0..<20 {
                    if renderer.renderSnapshotCGImage(pixelBuffer: sharedSrc) == nil {
                        return false
                    }
                }
                return true
            }
            group.addTask {
                for i in 0..<20 {
                    var mutated = display
                    mutated.colorSpaceMode = ColorSpaceMode.allCases[i % ColorSpaceMode.allCases.count]
                    mutated.scalingMode = ScalingMode.allCases[i % ScalingMode.allCases.count]
                    mutated.deinterlaceMode = DeinterlaceMode.allCases[i % DeinterlaceMode.allCases.count]
                    mutated.effects.rotationQuarterTurns = i % 4
                    mutated.overscanX = (i % 2 == 0) ? -1.0 : 5.0 // out-of-range must clamp cleanly
                    renderer.apply(mutated, edrHeadroom: Float(i % 3))
                }
                return true
            }
            for await ok in group {
                #expect(ok)
            }
        }
    }

    @Test("Battle: RecordingManager survives zero-frame cancel, duplicate/backwards PTS, double start, and read-only folder")
    func battleRecordingManagerEdgeCases() async throws {
        let manager = RecordingManager()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-rec-battle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var rawConfig = RecordingConfig()
        rawConfig.codec = .h264
        rawConfig.includeAudio = false
        rawConfig.includeEffectsInRecordings = false
        rawConfig.customDirectory = tempDir

        // 1. Start and immediately stop before any frame arrives -> returns nil and leaves no orphan file
        let firstURL = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
            manager.startRecording(width: 64, height: 64, hasAudio: false, config: rawConfig) { result in
                cont.resume(with: result)
            }
        }
        let cancelledResult = await withCheckedContinuation { (cont: CheckedContinuation<URL?, Never>) in
            manager.stopRecording { url in cont.resume(returning: url) }
        }
        #expect(cancelledResult == nil)
        #expect(!FileManager.default.fileExists(atPath: firstURL.path))
        #expect(!manager.hasActiveOrFinalizingRecording)

        // 2. Start raw recording, attempt double-start (must fail cleanly), then feed valid + duplicate + backwards PTS
        _ = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
            manager.startRecording(width: 64, height: 64, hasAudio: false, config: rawConfig) { result in
                cont.resume(with: result)
            }
        }
        let doubleStartFailed: Bool = await withCheckedContinuation { cont in
            manager.startRecording(width: 64, height: 64, hasAudio: false, config: rawConfig) { result in
                if case .failure = result { cont.resume(returning: true) } else { cont.resume(returning: false) }
            }
        }
        #expect(doubleStartFailed)

        func makeSample(ptsSeconds: Double) throws -> CMSampleBuffer {
            var pb: CVPixelBuffer?
            #expect(CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA, nil, &pb) == kCVReturnSuccess)
            let pixelBuffer = try #require(pb)
            var fmtDesc: CMVideoFormatDescription?
            #expect(CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &fmtDesc) == noErr)
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: 60),
                presentationTimeStamp: CMTime(seconds: ptsSeconds, preferredTimescale: 600),
                decodeTimeStamp: .invalid
            )
            var sb: CMSampleBuffer?
            #expect(CMSampleBufferCreateReadyWithImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pixelBuffer,
                formatDescription: try #require(fmtDesc),
                sampleTiming: &timing,
                sampleBufferOut: &sb
            ) == noErr)
            return try #require(sb)
        }

        // Feed increasing, duplicate, backwards, then increasing again
        manager.appendVideoSampleBuffer(try makeSample(ptsSeconds: 1.00))
        try? await Task.sleep(for: .milliseconds(30))
        manager.appendVideoSampleBuffer(try makeSample(ptsSeconds: 1.00)) // duplicate -> dropped cleanly
        manager.appendVideoSampleBuffer(try makeSample(ptsSeconds: 0.90)) // backwards -> dropped cleanly
        try? await Task.sleep(for: .milliseconds(30))
        manager.appendVideoSampleBuffer(try makeSample(ptsSeconds: 1.05))
        manager.appendVideoSampleBuffer(try makeSample(ptsSeconds: 1.10))

        let savedURL = await withCheckedContinuation { (cont: CheckedContinuation<URL?, Never>) in
            manager.stopRecording { url in cont.resume(returning: url) }
        }
        let finalURL = try #require(savedURL)
        #expect(FileManager.default.fileExists(atPath: finalURL.path))
        #expect(manager.droppedVideoFrameCount >= 2)

        // 3. Unwritable directory fails gracefully without sticking busy state
        let readOnlyDir = tempDir.appendingPathComponent("readonly", isDirectory: true)
        try FileManager.default.createDirectory(at: readOnlyDir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: readOnlyDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: readOnlyDir.path) }

        var roConfig = rawConfig
        roConfig.customDirectory = readOnlyDir
        let roFailed: Bool = await withCheckedContinuation { cont in
            manager.startRecording(width: 64, height: 64, hasAudio: false, config: roConfig) { result in
                if case .failure = result { cont.resume(returning: true) } else { cont.resume(returning: false) }
            }
        }
        #expect(roFailed)
        #expect(!manager.hasActiveOrFinalizingRecording)
    }

    @Test("Battle: ReplayBufferManager survives rapid start/stop/save storms without deadlocking or leaking stale segments")
    func battleReplayBufferStartStopSaveStorm() async throws {
        let replay = ReplayBufferManager(segmentDurationSeconds: 1.0)
        let outDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-replay-storm-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outDir) }

        var cfg = RecordingConfig()
        cfg.includeAudio = false

        // Trigger save while disarmed -> immediate clean failure
        let disarmedFailed: Bool = await withCheckedContinuation { cont in
            replay.saveReplay(to: outDir) { result in
                if case .failure = result { cont.resume(returning: true) } else { cont.resume(returning: false) }
            }
        }
        #expect(disarmedFailed)
        #expect(!replay.hasActiveExport)

        // Rapid start -> save -> immediate stop -> restart storm: every save completion must fire and whenIdle must resolve
        for round in 0..<3 {
            replay.start(width: 64, height: 64, hasAudio: false, durationSeconds: 15, config: cfg)
            let saveDone: Bool = await withCheckedContinuation { cont in
                replay.saveReplay(to: outDir) { _ in
                    cont.resume(returning: true)
                }
                if round < 2 {
                    replay.stop()
                }
            }
            #expect(saveDone)
        }
        replay.stop()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            replay.whenIdle { cont.resume() }
        }
        #expect(!replay.hasActiveExport)
    }

    @Test("Battle: LUT Latin-1/degenerate domains, invalid custom shaders, corrupt JSON, and compensator toggle")
    @MainActor
    func battleParsersCorruptStateAndCompensatorToggle() throws {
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

    @Test("Bicubic chroma upsampling and contrast-adaptive sharpness persist and render cleanly")
    func sharpnessAndBicubicChroma() throws {
        // 1. DisplaySettings round-trip & clamping
        let settings = DisplaySettings(
            scalingFilter: .bicubic,
            sharpness: 0.65
        )
        let data = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(DisplaySettings.self, from: data)
        #expect(abs(decoded.sharpness - 0.65) < 0.0001)

        let clampedJSON = Data(#"{"sharpness": 3.5}"#.utf8)
        let clamped = try JSONDecoder().decode(DisplaySettings.self, from: clampedJSON)
        #expect(clamped.sharpness == 1.0)

        // 2. MetalRenderer renders NV12 (Bicubic chroma + Sharpness) and BGRA (Sharpness)
        let renderer = try #require(MetalRenderer())
        let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]]

        var nv12Buf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(
            kCFAllocatorDefault, 160, 120,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            attrs as CFDictionary, &nv12Buf
        ) == kCVReturnSuccess)
        let nv12 = try #require(nv12Buf)
        CVPixelBufferLockBaseAddress(nv12, [])
        if let yBase = CVPixelBufferGetBaseAddressOfPlane(nv12, 0),
           let uvBase = CVPixelBufferGetBaseAddressOfPlane(nv12, 1) {
            let yStride = CVPixelBufferGetBytesPerRowOfPlane(nv12, 0)
            let uvStride = CVPixelBufferGetBytesPerRowOfPlane(nv12, 1)
            for row in 0..<120 {
                let yPtr = yBase.advanced(by: row * yStride).assumingMemoryBound(to: UInt8.self)
                for col in 0..<160 {
                    yPtr[col] = (col + row < 140) ? 200 : 40
                }
            }
            for row in 0..<60 {
                let uvPtr = uvBase.advanced(by: row * uvStride).assumingMemoryBound(to: UInt8.self)
                for col in 0..<80 {
                    uvPtr[col * 2] = 90
                    uvPtr[col * 2 + 1] = (col < 40) ? 220 : 60
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(nv12, [])

        var bgraBuf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(
            kCFAllocatorDefault, 160, 120,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary, &bgraBuf
        ) == kCVReturnSuccess)
        let bgra = try #require(bgraBuf)
        CVPixelBufferLockBaseAddress(bgra, [])
        if let base = CVPixelBufferGetBaseAddress(bgra) {
            let stride = CVPixelBufferGetBytesPerRow(bgra)
            for row in 0..<120 {
                let ptr = base.advanced(by: row * stride).assumingMemoryBound(to: UInt8.self)
                for col in 0..<160 {
                    let bright: UInt8 = (col > row) ? 240 : 20
                    ptr[col * 4] = bright
                    ptr[col * 4 + 1] = bright / 2
                    ptr[col * 4 + 2] = 255 - bright / 2
                    ptr[col * 4 + 3] = 255
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(bgra, [])

        var outBuf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(
            kCFAllocatorDefault, 320, 240,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary, &outBuf
        ) == kCVReturnSuccess)
        let dst = try #require(outBuf)

        func readBGRA(_ pb: CVPixelBuffer) -> [UInt8] {
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
            let w = CVPixelBufferGetWidth(pb)
            let h = CVPixelBufferGetHeight(pb)
            let stride = CVPixelBufferGetBytesPerRow(pb)
            guard let base = CVPixelBufferGetBaseAddress(pb) else { return [] }
            var out = [UInt8](repeating: 0, count: w * h * 4)
            for row in 0..<h {
                let src = base.advanced(by: row * stride).assumingMemoryBound(to: UInt8.self)
                _ = out.withUnsafeMutableBufferPointer { dstPtr in
                    memcpy(dstPtr.baseAddress!.advanced(by: row * w * 4), src, w * 4)
                }
            }
            return out
        }

        // Compare sharpness 0 vs 0.75 on NV12: edge changes, flat regions unchanged, no halo beyond ±0.04.
        renderer.apply(DisplaySettings(scalingFilter: .bicubic, sharpness: 0.0), edrHeadroom: 1.0)
        #expect(renderer.renderOffscreenPixelBuffer(source: nv12, destination: dst))
        let nv12BasePixels = readBGRA(dst)

        renderer.apply(DisplaySettings(scalingFilter: .bicubic, sharpness: 0.75), edrHeadroom: 1.0)
        #expect(renderer.renderOffscreenPixelBuffer(source: nv12, destination: dst))
        let nv12SharpPixels = readBGRA(dst)

        var edgeDiffCount = 0
        for row in 20..<220 {
            for col in 20..<300 {
                let idx = (row * 320 + col) * 4
                let dR = abs(Int(nv12SharpPixels[idx + 2]) - Int(nv12BasePixels[idx + 2]))
                if abs(col - row) <= 8 && dR >= 3 {
                    edgeDiffCount += 1
                }
            }
        }
        #expect(edgeDiffCount >= 10)

        // Flat regions far from the diagonal edge and chroma split should be unchanged (within ±2/255).
        for (row, col) in [(20, 280), (220, 20)] {
            let idx = (row * 320 + col) * 4
            for ch in 0..<3 {
                #expect(abs(Int(nv12SharpPixels[idx + ch]) - Int(nv12BasePixels[idx + ch])) <= 2)
            }
        }

        // BGRA sharpness 0 vs 0.60: edge changes, flat regions unchanged, and no channel halos beyond ±0.04 (+GPU tol).
        renderer.apply(DisplaySettings(scalingFilter: .bicubic, sharpness: 0.0), edrHeadroom: 1.0)
        #expect(renderer.renderOffscreenPixelBuffer(source: bgra, destination: dst))
        let bgraBasePixels = readBGRA(dst)

        renderer.apply(DisplaySettings(scalingFilter: .bicubic, sharpness: 0.60), edrHeadroom: 1.0)
        #expect(renderer.renderOffscreenPixelBuffer(source: bgra, destination: dst))
        let bgraSharpPixels = readBGRA(dst)

        var bgraEdgeDiff = 0
        for row in 20..<220 {
            for col in 20..<300 {
                let idx = (row * 320 + col) * 4
                let dB = abs(Int(bgraSharpPixels[idx]) - Int(bgraBasePixels[idx]))
                if abs(col - row) <= 8 && dB >= 3 {
                    bgraEdgeDiff += 1
                }
            }
        }
        #expect(bgraEdgeDiff > 50)
        for (row, col) in [(20, 280), (220, 20)] {
            let idx = (row * 320 + col) * 4
            for ch in 0..<3 {
                #expect(abs(Int(bgraSharpPixels[idx + ch]) - Int(bgraBasePixels[idx + ch])) <= 2)
            }
        }
        // Check halo bound along the diagonal edge: sharpened value stays within 3x3 base neighbor min/max ± (0.04 * 255 + 4).
        let haloAllowance = Int((0.04 * 255.0).rounded()) + 4
        for row in 40..<200 {
            let col = row
            var chMin = [255, 255, 255]
            var chMax = [0, 0, 0]
            for dr in -2...2 {
                for dc in -2...2 {
                    let nIdx = ((row + dr) * 320 + (col + dc)) * 4
                    for ch in 0..<3 {
                        chMin[ch] = min(chMin[ch], Int(bgraBasePixels[nIdx + ch]))
                        chMax[ch] = max(chMax[ch], Int(bgraBasePixels[nIdx + ch]))
                    }
                }
            }
            let cIdx = (row * 320 + col) * 4
            for ch in 0..<3 {
                let v = Int(bgraSharpPixels[cIdx + ch])
                #expect(v >= max(0, chMin[ch] - haloAllowance))
                #expect(v <= min(255, chMax[ch] + haloAllowance))
            }
        }
    }

    @Test("Stage A NV12 chroma matches direct Pixel path when Pixel filter + Blend deinterlace is active")
    func stageANV12PixelChromaParity() throws {
        guard let renderer = MetalRenderer() else { return }

        let attrs: [String: Any] = [kCVPixelBufferMetalCompatibilityKey as String: true]
        var nv12Buf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(
            kCFAllocatorDefault, 160, 120,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            attrs as CFDictionary, &nv12Buf
        ) == kCVReturnSuccess)
        let nv12 = try #require(nv12Buf)
        CVPixelBufferLockBaseAddress(nv12, [])
        if let yBase = CVPixelBufferGetBaseAddressOfPlane(nv12, 0),
           let uvBase = CVPixelBufferGetBaseAddressOfPlane(nv12, 1) {
            let yStride = CVPixelBufferGetBytesPerRowOfPlane(nv12, 0)
            let uvStride = CVPixelBufferGetBytesPerRowOfPlane(nv12, 1)
            for row in 0..<120 {
                let yPtr = yBase.advanced(by: row * yStride).assumingMemoryBound(to: UInt8.self)
                for col in 0..<160 {
                    yPtr[col] = 160
                }
            }
            for row in 0..<60 {
                let uvPtr = uvBase.advanced(by: row * uvStride).assumingMemoryBound(to: UInt8.self)
                for col in 0..<80 {
                    // Alternating vertical chroma stripes (identical across rows so Blend deinterlace is a no-op).
                    let stripe = (col / 2) % 2 == 0
                    uvPtr[col * 2] = stripe ? 60 : 210
                    uvPtr[col * 2 + 1] = stripe ? 210 : 60
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(nv12, [])

        var outBuf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(
            kCFAllocatorDefault, 160, 120,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary, &outBuf
        ) == kCVReturnSuccess)
        let dst = try #require(outBuf)

        func readBGRA(_ pb: CVPixelBuffer) -> [UInt8] {
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
            let w = CVPixelBufferGetWidth(pb)
            let h = CVPixelBufferGetHeight(pb)
            let stride = CVPixelBufferGetBytesPerRow(pb)
            guard let base = CVPixelBufferGetBaseAddress(pb) else { return [] }
            var out = [UInt8](repeating: 0, count: w * h * 4)
            for row in 0..<h {
                let src = base.advanced(by: row * stride).assumingMemoryBound(to: UInt8.self)
                _ = out.withUnsafeMutableBufferPointer { dstPtr in
                    memcpy(dstPtr.baseAddress!.advanced(by: row * w * 4), src, w * 4)
                }
            }
            return out
        }

        renderer.apply(DisplaySettings(deinterlaceMode: .off, scalingFilter: .pixel), edrHeadroom: 1.0)
        #expect(renderer.renderOffscreenPixelBuffer(source: nv12, destination: dst))
        let directPixels = readBGRA(dst)

        renderer.apply(DisplaySettings(deinterlaceMode: .blend, scalingFilter: .pixel), edrHeadroom: 1.0)
        #expect(renderer.renderOffscreenPixelBuffer(source: nv12, destination: dst))
        let stageAPixels = readBGRA(dst)

        var maxDiff = 0
        for i in 0..<directPixels.count {
            maxDiff = max(maxDiff, abs(Int(directPixels[i]) - Int(stageAPixels[i])))
        }
        #expect(maxDiff <= 1)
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

    @Test("Replay stale directory sweep removes dead old sessions and preserves live or recent ones")
    func replayStaleDirectorySweep() throws {
        let fm = FileManager.default
        let tmpRoot = fm.temporaryDirectory.appendingPathComponent("PrismSweepTest-\(UUID().uuidString)", isDirectory: true)
        let replayRoot = tmpRoot.appendingPathComponent("PrismReplay", isDirectory: true)
        defer { try? fm.removeItem(at: tmpRoot) }

        let deadOldDir = replayRoot.appendingPathComponent("dead-old", isDirectory: true)
        let aliveOldDir = replayRoot.appendingPathComponent("alive-old", isDirectory: true)
        let recentDir = replayRoot.appendingPathComponent("recent", isDirectory: true)
        let oldExportDir = tmpRoot.appendingPathComponent("PrismReplayExport-old", isDirectory: true)

        for dir in [deadOldDir, aliveOldDir, recentDir, oldExportDir] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        // Write our own PID to aliveOldDir so liveness check keeps it even when aged.
        try "\(ProcessInfo.processInfo.processIdentifier)".write(
            to: aliveOldDir.appendingPathComponent("owner.pid"),
            atomically: true,
            encoding: .utf8
        )
        let twoHoursAgo = Date().addingTimeInterval(-7200)
        for dir in [deadOldDir, aliveOldDir, oldExportDir] {
            try fm.setAttributes([.modificationDate: twoHoursAgo], ofItemAtPath: dir.path)
            if let children = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                for child in children {
                    try fm.setAttributes([.modificationDate: twoHoursAgo], ofItemAtPath: child.path)
                }
            }
        }

        ReplayBufferManager.sweepStaleReplayDirectories(
            excluding: nil,
            maxAgeSeconds: 3600,
            baseDirectory: tmpRoot
        )

        #expect(!fm.fileExists(atPath: deadOldDir.path))
        #expect(!fm.fileExists(atPath: oldExportDir.path))
        #expect(fm.fileExists(atPath: aliveOldDir.path))
        #expect(fm.fileExists(atPath: recentDir.path))
    }

    @Test("Critical memory pressure suspends Instant Replay for session and auto-resumes after stable normal pressure")
    @MainActor
    func criticalMemoryPressureSuspendsAndResumesInstantReplay() async {
        let engine = CaptureEngine()
        engine.replayBufferEnabled = false
        engine.handleMemoryPressureEvent(.critical)
        #expect(!engine.isReplaySuspendedForMemoryPressure)
        #expect(engine.notices.isEmpty)

        // Critical pressure suspends replay without overwriting the saved preference.
        engine.replayBufferEnabled = true
        engine.handleMemoryPressureEvent(.critical)
        #expect(engine.replayBufferEnabled)
        #expect(engine.isReplaySuspendedForMemoryPressure)
        #expect(engine.notices.contains { $0.source == .replay && $0.severity == .warning && $0.message.localizedCaseInsensitiveContains("memory pressure") })

        // Pressing Save Instant Replay while paused posts an explanatory notice instead of doing nothing silently.
        engine.clearNotices(for: .replay)
        engine.saveInstantReplay()
        #expect(engine.notices.contains { $0.source == .replay && $0.severity == .warning && $0.message.localizedCaseInsensitiveContains("paused") })

        // A warning event during the normal recovery window cancels auto-resume.
        engine.handleMemoryPressureEvent(.normal, recoveryDelay: .milliseconds(80))
        engine.handleMemoryPressureEvent(.warning)
        try? await Task.sleep(for: .milliseconds(120))
        #expect(engine.isReplaySuspendedForMemoryPressure)

        // Sustained normal pressure resumes Instant Replay and posts an info notice.
        engine.handleMemoryPressureEvent(.normal, recoveryDelay: .milliseconds(40))
        try? await Task.sleep(for: .milliseconds(100))
        #expect(!engine.isReplaySuspendedForMemoryPressure)
        #expect(engine.replayBufferEnabled)
        #expect(engine.notices.contains { $0.source == .replay && $0.severity == .info && $0.message.localizedCaseInsensitiveContains("resumed") })
    }

    @Test("AudioRingBuffer defaults to 1536/1920 for lowest latency and conceals slow-clock drift without clicks", .timeLimit(.minutes(5)))
    func audioRingBufferSlowClockRewindConcealment() {
        // Verify R2 defaults: maxBufferedFrames = 1920, targetClampFrames = 1536.
        do {
            let defaultRing = AudioRingBuffer()
            let buf1920 = [Float](repeating: 0.25, count: 1920 * 2)
            buf1920.withUnsafeBufferPointer { ptr in
                defaultRing.writeInterleavedStereo(from: ptr.baseAddress!, frameCount: 1920)
            }
            #expect(defaultRing.bufferedFrames == 1920)
            #expect(defaultRing.diagnostics.driftDrops == 0)

            let oneFrame: [Float] = [0.25, 0.25]
            oneFrame.withUnsafeBufferPointer { ptr in
                defaultRing.writeInterleavedStereo(from: ptr.baseAddress!, frameCount: 1)
            }
            #expect(defaultRing.bufferedFrames == 1536)
            #expect(defaultRing.diagnostics.driftDrops == 1)
        }

        // Deterministic 30-minute simulation at -100 ppm and -300 ppm (1024-frame writes, 512-frame reads).
        // 440 Hz and 2500 Hz at 48 kHz are jointly periodic every lcm(1200, 480) = 2400 frames, so a
        // precomputed table of 2400 + 1024 interleaved frames gives the exact continuous waveform with
        // zero per-frame sin() overhead in debug builds.
        let sampleRate = 48_000.0
        let writeFrames = 1024
        let readFrames = 512
        let durationSeconds = 30.0 * 60.0
        let periodFrames = 2400
        let omega1 = 2.0 * Double.pi * 440.0 / sampleRate
        let omega2 = 2.0 * Double.pi * 2500.0 / sampleRate
        var toneTable = [Float](repeating: 0, count: (periodFrames + writeFrames) * 2)
        for i in 0..<(periodFrames + writeFrames) {
            let n = Double(i % periodFrames)
            let s = Float(0.5 * sin(omega1 * n) + 0.1 * sin(omega2 * n))
            toneTable[i * 2] = s
            toneTable[i * 2 + 1] = s
        }

        for ppm in [-100.0, -300.0] {
            let ring = AudioRingBuffer()
            let readerInterval = Double(readFrames) / sampleRate
            let writerInterval = (Double(writeFrames) / sampleRate) / (1.0 + ppm * 1e-6)

            var left = [Float](repeating: 0, count: readFrames)
            var right = [Float](repeating: 0, count: readFrames)
            var tableOffset = 0

            toneTable.withUnsafeBufferPointer { tonePtr in
                let toneBase = tonePtr.baseAddress!
                left.withUnsafeMutableBufferPointer { lPtr in
                    right.withUnsafeMutableBufferPointer { rPtr in
                        let lBase = lPtr.baseAddress!
                        let rBase = rPtr.baseAddress!

                        // Prime the ring with an initial write at t = 0.
                        ring.writeInterleavedStereo(from: toneBase, frameCount: writeFrames)
                        tableOffset = writeFrames % periodFrames

                        var nextWriteTime = writerInterval
                        var nextReadTime = readerInterval
                        var hasPrevSample = false
                        var prevL: Float = 0
                        var maxStep: Float = 0
                        var lastRewindCount: UInt64 = 0

                        while nextReadTime <= durationSeconds {
                            if nextWriteTime <= nextReadTime {
                                ring.writeInterleavedStereo(from: toneBase.advanced(by: tableOffset * 2), frameCount: writeFrames)
                                tableOffset += writeFrames
                                if tableOffset >= periodFrames { tableOffset -= periodFrames }
                                nextWriteTime += writerInterval
                            } else {
                                _ = ring.readNonInterleaved(
                                    left: lBase,
                                    right: rBase,
                                    frameCount: readFrames,
                                    gain: 1.0
                                )
                                // Always check the quantum boundary step, and scan the full quantum on
                                // rewinds (plus the first few quanta) to keep debug test runtime fast.
                                let curRewinds = ring.diagnostics.rewindCount
                                if hasPrevSample {
                                    let boundaryStep = abs(lBase[0] - prevL)
                                    if boundaryStep > maxStep { maxStep = boundaryStep }
                                } else {
                                    hasPrevSample = true
                                }
                                if curRewinds != lastRewindCount {
                                    lastRewindCount = curRewinds
                                    var p = lBase[0]
                                    for i in 1..<readFrames {
                                        let v = lBase[i]
                                        let step = abs(v - p)
                                        if step > maxStep { maxStep = step }
                                        p = v
                                    }
                                }
                                prevL = lBase[readFrames - 1]
                                nextReadTime += readerInterval
                            }
                        }

                        let diag = ring.diagnostics
                        #expect(diag.underruns == 0, "Expected 0 underruns at \(ppm) ppm, got \(diag.underruns)")
                        #expect(diag.rewindCount > 0, "Expected rewinds at \(ppm) ppm")
                        #expect(maxStep <= 0.08, "Expected smooth crossfade step <= 0.08 at \(ppm) ppm, got \(maxStep)")
                    }
                }
            }
        }
    }

    @Test("AudioRingBuffer rewinds at most once on stall and never rewinds across clear()")
    func audioRingBufferRewindStallAndClearGuards() {
        let readFrames = 512
        var left = [Float](repeating: 0, count: readFrames)
        var right = [Float](repeating: 0, count: readFrames)

        // 1. Stall guard: stop writing for 3 simulated seconds -> exactly 1 rewind, then silence.
        do {
            let ring = AudioRingBuffer()
            let initial = [Float](repeating: 0.4, count: 1024 * 2)
            initial.withUnsafeBufferPointer { ptr in
                ring.writeInterleavedStereo(from: ptr.baseAddress!, frameCount: 1024)
            }

            // Read 1024 frames (2 reads) so the ring is drained after >= 512 played frames.
            for _ in 0..<2 {
                left.withUnsafeMutableBufferPointer { lPtr in
                    right.withUnsafeMutableBufferPointer { rPtr in
                        _ = ring.readNonInterleaved(left: lPtr.baseAddress!, right: rPtr.baseAddress!, frameCount: readFrames, gain: 1.0)
                    }
                }
            }
            #expect(ring.diagnostics.rewindCount == 0)
            #expect(ring.diagnostics.underruns == 0)

            // Simulate 3 seconds of stalled source (no writes).
            let stallReads = Int(3.0 * 48_000.0 / Double(readFrames))
            var silentReadsAfterUnderrun = 0
            for idx in 0..<stallReads {
                let peak = left.withUnsafeMutableBufferPointer { lPtr in
                    right.withUnsafeMutableBufferPointer { rPtr in
                        ring.readNonInterleaved(left: lPtr.baseAddress!, right: rPtr.baseAddress!, frameCount: readFrames, gain: 1.0)
                    }
                }
                if idx == 0 {
                    // First starved read performs the single allowed rewind.
                    #expect(peak > 0.1)
                } else {
                    // Subsequent reads must be pure silence (never loop).
                    #expect(peak == 0)
                    #expect(left.allSatisfy { $0 == 0 })
                    #expect(right.allSatisfy { $0 == 0 })
                    silentReadsAfterUnderrun += 1
                }
            }
            #expect(silentReadsAfterUnderrun == stallReads - 1)
            #expect(ring.diagnostics.rewindCount == 1)
            #expect(ring.diagnostics.underruns == 1)
        }

        // 2. Clear guard: clear() followed by a starved read before 512 played frames must not rewind.
        do {
            let ring = AudioRingBuffer()
            let stale = [Float](repeating: 0.9, count: 1024 * 2)
            stale.withUnsafeBufferPointer { ptr in
                ring.writeInterleavedStereo(from: ptr.baseAddress!, frameCount: 1024)
            }
            left.withUnsafeMutableBufferPointer { lPtr in
                right.withUnsafeMutableBufferPointer { rPtr in
                    _ = ring.readNonInterleaved(left: lPtr.baseAddress!, right: rPtr.baseAddress!, frameCount: readFrames, gain: 1.0)
                }
            }

            ring.clear()
            #expect(ring.diagnostics.rewindCount == 0)

            // Prime with 512 frames of new audio, play 256 (< 512), then starve on a 512-frame read.
            let fresh = [Float](repeating: 0.2, count: 512 * 2)
            fresh.withUnsafeBufferPointer { ptr in
                ring.writeInterleavedStereo(from: ptr.baseAddress!, frameCount: 512)
            }
            left.withUnsafeMutableBufferPointer { lPtr in
                right.withUnsafeMutableBufferPointer { rPtr in
                    _ = ring.readNonInterleaved(left: lPtr.baseAddress!, right: rPtr.baseAddress!, frameCount: 256, gain: 1.0)
                    _ = ring.readNonInterleaved(left: lPtr.baseAddress!, right: rPtr.baseAddress!, frameCount: 512, gain: 1.0)
                }
            }
            #expect(ring.diagnostics.rewindCount == 0)
            #expect(ring.diagnostics.underruns == 1)
        }
    }
}

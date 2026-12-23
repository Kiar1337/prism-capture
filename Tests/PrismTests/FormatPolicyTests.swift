import AVFoundation
import CoreVideo
import Foundation
import Testing
@testable import Prism

extension PrismTests {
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

    @Test("USBLinkInspector parses AVCaptureDevice uniqueID and speed tiers")
    func usbLinkParsingAndSpeedTiers() {
        let parsed = USBLinkInspector.parseAVCaptureUniqueID("0x14200000046d085e")
        #expect(parsed?.locationID == 0x14200000)
        #expect(parsed?.vendorID == 0x046d)
        #expect(parsed?.productID == 0x085e)
        #expect(USBLinkInspector.parseAVCaptureUniqueID("FaceTimeHD") == nil)

        // macOS drops the leading zero of the location, so cards on low-numbered buses have 15 digits.
        let short = USBLinkInspector.parseAVCaptureUniqueID("0x2100000046d085e")
        #expect(short?.locationID == 0x0210_0000)
        #expect(short?.vendorID == 0x046d)
        #expect(short?.productID == 0x085e)
        #expect(USBLinkInspector.parseAVCaptureUniqueID("2100000046d085e") == nil, "Short IDs need the 0x prefix")
        #expect(USBLinkInspector.parseAVCaptureUniqueID("0x046d085e") == nil, "No location digits")
        #expect(USBLinkInspector.parseAVCaptureUniqueID("0x114200000046d085e") == nil, "Too long")
        #expect(USBLinkInspector.parseAVCaptureUniqueID("0x+100000046d085e") == nil)
        #expect(USBLinkInspector.parseAVCaptureUniqueID("7626645E-4425-469E-9D8B-97E0FA59AC75") == nil)

        let usb2 = USBLinkInfo.from(rawSpeed: 2)
        #expect(usb2.isBottleneckedFor1080p60)
        #expect(usb2.label == "USB 2.0 • 480 Mbps")

        let usb3 = USBLinkInfo.from(rawSpeed: 3)
        #expect(!usb3.isBottleneckedFor1080p60)
        #expect(usb3.label == "USB 3.0 • 5 Gbps")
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

    @Test("Home launcher ranks wired capture cards and built-in webcams before wireless Continuity Camera iPhones")
    func launcherDeviceRankingAvoidsWakingContinuityCamera() {
        let iphone = VideoDeviceOption(
            id: "continuity-iphone",
            localizedName: "User's iPhone Camera",
            manufacturer: "Apple Inc.",
            isExternal: false,
            connectionKind: .continuityCamera,
            usbLink: nil,
            formats: []
        )
        let obsVirtual = VideoDeviceOption(
            id: "obs-virtual",
            localizedName: "OBS Virtual Camera",
            manufacturer: "OBS Project",
            isExternal: false,
            connectionKind: .virtualCamera,
            usbLink: nil,
            formats: []
        )
        let facetime = VideoDeviceOption(
            id: "builtin-facetime",
            localizedName: "FaceTime HD Camera",
            manufacturer: "Apple Inc.",
            isExternal: false,
            connectionKind: .builtInCamera,
            usbLink: nil,
            formats: []
        )
        let usbCard = VideoDeviceOption(
            id: "usb-capture",
            localizedName: "ShadowCast 2",
            manufacturer: "GENKI",
            isExternal: true,
            connectionKind: .usbCapture,
            usbLink: USBLinkInfo(speedTier: .superSpeedPlus10, label: "USB 3.1 • 10 Gbps", isBottleneckedFor1080p60: false),
            formats: []
        )

        // 1. All present: wired capture card -> built-in webcam -> virtual -> Continuity Camera last
        let sorted = VideoDeviceOption.sortedForLauncher([iphone, obsVirtual, facetime, usbCard])
        #expect(sorted.map(\.id) == [usbCard.id, facetime.id, obsVirtual.id, iphone.id])
        #expect(VideoDeviceOption.preferredDefault(from: [iphone, obsVirtual, facetime, usbCard])?.id == usbCard.id)

        // 2. No capture card connected: picks built-in webcam instead of waking iPhone
        #expect(VideoDeviceOption.preferredDefault(from: [iphone, obsVirtual, facetime])?.id == facetime.id)

        // 3. Only Continuity Camera present: falls back to iPhone
        #expect(VideoDeviceOption.preferredDefault(from: [iphone])?.id == iphone.id)

        // 4. Continuity Camera inference recognizes iPhone even when flagged external
        let inferred = VideoDeviceOption.inferConnectionKind(
            localizedName: "My iPhone Camera",
            manufacturer: "Apple Inc.",
            isExternal: true,
            usbLink: nil
        )
        #expect(inferred == .continuityCamera)
    }

    @Test("T14 regression: BandwidthMonitor does not downgrade healthy steady 30 fps sources on fast USB links")
    func bandwidthMonitorDoesNotDowngradeHealthy30FPSSource() {
        var monitor = BandwidthMonitor()
        let t0 = Date(timeIntervalSince1970: 1_000)
        monitor.resetAll(now: t0)

        let fastLink = USBLinkInfo.from(rawSpeed: 4) // 10 Gbps (6400 Mbps usable)
        let healthy30In60 = LatencySnapshot(
            fps: 30.0,
            targetFPS: 60.0,
            frameIntervalMs: 33.33,
            maxIntervalMs: 35.0,
            droppedFrames: 0,
            totalFrames: 120
        )

        // 40 ticks (4 seconds) past warmup on a steady 30 fps source -> must NOT downgrade.
        for tick in 0..<40 {
            let reason = monitor.evaluate(
                snapshot: healthy30In60,
                connectionKind: .usbCapture,
                estimatedFormatMbps: 1990.0,
                usbLink: fastLink,
                now: t0.addingTimeInterval(3.0 + Double(tick) * 0.1)
            )
            #expect(reason == nil)
        }

        // Now simulate a genuinely throttled USB 2.0 link (320 Mbps ceiling) -> MUST downgrade.
        monitor.resetAll(now: t0)
        let usb2Link = USBLinkInfo.from(rawSpeed: 2)
        var triggeredReason: String?
        for tick in 0..<40 {
            if let reason = monitor.evaluate(
                snapshot: healthy30In60,
                connectionKind: .usbCapture,
                estimatedFormatMbps: 400.0,
                usbLink: usb2Link,
                now: t0.addingTimeInterval(3.0 + Double(tick) * 0.1)
            ) {
                triggeredReason = reason
                break
            }
        }
        #expect(triggeredReason != nil)

        // W1 regression: simulate a 30 fps source in a 60 fps mode through the real LatencyTracker
        // and BandwidthMonitor. An isolated single drop or 3-frame drop burst must NOT downgrade at
        // any alignment against the 3.0 s peak-interval window, whereas sustained 1 drop/sec MUST.
        func simulate30FPSIn60Mode(dropFrameIndices: Set<Int>, totalSeconds: Double = 14.0) -> String? {
            let tracker = LatencyTracker()
            tracker.setTargetFPS(60.0)
            var simMonitor = BandwidthMonitor()
            simMonitor.resetAll(now: t0)

            let totalFrames = Int(totalSeconds * 30.0)
            let totalTicks = Int(totalSeconds * 10.0)
            var nextFrameIndex = 0

            for tick in 0..<totalTicks {
                let tickSeconds = Double(tick) * 0.1
                while nextFrameIndex < totalFrames, Double(nextFrameIndex) / 30.0 <= tickSeconds + 1e-6 {
                    let frameTime = Double(nextFrameIndex) / 30.0
                    if dropFrameIndices.contains(nextFrameIndex) {
                        tracker.recordDroppedFrame()
                    } else {
                        let cmTime = CMTime(seconds: 100.0 + frameTime, preferredTimescale: 600)
                        tracker.recordFrame(
                            presentationTime: cmTime,
                            renderDurationSeconds: 0.002,
                            width: 1920,
                            height: 1080,
                            pixelFormat: kCVPixelFormatType_422YpCbCr8_yuvs,
                            hostTime: cmTime
                        )
                    }
                    nextFrameIndex += 1
                }
                if let reason = simMonitor.evaluate(
                    snapshot: tracker.snapshot(),
                    connectionKind: .usbCapture,
                    estimatedFormatMbps: 1990.0,
                    usbLink: fastLink,
                    now: t0.addingTimeInterval(tickSeconds)
                ) {
                    return reason
                }
            }
            return nil
        }

        // Single drop tested across 120 different phase offsets (4 full seconds of 30 fps alignments):
        for offset in 0..<120 {
            let dropAt = 90 + offset // after 3 s warmup
            #expect(simulate30FPSIn60Mode(dropFrameIndices: [dropAt]) == nil)
        }

        // Three consecutive drops (burst) across 120 phase offsets -> still NO downgrade:
        for offset in 0..<120 {
            let start = 90 + offset
            #expect(simulate30FPSIn60Mode(dropFrameIndices: [start, start + 1, start + 2]) == nil)
        }

        // Sustained 1 drop every second (real throttling) -> MUST downgrade:
        let periodicDrops = Set(stride(from: 90, to: 420, by: 30))
        #expect(simulate30FPSIn60Mode(dropFrameIndices: periodicDrops) != nil)
    }

    /// Runs frames through the real tracker and monitor; `arrives` decides per frame whether it is delivered.
    private func compensatorReason(
        sourceFPS: Double,
        targetFPS: Double,
        formatMbps: Double,
        link: USBLinkInfo,
        seconds: Double = 14,
        arrives: (_ index: Int, _ time: Double) -> Bool
    ) -> String? {
        let start = Date(timeIntervalSince1970: 1_000)
        let tracker = LatencyTracker()
        tracker.setTargetFPS(targetFPS)
        var monitor = BandwidthMonitor()
        monitor.resetAll(now: start)
        var index = 0
        for tick in 0..<Int(seconds * 10) {
            let now = Double(tick) * 0.1
            while Double(index) / sourceFPS <= now + 1e-6 {
                let time = Double(index) / sourceFPS
                if arrives(index, time) {
                    let stamp = CMTime(seconds: 100 + time, preferredTimescale: 60_000)
                    tracker.recordFrame(
                        presentationTime: stamp, renderDurationSeconds: 0.002, width: 1920, height: 1080,
                        pixelFormat: kCVPixelFormatType_422YpCbCr8_yuvs, hostTime: stamp
                    )
                } else {
                    tracker.recordDroppedFrame()
                }
                index += 1
            }
            if let reason = monitor.evaluate(
                snapshot: tracker.snapshot(), connectionKind: .usbCapture, estimatedFormatMbps: formatMbps,
                usbLink: link, now: start.addingTimeInterval(now)
            ) {
                return reason
            }
        }
        return nil
    }

    @Test("Auto Comp ignores one hiccup of the Mac but reacts to steady losses")
    func compensatorIgnoresSingleStall() {
        let link = USBLinkInfo.from(rawSpeed: 4)
        for length in [0.4, 0.6, 1.0] {
            for offset in stride(from: 0.0, to: 3.0, by: 0.2) {
                let stall = (4 + offset)..<(4 + offset + length)
                #expect(compensatorReason(sourceFPS: 60, targetFPS: 60, formatMbps: 1990, link: link) { _, time in
                    !stall.contains(time)
                } == nil)
            }
        }
        #expect(compensatorReason(sourceFPS: 60, targetFPS: 60, formatMbps: 1990, link: link) { index, _ in
            index % 6 != 0
        } != nil)
    }

    @Test("Auto Comp leaves a healthy 60 fps source in a 120 fps format alone")
    func compensatorIgnoresSlowerSource() {
        let link = USBLinkInfo.from(rawSpeed: 3)
        let formatMbps = link.usablePayloadMbps * 0.9
        #expect(compensatorReason(sourceFPS: 60, targetFPS: 120, formatMbps: formatMbps, link: link) { _, _ in true } == nil)
    }

    @Test("USB 2.0 gets compressed 1080p60 rather than raw 480p")
    @MainActor
    func slowLinkPrefersUsefulResolution() {
        func format(_ id: String, _ width: Int32, _ height: Int32, compressed: Bool) -> VideoFormatOption {
            VideoFormatOption(
                id: id, formatIndex: 0, width: width, height: height,
                mediaSubType: compressed ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_422YpCbCr8_yuvs,
                pixelFormatName: compressed ? "420v" : "yuvs", maxFPS: 60, minFPS: 60,
                isDecompressedFromCompressed: compressed
            )
        }
        let full = format("1080p-mjpeg", 1920, 1080, compressed: true)
        let tiny = format("480p-raw", 640, 480, compressed: false)
        let link = USBLinkInfo.from(rawSpeed: 2)
        #expect(tiny.estimatedBandwidthMbps <= link.usablePayloadMbps)
        #expect(CaptureEngine.pickLowestLatencyFormat(from: [full, tiny], usbLink: link)?.id == full.id)
        #expect(CaptureEngine.pickLowestLatencyFormat(from: [tiny], usbLink: link)?.id == tiny.id)
    }
}

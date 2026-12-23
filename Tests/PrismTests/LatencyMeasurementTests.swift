import CoreMedia
import CoreVideo
import Foundation
import Testing
@testable import Prism

@Suite("Latency Measurement Tests")
struct LatencyMeasurementTests {
    @Test("Screen latency metric handles valid frames, 3s peak reset, presentedTime == 0, and backwards timestamps")
    func screenLatencyMetricHandlesValidZeroAndBackwardsTimestamps() {
        let tracker = LatencyTracker()
        let basePTS = CMTime(seconds: 100.0, preferredTimescale: 1000)

        // Establish initial peak window at t = 100.0
        tracker.recordFrame(presentationTime: basePTS, renderDurationSeconds: nil, width: 1920, height: 1080, pixelFormat: kCVPixelFormatType_32BGRA, hostTime: basePTS)

        // Valid presentation: 18.5 ms
        let ms1 = tracker.recordScreenPresentation(presentedTime: 100.0185, arrivalTime: 100.0)
        #expect(ms1 != nil)
        #expect(abs((ms1 ?? 0) - 18.5) < 0.001)
        var snap = tracker.snapshot()
        #expect(abs(snap.screenLatencyMs - 18.5) < 0.001)
        #expect(abs(snap.peakScreenLatencyMs - 18.5) < 0.001)
        #expect(snap.notShownFrames == 0)

        // Higher presentation: 28.5 ms -> peak updates, EMA = 0.8 * 18.5 + 0.2 * 28.5 = 20.5
        _ = tracker.recordScreenPresentation(presentedTime: 100.0285, arrivalTime: 100.0)
        snap = tracker.snapshot()
        #expect(abs(snap.screenLatencyMs - 20.5) < 0.001)
        #expect(abs(snap.peakScreenLatencyMs - 28.5) < 0.001)

        // presentedTime == 0 -> notShownFrames increments, smoothed/peak untouched
        #expect(tracker.recordScreenPresentation(presentedTime: 0, arrivalTime: 100.0) == nil)
        #expect(tracker.recordScreenPresentation(presentedTime: .nan, arrivalTime: 100.0) == nil)
        snap = tracker.snapshot()
        #expect(snap.notShownFrames == 2)
        #expect(abs(snap.screenLatencyMs - 20.5) < 0.001)
        #expect(abs(snap.peakScreenLatencyMs - 28.5) < 0.001)

        // Backwards timestamp -> ignored without incrementing notShownFrames
        #expect(tracker.recordScreenPresentation(presentedTime: 99.99, arrivalTime: 100.0) == nil)
        snap = tracker.snapshot()
        #expect(snap.notShownFrames == 2)
        #expect(abs(snap.screenLatencyMs - 20.5) < 0.001)

        // Outlier >= 2000 ms -> ignored without polluting stats
        #expect(tracker.recordScreenPresentation(presentedTime: 103.5, arrivalTime: 100.0) == nil)
        snap = tracker.snapshot()
        #expect(abs(snap.peakScreenLatencyMs - 28.5) < 0.001)

        // Advancing past 3-second peak window resets peakScreenLatencyMs
        let later = CMTime(seconds: 103.5, preferredTimescale: 1000)
        tracker.recordFrame(presentationTime: later, renderDurationSeconds: nil, width: 1920, height: 1080, pixelFormat: kCVPixelFormatType_32BGRA, hostTime: later)
        snap = tracker.snapshot()
        #expect(snap.peakScreenLatencyMs == 0)
        #expect(abs(snap.screenLatencyMs - 20.5) < 0.001)
    }

    @Test("LoopbackEdgeDetector handles clean transitions, noisy frames, pre-toggle frames, and missed toggles")
    func loopbackEdgeDetectorHandlesCleanNoisyAndMissedToggles() {
        var detector = LoopbackEdgeDetector(riseThreshold: 0.45, fallThreshold: 0.25, minDeltaFromBaseline: 0.25, maxWindowSeconds: 0.40)

        // Establish dark baseline with small sensor noise
        #expect(detector.processSample(luma: 0.04, arrivalTime: 1.000) == nil)
        #expect(detector.processSample(luma: 0.08, arrivalTime: 1.016) == nil)

        // Toggle 1: pre-toggle frame ignored, noisy dark frame ignored, first rising frame fires once
        detector.armToggle(at: 1.100)
        #expect(detector.processSample(luma: 0.95, arrivalTime: 1.095) == nil)
        #expect(detector.processSample(luma: 0.22, arrivalTime: 1.116) == nil)
        let hit1 = detector.processSample(luma: 0.78, arrivalTime: 1.148)
        #expect(hit1 != nil)
        #expect(abs((hit1 ?? 0) - 48.0) < 0.001)
        // Subsequent bright frames for same toggle do not re-trigger
        #expect(detector.processSample(luma: 0.90, arrivalTime: 1.164) == nil)

        // Return to dark
        #expect(detector.processSample(luma: 0.05, arrivalTime: 1.300) == nil)

        // Toggle 2: times out without crossing threshold -> missedToggles == 1
        detector.armToggle(at: 1.500)
        #expect(detector.processSample(luma: 0.30, arrivalTime: 1.600) == nil)
        #expect(detector.processSample(luma: 0.90, arrivalTime: 1.950) == nil)
        #expect(detector.missedToggles == 1)

        // Toggle 3 superseded by Toggle 4 before detection -> missedToggles == 2
        detector.armToggle(at: 2.000)
        detector.armToggle(at: 2.500)
        #expect(detector.missedToggles == 2)

        // Toggle 4 finalized while still armed -> missedToggles == 3
        detector.finalizePendingToggle()
        #expect(detector.missedToggles == 3)
        #expect(detector.totalToggles == 4)
    }

    @Test("LatencyDistribution computes exact median and linear-interpolated P95 while filtering invalid values")
    func latencyDistributionComputesExactMedianAndP95() {
        #expect(LatencyDistribution.compute(from: []) == nil)
        #expect(LatencyDistribution.compute(from: [.nan, .infinity, -5.0]) == nil)

        let single = LatencyDistribution.compute(from: [12.5])
        #expect(single == LatencyDistribution(sampleCount: 1, medianMs: 12.5, p95Ms: 12.5, minMs: 12.5, maxMs: 12.5))

        // 20 sorted values 10..200 step 10 with unsorted input + invalid values mixed in
        let samples = (1...20).map { Double($0 * 10) }.reversed() + [-1.0, .nan, .infinity]
        let dist = LatencyDistribution.compute(from: samples)
        #expect(dist != nil)
        #expect(dist?.sampleCount == 20)
        #expect(dist?.minMs == 10.0)
        #expect(dist?.maxMs == 200.0)
        #expect(abs((dist?.medianMs ?? 0) - 105.0) < 0.001)
        // idx = 0.95 * 19 = 18.05 -> 190 * 0.95 + 200 * 0.05 = 190.5
        #expect(abs((dist?.p95Ms ?? 0) - 190.5) < 0.001)

        // Odd count (5)
        let odd = LatencyDistribution.compute(from: [30, 10, 50, 20, 40])
        #expect(odd?.medianMs == 30.0)
    }

    @Test("sampleCenterMeanLuma accurately samples 420v, 2vuy, and 32BGRA buffers")
    func centerMeanLumaSamplesSupportedPixelFormats() throws {
        // 420v dark (Y=16) and bright (Y=235)
        let yuvDark = try makeBiPlanar420v(width: 64, height: 64, luma: 16)
        let yuvBright = try makeBiPlanar420v(width: 64, height: 64, luma: 235)
        #expect((LatencyLoopbackProbe.sampleCenterMeanLuma(pixelBuffer: yuvDark) ?? 1) < 0.02)
        #expect((LatencyLoopbackProbe.sampleCenterMeanLuma(pixelBuffer: yuvBright) ?? 0) > 0.98)

        // 2vuy dark (Y=16) and bright (Y=235)
        let uyvyDark = try make2vuy(width: 64, height: 64, luma: 16)
        let uyvyBright = try make2vuy(width: 64, height: 64, luma: 235)
        #expect((LatencyLoopbackProbe.sampleCenterMeanLuma(pixelBuffer: uyvyDark) ?? 1) < 0.02)
        #expect((LatencyLoopbackProbe.sampleCenterMeanLuma(pixelBuffer: uyvyBright) ?? 0) > 0.98)

        // 32BGRA dark (0) and bright (255)
        let bgraDark = try makeBGRA(width: 64, height: 64, value: 0)
        let bgraBright = try makeBGRA(width: 64, height: 64, value: 255)
        #expect((LatencyLoopbackProbe.sampleCenterMeanLuma(pixelBuffer: bgraDark) ?? 1) < 0.01)
        #expect((LatencyLoopbackProbe.sampleCenterMeanLuma(pixelBuffer: bgraBright) ?? 0) > 0.99)
    }

    @Test("LatencyLoopbackProbe pairs capture, prism, and total latencies and scrubs Markdown output")
    func loopbackProbePairsCapturePrismAndTotalAndScrubsMarkdown() {
        let probe = LatencyLoopbackProbe()
        probe.processLumaSample(luma: 0.05, arrivalMediaTime: 1.000)

        // Toggle 1 presented at 1.100, captured at 1.140 (40 ms), shown on preview at 1.158 (18 ms prism, 58 ms total)
        probe.armToggle(presentedTime: 1.100)
        probe.processLumaSample(luma: 0.92, arrivalMediaTime: 1.140)
        probe.recordPreviewPresentation(presentedTime: 1.158, arrivalTime: 1.140, screenLatencyMs: 18.0)

        // Second preview frame without new toggle still updates Prism distribution, not Total
        probe.recordPreviewPresentation(presentedTime: 1.174, arrivalTime: 1.156, screenLatencyMs: 18.0)

        let result = probe.finish(vsyncEnabled: true, displayRefreshHz: 60.0)
        #expect(result.totalToggles == 1)
        #expect(result.missedToggles == 0)
        #expect(result.capture?.sampleCount == 1)
        #expect(abs((result.capture?.medianMs ?? 0) - 40.0) < 0.001)
        #expect(result.prism?.sampleCount == 2)
        #expect(result.total?.sampleCount == 1)
        #expect(abs((result.total?.medianMs ?? 0) - 58.0) < 0.001)

        let snapshot = DiagnosticsReportBuilder.Snapshot(
            appVersion: "0.6.3",
            buildNumber: "19",
            osVersion: "macOS 27.3",
            macModel: "MacBookPro18,1",
            gpuName: "Apple M1 Pro",
            metalFXSupported: true,
            sourceDisplayName: "Personal HDMI Card",
            sourceConnectionKind: .usbCapture,
            sourceUniqueID: "0x142000000fd9007b",
            formatSummary: "1920×1080 @ 60 fps",
            fourCC: "2vuy",
            targetFPS: 60,
            actualFPS: 60,
            usbTier: "USB 3.0 • 5 Gbps",
            hdrState: "SDR",
            displayP3Detected: false,
            deliveryLatencyMs: 8.0,
            gpuRenderMs: 1.2,
            screenLatencyMs: 18.0,
            peakScreenLatencyMs: 22.0,
            notShownFrames: 0,
            droppedFrames: 0,
            mailboxSuperseded: 0,
            vsyncSkips: 0,
            renderSkips: 0,
            renderPathLabel: "Direct YUV",
            metalFXActive: false,
            audioDiagnostics: AudioRingBuffer.Diagnostics(trylockMisses: 0, underruns: 0, driftDrops: 0, rewindCount: 0, overflows: 0),
            replayDrops: ReplayBufferManager.DropCounts(),
            isRecording: false,
            recordingCodec: "HEVC",
            recordingBitrateMbps: 20,
            recordingIncludesEffects: false,
            recordingIncludesAudio: true,
            replayEnabled: false,
            replayDurationSeconds: 30,
            replaySuspendedForMemory: false,
            nonDefaultSettings: []
        )

        let masked = result.formattedMarkdown(snapshot: snapshot, includeDeviceNames: false)
        #expect(!masked.contains("Personal HDMI Card"))
        #expect(masked.contains("USB Capture (VID:0x0FD9 PID:0x007B)"))
        #expect(masked.contains("VSync: On"))
        #expect(masked.contains("60 Hz"))

        let named = result.formattedMarkdown(snapshot: snapshot, includeDeviceNames: true)
        #expect(named.contains("Personal HDMI Card"))
    }

    @Test("R11 regression: overlay display counts as changed only when it is gone, moved, or resized")
    func overlayDisplayChangeDetection() {
        let main = OverlayDisplay(id: 1, frame: CGRect(x: 0, y: 0, width: 1512, height: 982))
        let target = OverlayDisplay(id: 2, frame: CGRect(x: 1512, y: 0, width: 1920, height: 1080))
        #expect(target.isUnchanged(in: [main, target]))
        #expect(target.isUnchanged(in: [target]), "Another display leaving must not stop the test")
        #expect(!target.isUnchanged(in: [main]))
        #expect(!target.isUnchanged(in: []))
        #expect(!target.isUnchanged(in: [main, OverlayDisplay(id: 2, frame: target.frame.offsetBy(dx: 100, dy: 0))]))
        #expect(!target.isUnchanged(in: [main, OverlayDisplay(id: 2, frame: CGRect(x: 1512, y: 0, width: 1280, height: 720))]))
        #expect(!target.isUnchanged(in: [OverlayDisplay(id: 3, frame: target.frame)]))
    }

    @Test("Cable latency test never offers a built-in or only display, and gives up when nothing is seen")
    func cableTestDisplayChoiceAndEarlyStop() {
        #expect(LatencyCableTest.eligibleDisplayIndices(isBuiltIn: []) == [])
        #expect(LatencyCableTest.eligibleDisplayIndices(isBuiltIn: [true]) == [], "iMac or MacBook on its own")
        #expect(LatencyCableTest.eligibleDisplayIndices(isBuiltIn: [false]) == [], "Mac mini with one monitor")
        #expect(LatencyCableTest.eligibleDisplayIndices(isBuiltIn: [true, false]) == [1])
        #expect(LatencyCableTest.eligibleDisplayIndices(isBuiltIn: [false, false]) == [0, 1])

        #expect(!LatencyCableTest.shouldGiveUp(flashes: 2, detected: 0))
        #expect(LatencyCableTest.shouldGiveUp(flashes: 3, detected: 0))
        #expect(!LatencyCableTest.shouldGiveUp(flashes: 20, detected: 1))
    }

    @Test("R8 regression: late armToggle retroactively matches buffered loopback edges and previews")
    func lateArmToggleRetroactivelyMatchesBufferedSamplesAndPreviews() {
        // 1. LoopbackEdgeDetector retroactive match
        var detector = LoopbackEdgeDetector(riseThreshold: 0.45, fallThreshold: 0.25, minDeltaFromBaseline: 0.25, maxWindowSeconds: 0.40)
        #expect(detector.processSample(luma: 0.05, arrivalTime: 1.000) == nil)
        // Bright loopback frame arrives at 1.132 BEFORE armToggle(at: 1.100) runs
        #expect(detector.processSample(luma: 0.90, arrivalTime: 1.132) == nil)
        let retro = detector.armToggleWithMatch(at: 1.100)
        #expect(retro != nil)
        #expect(abs((retro?.latencyMs ?? 0) - 32.0) < 0.001)
        #expect(abs((retro?.arrivalTime ?? 0) - 1.132) < 0.001)
        #expect(detector.missedToggles == 0)

        // 2. LatencyLoopbackProbe: preview arrives BEFORE armToggle (case A) and AFTER armToggle (case B)
        let probe = LatencyLoopbackProbe()
        probe.processLumaSample(luma: 0.05, arrivalMediaTime: 1.000)

        // Case A: bright capture at 1.130 and its preview presentation at 1.148 both occur before armToggle(1.100)
        probe.processLumaSample(luma: 0.92, arrivalMediaTime: 1.130)
        probe.recordPreviewPresentation(presentedTime: 1.148, arrivalTime: 1.130, screenLatencyMs: 18.0)
        probe.armToggle(presentedTime: 1.100)

        // Return to dark
        probe.processLumaSample(luma: 0.05, arrivalMediaTime: 1.300)

        // Case B: bright capture at 1.540 occurs before armToggle(1.500), preview arrives after at 1.558
        probe.processLumaSample(luma: 0.91, arrivalMediaTime: 1.540)
        probe.armToggle(presentedTime: 1.500)
        probe.recordPreviewPresentation(presentedTime: 1.558, arrivalTime: 1.540, screenLatencyMs: 18.0)

        let result = probe.finish(vsyncEnabled: true, displayRefreshHz: 60.0)
        #expect(result.totalToggles == 2)
        #expect(result.missedToggles == 0)
        #expect(result.capture?.sampleCount == 2)
        #expect(abs((result.capture?.minMs ?? 0) - 30.0) < 0.001)
        #expect(abs((result.capture?.maxMs ?? 0) - 40.0) < 0.001)
        #expect(result.total?.sampleCount == 2)
        #expect(abs((result.total?.minMs ?? 0) - 48.0) < 0.001)
        #expect(abs((result.total?.maxMs ?? 0) - 58.0) < 0.001)
    }

    // MARK: - Synthetic Buffer Helpers

    private func makeBiPlanar420v(width: Int, height: Int, luma: UInt8) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pb)
        let buffer = try #require(status == kCVReturnSuccess ? pb : nil)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 0))
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        for y in 0..<height {
            memset(base.advanced(by: y * stride), Int32(luma), width)
        }
        return buffer
    }

    private func make2vuy(width: Int, height: Int, luma: UInt8) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_422YpCbCr8, nil, &pb)
        let buffer = try #require(status == kCVReturnSuccess ? pb : nil)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try #require(CVPixelBufferGetBaseAddress(buffer))
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
            for x in 0..<width {
                row[x * 2 + 0] = 128 // U/V neutral
                row[x * 2 + 1] = luma
            }
        }
        return buffer
    }

    private func makeBGRA(width: Int, height: Int, value: UInt8) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &pb)
        let buffer = try #require(status == kCVReturnSuccess ? pb : nil)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try #require(CVPixelBufferGetBaseAddress(buffer))
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
            for x in 0..<width {
                row[x * 4 + 0] = value
                row[x * 4 + 1] = value
                row[x * 4 + 2] = value
                row[x * 4 + 3] = 255
            }
        }
        return buffer
    }
}

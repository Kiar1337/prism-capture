import AppKit
import AVFoundation
import CoreAudio
import CoreMedia
import CoreVideo
import os
import Testing
import UniformTypeIdentifiers
@testable import Prism

extension PrismTests {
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

        let autoDisplayP3 = RecordingManager.videoColorProperties(
            for: .auto,
            hdrSignalDetected: false,
            displayP3SignalDetected: true
        )
        #expect(autoDisplayP3[AVVideoColorPrimariesKey] as? String == AVVideoColorPrimaries_P3_D65)
        config.colorSpaceMode = .auto
        #expect(config.colorSpaceMode == .auto)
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

    @Test("H.264 recordings auto-upgrade to 10-bit HEVC when HDR is active")
    func h264AutoUpgradesToHEVCForHDR() {
        #expect(RecordingManager.resolvedCodec(for: .h264, isHDR: true) == .hevc)
        #expect(RecordingManager.resolvedCodec(for: .h264, isHDR: false) == .h264)
        #expect(RecordingManager.resolvedCodec(for: .hevc, isHDR: true) == .hevc)
        #expect(RecordingManager.resolvedCodec(for: .proRes422, isHDR: true) == .proRes422)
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

    @Test("Stress & edge cases: RecordingManager survives zero-frame cancel, duplicate/backwards PTS, double start, and read-only folder")
    func stressRecordingManagerEdgeCases() async throws {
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
        await manager.drainWriteQueue()
        manager.appendVideoSampleBuffer(try makeSample(ptsSeconds: 1.00)) // duplicate -> dropped cleanly
        manager.appendVideoSampleBuffer(try makeSample(ptsSeconds: 0.90)) // backwards -> dropped cleanly
        await manager.drainWriteQueue()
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

    @Test("T8 regression: frozen frame snapshot captures the exact frame on screen, and blank startup frames do not swallow screenshot requests")
    func videoSampleDelegateFrozenFrameAndBlankStartupSafety() async throws {
        let delegate = VideoSampleDelegate(
            session: AVCaptureSession(),
            renderer: nil,
            latencyTracker: LatencyTracker(),
            recordingManager: RecordingManager(),
            replayBufferManager: nil
        )
        let dummyOutput = AVCaptureVideoDataOutput()
        let dummyConnection = AVCaptureConnection(inputPorts: [], output: dummyOutput)

        func makeSolidBGRA(r: UInt8, g: UInt8, b: UInt8, pts: Int64) throws -> CMSampleBuffer {
            var pb: CVPixelBuffer?
            #expect(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, nil, &pb) == kCVReturnSuccess)
            let buffer = try #require(pb)
            CVPixelBufferLockBaseAddress(buffer, [])
            let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            for y in 0..<16 {
                let row = base.advanced(by: y * stride)
                for x in 0..<16 {
                    row[x * 4 + 0] = b
                    row[x * 4 + 1] = g
                    row[x * 4 + 2] = r
                    row[x * 4 + 3] = 255
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            var fmtDesc: CMVideoFormatDescription?
            #expect(CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer, formatDescriptionOut: &fmtDesc) == noErr)
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 60), presentationTimeStamp: CMTime(value: pts, timescale: 60), decodeTimeStamp: .invalid)
            var sb: CMSampleBuffer?
            #expect(CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer, formatDescription: try #require(fmtDesc), sampleTiming: &timing, sampleBufferOut: &sb) == noErr)
            return try #require(sb)
        }

        func readCenterRGB(_ image: CGImage) throws -> (r: UInt8, g: UInt8, b: UInt8) {
            var rgba = [UInt8](repeating: 0, count: 16 * 16 * 4)
            let ctx = try #require(CGContext(
                data: &rgba, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 16 * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: 16, height: 16))
            let idx = (8 * 16 + 8) * 4
            return (rgba[idx], rgba[idx + 1], rgba[idx + 2])
        }

        // 1. Blank startup frame must NOT swallow a pending screenshot request.
        delegate.armStartupBlankFilter()
        let blankShotTask = Task<CGImage?, Never> {
            await withCheckedContinuation { cont in
                delegate.requestSnapshot(includeEffects: false) { img in cont.resume(returning: img) }
            }
        }
        try await Task.sleep(for: .milliseconds(20))

        // Feed an all-zero YUVS startup frame (blank/green flash -> skipped).
        var zeroPB: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_422YpCbCr8_yuvs, nil, &zeroPB) == kCVReturnSuccess)
        let zeroBuf = try #require(zeroPB)
        CVPixelBufferLockBaseAddress(zeroBuf, [])
        if let zeroBase = CVPixelBufferGetBaseAddress(zeroBuf) {
            memset(zeroBase, 0, CVPixelBufferGetBytesPerRow(zeroBuf) * 16)
        }
        CVPixelBufferUnlockBaseAddress(zeroBuf, [])
        var zFmt: CMVideoFormatDescription?
        #expect(CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: zeroBuf, formatDescriptionOut: &zFmt) == noErr)
        var zTiming = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 60), presentationTimeStamp: CMTime(value: 0, timescale: 60), decodeTimeStamp: .invalid)
        var zSB: CMSampleBuffer?
        #expect(CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: zeroBuf, formatDescription: try #require(zFmt), sampleTiming: &zTiming, sampleBufferOut: &zSB) == noErr)
        delegate.captureOutput(dummyOutput, didOutput: try #require(zSB), from: dummyConnection)

        // Now feed a real red frame -> the earlier screenshot request completes with red!
        delegate.captureOutput(dummyOutput, didOutput: try makeSolidBGRA(r: 240, g: 10, b: 10, pts: 1), from: dummyConnection)
        let firstShot = try #require(await blankShotTask.value)
        let firstRGB = try readCenterRGB(firstShot)
        #expect(firstRGB.r > 200 && firstRGB.b < 40)

        // 2. T8: after red frame renders on screen, freeze, feed a blue frame, then take screenshot -> must be RED (exact frozen frame).
        await delegate.drainRenderQueue()
        delegate.setFrozen(true)
        delegate.captureOutput(dummyOutput, didOutput: try makeSolidBGRA(r: 10, g: 10, b: 240, pts: 2), from: dummyConnection)

        let frozenShot = try #require(await withCheckedContinuation { (cont: CheckedContinuation<CGImage?, Never>) in
            delegate.requestSnapshot(includeEffects: false) { img in cont.resume(returning: img) }
        })
        let frozenRGB = try readCenterRGB(frozenShot)
        #expect(frozenRGB.r > 200 && frozenRGB.b < 40, "Frozen screenshot should match the rendered red frame, got \(frozenRGB)")
    }
}

extension PrismVideoEncoderTests {
    @Test("RecordingManager encodes processed GPU frames via PixelBufferSink into a playable MP4")
    func recordingManagerProcessedPixelBufferSinkEndToEnd() async throws {
        let renderer = try #require(MetalRenderer())
        let manager = RecordingManager()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-rec-processed-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var config = RecordingConfig()
        config.codec = .h264
        config.includeAudio = true
        config.includeEffectsInRecordings = true
        config.customDirectory = tempDir

        _ = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
            manager.startRecording(width: 64, height: 64, hasAudio: true, config: config) { result in
                cont.resume(with: result)
            }
        }
        #expect(manager.usesProcessedVideoFrames)

        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var audioFmt: CMAudioFormatDescription?
        #expect(CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &audioFmt
        ) == noErr)
        let unwrappedAudioFmt = try #require(audioFmt)

        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        // Deterministic correctness: feed synthetic 60 fps timestamps and drain after each frame
        // so video + audio track creation and duration never depend on wall-clock speed.
        for i in 0..<24 {
            var pb: CVPixelBuffer?
            #expect(CVPixelBufferCreate(
                kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb
            ) == kCVReturnSuccess)
            let pixelBuffer = try #require(pb)
            var fmtDesc: CMVideoFormatDescription?
            #expect(CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &fmtDesc
            ) == noErr)
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: 60),
                presentationTimeStamp: CMTime(value: CMTimeValue(i), timescale: 60),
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
            if i == 0 { try Self.buildPipelines(for: try #require(sb), renderer: renderer) }
            manager.appendProcessedVideoFrame(sampleBuffer: try #require(sb), renderer: renderer)

            var block: CMBlockBuffer?
            #expect(CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: 1024 * 8,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: 1024 * 8,
                flags: 0,
                blockBufferOut: &block
            ) == kCMBlockBufferNoErr)
            var audioSB: CMSampleBuffer?
            #expect(CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault,
                dataBuffer: try #require(block),
                formatDescription: unwrappedAudioFmt,
                sampleCount: 1024,
                presentationTimeStamp: CMTime(value: CMTimeValue(i * 1024), timescale: 48_000),
                packetDescriptions: nil,
                sampleBufferOut: &audioSB
            ) == noErr)
            manager.appendAudioSampleBuffer(try #require(audioSB))
            await manager.drainWriteQueue()
        }

        let savedURL = await withCheckedContinuation { (cont: CheckedContinuation<URL?, Never>) in
            manager.stopRecording { url in cont.resume(returning: url) }
        }
        let finalURL = try #require(savedURL)
        #expect(FileManager.default.fileExists(atPath: finalURL.path))

        let asset = AVURLAsset(url: finalURL)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let duration = try await asset.load(.duration)
        #expect(videoTracks.count == 1)
        #expect(audioTracks.count == 1)
        #expect(CMTimeGetSeconds(duration) > 0.3)
    }

    @Test(
        "RecordingManager sustains real-time 60 fps processed GPU recording with zero drops",
        .tags(.realtime),
        .enabled(
            if: ProcessInfo.processInfo.environment["CI"] == nil,
            "Real-time GPU throughput requires native Apple Silicon hardware rather than paravirtualized CI VMs"
        )
    )
    func recordingManagerProcessedRealTimeThroughput() async throws {
        let renderer = try #require(MetalRenderer())
        let manager = RecordingManager()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-rec-realtime-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var config = RecordingConfig()
        config.codec = .h264
        config.includeAudio = true
        config.includeEffectsInRecordings = true
        config.customDirectory = tempDir

        _ = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
            manager.startRecording(width: 64, height: 64, hasAudio: true, config: config) { result in
                cont.resume(with: result)
            }
        }

        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var audioFmt: CMAudioFormatDescription?
        #expect(CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &audioFmt
        ) == noErr)
        let unwrappedAudioFmt = try #require(audioFmt)

        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        let startClock = ContinuousClock.now
        let frameIntervalNs: UInt64 = 16_666_667
        for i in 0..<24 {
            let target = startClock + .nanoseconds(Int64(UInt64(i) * frameIntervalNs))
            let now = ContinuousClock.now
            if target > now {
                try await Task.sleep(for: target - now)
            }
            var pb: CVPixelBuffer?
            #expect(CVPixelBufferCreate(
                kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb
            ) == kCVReturnSuccess)
            let pixelBuffer = try #require(pb)
            var fmtDesc: CMVideoFormatDescription?
            #expect(CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &fmtDesc
            ) == noErr)
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: 60),
                presentationTimeStamp: CMTime(value: CMTimeValue(i), timescale: 60),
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
            manager.appendProcessedVideoFrame(sampleBuffer: try #require(sb), renderer: renderer)

            var block: CMBlockBuffer?
            #expect(CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: 1024 * 8,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: 1024 * 8,
                flags: 0,
                blockBufferOut: &block
            ) == kCMBlockBufferNoErr)
            var audioSB: CMSampleBuffer?
            #expect(CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault,
                dataBuffer: try #require(block),
                formatDescription: unwrappedAudioFmt,
                sampleCount: 1024,
                presentationTimeStamp: CMTime(value: CMTimeValue(i * 1024), timescale: 48_000),
                packetDescriptions: nil,
                sampleBufferOut: &audioSB
            ) == noErr)
            manager.appendAudioSampleBuffer(try #require(audioSB))
        }

        let savedURL = await withCheckedContinuation { (cont: CheckedContinuation<URL?, Never>) in
            manager.stopRecording { url in cont.resume(returning: url) }
        }
        let finalURL = try #require(savedURL)
        #expect(FileManager.default.fileExists(atPath: finalURL.path))
        // Multi-track real-time recording must not be throttled by offline interleaving
        // (without expectsMediaDataInRealTime, >55% of frames drop).
        #expect(manager.droppedVideoFrameCount == 0)
    }

    @Test("RecordingManager preserves playable fragmented MP4 on disk when writer fails mid-recording")
    func recordingManagerPreservesPlayablePartialFileOnWriterFailure() async throws {
        let manager = RecordingManager()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-rec-failure-partial-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let errorReceived = OSAllocatedUnfairLock(initialState: false)
        manager.onRecordingError = { _ in
            errorReceived.withLock { $0 = true }
        }

        var config = RecordingConfig()
        config.codec = .hevc
        config.includeAudio = true
        config.includeEffectsInRecordings = false
        config.customDirectory = tempDir

        let outputURL = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
            manager.startRecording(width: 160, height: 120, hasAudio: true, config: config) { result in
                cont.resume(with: result)
            }
        }

        // Append one valid interleaved 48 kHz stereo PCM audio buffer at session start, then
        // feed a mismatched planar PCM buffer after 3.0 s of video so AVAssetWriter fails cleanly
        // (e.g. -12737) without throwing an ObjC NSInvalidArgumentException.
        @Sendable func makePCM(asbd: AudioStreamBasicDescription, sampleCount: Int, byteCount: Int, pts: CMTime) throws -> CMSampleBuffer {
            var mutableASBD = asbd
            var fmt: CMAudioFormatDescription?
            #expect(CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &mutableASBD,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: 0,
                magicCookie: nil,
                extensions: nil,
                formatDescriptionOut: &fmt
            ) == noErr)
            var block: CMBlockBuffer?
            #expect(CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: byteCount,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: byteCount,
                flags: 0,
                blockBufferOut: &block
            ) == kCMBlockBufferNoErr)
            var sb: CMSampleBuffer?
            #expect(CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault,
                dataBuffer: try #require(block),
                formatDescription: try #require(fmt),
                sampleCount: sampleCount,
                presentationTimeStamp: pts,
                packetDescriptions: nil,
                sampleBufferOut: &sb
            ) == noErr)
            return try #require(sb)
        }

        let validPCM = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        let mismatchedPlanarPCM = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 16,
            mReserved: 0
        )

        // Write 3.0 s of valid video (30 fps) + audio (48 kHz stereo PCM) so at least one
        // complete 2 s movie fragment is flushed to disk.
        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        let audioChunks = Int((3.0 * 48_000.0) / 1024.0)
        var nextAudioChunk = 0
        for i in 0..<90 {
            var pb: CVPixelBuffer?
            #expect(CVPixelBufferCreate(
                kCFAllocatorDefault, 160, 120, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb
            ) == kCVReturnSuccess)
            let pixelBuffer = try #require(pb)
            var fmtDesc: CMVideoFormatDescription?
            #expect(CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &fmtDesc
            ) == noErr)
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: 30),
                presentationTimeStamp: CMTime(value: CMTimeValue(i), timescale: 30),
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
            let sample = try #require(sb)
            let boxedSample = UncheckedSendableBox(sample)
            // Retry the same frame only if AVAssetWriterInput reports backpressure (no fixed sleep).
            #expect(await waitUntil(timeout: .seconds(5), pollInterval: .milliseconds(5)) {
                let dropsBefore = manager.droppedVideoFrameCount
                manager.appendVideoSampleBuffer(boxedSample.value)
                await manager.drainWriteQueue()
                return manager.droppedVideoFrameCount == dropsBefore
            })
            let videoTime = Double(i) / 30.0
            while nextAudioChunk < audioChunks && Double(nextAudioChunk * 1024) / 48_000.0 <= videoTime {
                manager.appendAudioSampleBuffer(try makePCM(
                    asbd: validPCM,
                    sampleCount: 1024,
                    byteCount: 1024 * 4,
                    pts: CMTime(value: CMTimeValue(nextAudioChunk * 1024), timescale: 48_000)
                ))
                nextAudioChunk += 1
            }
            await manager.drainWriteQueue()
        }

        // Trigger a real AVAssetWriter failure by feeding a mismatched planar PCM buffer, then
        // follow up until the writer observes `.failed` and runs `handleWriterFailureLocked`.
        let mismatchCounter = OSAllocatedUnfairLock(initialState: 0)
        let baseAudioChunk = nextAudioChunk
        #expect(await waitUntil(timeout: .seconds(5), pollInterval: .milliseconds(15)) {
            if errorReceived.withLock({ $0 }) && !manager.hasActiveOrFinalizingRecording {
                return true
            }
            let offset = mismatchCounter.withLock { count -> Int in
                let current = count
                count += 1
                return current
            }
            if let badPCM = try? makePCM(
                asbd: mismatchedPlanarPCM,
                sampleCount: 1024,
                byteCount: 1024 * 4,
                pts: CMTime(value: CMTimeValue((baseAudioChunk + offset) * 1024), timescale: 48_000)
            ) {
                manager.appendAudioSampleBuffer(badPCM)
                await manager.drainWriteQueue()
            }
            return errorReceived.withLock { $0 } && !manager.hasActiveOrFinalizingRecording
        })

        #expect(errorReceived.withLock { $0 })
        #expect(!manager.isRecordingActive)
        #expect(!manager.hasActiveOrFinalizingRecording)
        #expect(FileManager.default.fileExists(atPath: outputURL.path))

        // Verify the preserved partial MP4 is readable and contains playable frames up to the
        // last flushed 2 s movie fragment.
        let asset = AVURLAsset(url: outputURL)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        #expect(videoTracks.count == 1)
        let duration = CMTimeGetSeconds(try await asset.load(.duration))
        #expect(duration >= 1.5)

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: try #require(videoTracks.first), outputSettings: nil)
        reader.add(output)
        #expect(reader.startReading())
        var decodedFrames = 0
        while output.copyNextSampleBuffer() != nil {
            decodedFrames += 1
        }
        #expect(decodedFrames >= 45)
    }

    @Test("HDR recording requested with H.264 automatically writes a playable 10-bit HEVC MP4")
    func hdrRecordingWithH264UpgradesToPlayableHEVC() async throws {
        let renderer = try #require(MetalRenderer())
        renderer.apply(DisplaySettings(colorSpaceMode: .hdr10PQ), edrHeadroom: 1.0)
        let manager = RecordingManager()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-rec-hdr-upgrade-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var config = RecordingConfig()
        config.codec = .h264
        config.includeAudio = false
        config.includeEffectsInRecordings = true
        config.colorSpaceMode = .hdr10PQ
        config.customDirectory = tempDir

        _ = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
            manager.startRecording(
                width: 64,
                height: 64,
                hasAudio: false,
                config: config,
                hdrSignalDetected: true,
                detectedHDRMode: .hdr10PQ
            ) { result in
                cont.resume(with: result)
            }
        }

        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        for i in 0..<12 {
            var pb: CVPixelBuffer?
            #expect(CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb) == kCVReturnSuccess)
            let pixelBuffer = try #require(pb)
            var fmtDesc: CMVideoFormatDescription?
            #expect(CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &fmtDesc) == noErr)
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: 60),
                presentationTimeStamp: CMTime(value: CMTimeValue(i), timescale: 60),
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
            if i == 0 { try Self.buildPipelines(for: try #require(sb), renderer: renderer, isHDR: true) }
            manager.appendProcessedVideoFrame(sampleBuffer: try #require(sb), renderer: renderer)
            await manager.drainWriteQueue()
        }

        let savedURL = await withCheckedContinuation { (cont: CheckedContinuation<URL?, Never>) in
            manager.stopRecording { url in cont.resume(returning: url) }
        }
        let finalURL = try #require(savedURL)
        let asset = AVURLAsset(url: finalURL)
        let videoTrack = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let descriptions = try await videoTrack.load(.formatDescriptions)
        let firstDesc = try #require(descriptions.first)
        let mediaSubType = CMFormatDescriptionGetMediaSubType(firstDesc)
        #expect(mediaSubType == kCMVideoCodecType_HEVC, "expected HEVC ('hvc1') for HDR recording, got \(PixelFormatClassifier.fourCCString(mediaSubType))")
    }

    /// Builds what a recording or replay of `frame` needs, so that not even its first frame is left out.
    static func buildPipelines(for frame: CMSampleBuffer, renderer: MetalRenderer, isHDR: Bool = false) throws {
        let source = try #require(CMSampleBufferGetImageBuffer(frame))
        var target: CVPixelBuffer?
        CVPixelBufferCreate(
            kCFAllocatorDefault, CVPixelBufferGetWidth(source), CVPixelBufferGetHeight(source),
            isHDR ? kCVPixelFormatType_64RGBAHalf : kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey as String: [:], kCVPixelBufferMetalCompatibilityKey as String: true] as CFDictionary,
            &target
        )
        #expect(renderer.renderOffscreenPixelBuffer(source: source, destination: try #require(target)))
    }

    @Test("Auto-Split HDR guard keeps HDR-interpreted frames out of a closing SDR recording")
    func autoSplitSDRRecordingDropsTailHDRFrames() async throws {
        let renderer = try #require(MetalRenderer())
        renderer.apply(DisplaySettings(colorSpaceMode: .rec709), edrHeadroom: 1.0)
        let manager = RecordingManager()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-rec-sdr-tail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var config = RecordingConfig()
        config.codec = .h264
        config.includeAudio = false
        config.includeEffectsInRecordings = true
        config.colorSpaceMode = .rec709
        config.autoSplitRecordingOnHDRSwitch = true
        config.customDirectory = tempDir

        _ = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
            manager.startRecording(width: 64, height: 64, hasAudio: false, config: config) { result in
                cont.resume(with: result)
            }
        }

        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        func makeFrame(index: Int, gray: UInt8) throws -> CMSampleBuffer {
            var pb: CVPixelBuffer?
            #expect(CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb) == kCVReturnSuccess)
            let pixelBuffer = try #require(pb)
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
                memset(base, Int32(gray), CVPixelBufferGetBytesPerRow(pixelBuffer) * 64)
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
            var fmtDesc: CMVideoFormatDescription?
            #expect(CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &fmtDesc) == noErr)
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: 60),
                presentationTimeStamp: CMTime(value: CMTimeValue(index), timescale: 60),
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

        // Write 8 SDR frames, then begin an explicit SDR -> HDR split and flip renderer to HDR10
        // (simulating frames still arriving before stopRecording drains the queue).
        try Self.buildPipelines(for: try makeFrame(index: 0, gray: 180), renderer: renderer)
        for i in 0..<8 {
            manager.appendProcessedVideoFrame(sampleBuffer: try makeFrame(index: i, gray: 180), renderer: renderer)
            await manager.drainWriteQueue()
        }
        manager.beginHDRSplitWithhold()
        renderer.setColorSpaceMode(.hdr10PQ)
        #expect(renderer.isHDRSignalDetected)
        for i in 8..<12 {
            manager.appendProcessedVideoFrame(sampleBuffer: try makeFrame(index: i, gray: 255), renderer: renderer)
            await manager.drainWriteQueue()
        }

        let savedURL = await withCheckedContinuation { (cont: CheckedContinuation<URL?, Never>) in
            manager.stopRecording { url in cont.resume(returning: url) }
        }
        let finalURL = try #require(savedURL)
        let asset = AVURLAsset(url: finalURL)
        let vTrack = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(
            track: vTrack,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        reader.add(output)
        #expect(reader.startReading())
        var decodedPTS: [Double] = []
        var lastFrameLuma: UInt8 = 0
        while let sb = output.copyNextSampleBuffer() {
            let t = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb))
            if t.isFinite { decodedPTS.append(t) }
            if let pb = CMSampleBufferGetImageBuffer(sb) {
                CVPixelBufferLockBaseAddress(pb, .readOnly)
                if let base = CVPixelBufferGetBaseAddress(pb) {
                    let row = base.advanced(by: 32 * CVPixelBufferGetBytesPerRow(pb)).assumingMemoryBound(to: UInt8.self)
                    lastFrameLuma = row[32 * 4 + 1]
                }
                CVPixelBufferUnlockBaseAddress(pb, .readOnly)
            }
        }
        #expect(decodedPTS.count == 8, "HDR tail frames should not be written into closing SDR clip (got \(decodedPTS.count) frames)")
        #expect(abs(Int(lastFrameLuma) - 180) <= 12, "last SDR frame should remain ~180 SDR gray, not 255 HDR tail (got \(lastFrameLuma))")
    }

    @Test("Auto-Split on SDR -> HDR persists cleanly and splits/restarts active SDR recording when enabled")
    @MainActor
    func autoSplitRecordingOnHDRSwitchPersistenceAndBehavior() async throws {
        // 1. Flat JSON decode defaults to false for older saved preferences and round-trips true.
        let legacyDecoded = try JSONDecoder().decode(RecordingConfig.self, from: Data("{}".utf8))
        #expect(legacyDecoded.autoSplitRecordingOnHDRSwitch == false)
        var enabledConfig = RecordingConfig()
        enabledConfig.autoSplitRecordingOnHDRSwitch = true
        let roundTripped = try JSONDecoder().decode(RecordingConfig.self, from: try JSONEncoder().encode(enabledConfig))
        #expect(roundTripped.autoSplitRecordingOnHDRSwitch == true)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-hdr-autosplit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 2. When disabled (default): switching to HDR mid-SDR-recording keeps recording SDR and posts an info notice.
        let engine = CaptureEngine()
        engine.isRunning = true
        engine.recordingConfig.customDirectory = tempDir
        engine.recordingConfig.includeAudio = false
        engine.recordingConfig.colorSpaceMode = .rec709
        engine.recordingConfig.autoSplitRecordingOnHDRSwitch = false
        engine.startRecording()
        #expect(engine.isRecording)
        #expect(!engine.recordingStartedInHDR)

        engine.recordingConfig.colorSpaceMode = .hdr10PQ
        #expect(engine.isRecording)
        #expect(!engine.recordingStartedInHDR)
        #expect(engine.notices.contains { $0.source == .recording && $0.severity == .info && $0.message.contains("tone-mapped") })

        // 3. When enabled: switching to HDR mid-SDR-recording finalizes the SDR clip and restarts in 10-bit HDR.
        engine.clearNotices(for: .recording)
        engine.recordingConfig.colorSpaceMode = .rec709
        engine.recordingConfig.autoSplitRecordingOnHDRSwitch = true
        engine.recordingConfig.colorSpaceMode = .hdr10PQ
        #expect(await waitUntil {
            await MainActor.run {
                engine.isRecording && engine.recordingStartedInHDR && !engine.isSplittingRecordingForHDR
            }
        })
        #expect(engine.notices.contains { $0.source == .recording && $0.severity == .info && $0.message.localizedCaseInsensitiveContains("restarted recording in 10-bit HDR") })

        engine.stopRecording()
        #expect(await waitUntil {
            await MainActor.run { !engine.hasActiveOrFinalizingRecording }
        })
    }

    @Test("S1 regression Case A: raw Rec.709 recording with Auto-Split enabled never withholds PQ-tagged frames when no split starts")
    func autoSplitFixedSDRRawDoesNotWithholdHDRFrames() async throws {
        let manager = RecordingManager()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-rec-s1-caseA-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var config = RecordingConfig()
        config.codec = .h264
        config.includeAudio = false
        config.includeEffectsInRecordings = false
        config.colorSpaceMode = .rec709
        config.autoSplitRecordingOnHDRSwitch = true
        config.customDirectory = tempDir

        _ = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
            manager.startRecording(width: 64, height: 64, hasAudio: false, config: config) { result in
                cont.resume(with: result)
            }
        }

        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        let frameCount = 12
        for i in 0..<frameCount {
            var pb: CVPixelBuffer?
            #expect(CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb) == kCVReturnSuccess)
            let pixelBuffer = try #require(pb)
            CVBufferSetAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
            CVBufferSetAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
            var fmtDesc: CMVideoFormatDescription?
            #expect(CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &fmtDesc) == noErr)
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: 60),
                presentationTimeStamp: CMTime(value: CMTimeValue(i), timescale: 60),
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
            let sample = UncheckedSendableBox(try #require(sb))
            #expect(await waitUntil(timeout: .seconds(5), pollInterval: .milliseconds(5)) {
                let dropsBefore = manager.droppedVideoFrameCount
                manager.appendVideoSampleBuffer(sample.value)
                await manager.drainWriteQueue()
                return manager.droppedVideoFrameCount == dropsBefore
            })
        }

        let savedURL = await withCheckedContinuation { (cont: CheckedContinuation<URL?, Never>) in
            manager.stopRecording { url in cont.resume(returning: url) }
        }
        let finalURL = try #require(savedURL)
        let asset = AVURLAsset(url: finalURL)
        let vTrack = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(
            track: vTrack,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        reader.add(output)
        #expect(reader.startReading())
        var decoded = 0
        while output.copyNextSampleBuffer() != nil {
            decoded += 1
        }
        #expect(decoded + manager.droppedVideoFrameCount == frameCount)
        #expect(decoded == frameCount, "All PQ-tagged raw frames must be saved when no split was started (got \(decoded)/\(frameCount))")
    }

    @Test("S1 regression Case B: enabling Auto-Split after HDR already began never withholds subsequent frames")
    @MainActor
    func autoSplitToggledMidHDRRecordingContinuesSavingFrames() async throws {
        let engine = CaptureEngine()
        let renderer = try #require(engine.renderer)
        renderer.apply(DisplaySettings(colorSpaceMode: .rec709), edrHeadroom: 1.0)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-rec-s1-caseB-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        engine.isRunning = true
        engine.recordingConfig.customDirectory = tempDir
        engine.recordingConfig.includeAudio = false
        engine.recordingConfig.includeEffectsInRecordings = true
        engine.recordingConfig.colorSpaceMode = .rec709
        engine.recordingConfig.autoSplitRecordingOnHDRSwitch = false
        engine.startRecording()
        await engine.recordingManager.drainWriteQueue()

        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        func makeFrame(index: Int) throws -> CMSampleBuffer {
            var pb: CVPixelBuffer?
            #expect(CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb) == kCVReturnSuccess)
            let pixelBuffer = try #require(pb)
            var fmtDesc: CMVideoFormatDescription?
            #expect(CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &fmtDesc) == noErr)
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: 60),
                presentationTimeStamp: CMTime(value: CMTimeValue(index), timescale: 60),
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

        // Write 5 SDR frames, then switch to HDR with Auto-Split OFF (clip stays open in SDR).
        try Self.buildPipelines(for: try makeFrame(index: 0), renderer: renderer)
        for i in 0..<5 {
            engine.recordingManager.appendProcessedVideoFrame(sampleBuffer: try makeFrame(index: i), renderer: renderer)
            await engine.recordingManager.drainWriteQueue()
        }
        renderer.setColorSpaceMode(.hdr10PQ)
        engine.recordingConfig.colorSpaceMode = .hdr10PQ
        #expect(engine.isRecording && !engine.recordingStartedInHDR)

        // Now flip Auto-Split ON after the transition already happened: frames must keep being written.
        engine.recordingConfig.autoSplitRecordingOnHDRSwitch = true
        for i in 5..<13 {
            engine.recordingManager.appendProcessedVideoFrame(sampleBuffer: try makeFrame(index: i), renderer: renderer)
            await engine.recordingManager.drainWriteQueue()
        }

        let savedURL = await withCheckedContinuation { (cont: CheckedContinuation<URL?, Never>) in
            engine.recordingManager.stopRecording { url in cont.resume(returning: url) }
        }
        let finalURL = try #require(savedURL)
        let asset = AVURLAsset(url: finalURL)
        let vTrack = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(
            track: vTrack,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        reader.add(output)
        #expect(reader.startReading())
        var decoded = 0
        while output.copyNextSampleBuffer() != nil {
            decoded += 1
        }
        #expect(decoded == 13, "Frames sent after toggling Auto-Split mid-recording must not be silently dropped (got \(decoded)/13)")
    }

    @Test("T1 regression: stopping after an async writer failure preserves the playable partial MP4 and reports the error")
    func stopAfterAsyncWriterFailurePreservesPlayableFileAndReportsError() async throws {
        let manager = RecordingManager()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-rec-t1-stop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let receivedError = OSAllocatedUnfairLock<Error?>(initialState: nil)
        manager.onRecordingError = { err in
            receivedError.withLock { $0 = err }
        }

        var config = RecordingConfig()
        config.codec = .hevc
        config.includeAudio = true
        config.includeEffectsInRecordings = false
        config.customDirectory = tempDir

        let outputURL = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
            manager.startRecording(width: 160, height: 120, hasAudio: true, config: config) { result in
                cont.resume(with: result)
            }
        }

        @Sendable func makePCM(asbd: AudioStreamBasicDescription, sampleCount: Int, byteCount: Int, pts: CMTime) throws -> CMSampleBuffer {
            var mutableASBD = asbd
            var fmt: CMAudioFormatDescription?
            #expect(CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &mutableASBD,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: 0,
                magicCookie: nil,
                extensions: nil,
                formatDescriptionOut: &fmt
            ) == noErr)
            var block: CMBlockBuffer?
            #expect(CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: byteCount,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: byteCount,
                flags: 0,
                blockBufferOut: &block
            ) == kCMBlockBufferNoErr)
            var sb: CMSampleBuffer?
            #expect(CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault,
                dataBuffer: try #require(block),
                formatDescription: try #require(fmt),
                sampleCount: sampleCount,
                presentationTimeStamp: pts,
                packetDescriptions: nil,
                sampleBufferOut: &sb
            ) == noErr)
            return try #require(sb)
        }

        let validPCM = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        let mismatchedPlanarPCM = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 16,
            mReserved: 0
        )

        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        let audioChunks = Int((3.0 * 48_000.0) / 1024.0)
        var nextAudioChunk = 0
        for i in 0..<90 {
            var pb: CVPixelBuffer?
            #expect(CVPixelBufferCreate(
                kCFAllocatorDefault, 160, 120, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb
            ) == kCVReturnSuccess)
            let pixelBuffer = try #require(pb)
            var fmtDesc: CMVideoFormatDescription?
            #expect(CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &fmtDesc
            ) == noErr)
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: 30),
                presentationTimeStamp: CMTime(value: CMTimeValue(i), timescale: 30),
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
            let boxedSample = UncheckedSendableBox(try #require(sb))
            #expect(await waitUntil(timeout: .seconds(5), pollInterval: .milliseconds(5)) {
                let dropsBefore = manager.droppedVideoFrameCount
                manager.appendVideoSampleBuffer(boxedSample.value)
                await manager.drainWriteQueue()
                return manager.droppedVideoFrameCount == dropsBefore
            })
            let videoTime = Double(i) / 30.0
            while nextAudioChunk < audioChunks && Double(nextAudioChunk * 1024) / 48_000.0 <= videoTime {
                manager.appendAudioSampleBuffer(try makePCM(
                    asbd: validPCM,
                    sampleCount: 1024,
                    byteCount: 1024 * 4,
                    pts: CMTime(value: CMTimeValue(nextAudioChunk * 1024), timescale: 48_000)
                ))
                nextAudioChunk += 1
            }
            await manager.drainWriteQueue()
        }

        // Send ONE mismatched PCM buffer, wait 1 s with no further frames so AVAssetWriter fails
        // asynchronously, then call stopRecording.
        let badPCM = try makePCM(
            asbd: mismatchedPlanarPCM,
            sampleCount: 1024,
            byteCount: 1024 * 4,
            pts: CMTime(value: CMTimeValue(nextAudioChunk * 1024), timescale: 48_000)
        )
        manager.appendAudioSampleBuffer(badPCM)
        await manager.drainWriteQueue()
        try await Task.sleep(for: .milliseconds(350))

        let stoppedURL = await withCheckedContinuation { (cont: CheckedContinuation<URL?, Never>) in
            manager.stopRecording { url in cont.resume(returning: url) }
        }
        #expect(stoppedURL == nil)
        let err = try #require(receivedError.withLock { $0 })
        #expect(RecordingManager.partialFileURL(from: err) == outputURL)
        #expect(FileManager.default.fileExists(atPath: outputURL.path))

        let asset = AVURLAsset(url: outputURL)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        #expect(videoTracks.count == 1)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: try #require(videoTracks.first), outputSettings: nil)
        reader.add(output)
        #expect(reader.startReading())
        var decodedFrames = 0
        while output.copyNextSampleBuffer() != nil {
            decodedFrames += 1
        }
        #expect(decodedFrames >= 45)
    }
}

extension PrismVideoEncoderTests {
    enum EffectSwitchOutput: CaseIterable { case sdrRecording, hdr10Recording, replay }

    @Test(
        "Slow pipeline builds at the start and at an effect switch leave no gap in the file",
        .tags(.realtime),
        arguments: EffectSwitchOutput.allCases
    )
    func effectSwitchWithSlowPipelineBuildsLeavesNoGap(output: EffectSwitchOutput) async throws {
        let renderer = try #require(MetalRenderer())
        // Waiting for one such build would lose about ten frames.
        renderer.testPipelineBuildHook.withLock { $0 = { usleep(200_000) } }
        let isHDR = output == .hdr10Recording
        var display = DisplaySettings()
        display.colorSpaceMode = isHDR ? .hdr10PQ : .rec709
        display.effects.pictureEnabled = true
        display.effects.pictureBrightness = 0.2
        renderer.apply(display, edrHeadroom: 1)

        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-effect-switch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var config = RecordingConfig()
        config.codec = .hevc
        config.colorSpaceMode = display.colorSpaceMode
        config.includeAudio = false
        config.includeEffectsInRecordings = true
        config.customDirectory = folder

        let width = 320, height = 180
        let recorder = RecordingManager()
        let replay = ReplayBufferManager(segmentDurationSeconds: 1.0)
        if output == .replay {
            replay.start(width: width, height: height, hasAudio: false, durationSeconds: 15, config: config)
            #expect(await waitUntil { replay.hasPreparedSegment })
        } else {
            _ = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
                recorder.startRecording(width: width, height: height, hasAudio: false, config: config) {
                    cont.resume(with: $0)
                }
            }
        }

        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        var created: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &created)
        let picture = try #require(created)
        CVPixelBufferLockBaseAddress(picture, [])
        memset(CVPixelBufferGetBaseAddress(picture), 110, CVPixelBufferGetBytesPerRow(picture) * height)
        CVPixelBufferUnlockBaseAddress(picture, [])
        var createdFormat: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: picture, formatDescriptionOut: &createdFormat
        )
        let format = try #require(createdFormat)

        let frameCount = 90
        var next = ContinuousClock.now
        for i in 0..<frameCount {
            try await Task.sleep(until: next, clock: .continuous)
            next = max(next + .nanoseconds(16_666_667), .now + .milliseconds(15))
            if i == 45 {
                display.effects.crtScanlinesEnabled = true
                display.effects.pictureBrightness = -0.2
                renderer.apply(display, edrHeadroom: 1)
            }
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: 60),
                presentationTimeStamp: CMTime(value: CMTimeValue(i), timescale: 60),
                decodeTimeStamp: .invalid
            )
            var sample: CMSampleBuffer?
            CMSampleBufferCreateReadyWithImageBuffer(
                allocator: kCFAllocatorDefault, imageBuffer: picture, formatDescription: format,
                sampleTiming: &timing, sampleBufferOut: &sample
            )
            if output == .replay {
                replay.appendProcessedVideoFrame(sampleBuffer: try #require(sample), renderer: renderer)
            } else {
                recorder.appendProcessedVideoFrame(sampleBuffer: try #require(sample), renderer: renderer)
            }
        }

        let url: URL
        if output == .replay {
            url = try await withCheckedThrowingContinuation { cont in
                replay.saveReplay(to: folder) { cont.resume(with: $0) }
            }
        } else {
            let saved = await withCheckedContinuation { cont in recorder.stopRecording { cont.resume(returning: $0) } }
            url = try #require(saved)
        }

        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        let samples = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange]
        )
        reader.add(samples)
        #expect(reader.startReading())
        var frames: [(time: Double, luma: Double)] = []
        while let sample = samples.copyNextSampleBuffer() {
            guard let image = CMSampleBufferGetImageBuffer(sample) else { continue }
            CVPixelBufferLockBaseAddress(image, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
            let base = try #require(CVPixelBufferGetBaseAddressOfPlane(image, 0))
            let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
            let column = (0..<height).map {
                Double(base.load(fromByteOffset: $0 * stride + width / 2 * 2, as: UInt16.self) >> 6)
            }
            frames.append((CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample)), column.reduce(0, +) / Double(height)))
        }

        // A busy test machine may lose the odd frame, but not the ten or more that waiting costs.
        let lost = output == .replay ? replay.dropCounts.backlogCap : recorder.droppedVideoFrameCount
        let longestGap = zip(frames.dropFirst(), frames).map { $0.time - $1.time }.max() ?? 1
        #expect(lost <= 3, "lost \(lost) of \(frameCount) frames")
        #expect(longestGap < 0.07, "\(Int(longestGap * 1000)) ms without a new frame")
        // Only the frames before the first pipelines were ready are left out.
        #expect(frames.count > 60, "got \(frames.count) frames")

        let first = try #require(frames.first).luma
        let last = try #require(frames.last).luma
        #expect(abs(first - frames[frames.count / 4].luma) < 8, "the first frame already has the effect it started with")
        #expect(first - last > 20, "the new look is in the file (\(first) -> \(last))")

        await withCheckedContinuation { cont in replay.stop { cont.resume() } }
    }
}

@Suite("macOS 14–15 Legacy Fallback Tests")
struct LegacyFallbackTests {
    @Test("LegacySampleBufferSink writes playable MP4 via forceLegacy")
    func legacySampleBufferSinkWritesPlayableMP4() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-legacy-sb-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let url = tempDir.appendingPathComponent("legacy-sb.mp4")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 64,
            AVVideoHeightKey: 64
        ])
        let sink = try #require(AssetWriterBridge.makeSampleBufferSink(
            writer: writer, input: input, expectsRealTime: true, forceLegacy: true
        ))
        try AssetWriterBridge.start(writer, errorDomain: "com.prism.test", forceLegacy: true)
        writer.startSession(atSourceTime: .zero)

        let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
        for i in 0..<6 {
            var pb: CVPixelBuffer?
            #expect(CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb) == kCVReturnSuccess)
            let pixelBuffer = try #require(pb)
            var fmtDesc: CMVideoFormatDescription?
            #expect(CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &fmtDesc) == noErr)
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: 30),
                presentationTimeStamp: CMTime(value: CMTimeValue(i), timescale: 30),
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
            if i == 0 {
                _ = try sink.appendImmediately(try #require(sb))
            } else {
                try await sink.appendAsync(try #require(sb), writer: writer)
            }
        }
        sink.finish()
        await writer.finishWriting()
        #expect(writer.status == .completed)

        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        #expect(tracks.count == 1)
    }

    @Test("LegacyPixelBufferSink writes playable MP4 via forceLegacy")
    func legacyPixelBufferSinkWritesPlayableMP4() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-legacy-pb-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let url = tempDir.appendingPathComponent("legacy-pb.mp4")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 64,
            AVVideoHeightKey: 64
        ])
        let sink = try #require(AssetWriterBridge.makePixelBufferSink(
            writer: writer,
            input: input,
            pixelFormat: kCVPixelFormatType_32BGRA,
            width: 64,
            height: 64,
            forceLegacy: true
        ))
        try AssetWriterBridge.start(writer, errorDomain: "com.prism.test", forceLegacy: true)
        writer.startSession(atSourceTime: .zero)

        var appended = 0
        for i in 0..<6 {
            guard sink.isReadyForImmediateAppend, let pb = sink.makePixelBuffer() else { continue }
            if try sink.appendImmediately(pb, with: CMTime(value: CMTimeValue(i), timescale: 30)) {
                appended += 1
            }
        }
        #expect(appended >= 1)
        sink.finish()
        await writer.finishWriting()
        #expect(writer.status == .completed)

        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        #expect(tracks.count == 1)
    }

    @Test("AudioEngine.connectAudioGraph legacy path connects AVAudioSourceNode cleanly")
    func legacyAudioGraphConnectsCleanly() throws {
        let engine = AVAudioEngine()
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let node = AVAudioSourceNode(format: format) { _, _, _, _ in noErr }
        engine.attach(node)
        try AudioEngine.connectAudioGraph(engine, source: node, format: format, forceLegacy: true)
        #expect(engine.outputConnectionPoints(for: node, outputBus: 0).count == 1)
    }

    @Test("HDR JPEG screenshot macOS 14 fallback writes valid JPEG file")
    func legacyHDRJPEGScreenshotFallback() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-legacy-jpg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cs = try #require(CGColorSpace(name: CGColorSpace.itur_2100_PQ))
        let width = 16
        let height = 16
        let bytesPerRow = width * 8
        let pixels = [UInt16](repeating: 32768, count: width * height * 4)
        let provider = try #require(CGDataProvider(data: Data(bytes: pixels, count: pixels.count * 2) as CFData))
        let hdrImage = try #require(CGImage(
            width: width,
            height: height,
            bitsPerComponent: 16,
            bitsPerPixel: 64,
            bytesPerRow: bytesPerRow,
            space: cs,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
        let outURL = tempDir.appendingPathComponent("legacy-hdr.jpg")
        #expect(CaptureEngine.writeScreenshot(cgImage: hdrImage, format: .jpeg, to: outURL, forceLegacyHDRJPEG: true))
        let data = try Data(contentsOf: outURL)
        #expect(data.starts(with: [0xFF, 0xD8, 0xFF]))
    }
}

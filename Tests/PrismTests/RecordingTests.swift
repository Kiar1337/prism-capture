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
}

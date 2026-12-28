import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import Testing
@testable import Prism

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

        for i in 0..<6 {
            let pixelBuffer = try TestMediaFactories.makeBGRABuffer(width: 64, height: 64, value: 0)
            let sample = try TestMediaFactories.makeVideoSampleBuffer(
                pixelBuffer: pixelBuffer,
                pts: CMTime(value: CMTimeValue(i), timescale: 30),
                duration: CMTime(value: 1, timescale: 30)
            )
            if i == 0 {
                _ = try sink.appendImmediately(sample)
            } else {
                try await sink.appendAsync(sample, writer: writer)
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

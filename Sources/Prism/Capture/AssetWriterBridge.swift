@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

/// Abstraction over `AVAssetWriterInput` (macOS 14–25) and the modern `AVAssetWriterInput`
/// receivers introduced in macOS 26 (replacing APIs deprecated in macOS 27).
///
/// All methods on a sink are expected to be called from the owning writer's serial queue
/// (or a single async task for `appendAsync`).
protocol SampleBufferSink: AnyObject {
    /// Non-blocking real-time append. Returns `true` if accepted, `false` if the encoder is
    /// not ready (backpressure), or throws if the writer failed.
    func appendImmediately(_ sampleBuffer: CMSampleBuffer) throws -> Bool
    /// Async offline append that suspends until the encoder is ready.
    func appendAsync(_ sampleBuffer: CMSampleBuffer, writer: AVAssetWriter) async throws
    func finish()
}

/// Abstraction over `AVAssetWriterInputPixelBufferAdaptor` (macOS 14–25) and
/// `AVAssetWriterInput.PixelBufferReceiver` (macOS 26+).
protocol PixelBufferSink: AnyObject {
    /// Whether the legacy input is ready before allocating a destination buffer.
    /// On macOS 26+, backpressure is handled by `appendImmediately` and the caller's in-flight cap.
    var isReadyForImmediateAppend: Bool { get }
    /// Allocates a destination `CVPixelBuffer` from the writer's pool.
    func makePixelBuffer() -> CVPixelBuffer?
    /// Non-blocking real-time append. Returns `true` if accepted, `false` if not ready, or throws on writer failure.
    func appendImmediately(_ pixelBuffer: CVPixelBuffer, with presentationTime: CMTime) throws -> Bool
    func finish()
}

enum AssetWriterBridge {
    static func start(_ writer: AVAssetWriter, errorDomain: String, forceLegacy: Bool = false) throws {
        if !forceLegacy, #available(macOS 26.0, *) {
            try writer.start()
        } else {
            guard writer.startWriting() else {
                throw writer.error ?? NSError(
                    domain: errorDomain,
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "Failed to start AVAssetWriter."]
                )
            }
        }
    }

    static func makeSampleBufferSink(
        writer: AVAssetWriter,
        input: AVAssetWriterInput,
        expectsRealTime: Bool,
        forceLegacy: Bool = false
    ) -> (any SampleBufferSink)? {
        guard writer.canAdd(input) else { return nil }
        // Even on macOS 26–27 where `expectsMediaDataInRealTime` is deprecated in favor of
        // `appendImmediately`, AVAssetWriter still uses this flag to disable offline multi-track
        // interleaving backpressure; leaving it false drops >50% of video frames when recording
        // video + audio together.
        input.expectsMediaDataInRealTime = expectsRealTime
        if !forceLegacy, #available(macOS 26.0, *) {
            let receiver = writer.inputReceiver(for: input)
            return ModernSampleBufferSink(receiver: receiver)
        } else {
            writer.add(input)
            return LegacySampleBufferSink(input: input)
        }
    }

    static func makePixelBufferSink(
        writer: AVAssetWriter,
        input: AVAssetWriterInput,
        pixelFormat: OSType,
        width: Int,
        height: Int,
        forceLegacy: Bool = false
    ) -> (any PixelBufferSink)? {
        guard writer.canAdd(input) else { return nil }
        // Required on macOS 26–27 as well as 14–25 so multi-track video+audio interleaving
        // does not throttle `PixelBufferReceiver.appendImmediately`.
        input.expectsMediaDataInRealTime = true
        if !forceLegacy, #available(macOS 26.0, *) {
            var attrs = CVPixelBufferCreationAttributes(
                pixelFormatType: CVPixelFormatType(rawValue: pixelFormat),
                size: CVImageSize(width: width, height: height),
                compatibility: [.metalTexture]
            )
            attrs.backing = .ioSurface
            let receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: attrs)
            return ModernPixelBufferSink(
                receiver: receiver,
                pixelFormat: pixelFormat,
                width: width,
                height: height
            )
        } else {
            writer.add(input)
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferMetalCompatibilityKey as String: true
            ]
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: input,
                sourcePixelBufferAttributes: attrs
            )
            return LegacyPixelBufferSink(input: input, adaptor: adaptor)
        }
    }
}

// MARK: - macOS 26+ Implementations

@available(macOS 26.0, *)
private final class ModernSampleBufferSink: SampleBufferSink {
    private let receiver: AVAssetWriterInput.SampleBufferReceiver

    init(receiver: AVAssetWriterInput.SampleBufferReceiver) {
        self.receiver = receiver
    }

    func appendImmediately(_ sampleBuffer: CMSampleBuffer) throws -> Bool {
        nonisolated(unsafe) let rawBuffer = sampleBuffer
        let ready = CMReadySampleBuffer<CMSampleBuffer.DynamicContent>(unsafeBuffer: rawBuffer)
        return try receiver.appendImmediately(ready)
    }

    func appendAsync(_ sampleBuffer: CMSampleBuffer, writer: AVAssetWriter) async throws {
        nonisolated(unsafe) let rawBuffer = sampleBuffer
        let ready = CMReadySampleBuffer<CMSampleBuffer.DynamicContent>(unsafeBuffer: rawBuffer)
        try await receiver.append(ready)
    }

    func finish() {
        receiver.finish()
    }
}

@available(macOS 26.0, *)
private final class ModernPixelBufferSink: PixelBufferSink {
    private let receiver: AVAssetWriterInput.PixelBufferReceiver
    private let pool: CVPixelBufferPool?

    init(
        receiver: AVAssetWriterInput.PixelBufferReceiver,
        pixelFormat: OSType,
        width: Int,
        height: Int
    ) {
        self.receiver = receiver
        let pixelAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: pixelFormat,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        var createdPool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, pixelAttrs as CFDictionary, &createdPool)
        self.pool = createdPool
    }

    var isReadyForImmediateAppend: Bool { true }

    func makePixelBuffer() -> CVPixelBuffer? {
        guard let pool else { return nil }
        var pixelBuffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer) == kCVReturnSuccess else {
            return nil
        }
        return pixelBuffer
    }

    func appendImmediately(_ pixelBuffer: CVPixelBuffer, with presentationTime: CMTime) throws -> Bool {
        nonisolated(unsafe) let rawBuffer = pixelBuffer
        let readOnly = CVReadOnlyPixelBuffer(unsafeBuffer: rawBuffer)
        return try receiver.appendImmediately(readOnly, with: presentationTime)
    }

    func finish() {
        receiver.finish()
    }
}

// MARK: - macOS 14–25 Fallback Implementations

private final class LegacySampleBufferSink: SampleBufferSink {
    private let input: AVAssetWriterInput

    init(input: AVAssetWriterInput) {
        self.input = input
    }

    func appendImmediately(_ sampleBuffer: CMSampleBuffer) throws -> Bool {
        guard input.isReadyForMoreMediaData else { return false }
        return input.append(sampleBuffer)
    }

    func appendAsync(_ sampleBuffer: CMSampleBuffer, writer: AVAssetWriter) async throws {
        while !input.isReadyForMoreMediaData {
            guard writer.status == .writing else {
                throw writer.error ?? NSError(
                    domain: "com.prism.writer",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "Asset writer stopped before input became ready."]
                )
            }
            try? await Task.sleep(for: .milliseconds(2))
        }
        if !input.append(sampleBuffer) {
            throw writer.error ?? NSError(
                domain: "com.prism.writer",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "Failed to append sample buffer."]
            )
        }
    }

    func finish() {
        input.markAsFinished()
    }
}

private final class LegacyPixelBufferSink: PixelBufferSink {
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor

    init(input: AVAssetWriterInput, adaptor: AVAssetWriterInputPixelBufferAdaptor) {
        self.input = input
        self.adaptor = adaptor
    }

    var isReadyForImmediateAppend: Bool { input.isReadyForMoreMediaData }

    func makePixelBuffer() -> CVPixelBuffer? {
        guard let pool = adaptor.pixelBufferPool else { return nil }
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer)
        return status == kCVReturnSuccess ? pixelBuffer : nil
    }

    func appendImmediately(_ pixelBuffer: CVPixelBuffer, with presentationTime: CMTime) throws -> Bool {
        guard input.isReadyForMoreMediaData else { return false }
        return adaptor.append(pixelBuffer, withPresentationTime: presentationTime)
    }

    func finish() {
        input.markAsFinished()
    }
}

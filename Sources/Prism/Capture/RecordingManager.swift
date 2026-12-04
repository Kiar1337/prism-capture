@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import os
import UniformTypeIdentifiers
import VideoToolbox

public enum ScreenshotFormat: String, CaseIterable, Identifiable, Codable, Sendable {
    case png = "PNG"
    case jpeg = "JPEG"
    case heic = "HEIC"

    public var id: String { rawValue }
    public var label: String { rawValue }

    public var fileExtension: String {
        switch self {
        case .png: return "png"
        case .jpeg: return "jpg"
        case .heic: return "heic"
        }
    }

    public var utTypeIdentifier: CFString {
        switch self {
        case .png: return UTType.png.identifier as CFString
        case .jpeg: return UTType.jpeg.identifier as CFString
        case .heic: return UTType.heic.identifier as CFString
        }
    }
}

public enum RecordingCodec: String, CaseIterable, Identifiable, Codable, Sendable {
    case h264 = "H.264"
    case hevc = "HEVC"
    case proRes422 = "ProRes 422"

    public var id: String { rawValue }

    public var fileType: AVFileType {
        switch self {
        case .h264, .hevc: return .mp4
        case .proRes422: return .mov
        }
    }

    public var fileExtension: String {
        switch self {
        case .h264, .hevc: return "mp4"
        case .proRes422: return "mov"
        }
    }

    public var avCodecType: AVVideoCodecType {
        switch self {
        case .h264: return .h264
        case .hevc: return .hevc
        case .proRes422: return .proRes422
        }
    }

    public var supportsBitrateControl: Bool {
        self != .proRes422
    }
}

public enum RecordingBitrate: String, CaseIterable, Identifiable, Codable, Sendable {
    case mbps12 = "12"
    case mbps20 = "20"
    case mbps35 = "35"
    case mbps50 = "50"
    case custom = "Custom"

    public var id: String { rawValue }

    public var shortLabel: String { rawValue }
    public var presetMbps: Int {
        switch self {
        case .mbps12: return 12
        case .mbps20: return 20
        case .mbps35: return 35
        case .mbps50: return 50
        case .custom: return 25
        }
    }
}

/// User configuration for screenshots, hardware movie encoding, and save folder location.
public struct RecordingConfig: Equatable, Codable, Sendable {
    public static let minBitrateMbps = 1
    public static let maxBitrateMbps = 150

    public var codec: RecordingCodec = .h264
    public var bitrate: RecordingBitrate = .mbps20
    public var customBitrateMbps: Int = 25 {
        didSet {
            let clamped = Self.clampBitrateMbps(customBitrateMbps)
            if customBitrateMbps != clamped {
                customBitrateMbps = clamped
            }
        }
    }
    public var includeAudio: Bool = true
    public var colorSpaceMode: ColorSpaceMode = .auto
    public var screenshotFormat: ScreenshotFormat = .png
    public var includeEffectsInScreenshots: Bool = true
    public var includeEffectsInRecordings: Bool = true
    public var customDirectory: URL?

    public init(
        codec: RecordingCodec = .h264,
        bitrate: RecordingBitrate = .mbps20,
        customBitrateMbps: Int = 25,
        includeAudio: Bool = true,
        colorSpaceMode: ColorSpaceMode = .auto,
        screenshotFormat: ScreenshotFormat = .png,
        includeEffectsInScreenshots: Bool = true,
        includeEffectsInRecordings: Bool = true,
        customDirectory: URL? = nil
    ) {
        self.codec = codec
        self.bitrate = bitrate
        self.customBitrateMbps = Self.clampBitrateMbps(customBitrateMbps)
        self.includeAudio = includeAudio
        self.colorSpaceMode = colorSpaceMode
        self.screenshotFormat = screenshotFormat
        self.includeEffectsInScreenshots = includeEffectsInScreenshots
        self.includeEffectsInRecordings = includeEffectsInRecordings
        self.customDirectory = customDirectory
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        codec = (try? container.decodeIfPresent(RecordingCodec.self, forKey: .codec)) ?? .h264
        bitrate = (try? container.decodeIfPresent(RecordingBitrate.self, forKey: .bitrate)) ?? .mbps20
        let decodedBitrate = (try? container.decodeIfPresent(Int.self, forKey: .customBitrateMbps)) ?? 25
        customBitrateMbps = Self.clampBitrateMbps(decodedBitrate)
        includeAudio = (try? container.decodeIfPresent(Bool.self, forKey: .includeAudio)) ?? true
        colorSpaceMode = (try? container.decodeIfPresent(ColorSpaceMode.self, forKey: .colorSpaceMode)) ?? .auto
        screenshotFormat = (try? container.decodeIfPresent(ScreenshotFormat.self, forKey: .screenshotFormat)) ?? .png
        includeEffectsInScreenshots = (try? container.decodeIfPresent(Bool.self, forKey: .includeEffectsInScreenshots)) ?? true
        includeEffectsInRecordings = (try? container.decodeIfPresent(Bool.self, forKey: .includeEffectsInRecordings)) ?? true
        customDirectory = (try? container.decodeIfPresent(URL.self, forKey: .customDirectory))
    }

    public static func clampBitrateMbps(_ value: Int) -> Int {
        min(max(value, minBitrateMbps), maxBitrateMbps)
    }

    public var effectiveBitrateMbps: Int {
        bitrate == .custom ? Self.clampBitrateMbps(customBitrateMbps) : bitrate.presetMbps
    }

    public var effectiveBitsPerSecond: Int {
        effectiveBitrateMbps * 1_000_000
    }

    public var effectiveDirectory: URL {
        customDirectory ?? RecordingManager.defaultCaptureDirectory
    }
}

/// Records incoming video and audio sample buffers using hardware-accelerated encoding
/// on a dedicated utility queue so the live Metal preview never blocks.
///
/// Synchronization:
/// - `activeLock`, `processedModeLock`, `sessionBusyLock`, `pendingVideoFrames`, `droppedVideoFrames`
///   (`OSAllocatedUnfairLock`): guard their respective cross-thread flags and counters.
/// - `writeQueue` (serial `DispatchQueue`): guards `assetWriter`, `videoInput`, `pixelBufferAdaptor`,
///   `audioInput`, `isWriting`, `isFinalizing`, `sessionStarted`, `currentOutputURL`,
///   `pendingStopCompletions`, `lastAppendedVideoPTS`.
/// - Configured at init/setup before capture starts: `onRecordingError`.
public final class RecordingManager: @unchecked Sendable {
    // userInitiated (below the userInteractive capture/render queues) so the writer is not starved
    // under load and falls behind, which is what lets frames pile up.
    private let writeQueue = DispatchQueue(label: "com.prism.recording", qos: .userInitiated, autoreleaseFrequency: .workItem)
    public static let screenshotQueue = DispatchQueue(
        label: "com.prism.screenshot",
        qos: .utility,
        autoreleaseFrequency: .workItem
    )
    private let activeLock = OSAllocatedUnfairLock(initialState: false)
    private let processedModeLock = OSAllocatedUnfairLock(initialState: false)
    private let sessionBusyLock = OSAllocatedUnfairLock(initialState: false)
    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var audioInput: AVAssetWriterInput?
    private var isWriting = false
    private var isFinalizing = false
    private var sessionStarted = false
    private var currentOutputURL: URL?
    private var pendingStopCompletions: [@Sendable (URL?) -> Void] = []
    public var onRecordingError: (@Sendable (Error) -> Void)?

    // MARK: Backpressure
    // Each queued video frame holds one of AVCaptureVideoDataOutput's pooled IOSurfaces. An unbounded
    // backlog would drain that pool and make capture (and therefore the live preview) drop frames, so
    // the recorder caps how many frames it holds and drops the newest instead.

    /// Raw frames allowed to wait on the writer queue at once.
    public static let maxPendingRawFrames = 3
    /// Processed frames allowed in flight at once (queued + rendering on the GPU).
    public static let maxPendingProcessedFrames = 2

    private let pendingVideoFrames = OSAllocatedUnfairLock(initialState: 0)
    private let droppedVideoFrames = OSAllocatedUnfairLock(initialState: 0)
    private let inFlightVideoFrames = DispatchGroup()
    private var lastAppendedVideoPTS: CMTime = .invalid

    /// Video frames left out of the current recording because the writer or GPU was behind.
    public var droppedVideoFrameCount: Int {
        droppedVideoFrames.withLock { $0 }
    }

    private func reserveVideoSlot(limit: Int) -> Bool {
        let reserved = pendingVideoFrames.withLock { count -> Bool in
            guard count < limit else { return false }
            count += 1
            return true
        }
        if reserved {
            inFlightVideoFrames.enter()
        } else {
            noteDroppedVideoFrame()
        }
        return reserved
    }

    private func releaseVideoSlot() {
        pendingVideoFrames.withLock { $0 = max(0, $0 - 1) }
        inFlightVideoFrames.leave()
    }

    private func noteDroppedVideoFrame() {
        droppedVideoFrames.withLock { $0 += 1 }
    }

    public var usesProcessedVideoFrames: Bool {
        processedModeLock.withLock { $0 }
    }

    public var isRecordingActive: Bool {
        activeLock.withLock { $0 }
    }

    public var hasActiveOrFinalizingRecording: Bool {
        sessionBusyLock.withLock { $0 }
    }

    public static var defaultCaptureDirectory: URL {
        let moviesDir = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return moviesDir.appendingPathComponent("Prism Capture", isDirectory: true)
    }

    public init() {}

    private static let filenameDateFormatterLock: OSAllocatedUnfairLock<DateFormatter> = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return OSAllocatedUnfairLock(initialState: formatter)
    }()

    public static func makeCaptureURL(
        directory: URL? = nil,
        prefix: String = "Prism",
        fileExtension: String,
        date: Date = Date()
    ) -> URL {
        let baseDir = directory ?? defaultCaptureDirectory
        try? FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)

        let stamp = filenameDateFormatterLock.withLock { $0.string(from: date) }

        var candidate = baseDir.appendingPathComponent("\(prefix)_\(stamp).\(fileExtension)")
        var suffix = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = baseDir.appendingPathComponent("\(prefix)_\(stamp)-\(suffix).\(fileExtension)")
            suffix += 1
        }
        return candidate
    }

    public static let criticalLowDiskSpaceBytes: Int64 = 128 * 1024 * 1024

    public static func minimumRequiredRecordingBytes(for config: RecordingConfig) -> Int64 {
        config.codec == .proRes422 ? 512 * 1024 * 1024 : 256 * 1024 * 1024
    }

    public static func availableDiskSpaceBytes(at url: URL) -> Int64? {
        var probe = url
        let fm = FileManager.default
        while !fm.fileExists(atPath: probe.path) {
            let parent = probe.deletingLastPathComponent()
            if parent.path == probe.path { break }
            probe = parent
        }
        guard let values = try? probe.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey
        ]) else {
            return nil
        }
        if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 {
            return important
        }
        if let basic = values.volumeAvailableCapacity {
            return Int64(basic)
        }
        return nil
    }

    public static func hasSufficientDiskSpace(at directory: URL, minimumBytes: Int64) -> Bool {
        guard let available = availableDiskSpaceBytes(at: directory) else {
            return true
        }
        return available >= minimumBytes
    }

    public static func makeOutputURL(
        directory: URL? = nil,
        codec: RecordingCodec = .h264,
        date: Date = Date()
    ) -> URL {
        makeCaptureURL(
            directory: directory,
            prefix: "Prism",
            fileExtension: codec.fileExtension,
            date: date
        )
    }

    /// - Parameter detectedHDRMode: In `.auto`, the detected HDR transfer (`.hdr10PQ` or `.hlg`);
    ///   PQ is assumed when HDR is detected but the transfer is unknown.
    public static func videoColorProperties(
        for mode: ColorSpaceMode,
        hdrSignalDetected: Bool = false,
        detectedHDRMode: ColorSpaceMode? = nil
    ) -> [String: Any] {
        let detected: ColorSpaceMode = detectedHDRMode.flatMap { $0.isHDR ? $0 : nil } ?? .hdr10PQ
        let resolved: ColorSpaceMode = (mode == .auto) ? (hdrSignalDetected ? detected : .rec709) : mode
        switch resolved {
        case .hdr10PQ:
            return [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_SMPTE_ST_2084_PQ,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020
            ]
        case .hlg:
            return [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020
            ]
        case .rec2020:
            return [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020
            ]
        case .displayP3:
            return [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_P3_D65,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ]
        case .rec601:
            return [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_SMPTE_C,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_601_4
            ]
        case .auto, .rec709:
            return [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ]
        }
    }

    public func startRecording(
        width: Int,
        height: Int,
        hasAudio: Bool,
        config: RecordingConfig = RecordingConfig(),
        hdrSignalDetected: Bool = false,
        detectedHDRMode: ColorSpaceMode? = nil,
        completion: @escaping @Sendable (Result<URL, Error>) -> Void
    ) {
        let w = max(width, 2)
        let h = max(height, 2)
        writeQueue.async {
            if self.isWriting || self.isFinalizing {
                completion(.failure(NSError(
                    domain: "com.prism.recording",
                    code: -2,
                    userInfo: [NSLocalizedDescriptionKey: "A recording is already in progress or finishing."]
                )))
                return
            }

            let targetDir = config.effectiveDirectory
            do {
                try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
            } catch {
                completion(.failure(error))
                return
            }
            guard FileManager.default.isWritableFile(atPath: targetDir.path) else {
                completion(.failure(NSError(
                    domain: "com.prism.recording",
                    code: -3,
                    userInfo: [NSLocalizedDescriptionKey: "Save folder is not writable: \(targetDir.path)"]
                )))
                return
            }
            let minBytes = Self.minimumRequiredRecordingBytes(for: config)
            guard Self.hasSufficientDiskSpace(at: targetDir, minimumBytes: minBytes) else {
                let minMB = minBytes / (1024 * 1024)
                PrismLog.recording.warning(
                    "Recording start rejected: insufficient disk space in \(targetDir.path, privacy: .private) (minRequiredMB=\(minMB))"
                )
                completion(.failure(NSError(
                    domain: "com.prism.recording",
                    code: -5,
                    userInfo: [NSLocalizedDescriptionKey: "Not enough free disk space in \(targetDir.lastPathComponent) (at least \(minMB) MB required)."]
                )))
                return
            }

            let url = Self.makeOutputURL(directory: targetDir, codec: config.codec)
            do {
                let writer = try AVAssetWriter(outputURL: url, fileType: config.codec.fileType)
                let isHDR = config.colorSpaceMode.isHDR || (config.colorSpaceMode == .auto && hdrSignalDetected)

                var videoSettings: [String: Any] = [
                    AVVideoCodecKey: config.codec.avCodecType,
                    AVVideoWidthKey: w,
                    AVVideoHeightKey: h,
                    // Processed HDR frames are rendered as BT.2020 PQ whatever the source transfer;
                    // raw frames keep the source's own transfer (PQ or HLG).
                    AVVideoColorPropertiesKey: (isHDR && config.includeEffectsInRecordings)
                        ? Self.videoColorProperties(for: .hdr10PQ)
                        : Self.videoColorProperties(
                            for: config.colorSpaceMode,
                            hdrSignalDetected: hdrSignalDetected,
                            detectedHDRMode: detectedHDRMode
                        )
                ]

                if config.codec.supportsBitrateControl {
                    var compression: [String: Any] = [
                        AVVideoAverageBitRateKey: config.effectiveBitsPerSecond,
                        AVVideoAllowFrameReorderingKey: false
                    ]
                    if config.codec == .h264 {
                        compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
                    } else if config.codec == .hevc && isHDR {
                        compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel as String
                    }
                    videoSettings[AVVideoCompressionPropertiesKey] = compression
                }

                let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
                vInput.expectsMediaDataInRealTime = true
                if writer.canAdd(vInput) {
                    writer.add(vInput)
                }

                var adaptor: AVAssetWriterInputPixelBufferAdaptor?
                if config.includeEffectsInRecordings {
                    let srcPixelFormat = isHDR ? kCVPixelFormatType_64RGBAHalf : kCVPixelFormatType_32BGRA
                    let attrs: [String: Any] = [
                        kCVPixelBufferPixelFormatTypeKey as String: srcPixelFormat,
                        kCVPixelBufferWidthKey as String: w,
                        kCVPixelBufferHeightKey as String: h,
                        kCVPixelBufferMetalCompatibilityKey as String: true
                    ]
                    adaptor = AVAssetWriterInputPixelBufferAdaptor(
                        assetWriterInput: vInput,
                        sourcePixelBufferAttributes: attrs
                    )
                }

                var aInput: AVAssetWriterInput?
                if hasAudio && config.includeAudio {
                    let audioSettings: [String: Any] = config.codec == .proRes422
                        ? [
                            AVFormatIDKey: kAudioFormatLinearPCM,
                            AVSampleRateKey: 48000,
                            AVNumberOfChannelsKey: 2,
                            AVLinearPCMBitDepthKey: 24,
                            AVLinearPCMIsFloatKey: false,
                            AVLinearPCMIsBigEndianKey: false,
                            AVLinearPCMIsNonInterleaved: false
                        ]
                        : [
                            AVFormatIDKey: kAudioFormatMPEG4AAC,
                            AVSampleRateKey: 48000,
                            AVNumberOfChannelsKey: 2,
                            AVEncoderBitRateKey: 320_000
                        ]
                    let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
                    input.expectsMediaDataInRealTime = true
                    if writer.canAdd(input) {
                        writer.add(input)
                        aInput = input
                    }
                }

                guard writer.startWriting() else {
                    throw writer.error ?? NSError(
                        domain: "com.prism.recording",
                        code: -1,
                        userInfo: [NSLocalizedDescriptionKey: "Failed to start AVAssetWriter."]
                    )
                }

                let useProcessed = (adaptor != nil)
                self.assetWriter = writer
                self.videoInput = vInput
                self.pixelBufferAdaptor = adaptor
                self.audioInput = aInput
                self.currentOutputURL = url
                self.sessionStarted = false
                self.lastAppendedVideoPTS = .invalid
                self.droppedVideoFrames.withLock { $0 = 0 }
                self.isWriting = true
                self.sessionBusyLock.withLock { $0 = true }
                self.processedModeLock.withLock { $0 = useProcessed }
                self.activeLock.withLock { $0 = true }
                PrismLog.recording.info(
                    "Recording started: codec=\(config.codec.rawValue, privacy: .public) \(w)x\(h) bitrate=\(config.effectiveBitrateMbps)Mbps processed=\(useProcessed) audio=\(aInput != nil) path=\(url.path, privacy: .private)"
                )
                completion(.success(url))
            } catch {
                PrismLog.recording.error(
                    "Recording failed to start: error=\(error.localizedDescription, privacy: .private) path=\(url.path, privacy: .private)"
                )
                completion(.failure(error))
            }
        }
    }

    // MARK: - Sample Buffer Ingestion

    /// Appends a captured raw video frame on the dedicated utility writer queue.
    public func appendVideoSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard activeLock.withLock({ $0 }),
              reserveVideoSlot(limit: Self.maxPendingRawFrames) else { return }
        nonisolated(unsafe) let buffer = sampleBuffer
        writeQueue.async { [self] in
            defer { self.releaseVideoSlot() }
            guard self.isWriting, let writer = self.assetWriter else {
                return
            }
            if writer.status == .failed {
                self.handleWriterFailureLocked(writer)
                return
            }
            guard writer.status == .writing, let vInput = self.videoInput else {
                return
            }

            let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
            guard pts.isValid, pts.isNumeric else { return }
            // AVAssetWriter rejects non-increasing timestamps; drop duplicate or backwards frames cleanly.
            if self.lastAppendedVideoPTS.isValid, CMTimeCompare(pts, self.lastAppendedVideoPTS) <= 0 {
                self.noteDroppedVideoFrame()
                return
            }

            if !self.sessionStarted {
                writer.startSession(atSourceTime: pts)
                self.sessionStarted = true
            }

            if vInput.isReadyForMoreMediaData {
                if vInput.append(buffer) {
                    self.lastAppendedVideoPTS = pts
                } else if writer.status == .failed {
                    self.handleWriterFailureLocked(writer)
                }
            } else {
                self.noteDroppedVideoFrame()
            }
        }
    }

    /// Renders GPU filters, LUTs, color corrections, and aspect overrides offscreen into the adaptor's
    /// IOSurface pixel buffer pool and appends to the active movie recording without delaying live preview.
    public func appendProcessedVideoFrame(sampleBuffer: CMSampleBuffer, renderer: MetalRenderer?) {
        guard activeLock.withLock({ $0 }),
              let srcPixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid, pts.isNumeric,
              reserveVideoSlot(limit: Self.maxPendingProcessedFrames) else { return }

        nonisolated(unsafe) let srcBuffer = srcPixelBuffer
        writeQueue.async { [self] in
            // The slot is released here unless the frame is handed to the GPU, in which case the
            // GPU completion path releases it after the append.
            var handedToGPU = false
            defer {
                if !handedToGPU { self.releaseVideoSlot() }
            }
            guard self.isWriting, let writer = self.assetWriter else {
                return
            }
            if writer.status == .failed {
                self.handleWriterFailureLocked(writer)
                return
            }
            guard writer.status == .writing,
                  let vInput = self.videoInput,
                  let adaptor = self.pixelBufferAdaptor,
                  let pool = adaptor.pixelBufferPool,
                  let renderer else {
                return
            }

            if !self.sessionStarted {
                writer.startSession(atSourceTime: pts)
                self.sessionStarted = true
            }

            guard vInput.isReadyForMoreMediaData else {
                self.noteDroppedVideoFrame()
                return
            }

            var dstPixelBuffer: CVPixelBuffer?
            let poolStatus = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &dstPixelBuffer)
            guard poolStatus == kCVReturnSuccess, let dstPixelBuffer else {
                self.noteDroppedVideoFrame()
                return
            }

            // Encode without waiting: the writer queue moves on while the GPU renders, and the
            // finished frame is appended back on the writer queue.
            nonisolated(unsafe) let renderedBuffer = dstPixelBuffer
            nonisolated(unsafe) let expectedWriter = writer
            handedToGPU = renderer.encodeOffscreenPixelBuffer(
                source: srcBuffer,
                destination: dstPixelBuffer,
                presentationTime: pts
            ) { [self] success in
                self.writeQueue.async { [self] in
                    defer { self.releaseVideoSlot() }
                    guard success else {
                        self.noteDroppedVideoFrame()
                        return
                    }
                    self.appendRenderedFrameLocked(renderedBuffer, at: pts, writer: expectedWriter)
                }
            }
            if !handedToGPU {
                self.noteDroppedVideoFrame()
            }
        }
    }

    /// Appends a GPU-rendered frame. Runs on the writer queue.
    private func appendRenderedFrameLocked(_ pixelBuffer: CVPixelBuffer, at pts: CMTime, writer: AVAssetWriter) {
        dispatchPrecondition(condition: .onQueue(writeQueue))
        guard self.isWriting,
              self.assetWriter === writer,
              writer.status == .writing,
              let vInput = self.videoInput,
              let adaptor = self.pixelBufferAdaptor else {
            return
        }
        // AVAssetWriter rejects non-increasing timestamps; a frame that completes out of order is dropped.
        if self.lastAppendedVideoPTS.isValid, CMTimeCompare(pts, self.lastAppendedVideoPTS) <= 0 {
            self.noteDroppedVideoFrame()
            return
        }
        guard vInput.isReadyForMoreMediaData else {
            self.noteDroppedVideoFrame()
            return
        }
        if adaptor.append(pixelBuffer, withPresentationTime: pts) {
            self.lastAppendedVideoPTS = pts
        } else if writer.status == .failed {
            self.handleWriterFailureLocked(writer)
        }
    }

    /// Appends a captured audio buffer once the video session timestamp has started.
    public func appendAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard activeLock.withLock({ $0 }) else { return }
        nonisolated(unsafe) let buffer = sampleBuffer
        writeQueue.async { [weak self] in
            guard let self, self.isWriting, self.sessionStarted, let writer = self.assetWriter else {
                return
            }
            if writer.status == .failed {
                self.handleWriterFailureLocked(writer)
                return
            }
            guard writer.status == .writing, let aInput = self.audioInput else {
                return
            }

            if aInput.isReadyForMoreMediaData {
                if !aInput.append(buffer) && writer.status == .failed {
                    self.handleWriterFailureLocked(writer)
                }
            }
        }
    }

    private func handleWriterFailureLocked(_ writer: AVAssetWriter) {
        dispatchPrecondition(condition: .onQueue(writeQueue))
        let error = writer.error ?? NSError(
            domain: "com.prism.recording",
            code: -4,
            userInfo: [NSLocalizedDescriptionKey: "Recording aborted due to a media writer failure."]
        )
        let partialURL = writer.outputURL
        PrismLog.recording.error(
            "Recording writer failed: error=\(error.localizedDescription, privacy: .private) path=\(partialURL.path, privacy: .private)"
        )
        isWriting = false
        activeLock.withLock { $0 = false }
        processedModeLock.withLock { $0 = false }
        writer.cancelWriting()
        try? FileManager.default.removeItem(at: partialURL)
        cleanupLocked(onlyIfWriterMatches: writer)
        onRecordingError?(error)
    }

    /// Finalizes the active recording and invokes `completion` with the saved URL (or `nil` on cancel/failure).
    public func stopRecording(completion: @escaping @Sendable (URL?) -> Void) {
        activeLock.withLock { $0 = false }
        processedModeLock.withLock { $0 = false }
        // No new frames are admitted now; let frames already queued or rendering on the GPU land
        // in the file before the inputs are marked finished.
        inFlightVideoFrames.notify(queue: writeQueue) { [weak self] in
            guard let self else {
                completion(nil)
                return
            }
            if self.isFinalizing {
                self.pendingStopCompletions.append(completion)
                return
            }
            guard self.isWriting, let writer = self.assetWriter else {
                completion(nil)
                return
            }

            self.activeLock.withLock { $0 = false }
            self.processedModeLock.withLock { $0 = false }
            self.isWriting = false
            self.isFinalizing = true
            self.pendingStopCompletions.append(completion)
            let url = self.currentOutputURL
            self.videoInput?.markAsFinished()
            self.audioInput?.markAsFinished()

            if !self.sessionStarted || writer.status != .writing {
                writer.cancelWriting()
                if let url {
                    try? FileManager.default.removeItem(at: url)
                }
                let completions = self.pendingStopCompletions
                self.pendingStopCompletions.removeAll()
                self.isFinalizing = false
                self.cleanupLocked(onlyIfWriterMatches: writer)
                for cb in completions { cb(nil) }
                return
            }

            nonisolated(unsafe) let finishedWriter = writer
            let manager = self
            writer.finishWriting {
                let finalURL = (finishedWriter.status == .completed) ? url : nil
                if let finalURL {
                    PrismLog.recording.info("Recording stopped and saved: path=\(finalURL.path, privacy: .private)")
                } else {
                    let errMsg = finishedWriter.error?.localizedDescription ?? "status=\(finishedWriter.status.rawValue)"
                    PrismLog.recording.error("Recording finalization failed: \(errMsg, privacy: .private)")
                }
                manager.writeQueue.async {
                    let completions = manager.pendingStopCompletions
                    manager.pendingStopCompletions.removeAll()
                    manager.isFinalizing = false
                    manager.cleanupLocked(onlyIfWriterMatches: finishedWriter)
                    for cb in completions { cb(finalURL) }
                }
            }
        }
    }

    /// Invokes `completion` once the recording queue is completely idle (after any in-flight stop finishes).
    public func whenIdle(completion: @escaping @Sendable () -> Void) {
        // Goes through the in-flight group (like stopRecording) so it runs after any pending stop.
        inFlightVideoFrames.notify(queue: writeQueue) { [weak self] in
            guard let self else {
                completion()
                return
            }
            if self.isFinalizing {
                self.pendingStopCompletions.append { _ in completion() }
            } else {
                completion()
            }
        }
    }

    private func cleanupLocked(onlyIfWriterMatches writer: AVAssetWriter) {
        dispatchPrecondition(condition: .onQueue(writeQueue))
        guard assetWriter === writer else { return }
        assetWriter = nil
        videoInput = nil
        pixelBufferAdaptor = nil
        audioInput = nil
        currentOutputURL = nil
        sessionStarted = false
        lastAppendedVideoPTS = .invalid
        activeLock.withLock { $0 = false }
        processedModeLock.withLock { $0 = false }
        sessionBusyLock.withLock { $0 = false }
    }
}

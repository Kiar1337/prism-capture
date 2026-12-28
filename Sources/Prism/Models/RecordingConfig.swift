import AVFoundation
import Foundation
import UniformTypeIdentifiers

public enum ScreenshotFormat: String, CaseIterable, Identifiable, Codable, Sendable {
    case png = "PNG"
    case jpeg = "JPEG"
    case heic = "HEIC"
    case avif = "AVIF"

    public var id: String { rawValue }
    public var label: String { rawValue }

    public var fileExtension: String {
        switch self {
        case .png: return "png"
        case .jpeg: return "jpg"
        case .heic: return "heic"
        case .avif: return "avif"
        }
    }

    public var utTypeIdentifier: CFString {
        switch self {
        case .png: return UTType.png.identifier as CFString
        case .jpeg: return UTType.jpeg.identifier as CFString
        case .heic: return UTType.heic.identifier as CFString
        case .avif: return "public.avif" as CFString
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
    public var autoSplitRecordingOnHDRSwitch: Bool = false
    public var customDirectory: URL? {
        didSet {
            let validated = Self.validatedDirectory(customDirectory)
            if customDirectory != validated {
                customDirectory = validated
            }
        }
    }

    private static func validatedDirectory(_ url: URL?) -> URL? {
        guard let url, url.isFileURL else { return nil }
        return url
    }

    public init(
        codec: RecordingCodec = .h264,
        bitrate: RecordingBitrate = .mbps20,
        customBitrateMbps: Int = 25,
        includeAudio: Bool = true,
        colorSpaceMode: ColorSpaceMode = .auto,
        screenshotFormat: ScreenshotFormat = .png,
        includeEffectsInScreenshots: Bool = true,
        includeEffectsInRecordings: Bool = true,
        autoSplitRecordingOnHDRSwitch: Bool = false,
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
        self.autoSplitRecordingOnHDRSwitch = autoSplitRecordingOnHDRSwitch
        self.customDirectory = Self.validatedDirectory(customDirectory)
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
        autoSplitRecordingOnHDRSwitch = (try? container.decodeIfPresent(Bool.self, forKey: .autoSplitRecordingOnHDRSwitch)) ?? false
        customDirectory = Self.validatedDirectory(try? container.decodeIfPresent(URL.self, forKey: .customDirectory))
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
        Self.validatedDirectory(customDirectory) ?? RecordingManager.defaultCaptureDirectory
    }
}

import CoreVideo
import Foundation

// MARK: - Pixel Format & Device Metadata

public enum PixelFormatClassifier {
    public static func fourCCString(_ code: OSType) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xFF),
            UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF)
        ]
        return String(bytes: bytes, encoding: .ascii)?
            .trimmingCharacters(in: .controlCharacters) ?? String(format: "0x%08X", code)
    }

    public static let zeroCopySupportedFormats: [OSType] = [
        kCVPixelFormatType_422YpCbCr8,                      // '2vuy' (UYVY)
        kCVPixelFormatType_422YpCbCr8_yuvs,                 // 'yuvs' (YUY2)
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,    // '420v' (NV12 video)
        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,     // '420f' (NV12 full)
        kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,   // 'x420' (10-bit 4:2:0 video)
        kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,    // 'xf20' (10-bit 4:2:0 full)
        kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,   // 'x422' (10-bit 4:2:2 video)
        kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,    // 'xf22' (10-bit 4:2:2 full)
        kCVPixelFormatType_ARGB2101010LEPacked,             // 'l10r' (10-bit RGB)
        kCVPixelFormatType_64RGBAHalf,                      // 'RGhA' (16-bit float HDR)
        kCVPixelFormatType_32BGRA                           // 'BGRA'
    ]

    public static func is10BitFormat(_ subType: OSType) -> Bool {
        subType == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || subType == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            || subType == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
            || subType == kCVPixelFormatType_422YpCbCr10BiPlanarFullRange
            || subType == kCVPixelFormatType_422YpCbCr10 // 'v210'
            || subType == kCVPixelFormatType_ARGB2101010LEPacked
            || subType == kCVPixelFormatType_64RGBAHalf
    }

    public static func isFullRangeFormat(_ subType: OSType) -> Bool {
        subType == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            || subType == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            || subType == kCVPixelFormatType_422YpCbCr10BiPlanarFullRange
    }

    /// Picks the capture card's native pixel format when our Metal shaders support it directly
    /// (avoiding CPU colorspace conversion), or falls back to the fastest zero-copy format.
    public static func preferredPixelFormat(nativeSubType: OSType, available: [OSType]) -> OSType {
        if zeroCopySupportedFormats.contains(nativeSubType), available.contains(nativeSubType) {
            return nativeSubType
        }
        if is10BitFormat(nativeSubType) {
            let tenBitFallbackOrder: [OSType] = [
                kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
                kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
                kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
                kCVPixelFormatType_64RGBAHalf,
                kCVPixelFormatType_ARGB2101010LEPacked
            ]
            for candidate in tenBitFallbackOrder where available.contains(candidate) {
                return candidate
            }
        }
        // For compressed formats (e.g. MJPEG 'dmb1'), prefer NV12 (420f/420v) to avoid CPU 4:2:0->4:2:2 upsampling
        let compressedFallbackOrder: [OSType] = [
            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelFormatType_32BGRA,
            kCVPixelFormatType_422YpCbCr8,
            kCVPixelFormatType_422YpCbCr8_yuvs
        ]
        for candidate in compressedFallbackOrder where available.contains(candidate) {
            return candidate
        }
        return available.first ?? kCVPixelFormatType_32BGRA
    }
}

public struct VideoFormatOption: Identifiable, Hashable, Sendable {
    public let id: String
    public let formatIndex: Int
    public let width: Int32
    public let height: Int32
    public let mediaSubType: OSType
    public let pixelFormatName: String
    public let maxFPS: Double
    public let minFPS: Double
    public let isDecompressedFromCompressed: Bool
    public let decompressedSourceFourCC: String?

    public init(
        id: String,
        formatIndex: Int,
        width: Int32,
        height: Int32,
        mediaSubType: OSType,
        pixelFormatName: String,
        maxFPS: Double,
        minFPS: Double,
        isDecompressedFromCompressed: Bool = false,
        decompressedSourceFourCC: String? = nil
    ) {
        self.id = id
        self.formatIndex = formatIndex
        self.width = width
        self.height = height
        self.mediaSubType = mediaSubType
        self.pixelFormatName = pixelFormatName
        self.maxFPS = maxFPS
        self.minFPS = minFPS
        self.isDecompressedFromCompressed = isDecompressedFromCompressed
        self.decompressedSourceFourCC = decompressedSourceFourCC
    }

    public var resolutionLabel: String {
        "\(width)×\(height)"
    }

    public var shortResolutionLabel: String {
        switch (width, height) {
        case (3840, 2160): return "4K"
        case (2560, 1440): return "1440p"
        case (1920, 1080): return "1080p"
        case (1280, 720): return "720p"
        case (720, 480): return "480p"
        default: return resolutionLabel
        }
    }

    public var codecOrPixelLabel: String {
        compressedCodecLabel ?? pixelFormatName
    }

    public var compressedCodecLabel: String? {
        guard isDecompressedFromCompressed else { return nil }
        switch decompressedSourceFourCC?.lowercased() {
        case "dmb1", "mjpg", "jpeg", nil:
            return "MJPEG"
        case "avc1", "h264":
            return "H.264"
        case "hvc1", "hev1":
            return "HEVC"
        default:
            return decompressedSourceFourCC
        }
    }

    public var fpsLabel: String {
        let rounded = maxFPS.rounded()
        if abs(maxFPS - rounded) < 0.015 {
            return "\(Int(rounded))"
        }
        return String(format: "%.2f", maxFPS)
    }

    public var displayName: String {
        let formatTag = compressedCodecLabel ?? pixelFormatName
        return "\(width)×\(height) • \(fpsLabel) fps • \(formatTag)"
    }

    public var isPreferredUncompressed: Bool {
        PixelFormatClassifier.zeroCopySupportedFormats.contains(mediaSubType) && !isDecompressedFromCompressed
    }

    /// Estimated USB wire bitrate in Mbps for bandwidth bottleneck detection.
    public var estimatedBandwidthMbps: Double {
        let pixelsPerSec = Double(max(width, 1)) * Double(max(height, 1)) * max(maxFPS, 1)
        let src = decompressedSourceFourCC?.lowercased()
        if isDecompressedFromCompressed || mediaSubType == 0x646D6231 {
            let bpp: Double = switch src {
            case "hvc1", "hev1": 0.30
            case "avc1", "h264": 0.50
            default: 1.50
            }
            return (pixelsPerSec * bpp) / 1_000_000.0
        }
        switch mediaSubType {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            return (pixelsPerSec * 12.0) / 1_000_000.0
        case kCVPixelFormatType_422YpCbCr8,
             kCVPixelFormatType_422YpCbCr8_yuvs:
            return (pixelsPerSec * 16.0) / 1_000_000.0
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
            return (pixelsPerSec * 24.0) / 1_000_000.0
        case kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarFullRange:
            return (pixelsPerSec * 32.0) / 1_000_000.0
        default:
            return (pixelsPerSec * 32.0) / 1_000_000.0
        }
    }

    public var bandwidthLabel: String {
        let mbps = estimatedBandwidthMbps
        if mbps >= 1000 {
            return String(format: "%.2f Gbps", mbps / 1000.0)
        }
        return String(format: "%.0f Mbps", mbps)
    }
}

public enum VideoConnectionKind: String, Hashable, Sendable {
    case usbCapture
    case continuityCamera
    case virtualCamera
    case builtInCamera
    case externalOther

    public var label: String {
        switch self {
        case .usbCapture: return "USB Capture"
        case .continuityCamera: return "Continuity Camera"
        case .virtualCamera: return "Virtual Camera"
        case .builtInCamera: return "Built-in Camera"
        case .externalOther: return "External Video"
        }
    }

    public var symbolName: String {
        switch self {
        case .usbCapture: return "cable.connector"
        case .continuityCamera: return "iphone"
        case .virtualCamera: return "sparkles.tv"
        case .builtInCamera: return "camera"
        case .externalOther: return "cable.connector"
        }
    }

    /// Launcher ordering & default-selection priority:
    /// wired capture cards first, then local built-in hardware cameras, then virtual cameras,
    /// and wireless Continuity Camera (iPhone/iPad) last so Prism never wakes an iPhone unless
    /// it is the only available source.
    public var launcherPriority: Int {
        switch self {
        case .usbCapture: return 0
        case .externalOther: return 1
        case .builtInCamera: return 2
        case .virtualCamera: return 3
        case .continuityCamera: return 4
        }
    }
}

public struct VideoDeviceOption: Identifiable, Hashable, Sendable {
    public let id: String
    public let localizedName: String
    public let manufacturer: String
    public let isExternal: Bool
    public let connectionKind: VideoConnectionKind
    public let usbLink: USBLinkInfo?
    public let formats: [VideoFormatOption]

    public init(
        id: String,
        localizedName: String,
        manufacturer: String,
        isExternal: Bool,
        connectionKind: VideoConnectionKind? = nil,
        usbLink: USBLinkInfo?,
        formats: [VideoFormatOption]
    ) {
        self.id = id
        self.localizedName = localizedName
        self.manufacturer = manufacturer
        self.isExternal = isExternal
        self.usbLink = usbLink
        self.formats = formats
        self.connectionKind = connectionKind ?? Self.inferConnectionKind(
            localizedName: localizedName,
            manufacturer: manufacturer,
            isExternal: isExternal,
            usbLink: usbLink
        )
    }

    public var connectionSubtitle: String {
        if let usbLink {
            return usbLink.label
        }
        return connectionKind.label
    }

    public static func inferConnectionKind(
        localizedName: String,
        manufacturer: String,
        isExternal: Bool,
        usbLink: USBLinkInfo?
    ) -> VideoConnectionKind {
        let lowerName = localizedName.lowercased()
        let lowerMfg = manufacturer.lowercased()
        if lowerName.contains("virtual") || lowerMfg.contains("obs") || lowerMfg.contains("virtual") {
            return .virtualCamera
        }
        if lowerName.contains("iphone") || lowerName.contains("ipad") || lowerName.contains("continuity") {
            return .continuityCamera
        }
        if usbLink != nil {
            return .usbCapture
        }
        if isExternal {
            return .externalOther
        }
        return .builtInCamera
    }

    /// Sorts capture sources for the Home menu: wired USB/external capture hardware first,
    /// then built-in cameras, then virtual cameras, and wireless Continuity Cameras last.
    public static func sortedForLauncher(_ devices: [VideoDeviceOption]) -> [VideoDeviceOption] {
        devices.sorted { lhs, rhs in
            if lhs.connectionKind.launcherPriority != rhs.connectionKind.launcherPriority {
                return lhs.connectionKind.launcherPriority < rhs.connectionKind.launcherPriority
            }
            return lhs.localizedName.localizedCaseInsensitiveCompare(rhs.localizedName) == .orderedAscending
        }
    }

    /// Picks the default source for the Home menu without waking wireless Continuity Cameras
    /// whenever any wired capture card, built-in camera, or virtual camera is available.
    public static func preferredDefault(from devices: [VideoDeviceOption]) -> VideoDeviceOption? {
        sortedForLauncher(devices).first
    }
}

public struct AudioDeviceOption: Identifiable, Hashable, Sendable {
    public let id: String
    public let localizedName: String
    public let manufacturer: String
}

public struct AudioOutputDeviceOption: Identifiable, Hashable, Sendable {
    public let id: String          // CoreAudio kAudioDevicePropertyDeviceUID
    public let deviceID: UInt32    // CoreAudio AudioDeviceID
    public let localizedName: String
    public let isBluetooth: Bool
}

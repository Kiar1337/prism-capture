import Foundation

// MARK: - Display & Appearance Options

public enum ScalingMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case fit = "Fit"
    case fill = "Fill"
    case integer = "Integer"

    public var id: String { rawValue }
}

public enum AppearanceMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto = "Auto"
    case dark = "Dark"
    case light = "Light"

    public var id: String { rawValue }
}

public enum AspectRatioOverride: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto = "Auto"
    case ratio4x3 = "4:3"
    case ratio16x9 = "16:9"
    case ratio16x10 = "16:10"
    case anamorphic16x9 = "4:3 → 16:9"

    public static let standardCases: [AspectRatioOverride] = [
        .auto,
        .ratio4x3,
        .ratio16x9,
        .ratio16x10
    ]

    public var id: String { rawValue }

    public var numericRatio: Float? {
        switch self {
        case .auto: return nil
        case .ratio4x3: return 4.0 / 3.0
        case .ratio16x9: return 16.0 / 9.0
        case .ratio16x10: return 16.0 / 10.0
        case .anamorphic16x9: return 16.0 / 9.0
        }
    }

    /// Normalized source UV crop `(origin, size)` with independent X/Y overscan trim (`0.0...0.15`).
    /// Overscan trim applies only when `.anamorphic16x9` is active so turning Anamorphic off
    /// immediately restores the full uncropped frame without losing saved X/Y values.
    public func uvCrop(overscanX: Float = 0, overscanY: Float = 0) -> (origin: SIMD2<Float>, size: SIMD2<Float>) {
        switch self {
        case .anamorphic16x9:
            let insetX = min(max(overscanX, 0), 0.15)
            let insetY = min(max(overscanY, 0), 0.15)
            let baseOrigin = SIMD2<Float>(0.125, 0.0)
            let baseSize = SIMD2<Float>(0.75, 1.0)
            let origin = SIMD2<Float>(
                baseOrigin.x + baseSize.x * insetX,
                baseOrigin.y + baseSize.y * insetY
            )
            let size = SIMD2<Float>(
                baseSize.x * (1.0 - 2.0 * insetX),
                baseSize.y * (1.0 - 2.0 * insetY)
            )
            return (origin, size)
        case .auto, .ratio4x3, .ratio16x9, .ratio16x10:
            return (SIMD2<Float>(0.0, 0.0), SIMD2<Float>(1.0, 1.0))
        }
    }

    /// Normalized source UV crop origin `(u, v)` without overscan trim.
    public var uvCropOrigin: SIMD2<Float> {
        uvCrop().origin
    }

    /// Normalized source UV crop size `(width, height)` without overscan trim.
    public var uvCropSize: SIMD2<Float> {
        uvCrop().size
    }
}

public enum DeinterlaceMode: UInt32, CaseIterable, Identifiable, Codable, Sendable {
    case off = 0
    case blend = 1
    case bob = 2

    public var id: UInt32 { rawValue }

    public var label: String {
        switch self {
        case .off: return "Off"
        case .blend: return "Blend"
        case .bob: return "Bob"
        }
    }
}

public enum ScalingFilter: UInt32, CaseIterable, Identifiable, Codable, Sendable {
    case bicubic = 0
    case smooth = 1
    case pixel = 2
    case metalFX = 3

    public var id: UInt32 { rawValue }

    public var label: String {
        switch self {
        case .bicubic: return "Bicubic"
        case .smooth: return "Smooth"
        case .pixel: return "Pixel"
        case .metalFX: return "MetalFX"
        }
    }
}

public enum ColorRangeOverride: UInt32, CaseIterable, Identifiable, Codable, Sendable {
    case auto = 0
    case limited = 1
    case full = 2

    public var id: UInt32 { rawValue }

    public var label: String {
        switch self {
        case .auto: return "Auto"
        case .limited: return "Limited"
        case .full: return "Full"
        }
    }
}

public enum ColorSpaceMode: UInt32, CaseIterable, Identifiable, Codable, Sendable {
    case auto = 0
    case rec709 = 1
    case rec601 = 2
    case displayP3 = 3
    case rec2020 = 4
    case hdr10PQ = 5
    case hlg = 6

    public var id: UInt32 { rawValue }

    public var label: String {
        switch self {
        case .auto: return "Auto"
        case .rec709: return "Rec. 709"
        case .rec601: return "Rec. 601"
        case .displayP3: return "Display P3"
        case .rec2020: return "Rec. 2020"
        case .hdr10PQ: return "HDR10 (PQ)"
        case .hlg: return "HLG (HDR)"
        }
    }

    public var isHDR: Bool {
        self == .hdr10PQ || self == .hlg
    }
}

public enum CompositeFilterMode: UInt32, CaseIterable, Identifiable, Codable, Sendable {
    case off = 0
    case mild = 1
    case strong = 2

    public var id: UInt32 { rawValue }

    public var label: String {
        switch self {
        case .off: return "Off"
        case .mild: return "Mild"
        case .strong: return "Strong"
        }
    }
}

public enum EffectKind: String, CaseIterable, Identifiable, Codable, Sendable {
    case crtScanlines
    case crtPhosphor
    case lcdGrid
    case monochrome
    case vivid
    case picture
    case transform
    case lcdGhosting
    case customCubeLUT
    case customMetalShader

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .crtScanlines: return "CRT Scanlines"
        case .crtPhosphor: return "CRT Phosphor"
        case .lcdGrid: return "LCD Grid"
        case .monochrome: return "Monochrome"
        case .vivid: return "Vivid"
        case .picture: return "Picture"
        case .transform: return "Rotate / Flip"
        case .lcdGhosting: return "LCD Ghosting"
        case .customCubeLUT: return "Custom .cube LUT"
        case .customMetalShader: return "Custom .metal Shader"
        }
    }

    /// Name in the Effects panel.
    public var title: String {
        switch self {
        case .transform: return "Rotate & Flip"
        case .customCubeLUT: return "Color LUT"
        case .customMetalShader: return "Custom Shader"
        default: return label
        }
    }

    public var hasAddedLatency: Bool {
        self == .lcdGhosting
    }

    public var latencyValueText: String {
        hasAddedLatency ? "+1 frame" : "0 frames"
    }

    public var frameLatencyDescription: String {
        "Frame Latency: \(latencyValueText)"
    }
}

// MARK: - Composable Effect Settings

/// Stores per-effect toggles and parameters for the GPU post-processing pipeline.
public struct EffectSettings: Equatable, Codable, Sendable {
    public var crtScanlinesEnabled: Bool = false
    public var scanlineIntensity: Float = 0.70
    public var scanlineWeight: Float = 0.50

    public var crtPhosphorEnabled: Bool = false
    public var phosphorIntensity: Float = 0.75
    public var phosphorGlow: Float = 0.50

    public var lcdGridEnabled: Bool = false
    public var lcdGridIntensity: Float = 0.65

    public var monochromeEnabled: Bool = false
    public var monochromeIntensity: Float = 1.0
    public var monochromeTint: Float = 0.0 // 0 = Neutral, 0.5 = Green, 1.0 = Amber

    public var vividEnabled: Bool = false
    public var vividIntensity: Float = 0.65
    public var vividContrast: Float = 0.50

    public var pictureEnabled: Bool = false
    public var pictureBrightness: Float = 0.0   // -0.5 ... +0.5
    public var pictureContrast: Float = 1.0     //  0.5 ...  1.5
    public var pictureGamma: Float = 1.0        //  0.6 ...  1.6
    public var pictureSaturation: Float = 1.0   //  0.0 ...  2.0

    public var transformEnabled: Bool = false
    public var rotationQuarterTurns: Int = 0    // 0 = 0°, 1 = 90° CW, 2 = 180°, 3 = 270° CW
    public var flipHorizontal: Bool = false
    public var flipVertical: Bool = false

    public var lcdGhostingEnabled: Bool = false
    public var ghostingIntensity: Float = 0.55

    public var customCubeEnabled: Bool = false
    public var customCubeIntensity: Float = 1.0
    public var customCubeLUTPath: String?
    public var customCubeLUTBookmark: Data?

    public var customMetalEnabled: Bool = false
    public var customMetalIntensity: Float = 1.0
    public var customMetalShaderPath: String?
    public var customMetalShaderBookmark: Data?

    public init() {}

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        crtScanlinesEnabled = (try? container.decodeIfPresent(Bool.self, forKey: .crtScanlinesEnabled)) ?? false
        scanlineIntensity = DisplaySettings.finiteClamped(try? container.decodeIfPresent(Float.self, forKey: .scanlineIntensity), in: 0...1, default: 0.70)
        scanlineWeight = DisplaySettings.finiteClamped(try? container.decodeIfPresent(Float.self, forKey: .scanlineWeight), in: 0...1, default: 0.50)
        crtPhosphorEnabled = (try? container.decodeIfPresent(Bool.self, forKey: .crtPhosphorEnabled)) ?? false
        phosphorIntensity = DisplaySettings.finiteClamped(try? container.decodeIfPresent(Float.self, forKey: .phosphorIntensity), in: 0...1, default: 0.75)
        phosphorGlow = DisplaySettings.finiteClamped(try? container.decodeIfPresent(Float.self, forKey: .phosphorGlow), in: 0...1, default: 0.50)
        lcdGridEnabled = (try? container.decodeIfPresent(Bool.self, forKey: .lcdGridEnabled)) ?? false
        lcdGridIntensity = DisplaySettings.finiteClamped(try? container.decodeIfPresent(Float.self, forKey: .lcdGridIntensity), in: 0...1, default: 0.65)
        monochromeEnabled = (try? container.decodeIfPresent(Bool.self, forKey: .monochromeEnabled)) ?? false
        monochromeIntensity = DisplaySettings.finiteClamped(try? container.decodeIfPresent(Float.self, forKey: .monochromeIntensity), in: 0...1, default: 1.0)
        monochromeTint = DisplaySettings.finiteClamped(try? container.decodeIfPresent(Float.self, forKey: .monochromeTint), in: 0...1, default: 0.0)
        vividEnabled = (try? container.decodeIfPresent(Bool.self, forKey: .vividEnabled)) ?? false
        vividIntensity = DisplaySettings.finiteClamped(try? container.decodeIfPresent(Float.self, forKey: .vividIntensity), in: 0...1, default: 0.65)
        vividContrast = DisplaySettings.finiteClamped(try? container.decodeIfPresent(Float.self, forKey: .vividContrast), in: 0...1, default: 0.50)
        pictureEnabled = (try? container.decodeIfPresent(Bool.self, forKey: .pictureEnabled)) ?? false
        pictureBrightness = DisplaySettings.finiteClamped(try? container.decodeIfPresent(Float.self, forKey: .pictureBrightness), in: -0.5...0.5, default: 0.0)
        pictureContrast = DisplaySettings.finiteClamped(try? container.decodeIfPresent(Float.self, forKey: .pictureContrast), in: 0.5...1.5, default: 1.0)
        pictureGamma = DisplaySettings.finiteClamped(try? container.decodeIfPresent(Float.self, forKey: .pictureGamma), in: 0.6...1.6, default: 1.0)
        pictureSaturation = DisplaySettings.finiteClamped(try? container.decodeIfPresent(Float.self, forKey: .pictureSaturation), in: 0...2, default: 1.0)
        transformEnabled = (try? container.decodeIfPresent(Bool.self, forKey: .transformEnabled)) ?? false
        rotationQuarterTurns = ((try? container.decodeIfPresent(Int.self, forKey: .rotationQuarterTurns)) ?? 0) & 3
        flipHorizontal = (try? container.decodeIfPresent(Bool.self, forKey: .flipHorizontal)) ?? false
        flipVertical = (try? container.decodeIfPresent(Bool.self, forKey: .flipVertical)) ?? false
        lcdGhostingEnabled = (try? container.decodeIfPresent(Bool.self, forKey: .lcdGhostingEnabled)) ?? false
        ghostingIntensity = DisplaySettings.finiteClamped(try? container.decodeIfPresent(Float.self, forKey: .ghostingIntensity), in: 0...1, default: 0.55)
        customCubeEnabled = (try? container.decodeIfPresent(Bool.self, forKey: .customCubeEnabled)) ?? false
        customCubeIntensity = DisplaySettings.finiteClamped(try? container.decodeIfPresent(Float.self, forKey: .customCubeIntensity), in: 0...1, default: 1.0)
        customCubeLUTPath = (try? container.decodeIfPresent(String.self, forKey: .customCubeLUTPath))
        customCubeLUTBookmark = (try? container.decodeIfPresent(Data.self, forKey: .customCubeLUTBookmark))
        customMetalEnabled = (try? container.decodeIfPresent(Bool.self, forKey: .customMetalEnabled)) ?? false
        customMetalIntensity = DisplaySettings.finiteClamped(try? container.decodeIfPresent(Float.self, forKey: .customMetalIntensity), in: 0...1, default: 1.0)
        customMetalShaderPath = (try? container.decodeIfPresent(String.self, forKey: .customMetalShaderPath))
        customMetalShaderBookmark = (try? container.decodeIfPresent(Data.self, forKey: .customMetalShaderBookmark))
    }

    public var totalAddedFrames: Int {
        lcdGhostingEnabled ? 1 : 0
    }

    public var frameLatencyDescription: String {
        totalAddedFrames > 0 ? "Frame Latency: +\(totalAddedFrames) frame" : "Frame Latency: 0 frames"
    }

    public var hasAnyEffect: Bool {
        !activeKinds.isEmpty
    }

    /// What "Show Original" leaves on: a turned or mirrored picture stays the way up the game needs it.
    var withoutFilters: EffectSettings {
        var original = self
        original.clearAll()
        original.transformEnabled = transformEnabled
        return original
    }

    /// True if "Show Original" would change the picture.
    public var hasAnyFilter: Bool {
        activeKinds.contains { $0 != .transform }
    }

    /// Settings of effects that are off don't count, and neither do refreshed bookmarks of the same files.
    func changesPicture(from old: EffectSettings) -> Bool {
        self != old && inUse != old.inUse
    }

    /// Only what the effects that are on use; the rest has its default value.
    private var inUse: EffectSettings {
        var used = EffectSettings()
        for kind in activeKinds {
            used.setEnabled(kind, true)
            switch kind {
            case .crtScanlines: (used.scanlineIntensity, used.scanlineWeight) = (scanlineIntensity, scanlineWeight)
            case .crtPhosphor: (used.phosphorIntensity, used.phosphorGlow) = (phosphorIntensity, phosphorGlow)
            case .lcdGrid: used.lcdGridIntensity = lcdGridIntensity
            case .monochrome: (used.monochromeIntensity, used.monochromeTint) = (monochromeIntensity, monochromeTint)
            case .vivid: (used.vividIntensity, used.vividContrast) = (vividIntensity, vividContrast)
            case .picture:
                (used.pictureBrightness, used.pictureContrast) = (pictureBrightness, pictureContrast)
                (used.pictureGamma, used.pictureSaturation) = (pictureGamma, pictureSaturation)
            case .transform:
                (used.rotationQuarterTurns, used.flipHorizontal, used.flipVertical) = (rotationQuarterTurns, flipHorizontal, flipVertical)
            case .lcdGhosting: used.ghostingIntensity = ghostingIntensity
            case .customCubeLUT: (used.customCubeIntensity, used.customCubeLUTPath) = (customCubeIntensity, customCubeLUTPath)
            case .customMetalShader:
                (used.customMetalIntensity, used.customMetalShaderPath) = (customMetalIntensity, customMetalShaderPath)
            }
        }
        return used
    }

    public var isQuarterTurnRotated: Bool {
        transformEnabled && ((rotationQuarterTurns & 3) % 2 == 1)
    }

    public var transformFlags: UInt32 {
        guard transformEnabled else { return 0 }
        var flags = UInt32(rotationQuarterTurns & 3)
        if flipHorizontal { flags |= 1 << 2 }
        if flipVertical { flags |= 1 << 3 }
        return flags
    }

    public var activeKinds: [EffectKind] {
        var result: [EffectKind] = []
        if crtScanlinesEnabled { result.append(.crtScanlines) }
        if crtPhosphorEnabled { result.append(.crtPhosphor) }
        if lcdGridEnabled { result.append(.lcdGrid) }
        if monochromeEnabled { result.append(.monochrome) }
        if vividEnabled { result.append(.vivid) }
        if pictureEnabled { result.append(.picture) }
        if transformEnabled { result.append(.transform) }
        if lcdGhostingEnabled { result.append(.lcdGhosting) }
        if customCubeEnabled { result.append(.customCubeLUT) }
        if customMetalEnabled { result.append(.customMetalShader) }
        return result
    }

    public func isEnabled(_ kind: EffectKind) -> Bool {
        switch kind {
        case .crtScanlines: return crtScanlinesEnabled
        case .crtPhosphor: return crtPhosphorEnabled
        case .lcdGrid: return lcdGridEnabled
        case .monochrome: return monochromeEnabled
        case .vivid: return vividEnabled
        case .picture: return pictureEnabled
        case .transform: return transformEnabled
        case .lcdGhosting: return lcdGhostingEnabled
        case .customCubeLUT: return customCubeEnabled
        case .customMetalShader: return customMetalEnabled
        }
    }

    public mutating func setEnabled(_ kind: EffectKind, _ enabled: Bool) {
        switch kind {
        case .crtScanlines: crtScanlinesEnabled = enabled
        case .crtPhosphor: crtPhosphorEnabled = enabled
        case .lcdGrid: lcdGridEnabled = enabled
        case .monochrome: monochromeEnabled = enabled
        case .vivid: vividEnabled = enabled
        case .picture: pictureEnabled = enabled
        case .transform: transformEnabled = enabled
        case .lcdGhosting: lcdGhostingEnabled = enabled
        case .customCubeLUT: customCubeEnabled = enabled
        case .customMetalShader: customMetalEnabled = enabled
        }
    }

    public mutating func resetPicture() {
        pictureBrightness = 0.0
        pictureContrast = 1.0
        pictureGamma = 1.0
        pictureSaturation = 1.0
    }

    public mutating func clearAll() {
        crtScanlinesEnabled = false
        crtPhosphorEnabled = false
        lcdGridEnabled = false
        monochromeEnabled = false
        vividEnabled = false
        pictureEnabled = false
        transformEnabled = false
        lcdGhostingEnabled = false
        customCubeEnabled = false
        customMetalEnabled = false
    }
}

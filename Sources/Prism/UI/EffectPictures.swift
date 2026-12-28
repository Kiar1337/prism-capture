import CoreGraphics
import SwiftUI

/// The small example pictures in the Effects panel: one still frame of the game with each effect on it.
/// They are drawn on the CPU, so they take no GPU time from the game.
struct EffectPictures: @unchecked Sendable {
    /// 96 x 60 points on a Retina display.
    static let width = 192
    static let height = 120
    static let pixelSize = CGSize(width: width, height: height)

    private let images: [EffectKind: CGImage]

    /// `frame` fills the picture. Without one, or while it is still black, a drawn landscape is used.
    init(frame: CGImage?) {
        var source = frame.flatMap(Self.pixels(filledWith:))
        if let pixels = source, Self.isBlack(pixels) { source = nil }
        let base = source ?? Self.landscape()
        images = EffectKind.allCases.reduce(into: [:]) { result, kind in
            result[kind] = Self.image(from: Self.apply(kind, to: base))
        }
    }

    subscript(kind: EffectKind) -> CGImage? { images[kind] }

    // MARK: - Pixels

    typealias Pixel = SIMD3<Float>

    private static func makeContext(_ bytes: UnsafeMutableRawPointer?) -> CGContext? {
        CGContext(
            data: bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )
    }

    private static func pixels(filledWith image: CGImage) -> [Pixel]? {
        guard image.width > 0, image.height > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let isDrawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = makeContext(buffer.baseAddress) else { return false }
            let scale = max(CGFloat(width) / CGFloat(image.width), CGFloat(height) / CGFloat(image.height))
            let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(
                x: (CGFloat(width) - size.width) / 2, y: (CGFloat(height) - size.height) / 2,
                width: size.width, height: size.height
            ))
            return true
        }
        guard isDrawn else { return nil }
        return (0..<width * height).map { i in
            Pixel(Float(bytes[i * 4]), Float(bytes[i * 4 + 1]), Float(bytes[i * 4 + 2])) / 255
        }
    }

    private static func image(from pixels: [Pixel]) -> CGImage? {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for (i, pixel) in pixels.enumerated() {
            let value = (pixel.clamped(lowerBound: .zero, upperBound: .one) * 255).rounded(.toNearestOrEven)
            bytes[i * 4] = UInt8(value.x)
            bytes[i * 4 + 1] = UInt8(value.y)
            bytes[i * 4 + 2] = UInt8(value.z)
        }
        return bytes.withUnsafeMutableBytes { makeContext($0.baseAddress)?.makeImage() }
    }

    private static func isBlack(_ pixels: [Pixel]) -> Bool {
        pixels.reduce(0) { $0 + luma($1) } / Float(pixels.count) < 0.02
    }

    private static func luma(_ p: Pixel) -> Float { p.x * 0.2126 + p.y * 0.7152 + p.z * 0.0722 }

    /// Sky, sun and two hills: enough color and detail to tell the effects apart.
    private static func landscape() -> [Pixel] {
        var result = [Pixel]()
        result.reserveCapacity(width * height)
        for y in 0..<height {
            for x in 0..<width {
                let u = Float(x) / Float(width), v = Float(y) / Float(height)
                var color = Pixel(0.20, 0.42, 0.78) * (1 - v) + Pixel(0.95, 0.68, 0.50) * v
                let sun = ((u - 0.70) * (u - 0.70) * 2.56 + (v - 0.34) * (v - 0.34)).squareRoot()
                if sun < 0.13 { color = Pixel(1.0, 0.90, 0.62) }
                if v > 0.62 - 0.16 * sinf(u * 4.2 + 0.4) { color = Pixel(0.28, 0.40, 0.48) }
                if v > 0.80 - 0.12 * sinf(u * 5.0 + 2.6) { color = Pixel(0.16, 0.36, 0.24) }
                result.append(color)
            }
        }
        return result
    }

    // MARK: - Effects

    /// Coarser than the real effects, because their lines would be too fine to see at this size.
    static func apply(_ kind: EffectKind, to source: [Pixel]) -> [Pixel] {
        func at(_ x: Int, _ y: Int) -> Pixel { source[min(max(y, 0), height - 1) * width + min(max(x, 0), width - 1)] }
        func map(_ change: (_ x: Int, _ y: Int, _ color: Pixel) -> Pixel) -> [Pixel] {
            var result = source
            for y in 0..<height {
                for x in 0..<width { result[y * width + x] = change(x, y, source[y * width + x]) }
            }
            return result
        }
        func saturated(_ color: Pixel, _ amount: Float) -> Pixel {
            let gray = Pixel(repeating: luma(color))
            return gray + (color - gray) * amount
        }
        switch kind {
        case .crtScanlines:
            return map { _, y, color in color * (y % 6 < 3 ? 1.12 : 0.42) }
        case .crtPhosphor:
            return map { x, _, color in
                var mask = Pixel(repeating: 0.55)
                mask[(x / 2) % 3] = 1.55
                return color * mask + 0.03
            }
        case .lcdGrid:
            return map { x, y, color in x % 8 < 2 || y % 8 < 2 ? color * 0.38 : color * 1.08 }
        case .monochrome:
            return map { _, _, color in Pixel(repeating: luma(color)) }
        case .vivid:
            return map { _, _, color in (saturated(color, 1.75) - 0.5) * 1.15 + 0.5 }
        case .picture:
            return map { _, _, color in (color - 0.5) * 1.12 + 0.60 }
        case .transform:
            return map { x, y, _ in at(width - 1 - x, height - 1 - y) }
        case .lcdGhosting:
            return map { x, y, color in color * 0.46 + at(x + 9, y) * 0.26 + at(x + 18, y) * 0.17 + at(x + 27, y) * 0.11 }
        case .customCubeLUT:
            return map { _, _, color in
                saturated(color, 0.75) * Pixel(1.08, 0.98, 0.78) + Pixel(0.03, 0.03, 0.0)
            }
        case .customMetalShader:
            return source
        }
    }
}

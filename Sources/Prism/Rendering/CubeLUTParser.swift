import Foundation
import Metal

public struct ParsedCubeLUT: Sendable {
    public let size: Int
    public let rgba8Data: [UInt8]
    public let domainMin: SIMD3<Float>
    public let domainMax: SIMD3<Float>
}

public enum CubeLUTError: LocalizedError {
    case unreadableFile
    case invalidSize
    case incompleteData(expected: Int, actual: Int)

    public var errorDescription: String? {
        switch self {
        case .unreadableFile:
            return "Could not read .cube LUT file."
        case .invalidSize:
            return "Missing or invalid LUT_3D_SIZE in .cube file."
        case .incompleteData(let expected, let actual):
            return "Incomplete .cube LUT data: expected \(expected) entries, found \(actual)."
        }
    }
}

public enum CubeLUTParser {
    /// Maximum file size accepted for a `.cube` LUT (128 MB covers up to a full 128³ LUT with headroom).
    public static let maxFileSizeBytes: Int64 = 128 * 1024 * 1024

    public static func parse(url: URL) throws -> ParsedCubeLUT {
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = (attrs[.size] as? NSNumber)?.int64Value,
           size > maxFileSizeBytes {
            throw CubeLUTError.unreadableFile
        }
        guard let content = (try? String(contentsOf: url, encoding: .utf8))
            ?? (try? String(contentsOf: url, encoding: .isoLatin1)) else {
            throw CubeLUTError.unreadableFile
        }
        return try parse(string: content)
    }

    public static func parse(string: String) throws -> ParsedCubeLUT {
        var lutSize = 0
        var domainMin = SIMD3<Float>(0, 0, 0)
        var domainMax = SIMD3<Float>(1, 1, 1)
        var entries: [UInt8] = []

        for rawLine in string.split(whereSeparator: \.isNewline) {
            var cleaned = rawLine.trimmingCharacters(in: .whitespaces)
            if cleaned.hasPrefix("\u{FEFF}") {
                cleaned.removeFirst()
                cleaned = cleaned.trimmingCharacters(in: .whitespaces)
            }
            if let commentStart = cleaned.firstIndex(of: "#") {
                cleaned = String(cleaned[..<commentStart]).trimmingCharacters(in: .whitespaces)
            }
            if cleaned.isEmpty {
                continue
            }

            if cleaned.hasPrefix("TITLE") || cleaned.hasPrefix("LUT_1D_SIZE") {
                continue
            } else if cleaned.hasPrefix("LUT_3D_SIZE") {
                let parts = cleaned.split(whereSeparator: \.isWhitespace)
                if parts.count >= 2, let n = Int(parts[1]), n >= 2, n <= 128 {
                    lutSize = n
                    entries.reserveCapacity(n * n * n * 4)
                } else {
                    throw CubeLUTError.invalidSize
                }
            } else if cleaned.hasPrefix("DOMAIN_MIN") {
                let parts = cleaned.split(whereSeparator: \.isWhitespace)
                if parts.count >= 4,
                   let r = Float(parts[1]), r.isFinite,
                   let g = Float(parts[2]), g.isFinite,
                   let b = Float(parts[3]), b.isFinite {
                    domainMin = SIMD3<Float>(r, g, b)
                }
            } else if cleaned.hasPrefix("DOMAIN_MAX") {
                let parts = cleaned.split(whereSeparator: \.isWhitespace)
                if parts.count >= 4,
                   let r = Float(parts[1]), r.isFinite,
                   let g = Float(parts[2]), g.isFinite,
                   let b = Float(parts[3]), b.isFinite {
                    domainMax = SIMD3<Float>(r, g, b)
                }
            } else {
                let parts = cleaned.split(whereSeparator: \.isWhitespace)
                if parts.count >= 3,
                   let r = Float(parts[0]), r.isFinite,
                   let g = Float(parts[1]), g.isFinite,
                   let b = Float(parts[2]), b.isFinite {
                    entries.append(UInt8(min(max(r, 0), 1) * 255.0 + 0.5))
                    entries.append(UInt8(min(max(g, 0), 1) * 255.0 + 0.5))
                    entries.append(UInt8(min(max(b, 0), 1) * 255.0 + 0.5))
                    entries.append(255)
                }
            }
        }

        guard lutSize >= 2 else {
            throw CubeLUTError.invalidSize
        }

        let expectedCount = lutSize * lutSize * lutSize
        let actualCount = entries.count / 4
        guard actualCount == expectedCount else {
            throw CubeLUTError.incompleteData(expected: expectedCount, actual: actualCount)
        }

        return ParsedCubeLUT(
            size: lutSize,
            rgba8Data: entries,
            domainMin: domainMin,
            domainMax: domainMax
        )
    }

    public static func makeTexture(from lut: ParsedCubeLUT, device: MTLDevice) -> MTLTexture? {
        let desc = MTLTextureDescriptor()
        desc.textureType = .type3D
        desc.pixelFormat = .rgba8Unorm
        desc.width = lut.size
        desc.height = lut.size
        desc.depth = lut.size
        desc.usage = [.shaderRead]
        desc.storageMode = .shared

        guard let texture = device.makeTexture(descriptor: desc) else {
            return nil
        }

        let bytesPerRow = lut.size * 4
        let bytesPerImage = bytesPerRow * lut.size
        lut.rgba8Data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            texture.replace(
                region: MTLRegionMake3D(0, 0, 0, lut.size, lut.size, lut.size),
                mipmapLevel: 0,
                slice: 0,
                withBytes: base,
                bytesPerRow: bytesPerRow,
                bytesPerImage: bytesPerImage
            )
        }
        return texture
    }
}

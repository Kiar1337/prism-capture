import CoreVideo
import Foundation
import Metal
import simd
import Testing
@testable import Prism

/// Independent Double-precision CPU color-pipeline reference tests (P7).
///
/// Generates synthetic 64×32 frames in code across all 11 supported zero-copy pixel formats,
/// derives YCbCr and gamut matrices independently from ITU-R / CIE 1931 primaries, and verifies
/// GPU output pixel-for-pixel across SDR (`32BGRA`), HDR10 PQ (`64RGBAHalf`), and linear EDR.
@Suite("Color Pipeline Reference Tests", .serialized, .timeLimit(.minutes(1)))
struct ColorPipelineReferenceTests {
    private static let width = 64
    private static let height = 32

    private struct RGB: Equatable {
        var r: Double
        var g: Double
        var b: Double
    }

    private struct YCbCrInt {
        var y: Int
        var cb: Int
        var cr: Int
    }

    // MARK: - Independent Double-Precision Reference Math

    private static func ycbcrToRGB(y: Int, cb: Int, cr: Int, rangeMode: Int, matrixMode: Int) -> RGB {
        let yd: Double
        let cbd: Double
        let crd: Double
        switch rangeMode {
        case 0: // 8-bit limited
            yd = (Double(y) - 16.0) / 219.0
            cbd = (Double(cb) - 128.0) / 224.0
            crd = (Double(cr) - 128.0) / 224.0
        case 1: // 8-bit full (neutral chroma is 128/255, NOT 0.5)
            yd = Double(y) / 255.0
            cbd = (Double(cb) - 128.0) / 255.0
            crd = (Double(cr) - 128.0) / 255.0
        case 2: // 10-bit limited (stored MSB-aligned as c10 << 6)
            yd = (Double(y) - 64.0) / 876.0
            cbd = (Double(cb) - 512.0) / 896.0
            crd = (Double(cr) - 512.0) / 896.0
        default: // 10-bit full
            yd = Double(y) / 1023.0
            cbd = (Double(cb) - 512.0) / 1023.0
            crd = (Double(cr) - 512.0) / 1023.0
        }

        let (kr, kb): (Double, Double) = switch matrixMode {
        case 1: (0.299, 0.114)   // BT.601
        case 2: (0.2627, 0.0593) // BT.2020
        default: (0.2126, 0.0722) // BT.709
        }
        let kg = 1.0 - kr - kb

        let r = yd + 2.0 * (1.0 - kr) * crd
        let g = yd - (2.0 * kb * (1.0 - kb) / kg) * cbd - (2.0 * kr * (1.0 - kr) / kg) * crd
        let b = yd + 2.0 * (1.0 - kb) * cbd
        return RGB(
            r: min(max(r, 0.0), 1.0),
            g: min(max(g, 0.0), 1.0),
            b: min(max(b, 0.0), 1.0)
        )
    }

    private static func srgbToLinear(_ c: Double) -> Double {
        let v = min(max(c, 0.0), 1.0)
        return v <= 0.04045 ? (v / 12.92) : pow((v + 0.055) / 1.055, 2.4)
    }

    private static func linearToSRGB(_ c: Double) -> Double {
        let v = max(c, 0.0)
        return v <= 0.0031308 ? (v * 12.92) : (1.055 * pow(v, 1.0 / 2.4) - 0.055)
    }

    private static func pqToLinearEDR(_ pq: Double) -> Double {
        let m1 = 2610.0 / 16384.0
        let m2 = (2523.0 / 4096.0) * 128.0
        let c1 = 3424.0 / 4096.0
        let c2 = (2413.0 / 4096.0) * 32.0
        let c3 = (2392.0 / 4096.0) * 32.0
        let v = pow(min(max(pq, 0.0), 1.0), 1.0 / m2)
        let nits01 = pow(max(v - c1, 0.0) / max(c2 - c3 * v, 1e-12), 1.0 / m1)
        return nits01 * (10000.0 / 203.0)
    }

    private static func linearEDRToPQ(_ edr: Double) -> Double {
        let m1 = 2610.0 / 16384.0
        let m2 = (2523.0 / 4096.0) * 128.0
        let c1 = 3424.0 / 4096.0
        let c2 = (2413.0 / 4096.0) * 32.0
        let c3 = (2392.0 / 4096.0) * 32.0
        let nits01 = min(max(edr * (203.0 / 10000.0), 0.0), 1.0)
        let y = pow(nits01, m1)
        return min(max(pow((c1 + c2 * y) / (1.0 + c3 * y), m2), 0.0), 1.0)
    }

    private static func hlgToLinearEDR(_ sig: RGB) -> RGB {
        let a = 0.17883277
        let b = 1.0 - 4.0 * a
        let c = 0.5 - a * log(4.0 * a)
        func invOETF(_ e: Double) -> Double {
            let v = min(max(e, 0.0), 1.0)
            return v <= 0.5 ? (v * v) / 3.0 : (exp((v - c) / a) + b) / 12.0
        }
        let sR = invOETF(sig.r)
        let sG = invOETF(sig.g)
        let sB = invOETF(sig.b)
        let ys = 0.2627 * sR + 0.6780 * sG + 0.0593 * sB
        let ootf = pow(max(ys, 1e-12), 0.2)
        let scale = ootf * (1000.0 / 203.0)
        return RGB(r: sR * scale, g: sG * scale, b: sB * scale)
    }

    private static func primariesToXYZMatrix(rx: Double, ry: Double, gx: Double, gy: Double, bx: Double, by: Double) -> simd_double3x3 {
        let whiteXYZ = SIMD3<Double>(0.3127 / 0.3290, 1.0, (1.0 - 0.3127 - 0.3290) / 0.3290)
        let m = simd_double3x3(columns: (
            SIMD3<Double>(rx / ry, 1.0, (1.0 - rx - ry) / ry),
            SIMD3<Double>(gx / gy, 1.0, (1.0 - gx - gy) / gy),
            SIMD3<Double>(bx / by, 1.0, (1.0 - bx - by) / by)
        ))
        let s = m.inverse * whiteXYZ
        return simd_double3x3(columns: (m.columns.0 * s.x, m.columns.1 * s.y, m.columns.2 * s.z))
    }

    private static func convertGamut(_ rgb: RGB, srcPrimaries: Int, dstOutputMode: Int) -> RGB {
        let dstPrimaries: Int = switch dstOutputMode {
        case 1, 2: 1 // Display P3
        case 3: 2    // Rec.2020
        default: 0   // Rec.709
        }
        if srcPrimaries == dstPrimaries { return rgb }
        let m709 = primariesToXYZMatrix(rx: 0.64, ry: 0.33, gx: 0.30, gy: 0.60, bx: 0.15, by: 0.06)
        let mP3  = primariesToXYZMatrix(rx: 0.680, ry: 0.320, gx: 0.265, gy: 0.690, bx: 0.150, by: 0.060)
        let m2020 = primariesToXYZMatrix(rx: 0.708, ry: 0.292, gx: 0.170, gy: 0.797, bx: 0.131, by: 0.046)
        let matrices = [m709, mP3, m2020]
        let conv = matrices[dstPrimaries].inverse * matrices[srcPrimaries]
        let out = conv * SIMD3<Double>(rgb.r, rgb.g, rgb.b)
        return RGB(r: max(out.x, 0.0), g: max(out.y, 0.0), b: max(out.z, 0.0))
    }

    private static func toneMapReinhard(_ rgb: RGB, headroom: Double) -> RGB {
        let h = max(headroom, 1.0)
        let peak = max(rgb.r, max(rgb.g, rgb.b))
        let knee = 0.8 * h
        guard peak > knee else { return rgb }
        let span = max(h - knee, 1e-4)
        let excess = peak - knee
        let compressed = knee + span * excess / (excess + span)
        let scale = compressed / max(peak, 1e-12)
        return RGB(r: rgb.r * scale, g: rgb.g * scale, b: rgb.b * scale)
    }

    private static func referencePipeline(
        signal: RGB,
        srcPrimaries: Int,
        transferMode: Int,
        outputMode: Int,
        edrHeadroom: Double = 1.0
    ) -> RGB {
        if transferMode == 0 && srcPrimaries == 0 && outputMode == 0 {
            return RGB(
                r: min(max(signal.r, 0.0), 1.0),
                g: min(max(signal.g, 0.0), 1.0),
                b: min(max(signal.b, 0.0), 1.0)
            )
        }
        var lin: RGB
        switch transferMode {
        case 1:
            lin = RGB(r: pqToLinearEDR(signal.r), g: pqToLinearEDR(signal.g), b: pqToLinearEDR(signal.b))
        case 2:
            lin = hlgToLinearEDR(signal)
        default:
            lin = RGB(r: srgbToLinear(signal.r), g: srgbToLinear(signal.g), b: srgbToLinear(signal.b))
        }
        lin = convertGamut(lin, srcPrimaries: srcPrimaries, dstOutputMode: outputMode)
        if transferMode != 0 && outputMode != 3 {
            let h = (outputMode == 2) ? max(edrHeadroom, 1.0) : 1.0
            lin = toneMapReinhard(lin, headroom: h)
        }
        switch outputMode {
        case 2:
            return RGB(r: max(lin.r, 0.0), g: max(lin.g, 0.0), b: max(lin.b, 0.0))
        case 3:
            return RGB(r: linearEDRToPQ(lin.r), g: linearEDRToPQ(lin.g), b: linearEDRToPQ(lin.b))
        default:
            return RGB(
                r: min(max(linearToSRGB(lin.r), 0.0), 1.0),
                g: min(max(linearToSRGB(lin.g), 0.0), 1.0),
                b: min(max(linearToSRGB(lin.b), 0.0), 1.0)
            )
        }
    }

    // MARK: - Synthetic Frame Patterns & Buffer Builders

    private static let colorBars8BitLimited: [YCbCrInt] = [
        .init(y: 235, cb: 128, cr: 128), // White
        .init(y: 210, cb: 16,  cr: 146), // Yellow
        .init(y: 170, cb: 166, cr: 16),  // Cyan
        .init(y: 145, cb: 54,  cr: 34),  // Green
        .init(y: 106, cb: 202, cr: 222), // Magenta
        .init(y: 81,  cb: 90,  cr: 240), // Red
        .init(y: 41,  cb: 240, cr: 110), // Blue
        .init(y: 16,  cb: 128, cr: 128)  // Black
    ]

    private static let colorBars10BitLimited: [YCbCrInt] = [
        .init(y: 940, cb: 512, cr: 512), // White
        .init(y: 680, cb: 332, cr: 650), // Yellow (interior)
        .init(y: 600, cb: 680, cr: 320), // Cyan (interior)
        .init(y: 520, cb: 380, cr: 350), // Green (interior)
        .init(y: 480, cb: 660, cr: 680), // Magenta (interior)
        .init(y: 450, cb: 420, cr: 740), // Red (interior; cbAdj < 0, crAdj > 0)
        .init(y: 380, cb: 740, cr: 420), // Blue (interior; cbAdj > 0, crAdj < 0)
        .init(y: 64,  cb: 512, cr: 512)  // Black
    ]

    private static let greyRamp8Bit: [Int] = [0, 32, 64, 96, 128, 160, 192, 255]
    private static let greyRamp8BitLimited: [Int] = [16, 48, 80, 112, 144, 176, 208, 235]
    private static let greyRamp10BitLimited: [Int] = [64, 189, 314, 439, 564, 689, 814, 940]
    private static let pqRamp: [Double] = [0.0, 0.25, 0.40, 0.5081, 0.5807, 0.67, 0.7518, 0.90]
    private static let hlgRamp: [Double] = [0.0, 0.25, 0.45, 0.50, 0.60, 0.75, 0.88, 1.0]

    private func makeAttrs() -> CFDictionary {
        [
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ] as CFDictionary
    }

    private func attachColor(
        _ buffer: CVPixelBuffer,
        matrix: CFString? = kCVImageBufferYCbCrMatrix_ITU_R_709_2,
        primaries: CFString? = kCVImageBufferColorPrimaries_ITU_R_709_2,
        transfer: CFString? = kCVImageBufferTransferFunction_ITU_R_709_2,
        chromaLoc: CFString? = nil
    ) {
        if let matrix {
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, matrix, .shouldPropagate)
        }
        if let primaries {
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, primaries, .shouldPropagate)
        }
        if let transfer {
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, transfer, .shouldPropagate)
        }
        if let chromaLoc {
            CVBufferSetAttachment(buffer, kCVImageBufferChromaLocationTopFieldKey, chromaLoc, .shouldPropagate)
        }
    }

    private func makeBiPlanar8Buffer(format: OSType, sampleAtX: (Int, Int) -> YCbCrInt) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let st = CVPixelBufferCreate(kCFAllocatorDefault, Self.width, Self.height, format, makeAttrs(), &pb)
        let buf = try #require(st == kCVReturnSuccess ? pb : nil)
        CVPixelBufferLockBaseAddress(buf, [])
        defer { CVPixelBufferUnlockBaseAddress(buf, []) }
        let yBase = try #require(CVPixelBufferGetBaseAddressOfPlane(buf, 0))
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(buf, 0)
        let cBase = try #require(CVPixelBufferGetBaseAddressOfPlane(buf, 1))
        let cStride = CVPixelBufferGetBytesPerRowOfPlane(buf, 1)
        for y in 0..<Self.height {
            let yRow = yBase.advanced(by: y * yStride).assumingMemoryBound(to: UInt8.self)
            for x in 0..<Self.width {
                yRow[x] = UInt8(sampleAtX(x, y).y)
            }
        }
        let cw = CVPixelBufferGetWidthOfPlane(buf, 1)
        let ch = CVPixelBufferGetHeightOfPlane(buf, 1)
        let vScale = Self.height / ch
        for cy in 0..<ch {
            let cRow = cBase.advanced(by: cy * cStride).assumingMemoryBound(to: UInt8.self)
            for cx in 0..<cw {
                let px = sampleAtX(cx * 2, cy * vScale)
                cRow[cx * 2 + 0] = UInt8(px.cb)
                cRow[cx * 2 + 1] = UInt8(px.cr)
            }
        }
        return buf
    }

    private func makeBiPlanar10Buffer(format: OSType, sampleAtX: (Int, Int) -> YCbCrInt) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let st = CVPixelBufferCreate(kCFAllocatorDefault, Self.width, Self.height, format, makeAttrs(), &pb)
        let buf = try #require(st == kCVReturnSuccess ? pb : nil)
        CVPixelBufferLockBaseAddress(buf, [])
        defer { CVPixelBufferUnlockBaseAddress(buf, []) }
        let yBase = try #require(CVPixelBufferGetBaseAddressOfPlane(buf, 0))
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(buf, 0)
        let cBase = try #require(CVPixelBufferGetBaseAddressOfPlane(buf, 1))
        let cStride = CVPixelBufferGetBytesPerRowOfPlane(buf, 1)
        for y in 0..<Self.height {
            let yRow = yBase.advanced(by: y * yStride).assumingMemoryBound(to: UInt16.self)
            for x in 0..<Self.width {
                yRow[x] = UInt16(sampleAtX(x, y).y) << 6
            }
        }
        let cw = CVPixelBufferGetWidthOfPlane(buf, 1)
        let ch = CVPixelBufferGetHeightOfPlane(buf, 1)
        let vScale = Self.height / ch
        for cy in 0..<ch {
            let cRow = cBase.advanced(by: cy * cStride).assumingMemoryBound(to: UInt16.self)
            for cx in 0..<cw {
                let px = sampleAtX(cx * 2, cy * vScale)
                cRow[cx * 2 + 0] = UInt16(px.cb) << 6
                cRow[cx * 2 + 1] = UInt16(px.cr) << 6
            }
        }
        return buf
    }

    private func makePacked422Buffer(format: OSType, sampleAtX: (Int, Int) -> YCbCrInt) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let st = CVPixelBufferCreate(kCFAllocatorDefault, Self.width, Self.height, format, makeAttrs(), &pb)
        let buf = try #require(st == kCVReturnSuccess ? pb : nil)
        CVPixelBufferLockBaseAddress(buf, [])
        defer { CVPixelBufferUnlockBaseAddress(buf, []) }
        let base = try #require(CVPixelBufferGetBaseAddress(buf))
        let stride = CVPixelBufferGetBytesPerRow(buf)
        let isUYVY = (format == kCVPixelFormatType_422YpCbCr8)
        for y in 0..<Self.height {
            let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
            for cx in 0..<(Self.width / 2) {
                let p0 = sampleAtX(cx * 2, y)
                let p1 = sampleAtX(cx * 2 + 1, y)
                if isUYVY {
                    row[cx * 4 + 0] = UInt8(p0.cb)
                    row[cx * 4 + 1] = UInt8(p0.y)
                    row[cx * 4 + 2] = UInt8(p0.cr)
                    row[cx * 4 + 3] = UInt8(p1.y)
                } else {
                    row[cx * 4 + 0] = UInt8(p0.y)
                    row[cx * 4 + 1] = UInt8(p0.cb)
                    row[cx * 4 + 2] = UInt8(p1.y)
                    row[cx * 4 + 3] = UInt8(p0.cr)
                }
            }
        }
        return buf
    }

    private func makeBGRABuffer(sampleAtX: (Int, Int) -> (UInt8, UInt8, UInt8)) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let st = CVPixelBufferCreate(kCFAllocatorDefault, Self.width, Self.height, kCVPixelFormatType_32BGRA, makeAttrs(), &pb)
        let buf = try #require(st == kCVReturnSuccess ? pb : nil)
        CVPixelBufferLockBaseAddress(buf, [])
        defer { CVPixelBufferUnlockBaseAddress(buf, []) }
        let base = try #require(CVPixelBufferGetBaseAddress(buf))
        let stride = CVPixelBufferGetBytesPerRow(buf)
        for y in 0..<Self.height {
            let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
            for x in 0..<Self.width {
                let (r, g, b) = sampleAtX(x, y)
                row[x * 4 + 0] = b
                row[x * 4 + 1] = g
                row[x * 4 + 2] = r
                row[x * 4 + 3] = 255
            }
        }
        return buf
    }

    private func makeRGB10Buffer(sampleAtX: (Int, Int) -> (UInt32, UInt32, UInt32)) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let st = CVPixelBufferCreate(kCFAllocatorDefault, Self.width, Self.height, kCVPixelFormatType_ARGB2101010LEPacked, makeAttrs(), &pb)
        let buf = try #require(st == kCVReturnSuccess ? pb : nil)
        CVPixelBufferLockBaseAddress(buf, [])
        defer { CVPixelBufferUnlockBaseAddress(buf, []) }
        let base = try #require(CVPixelBufferGetBaseAddress(buf))
        let stride = CVPixelBufferGetBytesPerRow(buf)
        for y in 0..<Self.height {
            let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt32.self)
            for x in 0..<Self.width {
                let (r, g, b) = sampleAtX(x, y)
                row[x] = (3 << 30) | ((r & 0x3FF) << 20) | ((g & 0x3FF) << 10) | (b & 0x3FF)
            }
        }
        return buf
    }

    private func makeRGBAHalfBuffer(sampleAtX: (Int, Int) -> (Double, Double, Double)) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let st = CVPixelBufferCreate(kCFAllocatorDefault, Self.width, Self.height, kCVPixelFormatType_64RGBAHalf, makeAttrs(), &pb)
        let buf = try #require(st == kCVReturnSuccess ? pb : nil)
        CVPixelBufferLockBaseAddress(buf, [])
        defer { CVPixelBufferUnlockBaseAddress(buf, []) }
        let base = try #require(CVPixelBufferGetBaseAddress(buf))
        let stride = CVPixelBufferGetBytesPerRow(buf)
        for y in 0..<Self.height {
            let row = base.advanced(by: y * stride).assumingMemoryBound(to: Float16.self)
            for x in 0..<Self.width {
                let (r, g, b) = sampleAtX(x, y)
                row[x * 4 + 0] = Float16(r)
                row[x * 4 + 1] = Float16(g)
                row[x * 4 + 2] = Float16(b)
                row[x * 4 + 3] = Float16(1.0)
            }
        }
        return buf
    }

    private func makeDstBuffer(format: OSType) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let st = CVPixelBufferCreate(kCFAllocatorDefault, Self.width, Self.height, format, makeAttrs(), &pb)
        return try #require(st == kCVReturnSuccess ? pb : nil)
    }

    private func readBGRA(_ buf: CVPixelBuffer, x: Int, y: Int) -> (Int, Int, Int) {
        CVPixelBufferLockBaseAddress(buf, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buf, .readOnly) }
        let ptr = CVPixelBufferGetBaseAddress(buf)!.advanced(by: y * CVPixelBufferGetBytesPerRow(buf)).assumingMemoryBound(to: UInt8.self)
        return (Int(ptr[x * 4 + 2]), Int(ptr[x * 4 + 1]), Int(ptr[x * 4 + 0]))
    }

    private func readHalf(_ buf: CVPixelBuffer, x: Int, y: Int) -> RGB {
        CVPixelBufferLockBaseAddress(buf, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buf, .readOnly) }
        let ptr = CVPixelBufferGetBaseAddress(buf)!.advanced(by: y * CVPixelBufferGetBytesPerRow(buf)).assumingMemoryBound(to: Float16.self)
        return RGB(r: Double(ptr[x * 4 + 0]), g: Double(ptr[x * 4 + 1]), b: Double(ptr[x * 4 + 2]))
    }

    private func assertBGRA(_ actual: (Int, Int, Int), expected: RGB, context: String) {
        let er = Int((expected.r * 255.0).rounded())
        let eg = Int((expected.g * 255.0).rounded())
        let eb = Int((expected.b * 255.0).rounded())
        #expect(abs(actual.0 - er) <= 1, "\(context): R actual=\(actual.0) expected=\(er)")
        #expect(abs(actual.1 - eg) <= 1, "\(context): G actual=\(actual.1) expected=\(eg)")
        #expect(abs(actual.2 - eb) <= 1, "\(context): B actual=\(actual.2) expected=\(eb)")
    }

    private func assertHalf(_ actual: RGB, expected: RGB, context: String, floor: Double = 0.002) {
        let tolR = max(floor, 0.005 * abs(expected.r))
        let tolG = max(floor, 0.005 * abs(expected.g))
        let tolB = max(floor, 0.005 * abs(expected.b))
        #expect(abs(actual.r - expected.r) <= tolR, "\(context): R actual=\(actual.r) expected=\(expected.r) tol=\(tolR)")
        #expect(abs(actual.g - expected.g) <= tolG, "\(context): G actual=\(actual.g) expected=\(expected.g) tol=\(tolG)")
        #expect(abs(actual.b - expected.b) <= tolB, "\(context): B actual=\(actual.b) expected=\(expected.b) tol=\(tolB)")
    }

    // MARK: - Tests

    @Test("All 11 zero-copy formats match independent CPU reference in SDR 32BGRA and HDR10 PQ 64RGBAHalf")
    func allSupportedFormatsMatchCPUReference() throws {
        let renderer = try #require(MetalRenderer(useDefaultArchive: false))
        let dstBGRA = try makeDstBuffer(format: kCVPixelFormatType_32BGRA)
        let dstHalf = try makeDstBuffer(format: kCVPixelFormatType_64RGBAHalf)

        var display = DisplaySettings()
        display.scalingFilter = .pixel
        display.colorSpaceMode = .auto
        renderer.apply(display, edrHeadroom: 1.0)

        let yuv8Formats: [(OSType, Int, String)] = [
            (kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, 0, "420v"),
            (kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, 1, "420f"),
            (kCVPixelFormatType_422YpCbCr8, 0, "2vuy"),
            (kCVPixelFormatType_422YpCbCr8_yuvs, 0, "yuvs")
        ]
        for (fmt, rangeMode, label) in yuv8Formats {
            let src: CVPixelBuffer = (fmt == kCVPixelFormatType_422YpCbCr8 || fmt == kCVPixelFormatType_422YpCbCr8_yuvs)
                ? try makePacked422Buffer(format: fmt) { x, _ in Self.colorBars8BitLimited[x / 8] }
                : try makeBiPlanar8Buffer(format: fmt) { x, _ in Self.colorBars8BitLimited[x / 8] }
            attachColor(src)
            #expect(renderer.renderOffscreenPixelBuffer(source: src, destination: dstBGRA))
            for b in 0..<8 {
                let sample = Self.colorBars8BitLimited[b]
                let sig = Self.ycbcrToRGB(y: sample.y, cb: sample.cb, cr: sample.cr, rangeMode: rangeMode, matrixMode: 0)
                let exp = Self.referencePipeline(signal: sig, srcPrimaries: 0, transferMode: 0, outputMode: 0)
                assertBGRA(readBGRA(dstBGRA, x: b * 8 + 3, y: 16), expected: exp, context: "\(label) bar \(b)")
            }
        }

        // R6 guard: exact neutral-grey (R==G==B) checks for 8-bit video-range formats (catches 0.5 chroma zero)
        let yuv8LimitedFormats: [(OSType, String)] = [
            (kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, "420v"),
            (kCVPixelFormatType_422YpCbCr8, "2vuy"),
            (kCVPixelFormatType_422YpCbCr8_yuvs, "yuvs")
        ]
        for (fmt, label) in yuv8LimitedFormats {
            let greySrc: CVPixelBuffer = (fmt == kCVPixelFormatType_422YpCbCr8 || fmt == kCVPixelFormatType_422YpCbCr8_yuvs)
                ? try makePacked422Buffer(format: fmt) { x, _ in YCbCrInt(y: Self.greyRamp8BitLimited[x / 8], cb: 128, cr: 128) }
                : try makeBiPlanar8Buffer(format: fmt) { x, _ in YCbCrInt(y: Self.greyRamp8BitLimited[x / 8], cb: 128, cr: 128) }
            attachColor(greySrc)
            #expect(renderer.renderOffscreenPixelBuffer(source: greySrc, destination: dstBGRA))
            for b in 0..<8 {
                let p = readBGRA(dstBGRA, x: b * 8 + 4, y: 16)
                #expect(p.0 == p.1 && p.1 == p.2, "\(label) grey \(b) neutrality broken: \(p)")
                let sig = Self.ycbcrToRGB(y: Self.greyRamp8BitLimited[b], cb: 128, cr: 128, rangeMode: 0, matrixMode: 0)
                let exp = Self.referencePipeline(signal: sig, srcPrimaries: 0, transferMode: 0, outputMode: 0)
                assertBGRA(p, expected: exp, context: "\(label) grey \(b)")
            }
        }

        // Q4 guard: 420f neutral grey must have zero pink tint (exact R==G==B and <=0.5% PQ half-float error)
        let grey420f = try makeBiPlanar8Buffer(format: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) { x, _ in
            YCbCrInt(y: Self.greyRamp8Bit[x / 8], cb: 128, cr: 128)
        }
        attachColor(grey420f)
        #expect(renderer.renderOffscreenPixelBuffer(source: grey420f, destination: dstBGRA))
        #expect(renderer.renderOffscreenPixelBuffer(source: grey420f, destination: dstHalf))
        for b in 0..<8 {
            let p = readBGRA(dstBGRA, x: b * 8 + 4, y: 16)
            #expect(p.0 == p.1 && p.1 == p.2, "420f grey \(b) neutrality broken: \(p)")
            let yVal = Self.greyRamp8Bit[b]
            let sig = Self.ycbcrToRGB(y: yVal, cb: 128, cr: 128, rangeMode: 1, matrixMode: 0)
            let expPQ = Self.referencePipeline(signal: sig, srcPrimaries: 0, transferMode: 0, outputMode: 3)
            assertHalf(readHalf(dstHalf, x: b * 8 + 4, y: 16), expected: expPQ, context: "420f PQ grey \(b)")
        }

        // 10-bit bi-planar formats (x420, xf20, x422, xf22): neutral greys + colored bars (R6)
        let yuv10Formats: [(OSType, Int, String)] = [
            (kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, 2, "x420"),
            (kCVPixelFormatType_420YpCbCr10BiPlanarFullRange, 3, "xf20"),
            (kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange, 2, "x422"),
            (kCVPixelFormatType_422YpCbCr10BiPlanarFullRange, 3, "xf22")
        ]
        for (fmt, rangeMode, label) in yuv10Formats {
            let greySrc = try makeBiPlanar10Buffer(format: fmt) { x, _ in
                YCbCrInt(y: Self.greyRamp10BitLimited[x / 8], cb: 512, cr: 512)
            }
            attachColor(greySrc)
            #expect(renderer.renderOffscreenPixelBuffer(source: greySrc, destination: dstBGRA))
            #expect(renderer.renderOffscreenPixelBuffer(source: greySrc, destination: dstHalf))
            for b in 0..<8 {
                let p = readBGRA(dstBGRA, x: b * 8 + 4, y: 16)
                #expect(p.0 == p.1 && p.1 == p.2, "\(label) grey \(b) neutrality broken: \(p)")
                let sig = Self.ycbcrToRGB(y: Self.greyRamp10BitLimited[b], cb: 512, cr: 512, rangeMode: rangeMode, matrixMode: 0)
                let expSDR = Self.referencePipeline(signal: sig, srcPrimaries: 0, transferMode: 0, outputMode: 0)
                let expPQ = Self.referencePipeline(signal: sig, srcPrimaries: 0, transferMode: 0, outputMode: 3)
                assertBGRA(p, expected: expSDR, context: "\(label) SDR grey \(b)")
                assertHalf(readHalf(dstHalf, x: b * 8 + 4, y: 16), expected: expPQ, context: "\(label) PQ grey \(b)")
            }

            let barSrc = try makeBiPlanar10Buffer(format: fmt) { x, _ in
                Self.colorBars10BitLimited[x / 8]
            }
            attachColor(barSrc)
            #expect(renderer.renderOffscreenPixelBuffer(source: barSrc, destination: dstBGRA))
            #expect(renderer.renderOffscreenPixelBuffer(source: barSrc, destination: dstHalf))
            for b in 0..<8 {
                let s = Self.colorBars10BitLimited[b]
                let sig = Self.ycbcrToRGB(y: s.y, cb: s.cb, cr: s.cr, rangeMode: rangeMode, matrixMode: 0)
                let expSDR = Self.referencePipeline(signal: sig, srcPrimaries: 0, transferMode: 0, outputMode: 0)
                let expPQ = Self.referencePipeline(signal: sig, srcPrimaries: 0, transferMode: 0, outputMode: 3)
                assertBGRA(readBGRA(dstBGRA, x: b * 8 + 4, y: 16), expected: expSDR, context: "\(label) SDR bar \(b)")
                assertHalf(readHalf(dstHalf, x: b * 8 + 4, y: 16), expected: expPQ, context: "\(label) PQ bar \(b)")
            }
        }

        // R6 guard: real YCbCr BT.2020 matrix tests (main HDR capture path + BT.2020 SDR)
        let x420BT2020PQ = try makeBiPlanar10Buffer(format: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange) { x, _ in
            Self.colorBars10BitLimited[x / 8]
        }
        attachColor(
            x420BT2020PQ,
            matrix: kCVImageBufferYCbCrMatrix_ITU_R_2020,
            primaries: kCVImageBufferColorPrimaries_ITU_R_2020,
            transfer: kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
        )
        #expect(renderer.renderOffscreenPixelBuffer(source: x420BT2020PQ, destination: dstHalf))
        #expect(renderer.renderOffscreenPixelBuffer(source: x420BT2020PQ, destination: dstBGRA))
        for b in 0..<8 {
            let s = Self.colorBars10BitLimited[b]
            let sig = Self.ycbcrToRGB(y: s.y, cb: s.cb, cr: s.cr, rangeMode: 2, matrixMode: 2)
            let expPQ = Self.referencePipeline(signal: sig, srcPrimaries: 2, transferMode: 1, outputMode: 3)
            let expSDR = Self.referencePipeline(signal: sig, srcPrimaries: 2, transferMode: 1, outputMode: 0, edrHeadroom: 1.0)
            assertHalf(readHalf(dstHalf, x: b * 8 + 4, y: 16), expected: expPQ, context: "x420 BT.2020 PQ bar \(b)")
            assertBGRA(readBGRA(dstBGRA, x: b * 8 + 4, y: 16), expected: expSDR, context: "x420 BT.2020 PQ->SDR bar \(b)")
        }

        let bt2020SDRBars = Self.colorBars10BitLimited.map { YCbCrInt(y: $0.y / 4, cb: $0.cb / 4, cr: $0.cr / 4) }
        let yuv8BT2020SDR = try makeBiPlanar8Buffer(format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) { x, _ in
            bt2020SDRBars[x / 8]
        }
        attachColor(
            yuv8BT2020SDR,
            matrix: kCVImageBufferYCbCrMatrix_ITU_R_2020,
            primaries: kCVImageBufferColorPrimaries_ITU_R_2020,
            transfer: kCVImageBufferTransferFunction_ITU_R_709_2
        )
        #expect(renderer.renderOffscreenPixelBuffer(source: yuv8BT2020SDR, destination: dstBGRA))
        for b in 0..<8 {
            let s = bt2020SDRBars[b]
            let sig = Self.ycbcrToRGB(y: s.y, cb: s.cb, cr: s.cr, rangeMode: 0, matrixMode: 2)
            let expSDR = Self.referencePipeline(signal: sig, srcPrimaries: 2, transferMode: 0, outputMode: 0)
            assertBGRA(readBGRA(dstBGRA, x: b * 8 + 4, y: 16), expected: expSDR, context: "420v BT.2020 SDR bar \(b)")
        }

        // Direct RGB formats with asymmetric colors (R6: catches R/B or any channel swap)
        let bgraBars: [(UInt8, UInt8, UInt8)] = [
            (0, 0, 0), (220, 40, 90), (40, 210, 130), (60, 100, 230),
            (240, 180, 30), (180, 50, 220), (30, 190, 210), (255, 255, 255)
        ]
        let bgraSrc = try makeBGRABuffer { x, _ in bgraBars[x / 8] }
        attachColor(bgraSrc)
        #expect(renderer.renderOffscreenPixelBuffer(source: bgraSrc, destination: dstBGRA))
        for b in 0..<8 {
            let c = bgraBars[b]
            assertBGRA(
                readBGRA(dstBGRA, x: b * 8 + 4, y: 16),
                expected: RGB(r: Double(c.0) / 255.0, g: Double(c.1) / 255.0, b: Double(c.2) / 255.0),
                context: "32BGRA color bar \(b)"
            )
        }

        let rgb10Bars: [(UInt32, UInt32, UInt32)] = [
            (0, 0, 0), (900, 160, 360), (160, 840, 520), (240, 400, 920),
            (960, 720, 120), (720, 200, 880), (120, 760, 840), (1023, 1023, 1023)
        ]
        let rgb10Src = try makeRGB10Buffer { x, _ in rgb10Bars[x / 8] }
        attachColor(rgb10Src)
        #expect(renderer.renderOffscreenPixelBuffer(source: rgb10Src, destination: dstBGRA))
        for b in 0..<8 {
            let c = rgb10Bars[b]
            assertBGRA(
                readBGRA(dstBGRA, x: b * 8 + 4, y: 16),
                expected: RGB(r: Double(c.0) / 1023.0, g: Double(c.1) / 1023.0, b: Double(c.2) / 1023.0),
                context: "l10r color bar \(b)"
            )
        }

        let halfSrc = try makeRGBAHalfBuffer { x, _ in
            let v = Self.pqRamp[x / 8]
            return (v, v, v)
        }
        attachColor(
            halfSrc,
            matrix: kCVImageBufferYCbCrMatrix_ITU_R_2020,
            primaries: kCVImageBufferColorPrimaries_ITU_R_2020,
            transfer: kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
        )
        #expect(renderer.renderOffscreenPixelBuffer(source: halfSrc, destination: dstHalf))
        #expect(renderer.renderOffscreenPixelBuffer(source: halfSrc, destination: dstBGRA))
        for b in 0..<8 {
            let p = Self.pqRamp[b]
            let sig = RGB(r: p, g: p, b: p)
            let expPQ = Self.referencePipeline(signal: sig, srcPrimaries: 2, transferMode: 1, outputMode: 3)
            let expSDR = Self.referencePipeline(signal: sig, srcPrimaries: 2, transferMode: 1, outputMode: 0, edrHeadroom: 1.0)
            assertHalf(readHalf(dstHalf, x: b * 8 + 4, y: 16), expected: expPQ, context: "64RGBAHalf PQ \(b)")
            assertBGRA(readBGRA(dstBGRA, x: b * 8 + 4, y: 16), expected: expSDR, context: "64RGBAHalf tone-mapped SDR \(b)")
        }
    }

    @Test("All 7 ColorSpaceModes, SD missing-matrix BT.601 fallback, and ColorRangeOverrides match reference")
    func colorSpaceModesAndRangeOverridesMatchReference() throws {
        let renderer = try #require(MetalRenderer(useDefaultArchive: false))
        let dstBGRA = try makeDstBuffer(format: kCVPixelFormatType_32BGRA)
        let dstHalf = try makeDstBuffer(format: kCVPixelFormatType_64RGBAHalf)

        // Saturated primaries: R, G, B, White
        let prims: [(Double, Double, Double)] = [(0.9, 0.1, 0.1), (0.1, 0.9, 0.1), (0.1, 0.1, 0.9), (0.75, 0.75, 0.75)]
        let primSrc = try makeRGBAHalfBuffer { x, _ in prims[x / 16] }
        attachColor(primSrc)

        let modes: [(ColorSpaceMode, Int, Int)] = [
            (.rec709, 0, 0),
            (.rec601, 0, 0),
            (.displayP3, 1, 0),
            (.rec2020, 2, 0),
            (.hdr10PQ, 2, 1),
            (.hlg, 2, 2)
        ]
        for (mode, srcPrim, transfer) in modes {
            var display = DisplaySettings()
            display.scalingFilter = .pixel
            display.colorSpaceMode = mode
            renderer.apply(display, edrHeadroom: 1.0)
            #expect(renderer.renderOffscreenPixelBuffer(source: primSrc, destination: dstBGRA))
            let sdrOutputMode = (mode == .displayP3) ? 1 : 0
            for b in 0..<4 {
                let p = prims[b]
                let sig = RGB(r: p.0, g: p.1, b: p.2)
                let exp = Self.referencePipeline(signal: sig, srcPrimaries: srcPrim, transferMode: transfer, outputMode: sdrOutputMode)
                assertBGRA(readBGRA(dstBGRA, x: b * 16 + 8, y: 16), expected: exp, context: "mode \(mode.label) band \(b)")
            }
        }

        // HLG ramp through HDR10 PQ output
        let hlgSrc = try makeRGBAHalfBuffer { x, _ in
            let v = Self.hlgRamp[x / 8]
            return (v, v, v)
        }
        var hlgDisplay = DisplaySettings()
        hlgDisplay.scalingFilter = .pixel
        hlgDisplay.colorSpaceMode = .auto
        renderer.apply(hlgDisplay, edrHeadroom: 1.0)
        attachColor(
            hlgSrc,
            matrix: kCVImageBufferYCbCrMatrix_ITU_R_2020,
            primaries: kCVImageBufferColorPrimaries_ITU_R_2020,
            transfer: kCVImageBufferTransferFunction_ITU_R_2100_HLG
        )
        #expect(renderer.renderOffscreenPixelBuffer(source: hlgSrc, destination: dstHalf))
        for b in 0..<8 {
            let v = Self.hlgRamp[b]
            let expPQ = Self.referencePipeline(signal: RGB(r: v, g: v, b: v), srcPrimaries: 2, transferMode: 2, outputMode: 3)
            assertHalf(readHalf(dstHalf, x: b * 8 + 4, y: 16), expected: expPQ, context: "HLG->PQ step \(b)")
        }

        // Missing matrix attachment on 64×32 (<= 576p) defaults to BT.601 in .auto mode
        let sdSrc = try makeBiPlanar8Buffer(format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) { x, _ in
            Self.colorBars8BitLimited[x / 8]
        }
        var autoDisplay = DisplaySettings()
        autoDisplay.scalingFilter = .pixel
        autoDisplay.colorSpaceMode = .auto
        renderer.apply(autoDisplay, edrHeadroom: 1.0)
        #expect(renderer.renderOffscreenPixelBuffer(source: sdSrc, destination: dstBGRA))
        let redBar = Self.colorBars8BitLimited[5]
        let exp601 = Self.referencePipeline(
            signal: Self.ycbcrToRGB(y: redBar.y, cb: redBar.cb, cr: redBar.cr, rangeMode: 0, matrixMode: 1),
            srcPrimaries: 0,
            transferMode: 0,
            outputMode: 0
        )
        assertBGRA(readBGRA(dstBGRA, x: 5 * 8 + 3, y: 16), expected: exp601, context: "SD missing matrix -> BT.601")

        // ColorRangeOverride flips 8-bit limited <-> full
        attachColor(sdSrc)
        for (override, rangeMode) in [(ColorRangeOverride.limited, 0), (.full, 1)] {
            var d = DisplaySettings()
            d.scalingFilter = .pixel
            d.colorSpaceMode = .rec709
            d.colorRangeOverride = override
            renderer.apply(d, edrHeadroom: 1.0)
            #expect(renderer.renderOffscreenPixelBuffer(source: sdSrc, destination: dstBGRA))
            for b in 0..<8 {
                let s = Self.colorBars8BitLimited[b]
                let exp = Self.referencePipeline(
                    signal: Self.ycbcrToRGB(y: s.y, cb: s.cb, cr: s.cr, rangeMode: rangeMode, matrixMode: 0),
                    srcPrimaries: 0,
                    transferMode: 0,
                    outputMode: 0
                )
                assertBGRA(readBGRA(dstBGRA, x: b * 8 + 3, y: 16), expected: exp, context: "range \(override.rawValue) bar \(b)")
            }
        }
    }

    @Test("Chroma siting attachments (Left, Center, TopLeft, default) align chroma edges accurately")
    func chromaSitingMatchesReference() throws {
        let renderer = try #require(MetalRenderer(useDefaultArchive: false))
        let dstBGRA = try makeDstBuffer(format: kCVPixelFormatType_32BGRA)

        var display = DisplaySettings()
        display.scalingFilter = .smooth
        display.colorSpaceMode = .rec709
        renderer.apply(display, edrHeadroom: 1.0)

        // Horizontal step at x = 32: uniform Y=128, Cb/Cr jumps (128,128) -> (90,240)
        // Use unclamped chroma interpolation before YCbCr->RGB (matching GPU chroma sampling).
        let hEdge = try makeBiPlanar8Buffer(format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) { x, _ in
            x < 32 ? YCbCrInt(y: 128, cb: 128, cr: 128) : YCbCrInt(y: 128, cb: 90, cr: 240)
        }
        func expectedRed(weight: Double) -> Double {
            let cb = 128.0 * (1.0 - weight) + 90.0 * weight
            let cr = 128.0 * (1.0 - weight) + 240.0 * weight
            let yd = (128.0 - 16.0) / 219.0
            let crd = (cr - 128.0) / 224.0
            _ = cb
            return min(max(yd + 2.0 * (1.0 - 0.2126) * crd, 0.0), 1.0)
        }

        for (loc, name, w31, w32) in [
            (nil as CFString?, "default(Left)", 0.5, 1.0),
            (kCVImageBufferChromaLocation_Left, "Left", 0.5, 1.0),
            (kCVImageBufferChromaLocation_Center, "Center", 0.25, 0.75),
            (kCVImageBufferChromaLocation_TopLeft, "TopLeft", 0.5, 1.0)
        ] {
            CVBufferRemoveAttachment(hEdge, kCVImageBufferChromaLocationTopFieldKey)
            attachColor(hEdge, chromaLoc: loc)
            #expect(renderer.renderOffscreenPixelBuffer(source: hEdge, destination: dstBGRA))
            let r31 = Double(readBGRA(dstBGRA, x: 31, y: 16).0) / 255.0
            let r32 = Double(readBGRA(dstBGRA, x: 32, y: 16).0) / 255.0
            let exp31 = expectedRed(weight: w31)
            let exp32 = expectedRed(weight: w32)
            #expect(abs(r31 - exp31) <= 0.02, "\(name) h-edge x=31: actual=\(r31) expected=\(exp31)")
            #expect(abs(r32 - exp32) <= 0.02, "\(name) h-edge x=32: actual=\(r32) expected=\(exp32)")
        }

        // Vertical step at y = 16 on 4:2:0
        let vEdge = try makeBiPlanar8Buffer(format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) { _, y in
            y < 16 ? YCbCrInt(y: 128, cb: 128, cr: 128) : YCbCrInt(y: 128, cb: 90, cr: 240)
        }
        for (loc, name, w15, w16) in [
            (kCVImageBufferChromaLocation_Left, "Left", 0.25, 0.75),
            (kCVImageBufferChromaLocation_Center, "Center", 0.25, 0.75),
            (kCVImageBufferChromaLocation_TopLeft, "TopLeft", 0.5, 1.0)
        ] {
            CVBufferRemoveAttachment(vEdge, kCVImageBufferChromaLocationTopFieldKey)
            attachColor(vEdge, chromaLoc: loc)
            #expect(renderer.renderOffscreenPixelBuffer(source: vEdge, destination: dstBGRA))
            let r15 = Double(readBGRA(dstBGRA, x: 32, y: 15).0) / 255.0
            let r16 = Double(readBGRA(dstBGRA, x: 32, y: 16).0) / 255.0
            let exp15 = expectedRed(weight: w15)
            let exp16 = expectedRed(weight: w16)
            #expect(abs(r15 - exp15) <= 0.02, "\(name) v-edge y=15: actual=\(r15) expected=\(exp15)")
            #expect(abs(r16 - exp16) <= 0.02, "\(name) v-edge y=16: actual=\(r16) expected=\(exp16)")
        }
    }
}

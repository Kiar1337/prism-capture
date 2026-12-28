import CoreAudio
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import Testing

/// Shared CVPixelBuffer, CMSampleBuffer, pixel-readback, and HDR color-math helpers
/// reused across render, recording, replay, color-reference, and latency tests.
enum TestMediaFactories {
    static var metalAttributes: CFDictionary {
        [
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ] as CFDictionary
    }

    // MARK: - Pixel Buffer Factories

    static func makeBGRABufferXY(
        width: Int,
        height: Int,
        metalCompatible: Bool = true,
        fill: (Int, Int) -> (UInt8, UInt8, UInt8)
    ) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let attrs: CFDictionary? = metalCompatible ? metalAttributes : nil
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs,
            &pb
        )
        let buffer = try #require(status == kCVReturnSuccess ? pb : nil)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try #require(CVPixelBufferGetBaseAddress(buffer))
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
            for x in 0..<width {
                let (r, g, b) = fill(x, y)
                row[x * 4 + 0] = b
                row[x * 4 + 1] = g
                row[x * 4 + 2] = r
                row[x * 4 + 3] = 255
            }
        }
        return buffer
    }

    static func makeBGRABuffer(
        width: Int,
        height: Int,
        metalCompatible: Bool = true,
        fill: (Int) -> (UInt8, UInt8, UInt8)
    ) throws -> CVPixelBuffer {
        try makeBGRABufferXY(width: width, height: height, metalCompatible: metalCompatible) { x, _ in
            fill(x)
        }
    }

    static func makeBGRABuffer(
        width: Int,
        height: Int,
        metalCompatible: Bool = true,
        value: UInt8
    ) throws -> CVPixelBuffer {
        try makeBGRABufferXY(width: width, height: height, metalCompatible: metalCompatible) { _, _ in
            (value, value, value)
        }
    }

    static func makeHalfBufferXY(
        width: Int,
        height: Int,
        fill: (Int, Int) -> (Float, Float, Float)
    ) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_64RGBAHalf,
            metalAttributes,
            &pb
        )
        let buffer = try #require(status == kCVReturnSuccess ? pb : nil)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try #require(CVPixelBufferGetBaseAddress(buffer))
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            let row = base.advanced(by: y * stride).assumingMemoryBound(to: Float16.self)
            for x in 0..<width {
                let (r, g, b) = fill(x, y)
                row[x * 4 + 0] = Float16(r)
                row[x * 4 + 1] = Float16(g)
                row[x * 4 + 2] = Float16(b)
                row[x * 4 + 3] = Float16(1.0)
            }
        }
        return buffer
    }

    static func makeHalfBuffer(
        width: Int,
        height: Int,
        fill: (Int) -> (Float, Float, Float)
    ) throws -> CVPixelBuffer {
        try makeHalfBufferXY(width: width, height: height) { x, _ in fill(x) }
    }

    static func makeX420Buffer(
        width: Int,
        height: Int,
        luma10: (Int, Int) -> UInt16,
        cb10: UInt16 = 512,
        cr10: UInt16 = 512,
        attachPQ: Bool = false
    ) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            metalAttributes,
            &pb
        )
        let buffer = try #require(status == kCVReturnSuccess ? pb : nil)
        if attachPQ {
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let yBase = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 0))
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        for y in 0..<height {
            let row = yBase.advanced(by: y * yStride).assumingMemoryBound(to: UInt16.self)
            for x in 0..<width {
                row[x] = luma10(x, y) << 6
            }
        }
        let cBase = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 1))
        let cStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        for y in 0..<(height / 2) {
            let row = cBase.advanced(by: y * cStride).assumingMemoryBound(to: UInt16.self)
            for x in 0..<(width / 2) {
                row[x * 2 + 0] = cb10 << 6
                row[x * 2 + 1] = cr10 << 6
            }
        }
        return buffer
    }

    static func make420vBuffer(width: Int, height: Int, luma: UInt8) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            metalAttributes,
            &pb
        )
        let buffer = try #require(status == kCVReturnSuccess ? pb : nil)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let yBase = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 0))
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        for y in 0..<height {
            memset(yBase.advanced(by: y * yStride), Int32(luma), width)
        }
        let cBase = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 1))
        let cStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        for y in 0..<(height / 2) {
            memset(cBase.advanced(by: y * cStride), 128, width)
        }
        return buffer
    }

    // MARK: - Sample Buffer Factories

    static func makeVideoSampleBuffer(
        pixelBuffer: CVPixelBuffer,
        pts: CMTime,
        duration: CMTime = CMTime(value: 1, timescale: 60)
    ) throws -> CMSampleBuffer {
        var fmtDesc: CMVideoFormatDescription?
        let fmtStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &fmtDesc
        )
        #expect(fmtStatus == noErr)
        var timing = CMSampleTimingInfo(
            duration: duration,
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var sb: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: try #require(fmtDesc),
            sampleTiming: &timing,
            sampleBufferOut: &sb
        )
        #expect(sbStatus == noErr)
        return try #require(sb)
    }

    static func makePCMSampleBuffer(
        asbd: AudioStreamBasicDescription,
        sampleCount: Int,
        byteCount: Int,
        pts: CMTime
    ) throws -> CMSampleBuffer {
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

    // MARK: - Pixel Readback

    static func readBGRA(_ buffer: CVPixelBuffer, x: Int, y: Int) -> (Int, Int, Int) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let row = CVPixelBufferGetBaseAddress(buffer)!
            .advanced(by: y * CVPixelBufferGetBytesPerRow(buffer))
            .assumingMemoryBound(to: UInt8.self)
        return (Int(row[x * 4 + 2]), Int(row[x * 4 + 1]), Int(row[x * 4 + 0]))
    }

    static func readBGRAPixel(_ buffer: CVPixelBuffer, x: Int, y: Int) -> (Float, Float, Float) {
        let (r, g, b) = readBGRA(buffer, x: x, y: y)
        return (Float(r) / 255.0, Float(g) / 255.0, Float(b) / 255.0)
    }

    static func readHalfPixel(_ buffer: CVPixelBuffer, x: Int, y: Int) -> (Float, Float, Float) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let row = CVPixelBufferGetBaseAddress(buffer)!
            .advanced(by: y * CVPixelBufferGetBytesPerRow(buffer))
            .assumingMemoryBound(to: Float16.self)
        return (Float(row[x * 4 + 0]), Float(row[x * 4 + 1]), Float(row[x * 4 + 2]))
    }

    static func readCGImagePixel(_ image: CGImage, x: Int = 0, y: Int = 0) -> (Int, Int, Int)? {
        let cs = CGColorSpaceCreateDeviceRGB()
        var px = [UInt8](repeating: 0, count: 4)
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(
            data: &px,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: cs,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        ctx.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
        return (Int(px[0]), Int(px[1]), Int(px[2]))
    }

    // MARK: - HDR / Color Reference Math

    static func linearEDRToPQ(_ edr: Double) -> Double {
        let m1 = 2610.0 / 16384.0
        let m2 = (2523.0 / 4096.0) * 128.0
        let c1 = 3424.0 / 4096.0
        let c2 = (2413.0 / 4096.0) * 32.0
        let c3 = (2392.0 / 4096.0) * 32.0
        let y = max(edr * (203.0 / 10000.0), 0.0)
        let ym1 = pow(y, m1)
        return pow((c1 + c2 * ym1) / (1.0 + c3 * ym1), m2)
    }

    static func pqToLinearEDR(_ pq: Float) -> Float {
        let m1 = 2610.0 / 16384.0
        let m2 = (2523.0 / 4096.0) * 128.0
        let c1 = 3424.0 / 4096.0
        let c2 = (2413.0 / 4096.0) * 32.0
        let c3 = (2392.0 / 4096.0) * 32.0
        let v = pow(min(max(Double(pq), 0.0), 1.0), 1.0 / m2)
        let nits01 = pow(max(v - c1, 0.0) / max(c2 - c3 * v, 1e-12), 1.0 / m1)
        return Float(nits01 * (10000.0 / 203.0))
    }

    static func pqToSDRReferred(_ pq: Float) -> Float {
        let edr = Double(pqToLinearEDR(pq))
        return Float(edr <= 0.0031308 ? edr * 12.92 : 1.055 * pow(edr, 1.0 / 2.4) - 0.055)
    }

    static func srgbToPQ(_ srgb: Float) -> Float {
        let s = min(max(Double(srgb), 0.0), 1.0)
        let lin = s <= 0.04045 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
        return Float(linearEDRToPQ(lin))
    }

    static func srgbToLinear(_ c: Double) -> Double {
        c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }

    static func linearToSRGB(_ c: Double) -> Float {
        let clamped = min(max(c, 0.0), 1.0)
        let s = clamped <= 0.0031308 ? clamped * 12.92 : 1.055 * pow(clamped, 1.0 / 2.4) - 0.055
        return Float(s)
    }

    static func pqPixelToLinear(_ px: (Float, Float, Float)) -> (Double, Double, Double) {
        (Double(pqToLinearEDR(px.0)), Double(pqToLinearEDR(px.1)), Double(pqToLinearEDR(px.2)))
    }

    static func rec709LinearToBT2020Linear(_ rgb: (Double, Double, Double)) -> (Double, Double, Double) {
        let (r, g, b) = rgb
        return (
            0.6274039 * r + 0.3292830 * g + 0.0433131 * b,
            0.0690973 * r + 0.9195404 * g + 0.0113623 * b,
            0.0163914 * r + 0.0880133 * g + 0.8955953 * b
        )
    }

    static func bt2020LinearToP3Linear(_ rgb: (Double, Double, Double)) -> (Double, Double, Double) {
        let (r, g, b) = rgb
        return (
            1.3435783 * r - 0.2821797 * g - 0.0613986 * b,
            -0.0652975 * r + 1.0757879 * g - 0.0104905 * b,
            0.0028218 * r - 0.0195985 * g + 1.0167767 * b
        )
    }

    static func bt2020LinearToRec709Linear(_ rgb: (Double, Double, Double)) -> (Double, Double, Double) {
        let (r, g, b) = rgb
        return (
            1.6604910 * r - 0.5876411 * g - 0.0728499 * b,
            -0.1245505 * r + 1.1328999 * g - 0.0083494 * b,
            -0.0181508 * r - 0.1005789 * g + 1.1187297 * b
        )
    }
}

import AppKit
import CoreImage
import CoreMedia
import CoreVideo
import ImageIO
import Metal
import os
import PrismShaderTypes
import Testing
@testable import Prism

extension PrismTests {

    @Test("HDR tone-map shoulder is strictly monotonic and continuous across display headroom")
    func hdrToneMapKneeIsMonotonicAndContinuous() throws {
        let renderer = try #require(MetalRenderer())
        renderer.apply(DisplaySettings(colorSpaceMode: .hdr10PQ), edrHeadroom: 1.0)

        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        var srcBuf: CVPixelBuffer?
        var dstBuf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_64RGBAHalf, attrs as CFDictionary, &srcBuf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &dstBuf) == kCVReturnSuccess)
        let src = try #require(srcBuf)
        let dst = try #require(dstBuf)

        // Sweep PQ code values in tight 0.01 steps across the 0.8*headroom knee (PQ ~0.558) and
        // 1.0*headroom (203 nits, PQ ~0.581), then up to 1000 nits (PQ ~0.752).
        // A discontinuous knee drops sharply just above 0.581; a C1 shoulder stays strictly monotonic.
        let pqCodes: [Float] = [0.54, 0.55, 0.56, 0.57, 0.58, 0.59, 0.60, 0.65, 0.75]
        var outputs: [UInt8] = []
        for code in pqCodes {
            CVPixelBufferLockBaseAddress(src, [])
            let base = try #require(CVPixelBufferGetBaseAddress(src))
            let stride = CVPixelBufferGetBytesPerRow(src)
            let hVal = Float16(code)
            for y in 0..<16 {
                let row = base.advanced(by: y * stride).assumingMemoryBound(to: Float16.self)
                for x in 0..<16 {
                    row[x * 4 + 0] = hVal
                    row[x * 4 + 1] = hVal
                    row[x * 4 + 2] = hVal
                    row[x * 4 + 3] = Float16(1.0)
                }
            }
            CVPixelBufferUnlockBaseAddress(src, [])

            #expect(renderer.renderOffscreenPixelBuffer(source: src, destination: dst))
            CVPixelBufferLockBaseAddress(dst, .readOnly)
            let dstBase = try #require(CVPixelBufferGetBaseAddress(dst))
            let px = dstBase.advanced(by: 8 * CVPixelBufferGetBytesPerRow(dst)).assumingMemoryBound(to: UInt8.self)
            outputs.append(px[8 * 4 + 1]) // green channel
            CVPixelBufferUnlockBaseAddress(dst, .readOnly)
        }

        for idx in 1..<outputs.count {
            #expect(
                outputs[idx] >= outputs[idx - 1],
                "tone-map regression at step \(idx): \(outputs[idx - 1]) -> \(outputs[idx]) (all=\(outputs))"
            )
            // Tight 0.01 steps across the knee (indices 1...6) must stay smooth (<= 16 levels).
            if idx <= 6 {
                #expect(
                    Int(outputs[idx]) - Int(outputs[idx - 1]) <= 16,
                    "tone-map jump too steep at step \(idx): \(outputs[idx - 1]) -> \(outputs[idx])"
                )
            }
        }
        #expect(outputs.last! >= 240, "high PQ luminance should approach display white, got \(outputs.last!)")
    }

    @Test("HLG nominal diffuse white (0.75) maps to 203-nit EDR white matching PQ and stays bright on SDR")
    func hlgNominalWhiteMatchesPQReferenceWhite() throws {
        let renderer = try #require(MetalRenderer())
        renderer.apply(DisplaySettings(colorSpaceMode: .hlg), edrHeadroom: 1.0)

        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        var srcBuf: CVPixelBuffer?
        var pqDstBuf: CVPixelBuffer?
        var sdrDstBuf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_64RGBAHalf, attrs as CFDictionary, &srcBuf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_64RGBAHalf, attrs as CFDictionary, &pqDstBuf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &sdrDstBuf) == kCVReturnSuccess)
        let src = try #require(srcBuf)
        let pqDst = try #require(pqDstBuf)
        let sdrDst = try #require(sdrDstBuf)

        func fillHalf(_ pb: CVPixelBuffer, value: Float) throws {
            CVPixelBufferLockBaseAddress(pb, [])
            defer { CVPixelBufferUnlockBaseAddress(pb, []) }
            let base = try #require(CVPixelBufferGetBaseAddress(pb))
            let stride = CVPixelBufferGetBytesPerRow(pb)
            let hVal = Float16(value)
            for y in 0..<16 {
                let row = base.advanced(by: y * stride).assumingMemoryBound(to: Float16.self)
                for x in 0..<16 {
                    row[x * 4 + 0] = hVal
                    row[x * 4 + 1] = hVal
                    row[x * 4 + 2] = hVal
                    row[x * 4 + 3] = Float16(1.0)
                }
            }
        }

        // 1. HLG E' = 0.75 (BT.2408 reference diffuse white = 203 nits) -> PQ code ~0.5806 in HDR10 recording
        try fillHalf(src, value: 0.75)
        #expect(renderer.renderOffscreenPixelBuffer(source: src, destination: pqDst))
        CVPixelBufferLockBaseAddress(pqDst, .readOnly)
        let pqRow = try #require(CVPixelBufferGetBaseAddress(pqDst))
            .advanced(by: 8 * CVPixelBufferGetBytesPerRow(pqDst))
            .assumingMemoryBound(to: Float16.self)
        let pqWhite = Float(pqRow[8 * 4 + 1])
        CVPixelBufferUnlockBaseAddress(pqDst, .readOnly)
        #expect(abs(pqWhite - 0.5806) < 0.015, "HLG 0.75 should map to ~203 nits (PQ 0.5806), got \(pqWhite)")

        // On an SDR display (headroom = 1.0), HLG 0.75 should map brightly near SDR white (not ~5x dim).
        #expect(renderer.renderOffscreenPixelBuffer(source: src, destination: sdrDst))
        CVPixelBufferLockBaseAddress(sdrDst, .readOnly)
        let sdrPx = try #require(CVPixelBufferGetBaseAddress(sdrDst))
            .advanced(by: 8 * CVPixelBufferGetBytesPerRow(sdrDst))
            .assumingMemoryBound(to: UInt8.self)[8 * 4 + 1]
        CVPixelBufferUnlockBaseAddress(sdrDst, .readOnly)
        #expect(sdrPx >= 230, "HLG 0.75 on SDR should be bright (>=230/255), got \(sdrPx)")

        // 2. HLG E' = 1.0 (1000-nit reference peak) -> PQ code ~0.7518 in HDR10 recording
        try fillHalf(src, value: 1.0)
        #expect(renderer.renderOffscreenPixelBuffer(source: src, destination: pqDst))
        CVPixelBufferLockBaseAddress(pqDst, .readOnly)
        let pqPeakRow = try #require(CVPixelBufferGetBaseAddress(pqDst))
            .advanced(by: 8 * CVPixelBufferGetBytesPerRow(pqDst))
            .assumingMemoryBound(to: Float16.self)
        let pqPeak = Float(pqPeakRow[8 * 4 + 1])
        CVPixelBufferUnlockBaseAddress(pqDst, .readOnly)
        #expect(abs(pqPeak - 0.7518) < 0.015, "HLG 1.0 should map to ~1000 nits (PQ 0.7518), got \(pqPeak)")
    }

    @Test("10-bit video-range YCbCr (x420) decodes exact 64..940 black, mid-gray, and white levels")
    func tenBitVideoRangeYCbCrDecodesSpecExactLevels() throws {
        let renderer = try #require(MetalRenderer())
        renderer.apply(DisplaySettings(colorSpaceMode: .rec709), edrHeadroom: 1.0)

        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        var x420Buf: CVPixelBuffer?
        var dstBuf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(
            kCFAllocatorDefault, 32, 32,
            kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            attrs as CFDictionary, &x420Buf
        ) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(
            kCFAllocatorDefault, 32, 32,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary, &dstBuf
        ) == kCVReturnSuccess)
        let src = try #require(x420Buf)
        let dst = try #require(dstBuf)

        func render10BitY(_ code10: UInt16) throws -> UInt8 {
            CVPixelBufferLockBaseAddress(src, [])
            let yBase = try #require(CVPixelBufferGetBaseAddressOfPlane(src, 0))
            let yStride = CVPixelBufferGetBytesPerRowOfPlane(src, 0)
            let yWord: UInt16 = code10 << 6
            for row in 0..<32 {
                let ptr = yBase.advanced(by: row * yStride).assumingMemoryBound(to: UInt16.self)
                for col in 0..<32 { ptr[col] = yWord }
            }
            let uvBase = try #require(CVPixelBufferGetBaseAddressOfPlane(src, 1))
            let uvStride = CVPixelBufferGetBytesPerRowOfPlane(src, 1)
            let chromaZero: UInt16 = 512 << 6
            for row in 0..<16 {
                let ptr = uvBase.advanced(by: row * uvStride).assumingMemoryBound(to: UInt16.self)
                for col in 0..<32 { ptr[col] = chromaZero }
            }
            CVPixelBufferUnlockBaseAddress(src, [])

            #expect(renderer.renderOffscreenPixelBuffer(source: src, destination: dst))
            CVPixelBufferLockBaseAddress(dst, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(dst, .readOnly) }
            let dstBase = try #require(CVPixelBufferGetBaseAddress(dst))
            return dstBase.advanced(by: 16 * CVPixelBufferGetBytesPerRow(dst))
                .assumingMemoryBound(to: UInt8.self)[16 * 4 + 1]
        }

        // Exact 10-bit BT.709 video-range codes: 64 = black (0), 502 = mid-gray (~128), 940 = white (255)
        let black = try render10BitY(64)
        let midGray = try render10BitY(502)
        let white = try render10BitY(940)
        #expect(black <= 1, "10-bit video black (64<<6) should decode to 0, got \(black)")
        #expect(abs(Int(midGray) - 128) <= 1, "10-bit video mid-gray (502<<6) should decode to 128, got \(midGray)")
        #expect(white >= 254, "10-bit video white (940<<6) should decode to 255, got \(white)")
    }

    @Test("SDR recording/snapshot targets tone-map HDR inputs to 1.0 even on high-headroom XDR displays")
    func sdrTargetToneMapsHDRAtUnitHeadroomEvenOnXDRDisplay() throws {
        let renderer = try #require(MetalRenderer())
        // Simulate an XDR MacBook Pro display with 8x EDR headroom.
        renderer.apply(DisplaySettings(colorSpaceMode: .hdr10PQ), edrHeadroom: 8.0)

        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        var srcBuf: CVPixelBuffer?
        var dstBuf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_64RGBAHalf, attrs as CFDictionary, &srcBuf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &dstBuf) == kCVReturnSuccess)
        let src = try #require(srcBuf)
        let dst = try #require(dstBuf)

        func renderPQ(_ code: Float) throws -> UInt8 {
            CVPixelBufferLockBaseAddress(src, [])
            let base = try #require(CVPixelBufferGetBaseAddress(src))
            let stride = CVPixelBufferGetBytesPerRow(src)
            let hVal = Float16(code)
            for y in 0..<16 {
                let row = base.advanced(by: y * stride).assumingMemoryBound(to: Float16.self)
                for x in 0..<16 {
                    row[x * 4 + 0] = hVal
                    row[x * 4 + 1] = hVal
                    row[x * 4 + 2] = hVal
                    row[x * 4 + 3] = Float16(1.0)
                }
            }
            CVPixelBufferUnlockBaseAddress(src, [])
            #expect(renderer.renderOffscreenPixelBuffer(source: src, destination: dst))
            CVPixelBufferLockBaseAddress(dst, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(dst, .readOnly) }
            let dstBase = try #require(CVPixelBufferGetBaseAddress(dst))
            return dstBase.advanced(by: 8 * CVPixelBufferGetBytesPerRow(dst))
                .assumingMemoryBound(to: UInt8.self)[8 * 4 + 1]
        }

        // 250 nits (PQ ~0.60) vs 1000 nits (PQ ~0.752): with unit headroom tone-mapping, 250 nits
        // stays distinguishable below 1000 nits instead of both hard-clipping to 255.
        let pq250 = try renderPQ(0.60)
        let pq1000 = try renderPQ(0.752)
        #expect(pq250 < 252, "250-nit HDR should roll off smoothly below hard clip on SDR target, got \(pq250)")
        #expect(pq1000 > pq250, "1000-nit HDR (\(pq1000)) should preserve highlight separation over 250-nit (\(pq250)) on SDR target")
    }

    @Test("HDR screenshots preserve 16-bit/10-bit PQ dynamic range across PNG, HEIC, AVIF, and JPEG")
    func hdrSnapshotPreservesPQDynamicRangeAcrossPNGHEICAndJPEG() throws {
        let renderer = try #require(MetalRenderer())
        // Simulate an SDR display (edrHeadroom == 1.0) while capturing HDR10 PQ:
        // saved stills must still preserve unclipped HDR highlights (1000 nits).
        renderer.apply(DisplaySettings(colorSpaceMode: .hdr10PQ), edrHeadroom: 1.0)

        let width = 32
        let height = 16
        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        var srcBuf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(
            kCFAllocatorDefault, width, height,
            kCVPixelFormatType_64RGBAHalf,
            attrs as CFDictionary, &srcBuf
        ) == kCVReturnSuccess)
        let src = try #require(srcBuf)

        // Left half = 203 nits (PQ 0.58069 -> 1.0 EDR), right half = 1000 nits (PQ 0.75183 -> ~4.93 EDR).
        CVPixelBufferLockBaseAddress(src, [])
        let base = try #require(CVPixelBufferGetBaseAddress(src))
        let stride = CVPixelBufferGetBytesPerRow(src)
        for y in 0..<height {
            let row = base.advanced(by: y * stride).assumingMemoryBound(to: Float16.self)
            for x in 0..<width {
                let code = Float16(x < width / 2 ? 0.58069 : 0.75183)
                row[x * 4 + 0] = code
                row[x * 4 + 1] = code
                row[x * 4 + 2] = code
                row[x * 4 + 3] = Float16(1.0)
            }
        }
        CVPixelBufferUnlockBaseAddress(src, [])

        let cgImage = try #require(renderer.renderSnapshotCGImage(pixelBuffer: src))
        #expect(cgImage.bitsPerComponent == 16)
        #expect(CaptureEngine.isHDRImage(cgImage) == true)
        let cgCS = try #require(cgImage.colorSpace)
        #expect(CGColorSpaceUsesITUR_2100TF(cgCS) == true)

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-hdr-shots-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let ciCtx = CIContext(options: [.cacheIntermediates: false])
        let extLinP3 = try #require(CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3))

        func decodeExpandedEDR(at url: URL) throws -> (left: Float, right: Float) {
            let ci = try #require(CIImage(contentsOf: url, options: [.expandToHDR: true]))
            var pixels = [Float](repeating: 0, count: width * height * 4)
            ciCtx.render(
                ci,
                toBitmap: &pixels,
                rowBytes: width * 4 * MemoryLayout<Float>.size,
                bounds: CGRect(x: 0, y: 0, width: width, height: height),
                format: .RGBAf,
                colorSpace: extLinP3
            )
            let left = pixels[(height / 2 * width + 4) * 4 + 1]
            let right = pixels[(height / 2 * width + width - 4) * 4 + 1]
            return (left, right)
        }

        // 1. PNG -> 16-bit ITU-R BT.2100 PQ
        let pngURL = tmpDir.appendingPathComponent("hdr.png")
        #expect(CaptureEngine.writeScreenshot(cgImage: cgImage, format: .png, to: pngURL) == true)
        let pngSource = try #require(CGImageSourceCreateWithURL(pngURL as CFURL, nil))
        let pngProps = try #require(CGImageSourceCopyPropertiesAtIndex(pngSource, 0, nil) as? [CFString: Any])
        #expect((pngProps[kCGImagePropertyDepth] as? Int) == 16)
        let pngImg = try #require(CGImageSourceCreateImageAtIndex(pngSource, 0, nil))
        #expect(CaptureEngine.isHDRImage(pngImg) == true)
        let pngLin = try decodeExpandedEDR(at: pngURL)
        #expect(abs(pngLin.left - 1.0) < 0.08, "HDR PNG 203-nit white should decode near 1.0 EDR, got \(pngLin.left)")
        #expect(abs(pngLin.right - (1000.0 / 203.0)) < 0.25, "HDR PNG 1000-nit highlight should decode near 4.93 EDR, got \(pngLin.right)")

        // 2. HEIC -> 10-bit ITU-R BT.2100 PQ
        let heicURL = tmpDir.appendingPathComponent("hdr.heic")
        #expect(CaptureEngine.writeScreenshot(cgImage: cgImage, format: .heic, to: heicURL) == true)
        let heicSource = try #require(CGImageSourceCreateWithURL(heicURL as CFURL, nil))
        let heicProps = try #require(CGImageSourceCopyPropertiesAtIndex(heicSource, 0, nil) as? [CFString: Any])
        #expect(((heicProps[kCGImagePropertyDepth] as? Int) ?? 0) >= 10)
        let heicImg = try #require(CGImageSourceCreateImageAtIndex(heicSource, 0, nil))
        #expect(CaptureEngine.isHDRImage(heicImg) == true)
        let heicLin = try decodeExpandedEDR(at: heicURL)
        #expect(abs(heicLin.left - 1.0) < 0.12, "HDR HEIC 203-nit white should decode near 1.0 EDR, got \(heicLin.left)")
        #expect(heicLin.right > 4.0, "HDR HEIC 1000-nit highlight should stay above 4.0 EDR, got \(heicLin.right)")

        // 3. JPEG -> ISO 21496-1 HDR gain map on macOS 15+ (or PQ fallback on macOS 14)
        let jpgURL = tmpDir.appendingPathComponent("hdr.jpg")
        #expect(CaptureEngine.writeScreenshot(cgImage: cgImage, format: .jpeg, to: jpgURL) == true)
        let jpgSource = try #require(CGImageSourceCreateWithURL(jpgURL as CFURL, nil))
        if #available(macOS 15.0, *) {
            let hasISOGainMap = CGImageSourceCopyAuxiliaryDataInfoAtIndex(
                jpgSource, 0, kCGImageAuxiliaryDataTypeISOGainMap
            ) != nil
            #expect(hasISOGainMap == true, "macOS 15+ HDR JPEG should include an ISO 21496-1 HDR gain map")
        }
        let jpgLin = try decodeExpandedEDR(at: jpgURL)
        #expect(jpgLin.right > 3.5, "HDR JPEG 1000-nit highlight should expand well above SDR white (>3.5 EDR), got \(jpgLin.right)")

        // 4. AVIF -> 10-bit ITU-R BT.2100 PQ
        let avifURL = tmpDir.appendingPathComponent("hdr.avif")
        #expect(CaptureEngine.writeScreenshot(cgImage: cgImage, format: .avif, to: avifURL) == true)
        let avifSource = try #require(CGImageSourceCreateWithURL(avifURL as CFURL, nil))
        let avifProps = try #require(CGImageSourceCopyPropertiesAtIndex(avifSource, 0, nil) as? [CFString: Any])
        #expect(((avifProps[kCGImagePropertyDepth] as? Int) ?? 0) >= 10)
        let avifImg = try #require(CGImageSourceCreateImageAtIndex(avifSource, 0, nil))
        #expect(CaptureEngine.isHDRImage(avifImg) == true)
        let avifLin = try decodeExpandedEDR(at: avifURL)
        #expect(abs(avifLin.left - 1.0) < 0.12, "HDR AVIF 203-nit white should decode near 1.0 EDR, got \(avifLin.left)")
        #expect(avifLin.right > 4.0, "HDR AVIF 1000-nit highlight should stay above 4.0 EDR, got \(avifLin.right)")
    }

    @Test("SDR screenshots remain standard 8-bit SDR across PNG, HEIC, AVIF, and JPEG")
    func sdrSnapshotRemainsEightBitSDR() throws {
        let renderer = try #require(MetalRenderer())
        renderer.apply(DisplaySettings(colorSpaceMode: .rec709), edrHeadroom: 1.0)

        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        var srcBuf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(
            kCFAllocatorDefault, 16, 16,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary, &srcBuf
        ) == kCVReturnSuccess)
        let src = try #require(srcBuf)
        CVPixelBufferLockBaseAddress(src, [])
        let base = try #require(CVPixelBufferGetBaseAddress(src))
        memset(base, 180, CVPixelBufferGetBytesPerRow(src) * 16)
        CVPixelBufferUnlockBaseAddress(src, [])

        let cgImage = try #require(renderer.renderSnapshotCGImage(pixelBuffer: src))
        #expect(cgImage.bitsPerComponent == 8)
        #expect(CaptureEngine.isHDRImage(cgImage) == false)

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-sdr-shots-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        for format in ScreenshotFormat.allCases {
            let url = tmpDir.appendingPathComponent("sdr.\(format.fileExtension)")
            #expect(CaptureEngine.writeScreenshot(cgImage: cgImage, format: format, to: url) == true)
            let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
            let img = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            #expect(CaptureEngine.isHDRImage(img) == false)
        }
    }

    @Test("Processed HDR10 PQ preserves pure BT.2020 green without P3 gamut clipping")
    func processedHDR10PreservesBT2020Gamut() throws {
        let renderer = try #require(MetalRenderer())
        renderer.apply(DisplaySettings(colorSpaceMode: .hdr10PQ), edrHeadroom: 1.0)

        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true
        ]
        var srcBuf: CVPixelBuffer?
        var dstBuf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_64RGBAHalf, attrs as CFDictionary, &srcBuf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_64RGBAHalf, attrs as CFDictionary, &dstBuf) == kCVReturnSuccess)
        let src = try #require(srcBuf)
        let dst = try #require(dstBuf)

        CVPixelBufferLockBaseAddress(src, [])
        let sBase = try #require(CVPixelBufferGetBaseAddress(src))
        let sStride = CVPixelBufferGetBytesPerRow(src)
        for y in 0..<16 {
            let row = sBase.advanced(by: y * sStride).assumingMemoryBound(to: Float16.self)
            for x in 0..<16 {
                row[x * 4 + 0] = Float16(0.0)
                row[x * 4 + 1] = Float16(0.5806) // ~203-nit pure BT.2020 green (outside Display P3)
                row[x * 4 + 2] = Float16(0.0)
                row[x * 4 + 3] = Float16(1.0)
            }
        }
        CVPixelBufferUnlockBaseAddress(src, [])

        #expect(renderer.renderOffscreenPixelBuffer(source: src, destination: dst))

        CVPixelBufferLockBaseAddress(dst, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(dst, .readOnly) }
        let row = try #require(CVPixelBufferGetBaseAddress(dst))
            .advanced(by: 8 * CVPixelBufferGetBytesPerRow(dst))
            .assumingMemoryBound(to: Float16.self)
        let outR = Float(row[8 * 4 + 0])
        let outG = Float(row[8 * 4 + 1])
        let outB = Float(row[8 * 4 + 2])
        #expect(abs(outG - 0.5806) < 0.015, "Expected BT.2020 green ~0.5806, got \(outG)")
        #expect(outR < 0.01, "Expected pure BT.2020 green R < 0.01 (no P3 clip leak), got \(outR)")
        #expect(outB < 0.01, "Expected pure BT.2020 green B < 0.01 (no P3 clip leak), got \(outB)")
    }

    @Test("8-bit full-range 420f neutral grey (128,128,128) decodes with zero pink tint")
    func fullRange420fNeutralGreyHasNoTint() throws {
        let renderer = try #require(MetalRenderer())
        var display = DisplaySettings()
        display.colorRangeOverride = .full
        display.colorSpaceMode = .rec709
        renderer.apply(display, edrHeadroom: 1.0)

        let attrs: [CFString: Any] = [
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        var srcBuf: CVPixelBuffer?
        var dstBuf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, attrs as CFDictionary, &srcBuf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &dstBuf) == kCVReturnSuccess)
        let src = try #require(srcBuf)
        let dst = try #require(dstBuf)

        CVPixelBufferLockBaseAddress(src, [])
        let yBase = try #require(CVPixelBufferGetBaseAddressOfPlane(src, 0)).assumingMemoryBound(to: UInt8.self)
        memset(yBase, 128, CVPixelBufferGetBytesPerRowOfPlane(src, 0) * 16)
        let uvBase = try #require(CVPixelBufferGetBaseAddressOfPlane(src, 1)).assumingMemoryBound(to: UInt8.self)
        memset(uvBase, 128, CVPixelBufferGetBytesPerRowOfPlane(src, 1) * 8)
        CVPixelBufferUnlockBaseAddress(src, [])

        #expect(renderer.renderOffscreenPixelBuffer(source: src, destination: dst))

        CVPixelBufferLockBaseAddress(dst, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(dst, .readOnly) }
        let row = try #require(CVPixelBufferGetBaseAddress(dst))
            .advanced(by: 8 * CVPixelBufferGetBytesPerRow(dst))
            .assumingMemoryBound(to: UInt8.self)
        let b = Float(row[8 * 4 + 0])
        let g = Float(row[8 * 4 + 1])
        let r = Float(row[8 * 4 + 2])
        #expect(abs(r - g) <= 0.5 && abs(g - b) <= 0.5, "Expected neutral grey R=G=B, got (\(r), \(g), \(b))")
        #expect(abs(r - 128.0) <= 0.5, "Expected ~128, got \(r)")
    }

    @Test("ForceSDR snapshot tone-maps HDR10 PQ 203-nit grey to 8-bit SDR sRGB/P3")
    func forceSDRSnapshotToneMapsHDRAndClipboardWritesAutomaticTypes() throws {
        let renderer = try #require(MetalRenderer(useDefaultArchive: false))
        var display = DisplaySettings()
        display.colorSpaceMode = .hdr10PQ
        renderer.apply(display, edrHeadroom: 2.0)

        let attrs: [CFString: Any] = [
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        var srcBuf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_64RGBAHalf, attrs as CFDictionary, &srcBuf) == kCVReturnSuccess)
        let src = try #require(srcBuf)
        CVBufferSetAttachment(src, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
        CVBufferSetAttachment(src, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
        CVBufferSetAttachment(src, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)

        // 203-nit diffuse white in PQ code value (~0.5806)
        CVPixelBufferLockBaseAddress(src, [])
        let sBase = try #require(CVPixelBufferGetBaseAddress(src))
        let sStride = CVPixelBufferGetBytesPerRow(src)
        for y in 0..<16 {
            let row = sBase.advanced(by: y * sStride).assumingMemoryBound(to: Float16.self)
            for x in 0..<16 {
                row[x * 4 + 0] = Float16(0.5806)
                row[x * 4 + 1] = Float16(0.5806)
                row[x * 4 + 2] = Float16(0.5806)
                row[x * 4 + 3] = Float16(1.0)
            }
        }
        CVPixelBufferUnlockBaseAddress(src, [])

        let sdrImage = try #require(renderer.renderSnapshotCGImage(pixelBuffer: src, forceSDR: true))
        let hdrImage = try #require(renderer.renderSnapshotCGImage(pixelBuffer: src, forceSDR: false))

        #expect(sdrImage.bitsPerComponent == 8)
        #expect(hdrImage.bitsPerComponent == 16)
        let sdrCSName = sdrImage.colorSpace?.name
        #expect(sdrCSName == CGColorSpace.sRGB || sdrCSName == CGColorSpace.displayP3)

        // Sample the tone-mapped SDR pixel: 203-nit PQ white must land well above washed-out ~148 PQ code value.
        let sdrBytes = try #require(sdrImage.dataProvider?.data)
        let ptr = CFDataGetBytePtr(sdrBytes)!
        let rVal = ptr[0]
        #expect(rVal >= 170, "Expected 203-nit PQ white tone-mapped to bright SDR (>=170), got \(rVal)")

        // Clipboard writes SDR-only for SDR captures, and SDR + custom HDR PNG type for HDR captures.
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        #expect(CaptureEngine.writeClipboardImages(sdrImage: sdrImage, hdrImage: nil, to: pb))
        #expect(pb.data(forType: .png) != nil)
        #expect(pb.data(forType: CaptureEngine.hdrPNGPasteboardType) == nil)

        #expect(CaptureEngine.writeClipboardImages(sdrImage: sdrImage, hdrImage: hdrImage, to: pb))
        #expect(pb.data(forType: .png) != nil)
        #expect(pb.data(forType: CaptureEngine.hdrPNGPasteboardType) != nil)
    }

    @Test("HDR Picture identity preserves full 0-4000 nit PQ ramp unclipped")
    func hdrPictureIdentityPreservesFullPQRamp() throws {
        let renderer = try #require(MetalRenderer(useDefaultArchive: false))
        let pqSteps: [Float] = [0.10, 0.35, 0.58069, 0.75183, 0.90257] // up to 4000 nits
        let src = try TestMediaFactories.makeHalfBuffer(width: 40, height: 8) { x in
            let v = pqSteps[min(x / 8, pqSteps.count - 1)]
            return (v, v, v)
        }
        let dstOff = try TestMediaFactories.makeHalfBuffer(width: 40, height: 8) { _ in (0, 0, 0) }
        let dstOn = try TestMediaFactories.makeHalfBuffer(width: 40, height: 8) { _ in (0, 0, 0) }

        var d = DisplaySettings()
        d.scalingFilter = .pixel
        d.colorSpaceMode = .hdr10PQ
        renderer.apply(d, edrHeadroom: 1.0)
        #expect(renderer.renderOffscreenPixelBuffer(source: src, destination: dstOff))

        d.effects.pictureEnabled = true
        d.effects.resetPicture()
        renderer.apply(d, edrHeadroom: 1.0)
        #expect(renderer.renderOffscreenPixelBuffer(source: src, destination: dstOn))

        for i in 0..<pqSteps.count {
            let x = i * 8 + 4
            let a = TestMediaFactories.readHalfPixel(dstOff, x: x, y: 4)
            let b = TestMediaFactories.readHalfPixel(dstOn, x: x, y: 4)
            #expect(abs(a.0 - b.0) <= 0.002, "step \(i): off=\(a.0) on=\(b.0)")
            #expect(abs(a.1 - b.1) <= 0.002)
            #expect(abs(a.2 - b.2) <= 0.002)
        }
    }

    @Test("SDR and HDR Picture adjustments match within 1/255 below diffuse white and keep highlights > 203 nits")
    func hdrAndSDRPictureAdjustmentsMatchWithinOneLevel() throws {
        let renderer = try #require(MetalRenderer(useDefaultArchive: false))
        let sdrLevels: [Float] = [0.10, 0.25, 0.45, 0.65]
        let pqLevels: [Float] = sdrLevels.map(TestMediaFactories.srgbToPQ) + [0.75183] // 5th band = 1000 nits

        var sdrEffects = EffectSettings()
        sdrEffects.pictureEnabled = true
        sdrEffects.pictureBrightness = 0.08
        sdrEffects.pictureContrast = 1.15
        sdrEffects.pictureGamma = 1.2
        sdrEffects.pictureSaturation = 1.25

        // SDR render
        var sdrPB: CVPixelBuffer?
        let stS = CVPixelBufferCreate(kCFAllocatorDefault, 40, 8, kCVPixelFormatType_32BGRA, [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &sdrPB)
        let sdrSrc = try #require(stS == kCVReturnSuccess ? sdrPB : nil)
        var sdrDstPB: CVPixelBuffer?
        let stSD = CVPixelBufferCreate(kCFAllocatorDefault, 40, 8, kCVPixelFormatType_32BGRA, [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &sdrDstPB)
        let sdrDst = try #require(stSD == kCVReturnSuccess ? sdrDstPB : nil)
        CVPixelBufferLockBaseAddress(sdrSrc, [])
        for y in 0..<8 {
            let row = CVPixelBufferGetBaseAddress(sdrSrc)!.advanced(by: y * CVPixelBufferGetBytesPerRow(sdrSrc)).assumingMemoryBound(to: UInt8.self)
            for x in 0..<40 {
                let s = sdrLevels[min(x / 8, sdrLevels.count - 1)]
                let v = UInt8((s * 255.0).rounded())
                row[x * 4 + 0] = v; row[x * 4 + 1] = v; row[x * 4 + 2] = v; row[x * 4 + 3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(sdrSrc, [])

        var dSDR = DisplaySettings()
        dSDR.scalingFilter = .pixel
        dSDR.colorSpaceMode = .rec709
        dSDR.effects = sdrEffects
        renderer.apply(dSDR, edrHeadroom: 1.0)
        #expect(renderer.renderOffscreenPixelBuffer(source: sdrSrc, destination: sdrDst))

        // HDR render
        let hdrSrc = try TestMediaFactories.makeHalfBuffer(width: 40, height: 8) { x in
            let v = pqLevels[min(x / 8, pqLevels.count - 1)]
            return (v, v, v)
        }
        let hdrDst = try TestMediaFactories.makeHalfBuffer(width: 40, height: 8) { _ in (0, 0, 0) }
        var dHDR = DisplaySettings()
        dHDR.scalingFilter = .pixel
        dHDR.colorSpaceMode = .hdr10PQ
        dHDR.effects = sdrEffects
        renderer.apply(dHDR, edrHeadroom: 1.0)
        #expect(renderer.renderOffscreenPixelBuffer(source: hdrSrc, destination: hdrDst))

        CVPixelBufferLockBaseAddress(sdrDst, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(sdrDst, .readOnly) }
        let sdrRow = CVPixelBufferGetBaseAddress(sdrDst)!.advanced(by: 4 * CVPixelBufferGetBytesPerRow(sdrDst)).assumingMemoryBound(to: UInt8.self)
        for i in 0..<sdrLevels.count {
            let x = i * 8 + 4
            let sdrVal = Float(sdrRow[x * 4 + 2]) / 255.0
            let hdrVal = TestMediaFactories.pqToSDRReferred(TestMediaFactories.readHalfPixel(hdrDst, x: x, y: 4).0)
            #expect(abs(hdrVal - sdrVal) <= (1.0 / 255.0 + 0.001), "band \(i): hdr=\(hdrVal) sdr=\(sdrVal)")
        }

        // 1000-nit highlight remains well above diffuse white (0.5807 PQ)
        let hi = TestMediaFactories.readHalfPixel(hdrDst, x: 4 * 8 + 4, y: 4).0
        #expect(hi > 0.65, "Expected 1000-nit highlight > 0.65 PQ, got \(hi)")
    }

    @Test("HDR .cube LUT preserves highlights above 203 nits")
    func hdrCubeLUTPreservesHighlightsAbove203Nits() throws {
        let renderer = try #require(MetalRenderer(useDefaultArchive: false))
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("prism-hdr-lut-\(UUID().uuidString).cube")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let warmLUT = """
        LUT_3D_SIZE 2
        0.0 0.0 0.0
        1.0 0.0 0.0
        0.0 0.85 0.0
        1.0 0.85 0.0
        0.0 0.0 0.70
        1.0 0.0 0.70
        0.0 0.85 0.70
        1.0 0.85 0.70
        """
        try warmLUT.write(to: tmp, atomically: true, encoding: .utf8)
        try renderer.loadCubeLUT(url: tmp)

        let src = try TestMediaFactories.makeHalfBuffer(width: 16, height: 8) { x in
            x < 8 ? (0.58069, 0.58069, 0.58069) : (0.75183, 0.75183, 0.75183)
        }
        let dst = try TestMediaFactories.makeHalfBuffer(width: 16, height: 8) { _ in (0, 0, 0) }
        var d = DisplaySettings()
        d.scalingFilter = .pixel
        d.colorSpaceMode = .hdr10PQ
        d.effects.customCubeEnabled = true
        d.effects.customCubeIntensity = 1.0
        renderer.apply(d, edrHeadroom: 1.0)
        #expect(renderer.renderOffscreenPixelBuffer(source: src, destination: dst))

        let hi = TestMediaFactories.readHalfPixel(dst, x: 12, y: 4)
        #expect(hi.0 > 0.72, "Expected 1000-nit R > 0.72 PQ, got \(hi.0)")
        #expect(hi.0 > hi.1 && hi.1 > hi.2, "Expected warm tint R > G > B, got \(hi)")
    }

    @Test("Help chapter 4 warm-tint custom shader matches within 1% between HDR preview and PQ recording")
    func helpChapter4WarmTintMatchesBetweenHDRPreviewAndPQRecording() throws {
        let renderer = try #require(MetalRenderer(useDefaultArchive: false))
        let tmpURL = FileManager.default.temporaryDirectory.appendingPathComponent("prism-r1-warm-\(UUID().uuidString).metal")
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        let shaderSrc = """
        #include <metal_stdlib>
        using namespace metal;
        struct VertexOut { float4 position [[position]]; float2 texCoord; };
        struct CustomEffectUniforms { float intensity; float time; float2 resolution; };
        fragment float4 fragmentCustomEffect(VertexOut in [[stage_in]],
                                             texture2d<float> inputTex [[texture(0)]],
                                             constant CustomEffectUniforms &u [[buffer(0)]]) {
            constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::nearest);
            float4 src = inputTex.sample(s, in.texCoord);
            float3 warm = src.rgb * float3(1.06, 1.0, 0.92);
            return float4(mix(src.rgb, warm, u.intensity), src.a);
        }
        """
        try shaderSrc.write(to: tmpURL, atomically: true, encoding: .utf8)
        try renderer.loadCustomMetalShader(url: tmpURL)

        let pq203 = Float(TestMediaFactories.linearEDRToPQ(1.0))
        let pq400 = Float(TestMediaFactories.linearEDRToPQ(400.0 / 203.0))
        let src = try TestMediaFactories.makeHalfBuffer(width: 16, height: 8) { x in
            let v = x < 8 ? pq203 : pq400
            return (v, v, v)
        }
        let pqDst = try TestMediaFactories.makeHalfBuffer(width: 16, height: 8) { _ in (0, 0, 0) }

        var d = DisplaySettings()
        d.scalingFilter = .pixel
        d.colorSpaceMode = .hdr10PQ
        d.effects.customMetalEnabled = true
        d.effects.customMetalIntensity = 1.0
        d.effects.lcdGhostingEnabled = false
        renderer.apply(d, edrHeadroom: 4.0)

        #expect(renderer.renderOffscreenPixelBuffer(source: src, destination: pqDst))

        let texDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 16, height: 8, mipmapped: false)
        texDesc.usage = [.renderTarget, .shaderRead]
        texDesc.storageMode = .shared
        let edrTex = try #require(renderer.device.makeTexture(descriptor: texDesc))
        let config = renderer.captureFrameConfig()
        let cmd = renderer.previewPath.withLock { pathState in
            renderer.encodeFrame(
                source: .init(src),
                target: .init(texture: edrTex),
                scale: SIMD2<Float>(1, 1),
                timeSeconds: 0,
                config: config,
                resolvedColor: (matrix: 2, primaries: 2, transfer: 1, isHDR: true),
                pathState: &pathState,
                isPreviewPath: false,
                options: .init(allowGhosting: false, encodePQForRecording: false)
            )
        }
        let cb = try #require(cmd)
        cb.commit()
        cb.waitUntilCompleted()

        for (x, expectedEDR) in [(4, Float(1.0)), (12, Float(400.0 / 203.0))] {
            let pqPx = TestMediaFactories.readHalfPixel(pqDst, x: x, y: 4)
            // Compare in the preview's primaries (linear Display P3).
            let pqP3 = TestMediaFactories.bt2020LinearToP3Linear(TestMediaFactories.pqPixelToLinear(pqPx))
            let pqLin = (Float(pqP3.0), Float(pqP3.1), Float(pqP3.2))
            var edrPx = [Float16](repeating: 0, count: 4)
            edrTex.getBytes(&edrPx, bytesPerRow: 16 * 8, from: MTLRegionMake2D(x, 4, 1, 1), mipmapLevel: 0)
            let edrLin = (Float(edrPx[0]), Float(edrPx[1]), Float(edrPx[2]))

            #expect(pqLin.0 > pqLin.1 && pqLin.1 > pqLin.2, "Expected warm tint R > G > B in PQ output, got \(pqLin)")
            #expect(edrLin.0 > edrLin.1 && edrLin.1 > edrLin.2, "Expected warm tint R > G > B in EDR preview, got \(edrLin)")
            for (pqVal, edrVal, mult) in [
                (pqLin.0, edrLin.0, Float(1.06)),
                (pqLin.1, edrLin.1, Float(1.00)),
                (pqLin.2, edrLin.2, Float(0.92))
            ] {
                let relDiff = abs(pqVal - edrVal) / max(edrVal, 1e-4)
                #expect(relDiff < 0.01, "PQ vs EDR mismatch (\(pqVal) vs \(edrVal), rel=\(relDiff)) at \(expectedEDR)x203 nits")
                let targetDiff = abs(pqVal - expectedEDR * mult) / (expectedEDR * mult)
                #expect(targetDiff < 0.02, "Warm tint multiplier mismatch (\(pqVal) vs \(expectedEDR * mult))")
            }
        }

        // LCD Ghosting chains cleanly on deferred PQ path
        d.effects.lcdGhostingEnabled = true
        d.effects.ghostingIntensity = 0.5
        renderer.apply(d, edrHeadroom: 4.0)
        #expect(renderer.renderOffscreenPixelBuffer(source: src, destination: pqDst))
        #expect(renderer.renderOffscreenPixelBuffer(source: src, destination: pqDst))
        let ghostPx = TestMediaFactories.readHalfPixel(pqDst, x: 4, y: 4)
        #expect(ghostPx.0.isFinite && ghostPx.1.isFinite && ghostPx.2.isFinite && ghostPx.0 > ghostPx.1 && ghostPx.1 > ghostPx.2)
    }

    @Test("Custom shaders see the same primaries in HDR preview and PQ recording")
    func customShaderPrimariesMatchBetweenHDRPreviewAndPQRecording() throws {
        let renderer = try #require(MetalRenderer(useDefaultArchive: false))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("prism-r10-\(UUID().uuidString).metal")
        defer { try? FileManager.default.removeItem(at: url) }
        // Help chapter 4's first example: intensity 1 = greyscale, intensity 0 = identity.
        let shaderSrc = """
        #include <metal_stdlib>
        using namespace metal;
        struct VertexOut { float4 position [[position]]; float2 texCoord; };
        struct CustomEffectUniforms { float intensity; float time; float2 resolution; };
        fragment float4 fragmentCustomEffect(VertexOut in [[stage_in]],
                                             texture2d<float> inputTex [[texture(0)]],
                                             constant CustomEffectUniforms &u [[buffer(0)]]) {
            constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::nearest);
            float4 src = inputTex.sample(s, in.texCoord);
            float luma = dot(src.rgb, float3(0.2126, 0.7152, 0.0722));
            return float4(mix(src.rgb, float3(luma), u.intensity), 1.0);
        }
        """
        try shaderSrc.write(to: url, atomically: true, encoding: .utf8)
        try renderer.loadCustomMetalShader(url: url)

        // Saturated Rec.709 red, green, blue and orange, then pure BT.2020 green (outside P3).
        let colors2020: [(Double, Double, Double)] = [
            TestMediaFactories.rec709LinearToBT2020Linear((1, 0, 0)),
            TestMediaFactories.rec709LinearToBT2020Linear((0, 1, 0)),
            TestMediaFactories.rec709LinearToBT2020Linear((0, 0, 1)),
            TestMediaFactories.rec709LinearToBT2020Linear((1, 0.3, 0.02)),
            (0, 1, 0)
        ]
        let width = colors2020.count * 4
        let src = try TestMediaFactories.makeHalfBuffer(width: width, height: 4) { x in
            let c = colors2020[x / 4]
            return (Float(TestMediaFactories.linearEDRToPQ(c.0)), Float(TestMediaFactories.linearEDRToPQ(c.1)), Float(TestMediaFactories.linearEDRToPQ(c.2)))
        }
        let pqDst = try TestMediaFactories.makeHalfBuffer(width: width, height: 4) { _ in (0, 0, 0) }
        let texDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: 4, mipmapped: false)
        texDesc.usage = [.renderTarget, .shaderRead]
        texDesc.storageMode = .shared
        let edrTex = try #require(renderer.device.makeTexture(descriptor: texDesc))

        var d = DisplaySettings()
        d.scalingFilter = .pixel
        d.colorSpaceMode = .hdr10PQ
        d.effects.customMetalEnabled = true
        d.effects.customMetalIntensity = 1.0
        renderer.apply(d, edrHeadroom: 4.0)
        #expect(renderer.renderOffscreenPixelBuffer(source: src, destination: pqDst))
        let config = renderer.captureFrameConfig()
        let cb = try #require(renderer.previewPath.withLock { pathState in
            renderer.encodeFrame(
                source: .init(src),
                target: .init(texture: edrTex),
                scale: SIMD2<Float>(1, 1),
                timeSeconds: 0,
                config: config,
                resolvedColor: (matrix: 2, primaries: 2, transfer: 1, isHDR: true),
                pathState: &pathState,
                isPreviewPath: false,
                options: .init(allowGhosting: false, encodePQForRecording: false)
            )
        })
        cb.commit()
        cb.waitUntilCompleted()

        for i in 0..<colors2020.count {
            let x = i * 4 + 2
            let rec = TestMediaFactories.bt2020LinearToP3Linear(TestMediaFactories.pqPixelToLinear(TestMediaFactories.readHalfPixel(pqDst, x: x, y: 2)))
            var px = [Float16](repeating: 0, count: 4)
            edrTex.getBytes(&px, bytesPerRow: width * 8, from: MTLRegionMake2D(x, 2, 1, 1), mipmapLevel: 0)
            for (r, p) in [(rec.0, Double(px[0])), (rec.1, Double(px[1])), (rec.2, Double(px[2]))] {
                #expect(abs(r - p) < 0.01 * p, "Greyscale of color \(i): recording \(rec) vs preview \(px)")
            }
        }

        // Identity shader: every color, including BT.2020 green, survives the P3 round trip.
        d.effects.customMetalIntensity = 0.0
        renderer.apply(d, edrHeadroom: 4.0)
        let identityConfig = renderer.captureFrameConfig()
        let identityCB = try #require(renderer.previewPath.withLock { pathState in
            renderer.encodeFrame(
                source: .init(src),
                target: .init(texture: edrTex),
                scale: SIMD2<Float>(1, 1),
                timeSeconds: 0,
                config: identityConfig,
                resolvedColor: (matrix: 2, primaries: 2, transfer: 1, isHDR: true),
                pathState: &pathState,
                isPreviewPath: false,
                options: .init(allowGhosting: false, encodePQForRecording: false)
            )
        })
        identityCB.commit()
        identityCB.waitUntilCompleted()
        for (i, c) in colors2020.enumerated() {
            let want = TestMediaFactories.bt2020LinearToP3Linear(c)
            var px = [Float16](repeating: 0, count: 4)
            edrTex.getBytes(&px, bytesPerRow: width * 8, from: MTLRegionMake2D(i * 4 + 2, 2, 1, 1), mipmapLevel: 0)
            for (got, w) in [(Double(px[0]), want.0), (Double(px[1]), want.1), (Double(px[2]), want.2)] {
                #expect(abs(got - w) < 0.005, "Preview changed color \(i): \(px) vs \(want)")
            }
        }
        #expect(renderer.renderOffscreenPixelBuffer(source: src, destination: pqDst))
        for (i, c) in colors2020.enumerated() {
            let out = TestMediaFactories.pqPixelToLinear(TestMediaFactories.readHalfPixel(pqDst, x: i * 4 + 2, y: 2))
            for (got, want) in [(out.0, c.0), (out.1, c.1), (out.2, c.2)] {
                #expect(abs(got - want) < 0.005, "Identity shader changed color \(i): \(out) vs \(c)")
            }
        }
    }

    @Test("HDR effects match SDR on saturated Rec.709 primaries")
    func hdrEffectsMatchSDROnSaturatedRec709Primaries() throws {
        let renderer = try #require(MetalRenderer(useDefaultArchive: false))
        let primaries: [(Double, Double, Double)] = [
            (0.90, 0.10, 0.10),
            (0.10, 0.90, 0.10),
            (0.10, 0.10, 0.90),
            (0.85, 0.35, 0.05)
        ]
        let sdrSrc = try TestMediaFactories.makeBGRABuffer(width: 16, height: 4) { x in
            let p = primaries[min(x / 4, 3)]
            return (UInt8((p.0 * 255.0).rounded()), UInt8((p.1 * 255.0).rounded()), UInt8((p.2 * 255.0).rounded()))
        }
        let sdrDst = try TestMediaFactories.makeBGRABuffer(width: 16, height: 4) { _ in (0, 0, 0) }
        let hdrSrc = try TestMediaFactories.makeHalfBuffer(width: 16, height: 4) { x in
            let p = primaries[min(x / 4, 3)]
            let lin709 = (TestMediaFactories.srgbToLinear(p.0), TestMediaFactories.srgbToLinear(p.1), TestMediaFactories.srgbToLinear(p.2))
            let lin2020 = TestMediaFactories.rec709LinearToBT2020Linear(lin709)
            return (
                Float(TestMediaFactories.linearEDRToPQ(lin2020.0)),
                Float(TestMediaFactories.linearEDRToPQ(lin2020.1)),
                Float(TestMediaFactories.linearEDRToPQ(lin2020.2))
            )
        }
        let hdrDst = try TestMediaFactories.makeHalfBuffer(width: 16, height: 4) { _ in (0, 0, 0) }

        let warmLUTURL = FileManager.default.temporaryDirectory.appendingPathComponent("prism-r2-warm-\(UUID().uuidString).cube")
        defer { try? FileManager.default.removeItem(at: warmLUTURL) }
        let warmCube = """
        LUT_3D_SIZE 2
        0.02 0.00 0.00
        0.95 0.05 0.02
        0.05 0.92 0.02
        0.98 0.95 0.05
        0.02 0.02 0.85
        0.96 0.06 0.82
        0.05 0.90 0.84
        1.00 0.96 0.88
        """
        try warmCube.write(to: warmLUTURL, atomically: true, encoding: .utf8)

        let cases: [(String, (inout EffectSettings) -> Void, Bool)] = [
            ("Monochrome", { $0.monochromeEnabled = true; $0.monochromeIntensity = 1.0; $0.monochromeTint = 0.0 }, false),
            ("Picture", { $0.pictureEnabled = true; $0.pictureBrightness = 0.05; $0.pictureContrast = 1.15; $0.pictureGamma = 1.2; $0.pictureSaturation = 1.3 }, false),
            ("Vivid", { $0.vividEnabled = true; $0.vividIntensity = 0.8; $0.vividContrast = 0.5 }, false),
            ("WarmCubeLUT", { $0.customCubeEnabled = true; $0.customCubeIntensity = 1.0 }, true)
        ]

        for (name, configure, useLUT) in cases {
            if useLUT {
                try renderer.loadCubeLUT(url: warmLUTURL)
            } else {
                renderer.clearCubeLUT()
            }

            var sdrSettings = DisplaySettings()
            sdrSettings.scalingFilter = .pixel
            sdrSettings.colorSpaceMode = .rec709
            configure(&sdrSettings.effects)
            renderer.apply(sdrSettings, edrHeadroom: 1.0)
            #expect(renderer.renderOffscreenPixelBuffer(source: sdrSrc, destination: sdrDst))

            var hdrSettings = DisplaySettings()
            hdrSettings.scalingFilter = .pixel
            hdrSettings.colorSpaceMode = .hdr10PQ
            configure(&hdrSettings.effects)
            renderer.apply(hdrSettings, edrHeadroom: 1.0)
            #expect(renderer.renderOffscreenPixelBuffer(source: hdrSrc, destination: hdrDst))

            for idx in 0..<4 {
                let x = idx * 4 + 2
                let sdrPx = TestMediaFactories.readBGRAPixel(sdrDst, x: x, y: 2)
                let hdrPQ = TestMediaFactories.readHalfPixel(hdrDst, x: x, y: 2)
                let lin2020 = (
                    Double(TestMediaFactories.pqToLinearEDR(hdrPQ.0)),
                    Double(TestMediaFactories.pqToLinearEDR(hdrPQ.1)),
                    Double(TestMediaFactories.pqToLinearEDR(hdrPQ.2))
                )
                let lin709 = TestMediaFactories.bt2020LinearToRec709Linear(lin2020)
                let hdrSRGB = (TestMediaFactories.linearToSRGB(lin709.0), TestMediaFactories.linearToSRGB(lin709.1), TestMediaFactories.linearToSRGB(lin709.2))
                // Near-black channels under saturated primaries experience 1-ULP Float16 PQ
                // amplification through the BT.2020->Rec.709 inverse and 12.92x sRGB slope.
                for (ch, hdrVal, sdrVal, hdrLin) in [
                    ("R", hdrSRGB.0, sdrPx.0, lin709.0),
                    ("G", hdrSRGB.1, sdrPx.1, lin709.1),
                    ("B", hdrSRGB.2, sdrPx.2, lin709.2)
                ] {
                    let clampedLin = min(max(hdrLin, 0.0), 1.0)
                    let sdrLin = TestMediaFactories.srgbToLinear(Double(sdrVal))
                    #expect(abs(clampedLin - sdrLin) <= 0.010,
                            "\(name) primary \(idx) \(ch) linear mismatch: HDR=\(clampedLin) vs SDR=\(sdrLin)")
                    let tol: Float = sdrVal >= 0.20 ? Float(1.0 / 255.0 + 0.002) : Float(0.025)
                    #expect(abs(hdrVal - sdrVal) <= tol,
                            "\(name) primary \(idx) \(ch) sRGB mismatch: HDR=\(hdrVal) vs SDR=\(sdrVal) (tol=\(tol))")
                }
            }
        }
    }

    @Test("Neutral Picture + identity .cube LUT preserve pure BT.2020 green and extreme Picture stays finite")
    func hdrNeutralEffectsPreservePureBT2020GreenAndExtremeStaysFinite() throws {
        let renderer = try #require(MetalRenderer(useDefaultArchive: false))
        let idLUTURL = FileManager.default.temporaryDirectory.appendingPathComponent("prism-r2-id-\(UUID().uuidString).cube")
        defer { try? FileManager.default.removeItem(at: idLUTURL) }
        let identityCube = """
        LUT_3D_SIZE 2
        0.0 0.0 0.0
        1.0 0.0 0.0
        0.0 1.0 0.0
        1.0 1.0 0.0
        0.0 0.0 1.0
        1.0 0.0 1.0
        0.0 1.0 1.0
        1.0 1.0 1.0
        """
        try identityCube.write(to: idLUTURL, atomically: true, encoding: .utf8)
        try renderer.loadCubeLUT(url: idLUTURL)

        let baseDst = try TestMediaFactories.makeHalfBuffer(width: 16, height: 4) { _ in (0, 0, 0) }
        let fxDst = try TestMediaFactories.makeHalfBuffer(width: 16, height: 4) { _ in (0, 0, 0) }

        let modes: [(ColorSpaceMode, [(Float, Float, Float)])] = [
            (.hdr10PQ, [(0, 0.58069, 0), (0, 0.75183, 0)]),
            (.hlg, [(0, 0.75, 0), (0, 1.0, 0)])
        ]
        for (mode, greens) in modes {
            let src = try TestMediaFactories.makeHalfBuffer(width: 16, height: 4) { x in
                x < 8 ? greens[0] : greens[1]
            }
            var base = DisplaySettings()
            base.scalingFilter = .pixel
            base.colorSpaceMode = mode
            renderer.apply(base, edrHeadroom: 1.0)
            #expect(renderer.renderOffscreenPixelBuffer(source: src, destination: baseDst))

            var neutral = base
            neutral.effects.pictureEnabled = true
            neutral.effects.pictureBrightness = 0.0
            neutral.effects.pictureContrast = 1.0
            neutral.effects.pictureGamma = 1.0
            neutral.effects.pictureSaturation = 1.0
            neutral.effects.customCubeEnabled = true
            neutral.effects.customCubeIntensity = 1.0
            renderer.apply(neutral, edrHeadroom: 1.0)
            #expect(renderer.renderOffscreenPixelBuffer(source: src, destination: fxDst))

            for x in [4, 12] {
                let b = TestMediaFactories.readHalfPixel(baseDst, x: x, y: 2)
                let f = TestMediaFactories.readHalfPixel(fxDst, x: x, y: 2)
                #expect(abs(f.0 - b.0) <= 0.002 && abs(f.1 - b.1) <= 0.002 && abs(f.2 - b.2) <= 0.002,
                        "\(mode) neutral identity mismatch at x=\(x): \(f) vs \(b)")
            }
        }

        // Extreme Picture settings on pure BT.2020 green must stay finite and within [0, 1]
        let pqGreen = try TestMediaFactories.makeHalfBuffer(width: 16, height: 4) { x in
            x < 8 ? (0, 0.58069, 0) : (0, 0.75183, 0)
        }
        renderer.clearCubeLUT()
        for (brightness, gamma) in [(Float(-0.5), Float(0.4)), (Float(0.5), Float(2.5))] {
            var extreme = DisplaySettings()
            extreme.scalingFilter = .pixel
            extreme.colorSpaceMode = .hdr10PQ
            extreme.effects.pictureEnabled = true
            extreme.effects.pictureBrightness = brightness
            extreme.effects.pictureContrast = 2.0
            extreme.effects.pictureGamma = gamma
            extreme.effects.pictureSaturation = 2.0
            renderer.apply(extreme, edrHeadroom: 1.0)
            #expect(renderer.renderOffscreenPixelBuffer(source: pqGreen, destination: fxDst))
            for x in [4, 12] {
                let p = TestMediaFactories.readHalfPixel(fxDst, x: x, y: 2)
                for c in [p.0, p.1, p.2] {
                    #expect(c.isFinite && c >= 0.0 && c <= 1.0, "Extreme picture output out of range: \(p)")
                }
            }
        }
    }

    @Test("Untagged forced HDR10/HLG snapshots and bypassEffects match expected color space and framing")
    func untaggedForcedHDRSnapshotsAndBypassEffectsWorkCleanly() throws {
        let renderer = try #require(MetalRenderer(useDefaultArchive: false))
        let ciContext = CIContext()

        // 1. Untagged x420 + forced HDR10 PQ (203-nit Y = 573 << 6)
        let untaggedPQ = try TestMediaFactories.makeX420Buffer(width: 64, height: 32, luma10: { _, _ in 573 }, attachPQ: false)
        var d = DisplaySettings()
        d.colorSpaceMode = .hdr10PQ
        renderer.apply(d, edrHeadroom: 1.0)
        let pqSDR = try #require(VideoSampleDelegate.renderCGImage(from: untaggedPQ, includeEffects: false, forceSDR: true, renderer: renderer, ciContext: ciContext))
        #expect(pqSDR.bitsPerComponent == 8)
        let pqSDRCorner = try #require(TestMediaFactories.readCGImagePixel(pqSDR))
        #expect(pqSDRCorner.0 >= 220, "Forced PQ SDR snapshot should tone-map 203-nit white >= 220, got \(pqSDRCorner)")

        let pqHDR = try #require(VideoSampleDelegate.renderCGImage(from: untaggedPQ, includeEffects: false, forceSDR: false, renderer: renderer, ciContext: ciContext))
        #expect(pqHDR.bitsPerComponent == 16)
        #expect(pqHDR.colorSpace?.name == CGColorSpace.itur_2100_PQ)

        // 2. Untagged x420 + forced HLG (0.75 white Y = 721 << 6)
        let untaggedHLG = try TestMediaFactories.makeX420Buffer(width: 64, height: 32, luma10: { _, _ in 721 }, attachPQ: false)
        d.colorSpaceMode = .hlg
        renderer.apply(d, edrHeadroom: 1.0)
        let hlgSDR = try #require(VideoSampleDelegate.renderCGImage(from: untaggedHLG, includeEffects: false, forceSDR: true, renderer: renderer, ciContext: ciContext))
        #expect(hlgSDR.bitsPerComponent == 8)
        let hlgSDRCorner = try #require(TestMediaFactories.readCGImagePixel(hlgSDR))
        #expect(hlgSDRCorner.0 >= 225, "Forced HLG SDR snapshot should tone-map 0.75 white >= 225, got \(hlgSDRCorner)")

        let hlgHDR = try #require(VideoSampleDelegate.renderCGImage(from: untaggedHLG, includeEffects: false, forceSDR: false, renderer: renderer, ciContext: ciContext))
        #expect(hlgHDR.bitsPerComponent == 16)
        #expect(hlgHDR.colorSpace?.name == CGColorSpace.itur_2100_PQ)

        // 3. Tagged PQ x420 with white border / black interior and heavy geometry/filter settings
        let framed = try TestMediaFactories.makeX420Buffer(width: 64, height: 32, luma10: { x, y in
            (x < 4 || x >= 60 || y < 4 || y >= 28) ? 573 : 64
        }, attachPQ: true)
        var heavy = DisplaySettings()
        heavy.colorSpaceMode = .auto
        heavy.aspectRatioOverride = .ratio4x3
        heavy.overscanX = 0.15
        heavy.overscanY = 0.15
        heavy.sharpness = 0.8
        heavy.deinterlaceMode = .bob
        heavy.compositeFilter = .strong
        heavy.effects.rotationQuarterTurns = 1
        renderer.apply(heavy, edrHeadroom: 1.0)

        let copyImg = try #require(VideoSampleDelegate.renderCGImage(from: framed, includeEffects: false, forceSDR: true, renderer: renderer, ciContext: ciContext))
        let saveImg = try #require(renderer.renderSnapshotCGImage(pixelBuffer: framed, forceSDR: true, bypassEffects: true))
        #expect(copyImg.width == 64 && copyImg.height == 32)
        #expect(saveImg.width == 64 && saveImg.height == 32)
        let copyCorner = try #require(TestMediaFactories.readCGImagePixel(copyImg, x: 0, y: 0))
        let saveCorner = try #require(TestMediaFactories.readCGImagePixel(saveImg, x: 0, y: 0))
        #expect(copyCorner.0 >= 200 && saveCorner.0 >= 200, "bypassEffects must clear overscan/aspect/rotation; got copy=\(copyCorner) save=\(saveCorner)")
    }
}

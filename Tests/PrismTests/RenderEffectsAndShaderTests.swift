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

    @Test("MetalRenderer renders upright processed snapshots respecting effects and aspect overrides")
    func processedMetalSnapshotAndOrientation() throws {
        let renderer = try #require(MetalRenderer())

        var pixelBuffer: CVPixelBuffer?
        let width = 16
        let height = 16
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary,
            &pixelBuffer
        )
        #expect(status == kCVReturnSuccess)
        let buffer = try #require(pixelBuffer)

        CVPixelBufferLockBaseAddress(buffer, [])
        let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            let row = base.advanced(by: y * bytesPerRow)
            for x in 0..<width {
                let px = x * 4
                if y < height / 2 {
                    // BGRA pure red top half
                    row[px + 0] = 0
                    row[px + 1] = 0
                    row[px + 2] = 255
                    row[px + 3] = 255
                } else {
                    // BGRA pure blue bottom half
                    row[px + 0] = 255
                    row[px + 1] = 0
                    row[px + 2] = 0
                    row[px + 3] = 255
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])

        let snapshot = try #require(renderer.renderSnapshotCGImage(pixelBuffer: buffer))
        #expect(snapshot.width == width)
        #expect(snapshot.height == height)

        // Read back RGBA8 pixels from rendered CGImage to confirm upright vertical orientation
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let ctx = try #require(CGContext(
            data: &rgba,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.draw(snapshot, in: CGRect(x: 0, y: 0, width: width, height: height))

        // Row 2 (top half) should be predominantly red; row 13 (bottom half) should be blue
        let topIdx = (2 * width + 8) * 4
        #expect(rgba[topIdx + 0] > 180)
        #expect(rgba[topIdx + 2] < 60)

        let bottomIdx = (13 * width + 8) * 4
        #expect(rgba[bottomIdx + 2] > 180)
        #expect(rgba[bottomIdx + 0] < 60)

        // Aspect override must scale snapshot output width cleanly
        renderer.setAspectRatioOverride(.ratio4x3)
        let overridden = try #require(renderer.renderSnapshotCGImage(pixelBuffer: buffer))
        #expect(overridden.height == height)
        #expect(overridden.width == 21)

        // Enabling monochrome + CRT scanlines must apply both color conversion and 2x scanline resolution
        renderer.setAspectRatioOverride(.auto)
        var fx = EffectSettings()
        fx.monochromeEnabled = true
        fx.monochromeIntensity = 1.0
        fx.monochromeTint = 0.0
        fx.crtScanlinesEnabled = true
        fx.scanlineIntensity = 1.0
        fx.scanlineWeight = 1.0
        renderer.setEffectSettings(fx)

        let fxShot = try #require(renderer.renderSnapshotCGImage(pixelBuffer: buffer))
        #expect(fxShot.width == width * 2)
        #expect(fxShot.height == height * 2)

        var fxRGBA = [UInt8](repeating: 0, count: fxShot.width * fxShot.height * 4)
        let fxCtx = try #require(CGContext(
            data: &fxRGBA,
            width: fxShot.width,
            height: fxShot.height,
            bitsPerComponent: 8,
            bytesPerRow: fxShot.width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        fxCtx.draw(fxShot, in: CGRect(x: 0, y: 0, width: fxShot.width, height: fxShot.height))

        // Top region originally pure red -> monochrome must equalize R/G/B and scanlines must alternate rows
        let row0Idx = (2 * fxShot.width + 8) * 4
        let row1Idx = (3 * fxShot.width + 8) * 4
        #expect(abs(Int(fxRGBA[row0Idx + 0]) - Int(fxRGBA[row0Idx + 1])) < 20)
        #expect(abs(Int(fxRGBA[row0Idx + 1]) - Int(fxRGBA[row0Idx + 2])) < 20)
        #expect(abs(Int(fxRGBA[row0Idx + 0]) - Int(fxRGBA[row1Idx + 0])) > 20)
    }

    @Test("MetalRenderer renders processed offscreen video frames for recording with Nyquist scanlines")
    func processedOffscreenVideoFrameRendering() throws {
        let renderer = try #require(MetalRenderer())
        renderer.setAspectRatioOverride(.ratio4x3)

        let outSize = renderer.processedOutputSize(videoWidth: 64, videoHeight: 64)
        #expect(outSize.height == 64)
        #expect(outSize.width == 86) // 64 * 4/3 = 85.3 -> even-aligned 86

        var fx = EffectSettings()
        fx.monochromeEnabled = true
        fx.monochromeIntensity = 1.0
        fx.monochromeTint = 0.5 // Green P1 phosphor
        fx.crtScanlinesEnabled = true
        fx.scanlineIntensity = 1.0
        fx.scanlineWeight = 1.0
        renderer.setEffectSettings(fx)

        var srcBuf: CVPixelBuffer?
        var dstBuf: CVPixelBuffer?
        let attrs = [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA, attrs, &srcBuf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, outSize.width, outSize.height, kCVPixelFormatType_32BGRA, attrs, &dstBuf) == kCVReturnSuccess)
        let src = try #require(srcBuf)
        let dst = try #require(dstBuf)

        CVPixelBufferLockBaseAddress(src, [])
        let srcBase = try #require(CVPixelBufferGetBaseAddress(src)).assumingMemoryBound(to: UInt8.self)
        let srcStride = CVPixelBufferGetBytesPerRow(src)
        for y in 0..<64 {
            let row = srcBase.advanced(by: y * srcStride)
            for x in 0..<64 {
                let px = x * 4
                row[px + 0] = 220
                row[px + 1] = 220
                row[px + 2] = 220
                row[px + 3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(src, [])

        let ok = renderer.renderOffscreenPixelBuffer(source: src, destination: dst)
        #expect(ok)

        CVPixelBufferLockBaseAddress(dst, .readOnly)
        let dstBase = try #require(CVPixelBufferGetBaseAddress(dst)).assumingMemoryBound(to: UInt8.self)
        let dstStride = CVPixelBufferGetBytesPerRow(dst)
        let p0 = dstBase.advanced(by: 10 * dstStride + 40 * 4) // even row (BGRA)
        let p1 = dstBase.advanced(by: 11 * dstStride + 40 * 4) // odd row (BGRA)
        let g0 = Int(p0[1])
        let r0 = Int(p0[2])
        let g1 = Int(p1[1])
        let r1 = Int(p1[2])
        CVPixelBufferUnlockBaseAddress(dst, .readOnly)

        // Bright row must preserve green P1 phosphor dominance and contrast cleanly against adjacent dark scanline
        let brightG = max(g0, g1)
        let darkG = min(g0, g1)
        let brightR = (g0 >= g1) ? r0 : r1
        #expect(brightG > brightR + 40)
        #expect(brightG - darkG > 30)
    }

    @Test("Physical CRT optics model produces spatial halation, phosphor triad separation, and raster time life")
    func physicalCRTBeamHalationAndMaskOptics() throws {
        let renderer = try #require(MetalRenderer())
        var fx = EffectSettings()
        fx.crtScanlinesEnabled = true
        fx.scanlineIntensity = 0.85
        fx.scanlineWeight = 0.85
        fx.crtPhosphorEnabled = true
        fx.phosphorIntensity = 0.9
        fx.phosphorGlow = 1.0
        renderer.setEffectSettings(fx)

        let width = 32
        let height = 32
        let attrs = [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        var srcBuf: CVPixelBuffer?
        var dstT0Buf: CVPixelBuffer?
        var dstT1Buf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs, &srcBuf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, width * 2, height * 2, kCVPixelFormatType_32BGRA, attrs, &dstT0Buf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, width * 2, height * 2, kCVPixelFormatType_32BGRA, attrs, &dstT1Buf) == kCVReturnSuccess)
        let src = try #require(srcBuf)
        let dstT0 = try #require(dstT0Buf)
        let dstT1 = try #require(dstT1Buf)

        // Pure black frame with a bright white square [10..<22, 10..<22]
        CVPixelBufferLockBaseAddress(src, [])
        let srcBase = try #require(CVPixelBufferGetBaseAddress(src)).assumingMemoryBound(to: UInt8.self)
        let srcStride = CVPixelBufferGetBytesPerRow(src)
        for y in 0..<height {
            let row = srcBase.advanced(by: y * srcStride)
            for x in 0..<width {
                let isBright = (10..<22).contains(x) && (10..<22).contains(y)
                let val: UInt8 = isBright ? 245 : 0
                let px = x * 4
                row[px + 0] = val
                row[px + 1] = val
                row[px + 2] = val
                row[px + 3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(src, [])

        #expect(renderer.renderOffscreenPixelBuffer(source: src, destination: dstT0, presentationTime: .zero))
        #expect(renderer.renderOffscreenPixelBuffer(
            source: src,
            destination: dstT1,
            presentationTime: CMTime(seconds: 0.35, preferredTimescale: 600)
        ))

        CVPixelBufferLockBaseAddress(dstT0, .readOnly)
        CVPixelBufferLockBaseAddress(dstT1, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(dstT0, .readOnly)
            CVPixelBufferUnlockBaseAddress(dstT1, .readOnly)
        }
        let base0 = try #require(CVPixelBufferGetBaseAddress(dstT0)).assumingMemoryBound(to: UInt8.self)
        let base1 = try #require(CVPixelBufferGetBaseAddress(dstT1)).assumingMemoryBound(to: UInt8.self)
        let stride0 = CVPixelBufferGetBytesPerRow(dstT0)

        // 1. Spatial halation: a black border texel 1-2 source pixels outside the bright box (y=32, x=18 in 64x64)
        // receives warm phosphor scatter instead of staying pure 0.
        let haloPx = base0.advanced(by: 32 * stride0 + 18 * 4)
        #expect(max(haloPx[0], max(haloPx[1], haloPx[2])) > 5)

        // 2. Phosphor aperture grille triad separation inside bright square (y=32, cols 24..32)
        var maxChannelSpread = 0
        for x in 24..<32 {
            let p = base0.advanced(by: 32 * stride0 + x * 4)
            let mx = Int(max(p[0], max(p[1], p[2])))
            let mn = Int(min(p[0], min(p[1], p[2])))
            maxChannelSpread = max(maxChannelSpread, mx - mn)
        }
        #expect(maxChannelSpread > 20)

        // 3. Time modulation creates genuine subtle temporal variation across frames
        var totalDiff = 0
        for x in 24..<36 {
            let p0 = base0.advanced(by: 32 * stride0 + x * 4)
            let p1 = base1.advanced(by: 32 * stride0 + x * 4)
            totalDiff += abs(Int(p0[1]) - Int(p1[1]))
        }
        #expect(totalDiff > 0)
    }

    @Test("Two-pass LCD Ghosting executes on CAMetalLayer preview without exclusivity conflicts")
    func twoPassLCDGhostingOnCAMetalLayer() throws {
        let renderer = try #require(MetalRenderer())
        let layer = CAMetalLayer()
        layer.bounds = CGRect(x: 0, y: 0, width: 64, height: 64)
        layer.drawableSize = CGSize(width: 64, height: 64)
        renderer.attach(metalLayer: layer)

        var fx = EffectSettings()
        fx.lcdGhostingEnabled = true
        fx.ghostingIntensity = 0.85
        renderer.setEffectSettings(fx)

        var buf: CVPixelBuffer?
        let attrs = [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 32, 32, kCVPixelFormatType_32BGRA, attrs, &buf) == kCVReturnSuccess)
        let pixelBuffer = try #require(buf)

        // Render two consecutive frames through two-pass render(pixelBuffer:) to ensure no inout exclusivity trap
        let t1 = renderer.render(pixelBuffer: pixelBuffer)
        let t2 = renderer.render(pixelBuffer: pixelBuffer)
        #expect(t1 != nil)
        #expect(t2 != nil)
    }

    /// Holds every pipeline build of `renderer` back until `open()`, like a combination macOS has never built.
    /// Lets them through after 5 s, so that a frame waiting for a build fails the test instead of hanging it.
    final class PipelineBuildGate: Sendable {
        private let isOpen = OSAllocatedUnfairLock(initialState: false)

        init(_ renderer: MetalRenderer) {
            let isOpen = isOpen
            renderer.testPipelineBuildHook.withLock {
                $0 = {
                    let deadline = ContinuousClock.now + .seconds(5)
                    while !isOpen.withLock({ $0 }), ContinuousClock.now < deadline { usleep(500) }
                }
            }
        }

        func open() { isOpen.withLock { $0 = true } }
        deinit { open() }
    }

    @Test("LCD Ghosting accumulates true multi-frame exponential persistence decay")
    func lcdGhostingExponentialPersistenceDecay() throws {
        let renderer = try #require(MetalRenderer())
        var fx = EffectSettings()
        fx.lcdGhostingEnabled = true
        fx.ghostingIntensity = 0.80
        renderer.setEffectSettings(fx)

        let attrs = [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        var whiteBuf: CVPixelBuffer?
        var blackBuf: CVPixelBuffer?
        var dst1Buf: CVPixelBuffer?
        var dst2Buf: CVPixelBuffer?
        var dst3Buf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 32, 32, kCVPixelFormatType_32BGRA, attrs, &whiteBuf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 32, 32, kCVPixelFormatType_32BGRA, attrs, &blackBuf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 32, 32, kCVPixelFormatType_32BGRA, attrs, &dst1Buf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 32, 32, kCVPixelFormatType_32BGRA, attrs, &dst2Buf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 32, 32, kCVPixelFormatType_32BGRA, attrs, &dst3Buf) == kCVReturnSuccess)

        let white = try #require(whiteBuf)
        let black = try #require(blackBuf)
        let dst1 = try #require(dst1Buf)
        let dst2 = try #require(dst2Buf)
        let dst3 = try #require(dst3Buf)

        func fillSolid(_ buffer: CVPixelBuffer, value: UInt8) throws {
            CVPixelBufferLockBaseAddress(buffer, [])
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            for y in 0..<32 {
                let row = base.advanced(by: y * stride)
                for x in 0..<32 {
                    let px = x * 4
                    row[px + 0] = value
                    row[px + 1] = value
                    row[px + 2] = value
                    row[px + 3] = 255
                }
            }
        }
        func readCenterGreen(_ buffer: CVPixelBuffer) throws -> Int {
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            return Int(base.advanced(by: 16 * stride + 16 * 4)[1])
        }

        try fillSolid(white, value: 240)
        try fillSolid(black, value: 0)

        // Frame 1: bright white; Frame 2 & Frame 3: pure black -> ghost tail must decay smoothly across BOTH black frames
        #expect(renderer.renderOffscreenPixelBuffer(source: white, destination: dst1))
        #expect(renderer.renderOffscreenPixelBuffer(source: black, destination: dst2))
        #expect(renderer.renderOffscreenPixelBuffer(source: black, destination: dst3))

        let g1 = try readCenterGreen(dst1)
        let g2 = try readCenterGreen(dst2)
        let g3 = try readCenterGreen(dst3)

        #expect(g1 > 200)
        #expect(g2 > 140)
        #expect(g3 > 90)
        #expect(g1 > g2 && g2 > g3)
    }

    @Test("Custom .metal shader chains cleanly with LCD Ghosting across offscreen frames")
    func customShaderChainsWithLCDGhosting() throws {
        let renderer = try #require(MetalRenderer())
        let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;
        struct VertexOut {
            float4 position [[position]];
            float2 texCoord;
        };
        fragment float4 fragmentCustomEffect(VertexOut in [[stage_in]],
                                             texture2d<float, access::sample> tex [[texture(0)]],
                                             constant float &intensity [[buffer(0)]]) {
            constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
            float3 c = tex.sample(s, in.texCoord).rgb;
            return float4(mix(c, 1.0 - c, clamp(intensity, 0.0, 1.0)), 1.0);
        }
        """
        let shaderURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-invert-\(UUID().uuidString).metal")
        try shaderSource.write(to: shaderURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: shaderURL) }

        try renderer.loadCustomMetalShader(url: shaderURL)
        var fx = EffectSettings()
        fx.customMetalEnabled = true
        fx.customMetalShaderPath = shaderURL.path
        fx.customMetalIntensity = 1.0
        fx.lcdGhostingEnabled = true
        fx.ghostingIntensity = 0.75
        renderer.setEffectSettings(fx)

        let attrs = [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        var blackBuf: CVPixelBuffer?
        var whiteBuf: CVPixelBuffer?
        var dst1Buf: CVPixelBuffer?
        var dst2Buf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, attrs, &blackBuf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, attrs, &whiteBuf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, attrs, &dst1Buf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, attrs, &dst2Buf) == kCVReturnSuccess)

        let black = try #require(blackBuf)
        let white = try #require(whiteBuf)
        let dst1 = try #require(dst1Buf)
        let dst2 = try #require(dst2Buf)

        func fillSolid(_ buffer: CVPixelBuffer, value: UInt8) throws {
            CVPixelBufferLockBaseAddress(buffer, [])
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            for y in 0..<16 {
                let row = base.advanced(by: y * stride)
                for x in 0..<16 {
                    row[x * 4 + 0] = value
                    row[x * 4 + 1] = value
                    row[x * 4 + 2] = value
                    row[x * 4 + 3] = 255
                }
            }
        }
        func readCenterGreen(_ buffer: CVPixelBuffer) throws -> Int {
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            return Int(base.advanced(by: 8 * CVPixelBufferGetBytesPerRow(buffer) + 8 * 4)[1])
        }

        try fillSolid(black, value: 0)
        try fillSolid(white, value: 255)

        // Frame 1 (black -> inverted white); Frame 2 (white -> inverted black blended with previous inverted white)
        #expect(renderer.renderOffscreenPixelBuffer(source: black, destination: dst1))
        #expect(renderer.renderOffscreenPixelBuffer(source: white, destination: dst2))

        let g1 = try readCenterGreen(dst1)
        let g2 = try readCenterGreen(dst2)
        #expect(g1 > 220)
        #expect(g2 > 120 && g2 < 230)
    }

    @Test("Same-frame GPU Picture adjustments and 90-degree rotation transform render accurately")
    func zeroDelayPictureAndRotationTransform() throws {
        #expect(!EffectKind.picture.hasAddedLatency)
        #expect(!EffectKind.transform.hasAddedLatency)

        let renderer = try #require(MetalRenderer())
        renderer.setScalingFilter(.pixel)

        // Create 32x16 BGRA frame: top-left quadrant red (200, 40, 40), rest dark gray (60, 60, 60)
        let srcW = 32
        let srcH = 16
        let attrs = [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        var srcBuf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, srcW, srcH, kCVPixelFormatType_32BGRA, attrs, &srcBuf) == kCVReturnSuccess)
        let src = try #require(srcBuf)

        CVPixelBufferLockBaseAddress(src, [])
        let base = try #require(CVPixelBufferGetBaseAddress(src)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(src)
        for y in 0..<srcH {
            let row = base.advanced(by: y * stride)
            for x in 0..<srcW {
                let px = x * 4
                if x < srcW / 2 && y < srcH / 2 {
                    row[px + 0] = 40
                    row[px + 1] = 40
                    row[px + 2] = 200
                    row[px + 3] = 255
                } else {
                    row[px + 0] = 60
                    row[px + 1] = 60
                    row[px + 2] = 60
                    row[px + 3] = 255
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(src, [])

        // 1. Picture adjustments: brightness +0.25 and gamma 1.4 must lift dark gray (60 -> > 140)
        var fx = EffectSettings()
        fx.pictureEnabled = true
        fx.pictureBrightness = 0.25
        fx.pictureGamma = 1.4
        renderer.setEffectSettings(fx)

        let liftedShot = try #require(renderer.renderSnapshotCGImage(pixelBuffer: src))
        var liftedRGBA = [UInt8](repeating: 0, count: srcW * srcH * 4)
        let liftedCtx = try #require(CGContext(
            data: &liftedRGBA,
            width: srcW,
            height: srcH,
            bitsPerComponent: 8,
            bytesPerRow: srcW * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        liftedCtx.draw(liftedShot, in: CGRect(x: 0, y: 0, width: srcW, height: srcH))
        let darkPixelIdx = (12 * srcW + 24) * 4
        #expect(liftedRGBA[darkPixelIdx + 0] > 140)

        // 2. 90 deg CW rotation: 32x16 -> 16x32, top-left red quadrant rotates to top-right (x=12, y=4)
        fx.pictureEnabled = false
        fx.transformEnabled = true
        fx.rotationQuarterTurns = 1
        renderer.setEffectSettings(fx)

        let rotatedOutSize = renderer.processedOutputSize(videoWidth: 128, videoHeight: 72)
        #expect(rotatedOutSize.width == 72)
        #expect(rotatedOutSize.height == 128)

        let rotShot = try #require(renderer.renderSnapshotCGImage(pixelBuffer: src))
        #expect(rotShot.width == srcH)
        #expect(rotShot.height == srcW)

        var rotRGBA = [UInt8](repeating: 0, count: rotShot.width * rotShot.height * 4)
        let rotCtx = try #require(CGContext(
            data: &rotRGBA,
            width: rotShot.width,
            height: rotShot.height,
            bitsPerComponent: 8,
            bytesPerRow: rotShot.width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        rotCtx.draw(rotShot, in: CGRect(x: 0, y: 0, width: rotShot.width, height: rotShot.height))

        let topRightIdx = (4 * rotShot.width + 12) * 4
        let bottomLeftIdx = (24 * rotShot.width + 4) * 4
        #expect(rotRGBA[topRightIdx + 0] > 170 && rotRGBA[topRightIdx + 1] < 80)
        #expect(rotRGBA[bottomLeftIdx + 0] < 90)

        // 3. Codable round-trip
        let encoded = try JSONEncoder().encode(fx)
        let decoded = try JSONDecoder().decode(EffectSettings.self, from: encoded)
        #expect(decoded == fx)
    }

    @Test("Custom .cube LUT honors DOMAIN_MIN and DOMAIN_MAX on GPU")
    func cubeLUTDomainMinMaxHonoredOnGPU() throws {
        let renderer = try #require(MetalRenderer())
        // 2x2x2 identity LUT with narrowed domain [0.25, 0.75]:
        // input 0.25 -> 0.0, input 0.75 -> 1.0 (contrast stretch proving domain bounds are applied).
        let cubeText = """
        TITLE "Narrowed Domain"
        LUT_3D_SIZE 2
        DOMAIN_MIN 0.25 0.25 0.25
        DOMAIN_MAX 0.75 0.75 0.75
        0.0 0.0 0.0
        1.0 0.0 0.0
        0.0 1.0 0.0
        1.0 1.0 0.0
        0.0 0.0 1.0
        1.0 0.0 1.0
        0.0 1.0 1.0
        1.0 1.0 1.0
        """
        let lutURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-domain-lut-\(UUID().uuidString).cube")
        try cubeText.write(to: lutURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: lutURL) }

        try renderer.loadCubeLUT(url: lutURL)
        var fx = EffectSettings()
        fx.customCubeEnabled = true
        fx.customCubeLUTPath = lutURL.path
        fx.customCubeIntensity = 1.0
        renderer.setEffectSettings(fx)

        let attrs = [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        var srcBuf: CVPixelBuffer?
        var dstBuf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, attrs, &srcBuf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, attrs, &dstBuf) == kCVReturnSuccess)
        let src = try #require(srcBuf)
        let dst = try #require(dstBuf)

        // Left half = ~0.25 (64/255) -> should map to ~0; right half = ~0.75 (192/255) -> should map to ~255.
        CVPixelBufferLockBaseAddress(src, [])
        let srcBase = try #require(CVPixelBufferGetBaseAddress(src)).assumingMemoryBound(to: UInt8.self)
        let srcStride = CVPixelBufferGetBytesPerRow(src)
        for y in 0..<16 {
            let row = srcBase.advanced(by: y * srcStride)
            for x in 0..<16 {
                let val: UInt8 = x < 8 ? 64 : 192
                row[x * 4 + 0] = val
                row[x * 4 + 1] = val
                row[x * 4 + 2] = val
                row[x * 4 + 3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(src, [])

        #expect(renderer.renderOffscreenPixelBuffer(source: src, destination: dst))

        CVPixelBufferLockBaseAddress(dst, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(dst, .readOnly) }
        let dstBase = try #require(CVPixelBufferGetBaseAddress(dst)).assumingMemoryBound(to: UInt8.self)
        let dstStride = CVPixelBufferGetBytesPerRow(dst)
        let leftG = Int(dstBase.advanced(by: 8 * dstStride + 3 * 4)[1])
        let rightG = Int(dstBase.advanced(by: 8 * dstStride + 12 * 4)[1])
        #expect(leftG < 12)
        #expect(rightG > 243)
    }

    @Test("Stress & edge cases: MetalRenderer survives every pixel format, stacked effects, extreme dimensions, and concurrent paths")
    func stressMetalRendererFullPipelineChaos() async throws {
        let renderer = try #require(MetalRenderer())
        let attrs = [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary

        // Stack every built-in effect + custom LUT + custom Metal shader simultaneously
        let cubeText = """
        LUT_3D_SIZE 2
        DOMAIN_MIN 0.0 0.0 0.0
        DOMAIN_MAX 1.0 1.0 1.0
        0 0 0
        1 0 0
        0 1 0
        1 1 0
        0 0 1
        1 0 1
        0 1 1
        1 1 1
        """
        let lutURL = FileManager.default.temporaryDirectory.appendingPathComponent("battle-lut-\(UUID().uuidString).cube")
        try cubeText.write(to: lutURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: lutURL) }
        try renderer.loadCubeLUT(url: lutURL)

        let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;
        struct VertexOut { float4 position [[position]]; float2 texCoord; };
        struct CustomEffectUniforms { float intensity; float time; float2 resolution; };
        fragment float4 fragmentCustomEffect(
            VertexOut in [[stage_in]],
            texture2d<float> inputTex [[texture(0)]],
            constant CustomEffectUniforms& u [[buffer(0)]]
        ) {
            constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
            float4 c = inputTex.sample(s, in.texCoord);
            return float4(mix(c.rgb, c.bgr, clamp(u.intensity, 0.0, 1.0)), 1.0);
        }
        """
        let shaderURL = FileManager.default.temporaryDirectory.appendingPathComponent("battle-fx-\(UUID().uuidString).metal")
        try shaderSource.write(to: shaderURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: shaderURL) }
        try renderer.loadCustomMetalShader(url: shaderURL)

        var allEffects = EffectSettings()
        allEffects.crtScanlinesEnabled = true
        allEffects.crtPhosphorEnabled = true
        allEffects.lcdGridEnabled = true
        allEffects.monochromeEnabled = true
        allEffects.vividEnabled = true
        allEffects.pictureEnabled = true
        allEffects.pictureBrightness = 0.15
        allEffects.pictureContrast = 1.2
        allEffects.pictureGamma = 0.9
        allEffects.pictureSaturation = 1.3
        allEffects.transformEnabled = true
        allEffects.rotationQuarterTurns = 1
        allEffects.flipHorizontal = true
        allEffects.flipVertical = true
        allEffects.lcdGhostingEnabled = true
        allEffects.customCubeEnabled = true
        allEffects.customMetalEnabled = true

        let display = DisplaySettings(
            scalingMode: .fit,
            aspectRatioOverride: .anamorphic16x9,
            overscanX: 0.12,
            overscanY: 0.10,
            deinterlaceMode: .bob,
            scalingFilter: renderer.isMetalFXSupported ? .metalFX : .bicubic,
            colorRangeOverride: .auto,
            colorSpaceMode: .auto,
            compositeFilter: .strong,
            effects: allEffects,
            vsyncEnabled: false
        )
        renderer.apply(display, edrHeadroom: 2.0)

        // 1. Exercise every zero-copy pixel format through offscreen BGRA + HDR RGBA16F + snapshot
        var dstBGRA: CVPixelBuffer?
        var dstHDR: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 128, 72, kCVPixelFormatType_32BGRA, attrs, &dstBGRA) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 128, 72, kCVPixelFormatType_64RGBAHalf, attrs, &dstHDR) == kCVReturnSuccess)
        let sdrOut = try #require(dstBGRA)
        let hdrOut = try #require(dstHDR)

        for fmt in PixelFormatClassifier.zeroCopySupportedFormats {
            var srcBuf: CVPixelBuffer?
            let status = CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, fmt, attrs, &srcBuf)
            guard status == kCVReturnSuccess, let src = srcBuf else { continue }
            #expect(renderer.renderOffscreenPixelBuffer(source: src, destination: sdrOut))
            #expect(renderer.renderOffscreenPixelBuffer(source: src, destination: hdrOut))
            let snap = renderer.renderSnapshotCGImage(pixelBuffer: src)
            #expect(snap != nil)
        }

        // 2. Tiny (2x2) and anisotropic (64x64 -> 256x32) targets with MetalFX & every scaling mode
        var tinySrc: CVPixelBuffer?
        var anisoDst: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 2, 2, kCVPixelFormatType_32BGRA, attrs, &tinySrc) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 256, 32, kCVPixelFormatType_32BGRA, attrs, &anisoDst) == kCVReturnSuccess)
        #expect(renderer.renderOffscreenPixelBuffer(source: try #require(tinySrc), destination: try #require(anisoDst)))

        // 3. Concurrent recording + snapshot + live config mutation (separate CVMetalTextureCache per path)
        var sharedSrcBuf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs, &sharedSrcBuf) == kCVReturnSuccess)
        nonisolated(unsafe) let sharedSrc = try #require(sharedSrcBuf)
        nonisolated(unsafe) let concurrentDst = sdrOut

        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for _ in 0..<20 {
                    if !renderer.renderOffscreenPixelBuffer(source: sharedSrc, destination: concurrentDst) {
                        return false
                    }
                }
                return true
            }
            group.addTask {
                for _ in 0..<20 {
                    if renderer.renderSnapshotCGImage(pixelBuffer: sharedSrc) == nil {
                        return false
                    }
                }
                return true
            }
            group.addTask {
                for i in 0..<20 {
                    var mutated = display
                    mutated.colorSpaceMode = ColorSpaceMode.allCases[i % ColorSpaceMode.allCases.count]
                    mutated.scalingMode = ScalingMode.allCases[i % ScalingMode.allCases.count]
                    mutated.deinterlaceMode = DeinterlaceMode.allCases[i % DeinterlaceMode.allCases.count]
                    mutated.effects.rotationQuarterTurns = i % 4
                    mutated.overscanX = (i % 2 == 0) ? -1.0 : 5.0 // out-of-range must clamp cleanly
                    renderer.apply(mutated, edrHeadroom: Float(i % 3))
                }
                return true
            }
            for await ok in group {
                #expect(ok)
            }
        }
    }

    @Test("Custom .metal shaders receive full CustomEffectUniforms (intensity, time, resolution)")
    func customShaderReceivesIntensityTimeAndResolution() throws {
        let renderer = try #require(MetalRenderer())
        let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;
        struct VertexOut {
            float4 position [[position]];
            float2 texCoord;
        };
        struct CustomEffectUniforms {
            float intensity;
            float time;
            float2 resolution;
        };
        fragment float4 fragmentCustomEffect(
            VertexOut in [[stage_in]],
            texture2d<float> inputTex [[texture(0)]],
            constant CustomEffectUniforms& u [[buffer(0)]]
        ) {
            float r = clamp(u.intensity, 0.0, 1.0);
            float g = clamp(u.time / 10.0, 0.0, 1.0);
            float b = clamp((u.resolution.x == 48.0 && u.resolution.y == 32.0) ? 0.8 : 0.0, 0.0, 1.0);
            return float4(r, g, b, 1.0);
        }
        """
        let shaderURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-uniforms-\(UUID().uuidString).metal")
        try shaderSource.write(to: shaderURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: shaderURL) }

        try renderer.loadCustomMetalShader(url: shaderURL)
        var fx = EffectSettings()
        fx.customMetalEnabled = true
        fx.customMetalShaderPath = shaderURL.path
        fx.customMetalIntensity = 0.6
        renderer.setEffectSettings(fx)

        let attrs = [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        var srcBuf: CVPixelBuffer?
        var dstBuf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 48, 32, kCVPixelFormatType_32BGRA, attrs, &srcBuf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 48, 32, kCVPixelFormatType_32BGRA, attrs, &dstBuf) == kCVReturnSuccess)
        let src = try #require(srcBuf)
        let dst = try #require(dstBuf)

        #expect(renderer.renderOffscreenPixelBuffer(
            source: src,
            destination: dst,
            presentationTime: CMTime(seconds: 4.0, preferredTimescale: 600)
        ))

        CVPixelBufferLockBaseAddress(dst, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(dst, .readOnly) }
        let base = try #require(CVPixelBufferGetBaseAddress(dst)).assumingMemoryBound(to: UInt8.self)
        let pixel = base.advanced(by: 16 * CVPixelBufferGetBytesPerRow(dst) + 24 * 4)
        let b = Float(pixel[0]) / 255.0
        let g = Float(pixel[1]) / 255.0
        let r = Float(pixel[2]) / 255.0

        #expect(abs(r - 0.6) < 0.02, "expected intensity ~0.6 in R, got \(r)")
        #expect(abs(g - 0.4) < 0.02, "expected time/10 ~0.4 in G, got \(g)")
        #expect(abs(b - 0.8) < 0.02, "expected resolution check 0.8 in B, got \(b)")
    }

    @Test("CRT Phosphor 0-32 gray ramp is monotonically non-decreasing at 50% and 100% in SDR")
    func crtPhosphorDarkRampIsMonotonicInSDR() throws {
        let renderer = try #require(MetalRenderer())
        let attrs = [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        var srcBuf: CVPixelBuffer?
        var dstBuf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 32, 32, kCVPixelFormatType_32BGRA, attrs, &srcBuf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA, attrs, &dstBuf) == kCVReturnSuccess)
        let src = try #require(srcBuf)
        let dst = try #require(dstBuf)

        for intensity: Float in [0.5, 1.0] {
            var fx = EffectSettings()
            fx.crtPhosphorEnabled = true
            fx.phosphorIntensity = intensity
            fx.phosphorGlow = 0.0
            renderer.setEffectSettings(fx)

            var previousAverage: Double = -1.0
            for level in 0...32 {
                CVPixelBufferLockBaseAddress(src, [])
                let sBase = try #require(CVPixelBufferGetBaseAddress(src)).assumingMemoryBound(to: UInt8.self)
                let sStride = CVPixelBufferGetBytesPerRow(src)
                for y in 0..<32 {
                    let row = sBase.advanced(by: y * sStride)
                    for x in 0..<32 {
                        row[x * 4 + 0] = UInt8(level)
                        row[x * 4 + 1] = UInt8(level)
                        row[x * 4 + 2] = UInt8(level)
                        row[x * 4 + 3] = 255
                    }
                }
                CVPixelBufferUnlockBaseAddress(src, [])

                #expect(renderer.renderOffscreenPixelBuffer(source: src, destination: dst))

                CVPixelBufferLockBaseAddress(dst, .readOnly)
                let dBase = try #require(CVPixelBufferGetBaseAddress(dst)).assumingMemoryBound(to: UInt8.self)
                let dStride = CVPixelBufferGetBytesPerRow(dst)
                var sum = 0.0
                var count = 0
                for y in 16..<48 {
                    let row = dBase.advanced(by: y * dStride)
                    for x in 16..<48 {
                        sum += Double(row[x * 4 + 0]) + Double(row[x * 4 + 1]) + Double(row[x * 4 + 2])
                        count += 3
                    }
                }
                CVPixelBufferUnlockBaseAddress(dst, .readOnly)
                let avg = sum / Double(count)
                #expect(
                    avg >= previousAverage - 0.05,
                    "CRT Phosphor (\(Int(intensity * 100))%) decreased at level \(level): \(avg) < \(previousAverage)"
                )
                previousAverage = avg
            }
        }
    }

    @Test("CRT scanlines rotate onto the vertical axis in 90-degree TATE mode")
    func crtScanlinesFollowRotationInTATEMode() throws {
        let renderer = try #require(MetalRenderer())
        var fx = EffectSettings()
        fx.crtScanlinesEnabled = true
        fx.scanlineIntensity = 1.0
        fx.scanlineWeight = 1.0
        fx.transformEnabled = true
        fx.rotationQuarterTurns = 1 // 90 deg CW
        renderer.setEffectSettings(fx)

        let attrs = [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        var srcBuf: CVPixelBuffer?
        var dstBuf: CVPixelBuffer?
        // Source 32x16 -> rotated 90 deg output is 16x32, upscaled 2x -> 32x64 (so 16 source scanlines run across 32 horizontal pixels).
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 32, 16, kCVPixelFormatType_32BGRA, attrs, &srcBuf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 32, 64, kCVPixelFormatType_32BGRA, attrs, &dstBuf) == kCVReturnSuccess)
        let src = try #require(srcBuf)
        let dst = try #require(dstBuf)

        CVPixelBufferLockBaseAddress(src, [])
        let base = try #require(CVPixelBufferGetBaseAddress(src))
        memset(base, 200, CVPixelBufferGetBytesPerRow(src) * 16)
        CVPixelBufferUnlockBaseAddress(src, [])

        #expect(renderer.renderOffscreenPixelBuffer(source: src, destination: dst))

        CVPixelBufferLockBaseAddress(dst, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(dst, .readOnly) }
        let dBase = try #require(CVPixelBufferGetBaseAddress(dst)).assumingMemoryBound(to: UInt8.self)
        let dStride = CVPixelBufferGetBytesPerRow(dst)

        // In 90° TATE mode, scanlines alternate across X (horizontal columns), while staying uniform along Y!
        var horizVariation = 0
        for x in 8..<24 {
            let g0 = Int(dBase[32 * dStride + x * 4 + 1])
            let g1 = Int(dBase[32 * dStride + (x + 1) * 4 + 1])
            horizVariation = max(horizVariation, abs(g0 - g1))
        }
        var vertVariation = 0
        for y in 20..<44 {
            let g0 = Int(dBase[y * dStride + 16 * 4 + 1])
            let g1 = Int(dBase[(y + 1) * dStride + 16 * 4 + 1])
            vertVariation = max(vertVariation, abs(g0 - g1))
        }
        #expect(horizVariation > 30, "Expected scanline modulation across X in 90° TATE mode, got \(horizVariation)")
        #expect(vertVariation < 10, "Expected uniform brightness along Y in 90° TATE mode, got \(vertVariation)")
    }

    @Test("Recording and Instant Replay keep independent LCD ghosting history and scratch dimensions")
    func recordingAndReplayOffscreenPathsAreIsolated() throws {
        let renderer = try #require(MetalRenderer())
        var fx = EffectSettings()
        fx.lcdGhostingEnabled = true
        fx.ghostingIntensity = 1.0 // decay = 0.90
        renderer.setEffectSettings(fx)
        renderer.resetRecordingTemporalState()
        renderer.resetReplayTemporalState()

        let attrs: [CFString: Any] = [
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        func makeBGRA(_ w: Int, _ h: Int, fill: UInt8? = nil) throws -> CVPixelBuffer {
            var pb: CVPixelBuffer?
            #expect(CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb) == kCVReturnSuccess)
            let buffer = try #require(pb)
            if let fill {
                CVPixelBufferLockBaseAddress(buffer, [])
                memset(CVPixelBufferGetBaseAddress(buffer), Int32(fill), CVPixelBufferGetBytesPerRow(buffer) * h)
                CVPixelBufferUnlockBaseAddress(buffer, [])
            }
            return buffer
        }
        func readCenterGreen(_ pb: CVPixelBuffer) throws -> UInt8 {
            let w = CVPixelBufferGetWidth(pb)
            let h = CVPixelBufferGetHeight(pb)
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
            let base = try #require(CVPixelBufferGetBaseAddress(pb)).assumingMemoryBound(to: UInt8.self)
            return base[(h / 2) * CVPixelBufferGetBytesPerRow(pb) + (w / 2) * 4 + 1]
        }

        let white = try makeBGRA(64, 64, fill: 255)
        let black = try makeBGRA(64, 64, fill: 0)
        let recDst1 = try makeBGRA(64, 64)
        let recDst2 = try makeBGRA(64, 64)
        let replayDst1 = try makeBGRA(64, 64)
        let replayDst2 = try makeBGRA(96, 48)

        #expect(renderer.renderOffscreenPixelBuffer(source: white, destination: recDst1, outputKind: .recording))
        #expect(renderer.renderOffscreenPixelBuffer(source: white, destination: replayDst1, outputKind: .replay))

        // Replay renders at a different resolution (96x48), resetting ONLY replay's history.
        #expect(renderer.renderOffscreenPixelBuffer(source: black, destination: replayDst2, outputKind: .replay))
        // Recording must still retain its single-step ghosting trail (~0.90 * 255 ≈ 230, not 0 or double-decayed).
        #expect(renderer.renderOffscreenPixelBuffer(source: black, destination: recDst2, outputKind: .recording))

        let recG = try readCenterGreen(recDst2)
        let replayG = try readCenterGreen(replayDst2)
        #expect(recG >= 215 && recG <= 245, "Expected single-step ghosting (~230) on recording path, got \(recG)")
        #expect(replayG <= 5, "Expected replay path reset on dimension change (~0), got \(replayG)")
    }

    @Test("Custom .cube LUT preserves 16-bit float precision (0.1234 within 1e-3)")
    func cubeLUT16BitFloatPrecision() throws {
        let cubeText = """
        LUT_3D_SIZE 2
        0.1234 0.1234 0.1234
        0.1234 0.1234 0.1234
        0.1234 0.1234 0.1234
        0.1234 0.1234 0.1234
        0.1234 0.1234 0.1234
        0.1234 0.1234 0.1234
        0.1234 0.1234 0.1234
        0.1234 0.1234 0.1234
        """
        let parsed = try CubeLUTParser.parse(string: cubeText)
        #expect(abs(Float(parsed.rgba16FloatData[0]) - 0.1234) < 1e-3)

        let renderer = try #require(MetalRenderer())
        let texture = try #require(CubeLUTParser.makeTexture(from: parsed, device: renderer.device))
        #expect(texture.pixelFormat == .rgba16Float)

        var outPixels = [Float16](repeating: 0, count: 8 * 4)
        outPixels.withUnsafeMutableBytes { raw in
            texture.getBytes(
                raw.baseAddress!,
                bytesPerRow: 2 * 8,
                bytesPerImage: 2 * 2 * 8,
                from: MTLRegionMake3D(0, 0, 0, 2, 2, 2),
                mipmapLevel: 0,
                slice: 0
            )
        }
        #expect(abs(Float(outPixels[0]) - 0.1234) < 1e-3)
        #expect(abs(Float(outPixels[1]) - 0.1234) < 1e-3)
        #expect(abs(Float(outPixels[2]) - 0.1234) < 1e-3)

        // Verify HDR out-of-range LUT entries (>1.0) are not clipped during parsing.
        let hdrLUT = """
        LUT_3D_SIZE 2
        1.5 1.5 1.5
        1.5 1.5 1.5
        1.5 1.5 1.5
        1.5 1.5 1.5
        1.5 1.5 1.5
        1.5 1.5 1.5
        1.5 1.5 1.5
        1.5 1.5 1.5
        """
        let parsedHDR = try CubeLUTParser.parse(string: hdrLUT)
        #expect(abs(Float(parsedHDR.rgba16FloatData[0]) - 1.5) < 1e-3)
    }

    @Test("Custom .metal shaders run in HDR and receive optional buffer(1) HDR metadata")
    func customMetalShaderRunsInHDRAndReceivesHDRExtension() throws {
        let renderer = try #require(MetalRenderer(useDefaultArchive: false))
        let tmpDir = FileManager.default.temporaryDirectory
        let legacyURL = tmpDir.appendingPathComponent("prism-legacy-hdr-\(UUID().uuidString).metal")
        let extURL = tmpDir.appendingPathComponent("prism-ext-hdr-\(UUID().uuidString).metal")
        defer {
            try? FileManager.default.removeItem(at: legacyURL)
            try? FileManager.default.removeItem(at: extURL)
        }

        // 1. Legacy buffer(0)-only shader swaps R <-> B in HDR PQ while preserving 1000-nit highlight
        let legacySrc = """
        #include <metal_stdlib>
        using namespace metal;
        struct VertexOut { float4 position [[position]]; float2 texCoord; };
        struct CustomEffectUniforms { float intensity; float time; float2 resolution; };
        fragment float4 fragmentCustomEffect(VertexOut in [[stage_in]],
                                             texture2d<float> inputTex [[texture(0)]],
                                             constant CustomEffectUniforms &u [[buffer(0)]]) {
            constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::nearest);
            float4 c = inputTex.sample(s, in.texCoord);
            return float4(mix(c.rgb, c.bgr, u.intensity), 1.0);
        }
        """
        try legacySrc.write(to: legacyURL, atomically: true, encoding: .utf8)
        try renderer.loadCustomMetalShader(url: legacyURL)

        let hdrSrc = try TestMediaFactories.makeHalfBuffer(width: 16, height: 8) { _ in (0.75183, 0.0, 0.0) }
        let hdrDst = try TestMediaFactories.makeHalfBuffer(width: 16, height: 8) { _ in (0, 0, 0) }
        var d = DisplaySettings()
        d.scalingFilter = .pixel
        d.colorSpaceMode = .hdr10PQ
        d.effects.customMetalEnabled = true
        d.effects.customMetalIntensity = 1.0
        renderer.apply(d, edrHeadroom: 1.0)
        #expect(renderer.renderOffscreenPixelBuffer(source: hdrSrc, destination: hdrDst))
        let swapped = TestMediaFactories.readHalfPixel(hdrDst, x: 8, y: 4)
        // The shader runs in linear Display P3, so compare the swap there.
        let peak = TestMediaFactories.pqToLinearEDR(0.75183)
        let swappedP3 = TestMediaFactories.bt2020LinearToP3Linear(TestMediaFactories.pqPixelToLinear(swapped))
        let inputP3 = TestMediaFactories.bt2020LinearToP3Linear((Double(peak), 0, 0))
        #expect(swapped.2 > 0.72, "Expected R->B swap preserving 1000-nit highlight, got \(swapped)")
        #expect(abs(swappedP3.2 - inputP3.0) < 0.02 * inputP3.0, "Expected P3 blue \(inputP3.0), got \(swappedP3)")
        #expect(abs(swappedP3.0) < 0.02 * inputP3.0, "Expected no P3 red after swap, got \(swappedP3)")

        // 2. HDR + LCD Ghosting chains cleanly via rgba16Float postCustomIntermediate
        d.effects.lcdGhostingEnabled = true
        renderer.apply(d, edrHeadroom: 1.0)
        #expect(renderer.renderOffscreenPixelBuffer(source: hdrSrc, destination: hdrDst))
        #expect(renderer.renderOffscreenPixelBuffer(source: hdrSrc, destination: hdrDst))

        // 3. buffer(1) HDR-aware shader reports exact outputMode & isLinearHDR metadata
        let extSrc = """
        #include <metal_stdlib>
        using namespace metal;
        struct VertexOut { float4 position [[position]]; float2 texCoord; };
        struct CustomEffectUniforms { float intensity; float time; float2 resolution; };
        struct CustomEffectHDRExtension { uint isLinearHDR; uint outputMode; float edrHeadroom; float _reserved; };
        fragment float4 fragmentCustomEffect(VertexOut in [[stage_in]],
                                             texture2d<float> inputTex [[texture(0)]],
                                             constant CustomEffectUniforms &u [[buffer(0)]],
                                             constant CustomEffectHDRExtension &hdr [[buffer(1)]]) {
            (void)inputTex; (void)u;
            return float4(float(hdr.isLinearHDR), float(hdr.outputMode) / 4.0, hdr.edrHeadroom / 10.0, 1.0);
        }
        """
        try extSrc.write(to: extURL, atomically: true, encoding: .utf8)
        try renderer.loadCustomMetalShader(url: extURL)

        d.effects.lcdGhostingEnabled = false
        renderer.apply(d, edrHeadroom: 4.0)
        #expect(renderer.renderOffscreenPixelBuffer(source: hdrSrc, destination: hdrDst))
        let pqMeta = TestMediaFactories.readHalfPixel(hdrDst, x: 8, y: 4)
        let (pqMetaLinR, pqMetaLinG, pqMetaLinB) = TestMediaFactories.bt2020LinearToP3Linear(TestMediaFactories.pqPixelToLinear(pqMeta))
        #expect(abs(pqMetaLinR - 1.0) < 0.02, "Deferred PQ outputMode 4 must pass isLinearHDR=1 to custom shader, got \(pqMetaLinR) (pq=\(pqMeta.0))")
        #expect(abs(pqMetaLinG - 0.75) < 0.02, "Deferred PQ custom shader must see outputMode=3 (0.75), got \(pqMetaLinG) (pq=\(pqMeta.1))")
        #expect(abs(pqMetaLinB - 10000.0 / 203.0 / 10.0) < 0.08, "Deferred PQ carries 10000/203 EDR headroom (~4.93 scaled), got \(pqMetaLinB) (pq=\(pqMeta.2))")

        // Linear EDR target (outputMode == 2, encodePQForRecording: false)
        let texDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 16, height: 8, mipmapped: false)
        texDesc.usage = [.renderTarget, .shaderRead]
        texDesc.storageMode = .shared
        let edrTex = try #require(renderer.device.makeTexture(descriptor: texDesc))
        let config = renderer.captureFrameConfig()
        let cmd = renderer.previewPath.withLock { pathState in
            renderer.encodeFrame(
                source: .init(hdrSrc),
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
        var edrPx = [Float16](repeating: 0, count: 4)
        edrTex.getBytes(&edrPx, bytesPerRow: 16 * 8, from: MTLRegionMake2D(8, 4, 1, 1), mipmapLevel: 0)
        #expect(abs(Float(edrPx[0]) - 1.0) < 0.02, "Linear EDR must set isLinearHDR=1, got \(edrPx[0])")
        #expect(abs(Float(edrPx[1]) - 0.50) < 0.02, "Linear EDR outputMode must be 2 (0.50), got \(edrPx[1])")
        #expect(abs(Float(edrPx[2]) - 0.40) < 0.02, "EDR headroom 4.0 -> 0.40, got \(edrPx[2])")
    }

    // MARK: - R1, R2, R3, R4, R5 & R9 Regression Tests

    @Test("NaN/Inf from custom shader is sanitized before PQ encode and LCD ghosting")
    func customShaderNaNAndInfAreSanitizedBeforePQAndGhosting() throws {
        let renderer = try #require(MetalRenderer(useDefaultArchive: false))
        let poisonURL = FileManager.default.temporaryDirectory.appendingPathComponent("prism-r9-nan-\(UUID().uuidString).metal")
        defer { try? FileManager.default.removeItem(at: poisonURL) }

        // Frame 1 (intensity=1.0) emits NaN/+Inf/-Inf; Frame 2 (intensity=0.0) passes through 203-nit white.
        let srcCode = """
        #include <metal_stdlib>
        using namespace metal;
        struct VertexOut { float4 position [[position]]; float2 texCoord; };
        struct CustomEffectUniforms { float intensity; float time; float2 resolution; };
        fragment float4 fragmentCustomEffect(VertexOut in [[stage_in]],
                                             texture2d<float> inputTex [[texture(0)]],
                                             constant CustomEffectUniforms &u [[buffer(0)]]) {
            constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::nearest);
            if (u.intensity > 0.5) {
                return float4(0.0 / 0.0, 1.0 / 0.0, -1.0 / 0.0, 1.0);
            }
            return inputTex.sample(s, in.texCoord);
        }
        """
        try srcCode.write(to: poisonURL, atomically: true, encoding: .utf8)
        try renderer.loadCustomMetalShader(url: poisonURL)

        let pq203 = Float(TestMediaFactories.linearEDRToPQ(1.0))
        let hdrSrc = try TestMediaFactories.makeHalfBuffer(width: 16, height: 8) { _ in (pq203, pq203, pq203) }
        let hdrDst = try TestMediaFactories.makeHalfBuffer(width: 16, height: 8) { _ in (0, 0, 0) }

        // 1. PQ offscreen with ghosting
        var d = DisplaySettings()
        d.scalingFilter = .pixel
        d.colorSpaceMode = .hdr10PQ
        d.effects.customMetalEnabled = true
        d.effects.customMetalIntensity = 1.0
        d.effects.lcdGhostingEnabled = true
        d.effects.ghostingIntensity = 0.8
        renderer.apply(d, edrHeadroom: 4.0)
        #expect(renderer.renderOffscreenPixelBuffer(source: hdrSrc, destination: hdrDst))
        let pqFrame1 = TestMediaFactories.readHalfPixel(hdrDst, x: 8, y: 4)
        #expect(pqFrame1.0.isFinite && pqFrame1.1.isFinite && pqFrame1.2.isFinite, "PQ frame 1 not finite: \(pqFrame1)")

        d.effects.customMetalIntensity = 0.0
        renderer.apply(d, edrHeadroom: 4.0)
        #expect(renderer.renderOffscreenPixelBuffer(source: hdrSrc, destination: hdrDst))
        let pqFrame2 = TestMediaFactories.readHalfPixel(hdrDst, x: 8, y: 4)
        #expect(pqFrame2.0.isFinite && pqFrame2.1.isFinite && pqFrame2.2.isFinite, "PQ frame 2 not finite: \(pqFrame2)")
        #expect(pqFrame2.0 > 0.05 && pqFrame2.1 > 0.05 && pqFrame2.2 > 0.05, "PQ frame 2 collapsed after NaN ghosting: \(pqFrame2)")

        // 2. Linear EDR preview with ghosting
        let texDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 16, height: 8, mipmapped: false)
        texDesc.usage = [.renderTarget, .shaderRead]
        texDesc.storageMode = .shared
        let edrTex = try #require(renderer.device.makeTexture(descriptor: texDesc))

        d.effects.customMetalIntensity = 1.0
        renderer.apply(d, edrHeadroom: 4.0)
        let cfg1 = renderer.captureFrameConfig()
        let cb1 = try #require(renderer.previewPath.withLock { pathState in
            renderer.encodeFrame(
                source: .init(hdrSrc),
                target: .init(texture: edrTex),
                scale: SIMD2<Float>(1, 1),
                timeSeconds: 0,
                config: cfg1,
                resolvedColor: (matrix: 2, primaries: 2, transfer: 1, isHDR: true),
                pathState: &pathState,
                isPreviewPath: false,
                options: .init(allowGhosting: true, encodePQForRecording: false)
            )
        })
        cb1.commit()
        cb1.waitUntilCompleted()
        var px1 = [Float16](repeating: 0, count: 4)
        edrTex.getBytes(&px1, bytesPerRow: 16 * 8, from: MTLRegionMake2D(8, 4, 1, 1), mipmapLevel: 0)
        #expect(Float(px1[0]).isFinite && Float(px1[1]).isFinite && Float(px1[2]).isFinite, "EDR frame 1 not finite: \(px1)")

        d.effects.customMetalIntensity = 0.0
        renderer.apply(d, edrHeadroom: 4.0)
        let cfg2 = renderer.captureFrameConfig()
        let cb2 = try #require(renderer.previewPath.withLock { pathState in
            renderer.encodeFrame(
                source: .init(hdrSrc),
                target: .init(texture: edrTex),
                scale: SIMD2<Float>(1, 1),
                timeSeconds: 0.016,
                config: cfg2,
                resolvedColor: (matrix: 2, primaries: 2, transfer: 1, isHDR: true),
                pathState: &pathState,
                isPreviewPath: false,
                options: .init(allowGhosting: true, encodePQForRecording: false)
            )
        })
        cb2.commit()
        cb2.waitUntilCompleted()
        var px2 = [Float16](repeating: 0, count: 4)
        edrTex.getBytes(&px2, bytesPerRow: 16 * 8, from: MTLRegionMake2D(8, 4, 1, 1), mipmapLevel: 0)
        #expect(Float(px2[0]).isFinite && Float(px2[1]).isFinite && Float(px2[2]).isFinite, "EDR frame 2 not finite: \(px2)")
        #expect(Float(px2[0]) > 0.05 && Float(px2[1]) > 0.05 && Float(px2[2]) > 0.05, "EDR frame 2 collapsed after NaN ghosting: \(px2)")
    }
}

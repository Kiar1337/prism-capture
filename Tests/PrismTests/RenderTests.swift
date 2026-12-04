import AppKit
import AVFoundation
import CoreAudio
import CoreMedia
import CoreVideo
import Testing
import UniformTypeIdentifiers
@testable import Prism

extension PrismTests {
    @Test("Aspect ratio override adjusts NDC scaling")
    func aspectRatioOverrideScaling() {
        let autoScale = MetalRenderer.computeAspectScale(
            videoWidth: 1280,
            videoHeight: 720,
            viewWidth: 1920,
            viewHeight: 1080,
            mode: .fit,
            aspectOverride: .auto
        )
        #expect(abs(autoScale.x - 1.0) < 0.001)
        #expect(abs(autoScale.y - 1.0) < 0.001)

        let forced4x3 = MetalRenderer.computeAspectScale(
            videoWidth: 1280,
            videoHeight: 720,
            viewWidth: 1920,
            viewHeight: 1080,
            mode: .fit,
            aspectOverride: .ratio4x3
        )
        // 4:3 inside 16:9 should letterbox horizontally (x = (4/3)/(16/9) = 0.75)
        #expect(abs(forced4x3.x - 0.75) < 0.001)
        #expect(abs(forced4x3.y - 1.0) < 0.001)
    }

    @Test("MetalRenderer compiles Shaders.metal and accepts quality options")
    func metalRendererCompilesShaders() {
        let renderer = MetalRenderer()
        #expect(renderer != nil)
        renderer?.setScalingFilter(.bicubic)
        renderer?.setScalingFilter(.pixel)
        renderer?.setScalingFilter(.metalFX)
        renderer?.setColorRangeOverride(.limited)
        renderer?.setColorRangeOverride(.full)
        for mode in ColorSpaceMode.allCases {
            renderer?.setColorSpaceMode(mode)
        }
        renderer?.setEDRHeadroom(2.0)
        renderer?.setCompositeFilter(.mild)
        renderer?.setCompositeFilter(.strong)
        #expect(ScalingFilter.allCases.count == 4)
        #expect(ColorRangeOverride.allCases.count == 3)
        #expect(ColorSpaceMode.allCases.count == 7)
        #expect(CompositeFilterMode.allCases.count == 3)
    }

    @Test("MetalRenderer aspect scaling and RecordingManager handle degenerate inputs safely")
    func degenerateInputGuards() async {
        let zeroVideo = MetalRenderer.computeAspectScale(
            videoWidth: 0,
            videoHeight: 1080,
            viewWidth: 1920,
            viewHeight: 1080,
            mode: .fit
        )
        #expect(zeroVideo == SIMD2<Float>(1, 1))

        let zeroView = MetalRenderer.computeAspectScale(
            videoWidth: 1920,
            videoHeight: 1080,
            viewWidth: 0,
            viewHeight: 0,
            mode: .fill
        )
        #expect(zeroView == SIMD2<Float>(1, 1))

        // Invalid directory (pointing to a regular file) must fail cleanly without crashing
        let fileAsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-not-a-dir-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: fileAsDir.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: fileAsDir) }

        let manager = RecordingManager()
        let config = RecordingConfig(customDirectory: fileAsDir)
        let didFail: Bool = await withCheckedContinuation { continuation in
            manager.startRecording(width: 1920, height: 1080, hasAudio: false, config: config) { result in
                if case .failure = result {
                    continuation.resume(returning: true)
                } else {
                    continuation.resume(returning: false)
                }
            }
        }
        #expect(didFail)
    }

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

    @Test("Anamorphic 4:3-in-16:9 mode crops pillarbox bars and stretches active image to 16:9")
    func anamorphicPillarboxCropAndStretch() throws {
        #expect(AspectRatioOverride.standardCases == [.auto, .ratio4x3, .ratio16x9, .ratio16x10])
        #expect(abs((AspectRatioOverride.anamorphic16x9.numericRatio ?? 0) - (16.0 / 9.0)) < 0.0001)
        #expect(AspectRatioOverride.anamorphic16x9.uvCropOrigin == SIMD2<Float>(0.125, 0.0))
        #expect(AspectRatioOverride.anamorphic16x9.uvCropSize == SIMD2<Float>(0.75, 1.0))

        let trimmedCrop = AspectRatioOverride.anamorphic16x9.uvCrop(overscanX: 0.02, overscanY: 0.024)
        #expect(abs(trimmedCrop.origin.x - 0.140) < 0.0005)
        #expect(abs(trimmedCrop.origin.y - 0.024) < 0.0005)
        #expect(abs(trimmedCrop.size.x - 0.720) < 0.0005)
        #expect(abs(trimmedCrop.size.y - 0.952) < 0.0005)

        let autoOverscan = AspectRatioOverride.auto.uvCrop(overscanX: 0.03, overscanY: 0.02)
        #expect(autoOverscan.origin == SIMD2<Float>(0, 0))
        #expect(autoOverscan.size == SIMD2<Float>(1, 1))

        let scale16x9 = MetalRenderer.computeAspectScale(
            videoWidth: 1280,
            videoHeight: 720,
            viewWidth: 1920,
            viewHeight: 1080,
            mode: .fit,
            aspectOverride: .anamorphic16x9
        )
        #expect(abs(scale16x9.x - 1.0) < 0.001)
        #expect(abs(scale16x9.y - 1.0) < 0.001)

        // Default overscan is off (0, 0), and custom X/Y round-trips cleanly
        let defaultPrefs = AppPreferences()
        #expect(defaultPrefs.display.overscanX == 0)
        #expect(defaultPrefs.display.overscanY == 0)

        var prefs = AppPreferences()
        prefs.display.aspectRatioOverride = .anamorphic16x9
        prefs.display.overscanX = 0.020
        prefs.display.overscanY = 0.024
        let encoded = try JSONEncoder().encode(prefs)
        let decoded = try JSONDecoder().decode(AppPreferences.self, from: encoded)
        #expect(decoded.display.aspectRatioOverride == .anamorphic16x9)
        #expect(abs(decoded.display.overscanX - 0.020) < 0.0001)
        #expect(abs(decoded.display.overscanY - 0.024) < 0.0001)

        let renderer = try #require(MetalRenderer())
        renderer.setAspectRatioOverride(.anamorphic16x9)
        renderer.setOverscan(x: 0, y: 0)
        renderer.setScalingFilter(.pixel)

        let outSize = renderer.processedOutputSize(videoWidth: 1280, videoHeight: 720)
        #expect(outSize.width == 1280)
        #expect(outSize.height == 720)

        // 128x72 (16:9) buffer with 4:3 pillarboxed active area [16..<112]:
        // left bar [0..<16] black, left active [16..<64] red, right active [64..<112] green, right bar [112..<128] black
        let width = 128
        let height = 72
        let attrs = [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        var srcBuf: CVPixelBuffer?
        var dstBuf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs, &srcBuf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs, &dstBuf) == kCVReturnSuccess)
        let src = try #require(srcBuf)
        let dst = try #require(dstBuf)

        CVPixelBufferLockBaseAddress(src, [])
        let srcBase = try #require(CVPixelBufferGetBaseAddress(src)).assumingMemoryBound(to: UInt8.self)
        let srcStride = CVPixelBufferGetBytesPerRow(src)
        for y in 0..<height {
            let row = srcBase.advanced(by: y * srcStride)
            for x in 0..<width {
                let px = x * 4
                if x < 16 || x >= 112 {
                    row[px + 0] = 0
                    row[px + 1] = 0
                    row[px + 2] = 0
                    row[px + 3] = 255
                } else if x < 64 {
                    // BGRA pure red
                    row[px + 0] = 0
                    row[px + 1] = 0
                    row[px + 2] = 255
                    row[px + 3] = 255
                } else {
                    // BGRA pure green
                    row[px + 0] = 0
                    row[px + 1] = 255
                    row[px + 2] = 0
                    row[px + 3] = 255
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(src, [])

        // Snapshot path: 128x72 output must have red at far left (x=4) and green at far right (x=123)
        let snapshot = try #require(renderer.renderSnapshotCGImage(pixelBuffer: src))
        #expect(snapshot.width == width)
        #expect(snapshot.height == height)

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

        let leftIdx = (36 * width + 4) * 4
        let rightIdx = (36 * width + 123) * 4
        #expect(rgba[leftIdx + 0] > 200 && rgba[leftIdx + 1] < 30)
        #expect(rgba[rightIdx + 1] > 200 && rgba[rightIdx + 0] < 30)

        // Offscreen recording path: same crop + stretch applied to destination CVPixelBuffer
        #expect(renderer.renderOffscreenPixelBuffer(source: src, destination: dst))
        CVPixelBufferLockBaseAddress(dst, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(dst, .readOnly) }
        let dstBase = try #require(CVPixelBufferGetBaseAddress(dst)).assumingMemoryBound(to: UInt8.self)
        let dstStride = CVPixelBufferGetBytesPerRow(dst)
        let recLeft = dstBase.advanced(by: 36 * dstStride + 4 * 4)
        let recRight = dstBase.advanced(by: 36 * dstStride + 123 * 4)
        // BGRA byte order: [B, G, R, A]
        #expect(recLeft[2] > 200 && recLeft[1] < 30)
        #expect(recRight[1] > 200 && recRight[2] < 30)
    }

    @Test("Zero-delay GPU Picture adjustments and 90-degree rotation transform render accurately")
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

    @Test("Integer scaling locks exact pixel multiples and falls back cleanly below 1x")
    func integerScalingMath() {
        // 640x480 inside 1920x1080 -> max integer factor is 2x (1280x960)
        let scale2x = MetalRenderer.computeAspectScale(
            videoWidth: 640,
            videoHeight: 480,
            viewWidth: 1920,
            viewHeight: 1080,
            mode: .integer
        )
        #expect(abs(scale2x.x - (1280.0 / 1920.0)) < 0.0005)
        #expect(abs(scale2x.y - (960.0 / 1080.0)) < 0.0005)

        // 1920x1080 inside 1280x720 (< 1x) -> falls back cleanly to Fit (1.0, 1.0)
        let scaleFallback = MetalRenderer.computeAspectScale(
            videoWidth: 1920,
            videoHeight: 1080,
            viewWidth: 1280,
            viewHeight: 720,
            mode: .integer
        )
        #expect(abs(scaleFallback.x - 1.0) < 0.001)
        #expect(abs(scaleFallback.y - 1.0) < 0.001)
    }

    @Test("MetalRenderer uses triple-buffered CAMetalLayer and records true GPU completion times")
    func swapchainAndGPUTelemetryRegressionGuard() {
        let renderer = MetalRenderer()
        #expect(renderer != nil)
        let layer = CAMetalLayer()
        renderer?.attach(metalLayer: layer)
        #expect(layer.maximumDrawableCount == 3)
        #expect(layer.presentsWithTransaction == false)
        #expect(layer.framebufferOnly == true)

        let tracker = LatencyTracker()
        tracker.recordRenderDuration(0.00125) // 1.25 ms
        tracker.recordRenderDuration(-5.0)    // invalid, ignored
        tracker.recordRenderDuration(2.5)     // out-of-range, ignored
        let snap = tracker.snapshot()
        #expect(abs(snap.renderTimeMs - 1.25) < 0.001)
    }

    @Test("MetalFX spatial upscaling filter persists cleanly and renders upscaled frames on Apple Silicon")
    func metalFXSpatialUpscalingRendersCleanly() throws {
        var display = DisplaySettings()
        display.scalingFilter = .metalFX
        let data = try JSONEncoder().encode(display)
        let decoded = try JSONDecoder().decode(DisplaySettings.self, from: data)
        #expect(decoded.scalingFilter == .metalFX)

        guard let renderer = MetalRenderer(), renderer.isMetalFXSupported else {
            return
        }
        renderer.setScalingFilter(.metalFX)

        // Create a 320x180 BGRA source frame with a bright diagonal pattern and render to a 640x360 offscreen target.
        var srcPB: CVPixelBuffer?
        let srcAttrs: [String: Any] = [
            kCVPixelBufferWidthKey as String: 320,
            kCVPixelBufferHeightKey as String: 180,
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        CVPixelBufferCreate(kCFAllocatorDefault, 320, 180, kCVPixelFormatType_32BGRA, srcAttrs as CFDictionary, &srcPB)
        let src = try #require(srcPB)
        CVPixelBufferLockBaseAddress(src, [])
        if let base = CVPixelBufferGetBaseAddress(src) {
            let bpr = CVPixelBufferGetBytesPerRow(src)
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            for y in 0..<180 {
                let row = ptr.advanced(by: y * bpr)
                for x in 0..<320 {
                    let bright: UInt8 = (x > 80 && x < 240 && y > 40 && y < 140) ? 220 : 20
                    row[x * 4 + 0] = bright
                    row[x * 4 + 1] = bright
                    row[x * 4 + 2] = bright
                    row[x * 4 + 3] = 255
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(src, [])

        var dstPB: CVPixelBuffer?
        let dstAttrs: [String: Any] = [
            kCVPixelBufferWidthKey as String: 640,
            kCVPixelBufferHeightKey as String: 360,
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        CVPixelBufferCreate(kCFAllocatorDefault, 640, 360, kCVPixelFormatType_32BGRA, dstAttrs as CFDictionary, &dstPB)
        let dst = try #require(dstPB)

        let ok = renderer.renderOffscreenPixelBuffer(source: src, destination: dst, presentationTime: .zero)
        #expect(ok == true)

        CVPixelBufferLockBaseAddress(dst, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(dst, .readOnly) }
        let base = try #require(CVPixelBufferGetBaseAddress(dst))
        let bpr = CVPixelBufferGetBytesPerRow(dst)
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        let centerOffset = 180 * bpr + 320 * 4
        let centerLuma = Int(ptr[centerOffset + 1])
        let cornerOffset = 10 * bpr + 10 * 4
        let cornerLuma = Int(ptr[cornerOffset + 1])
        #expect(centerLuma > 180)
        #expect(cornerLuma < 50)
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

    @Test("Bicubic scaling clamps taps inside overscan crop bounds without black-bar edge bleed")
    func bicubicOverscanClampsWithoutEdgeBleed() throws {
        let renderer = try #require(MetalRenderer())
        renderer.setAspectRatioOverride(.anamorphic16x9)
        renderer.setOverscan(x: 0, y: 0)
        renderer.setScalingFilter(.bicubic)

        let width = 128
        let height = 72
        let attrs = [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        var srcBuf: CVPixelBuffer?
        var dstBuf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs, &srcBuf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs, &dstBuf) == kCVReturnSuccess)
        let src = try #require(srcBuf)
        let dst = try #require(dstBuf)

        // Black pillarbox bars [0..<16] & [112..<128], solid bright white [16..<112]
        CVPixelBufferLockBaseAddress(src, [])
        let srcBase = try #require(CVPixelBufferGetBaseAddress(src)).assumingMemoryBound(to: UInt8.self)
        let srcStride = CVPixelBufferGetBytesPerRow(src)
        for y in 0..<height {
            let row = srcBase.advanced(by: y * srcStride)
            for x in 0..<width {
                let val: UInt8 = (x >= 16 && x < 112) ? 240 : 0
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
        let edgeLeftG = Int(dstBase.advanced(by: 36 * dstStride + 0 * 4)[1])
        let edgeRightG = Int(dstBase.advanced(by: 36 * dstStride + (width - 1) * 4)[1])
        #expect(edgeLeftG > 230)
        #expect(edgeRightG > 230)
    }

    // MARK: - Battle Tests (Extreme & Concurrent Edge Cases)

    @Test("Battle: MetalRenderer survives every pixel format, stacked effects, extreme dimensions, and concurrent paths")
    func battleMetalRendererFullPipelineChaos() async throws {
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

    @Test("Bicubic chroma upsampling and contrast-adaptive sharpness persist and render cleanly")
    func sharpnessAndBicubicChroma() throws {
        // 1. DisplaySettings round-trip & clamping
        let settings = DisplaySettings(
            scalingFilter: .bicubic,
            sharpness: 0.65
        )
        let data = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(DisplaySettings.self, from: data)
        #expect(abs(decoded.sharpness - 0.65) < 0.0001)

        let clampedJSON = Data(#"{"sharpness": 3.5}"#.utf8)
        let clamped = try JSONDecoder().decode(DisplaySettings.self, from: clampedJSON)
        #expect(clamped.sharpness == 1.0)

        // 2. MetalRenderer renders NV12 (Bicubic chroma + Sharpness) and BGRA (Sharpness)
        let renderer = try #require(MetalRenderer())
        let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]]

        var nv12Buf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(
            kCFAllocatorDefault, 160, 120,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            attrs as CFDictionary, &nv12Buf
        ) == kCVReturnSuccess)
        let nv12 = try #require(nv12Buf)
        CVPixelBufferLockBaseAddress(nv12, [])
        if let yBase = CVPixelBufferGetBaseAddressOfPlane(nv12, 0),
           let uvBase = CVPixelBufferGetBaseAddressOfPlane(nv12, 1) {
            let yStride = CVPixelBufferGetBytesPerRowOfPlane(nv12, 0)
            let uvStride = CVPixelBufferGetBytesPerRowOfPlane(nv12, 1)
            for row in 0..<120 {
                let yPtr = yBase.advanced(by: row * yStride).assumingMemoryBound(to: UInt8.self)
                for col in 0..<160 {
                    yPtr[col] = (col + row < 140) ? 200 : 40
                }
            }
            for row in 0..<60 {
                let uvPtr = uvBase.advanced(by: row * uvStride).assumingMemoryBound(to: UInt8.self)
                for col in 0..<80 {
                    uvPtr[col * 2] = 90
                    uvPtr[col * 2 + 1] = (col < 40) ? 220 : 60
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(nv12, [])

        var bgraBuf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(
            kCFAllocatorDefault, 160, 120,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary, &bgraBuf
        ) == kCVReturnSuccess)
        let bgra = try #require(bgraBuf)
        CVPixelBufferLockBaseAddress(bgra, [])
        if let base = CVPixelBufferGetBaseAddress(bgra) {
            let stride = CVPixelBufferGetBytesPerRow(bgra)
            for row in 0..<120 {
                let ptr = base.advanced(by: row * stride).assumingMemoryBound(to: UInt8.self)
                for col in 0..<160 {
                    let bright: UInt8 = (col > row) ? 240 : 20
                    ptr[col * 4] = bright
                    ptr[col * 4 + 1] = bright / 2
                    ptr[col * 4 + 2] = 255 - bright / 2
                    ptr[col * 4 + 3] = 255
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(bgra, [])

        var outBuf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(
            kCFAllocatorDefault, 320, 240,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary, &outBuf
        ) == kCVReturnSuccess)
        let dst = try #require(outBuf)

        func readBGRA(_ pb: CVPixelBuffer) -> [UInt8] {
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
            let w = CVPixelBufferGetWidth(pb)
            let h = CVPixelBufferGetHeight(pb)
            let stride = CVPixelBufferGetBytesPerRow(pb)
            guard let base = CVPixelBufferGetBaseAddress(pb) else { return [] }
            var out = [UInt8](repeating: 0, count: w * h * 4)
            for row in 0..<h {
                let src = base.advanced(by: row * stride).assumingMemoryBound(to: UInt8.self)
                _ = out.withUnsafeMutableBufferPointer { dstPtr in
                    memcpy(dstPtr.baseAddress!.advanced(by: row * w * 4), src, w * 4)
                }
            }
            return out
        }

        // Compare sharpness 0 vs 0.75 on NV12: edge changes, flat regions unchanged, no halo beyond ±0.04.
        renderer.apply(DisplaySettings(scalingFilter: .bicubic, sharpness: 0.0), edrHeadroom: 1.0)
        #expect(renderer.renderOffscreenPixelBuffer(source: nv12, destination: dst))
        let nv12BasePixels = readBGRA(dst)

        renderer.apply(DisplaySettings(scalingFilter: .bicubic, sharpness: 0.75), edrHeadroom: 1.0)
        #expect(renderer.renderOffscreenPixelBuffer(source: nv12, destination: dst))
        let nv12SharpPixels = readBGRA(dst)

        var edgeDiffCount = 0
        for row in 20..<220 {
            for col in 20..<300 {
                let idx = (row * 320 + col) * 4
                let dR = abs(Int(nv12SharpPixels[idx + 2]) - Int(nv12BasePixels[idx + 2]))
                if abs(col - row) <= 8 && dR >= 3 {
                    edgeDiffCount += 1
                }
            }
        }
        #expect(edgeDiffCount >= 10)

        // Flat regions far from the diagonal edge and chroma split should be unchanged (within ±2/255).
        for (row, col) in [(20, 280), (220, 20)] {
            let idx = (row * 320 + col) * 4
            for ch in 0..<3 {
                #expect(abs(Int(nv12SharpPixels[idx + ch]) - Int(nv12BasePixels[idx + ch])) <= 2)
            }
        }

        // BGRA sharpness 0 vs 0.60: edge changes, flat regions unchanged, and no channel halos beyond ±0.04 (+GPU tol).
        renderer.apply(DisplaySettings(scalingFilter: .bicubic, sharpness: 0.0), edrHeadroom: 1.0)
        #expect(renderer.renderOffscreenPixelBuffer(source: bgra, destination: dst))
        let bgraBasePixels = readBGRA(dst)

        renderer.apply(DisplaySettings(scalingFilter: .bicubic, sharpness: 0.60), edrHeadroom: 1.0)
        #expect(renderer.renderOffscreenPixelBuffer(source: bgra, destination: dst))
        let bgraSharpPixels = readBGRA(dst)

        var bgraEdgeDiff = 0
        for row in 20..<220 {
            for col in 20..<300 {
                let idx = (row * 320 + col) * 4
                let dB = abs(Int(bgraSharpPixels[idx]) - Int(bgraBasePixels[idx]))
                if abs(col - row) <= 8 && dB >= 3 {
                    bgraEdgeDiff += 1
                }
            }
        }
        #expect(bgraEdgeDiff > 50)
        for (row, col) in [(20, 280), (220, 20)] {
            let idx = (row * 320 + col) * 4
            for ch in 0..<3 {
                #expect(abs(Int(bgraSharpPixels[idx + ch]) - Int(bgraBasePixels[idx + ch])) <= 2)
            }
        }
        // Check halo bound along the diagonal edge: sharpened value stays within 3x3 base neighbor min/max ± (0.04 * 255 + 4).
        let haloAllowance = Int((0.04 * 255.0).rounded()) + 4
        for row in 40..<200 {
            let col = row
            var chMin = [255, 255, 255]
            var chMax = [0, 0, 0]
            for dr in -2...2 {
                for dc in -2...2 {
                    let nIdx = ((row + dr) * 320 + (col + dc)) * 4
                    for ch in 0..<3 {
                        chMin[ch] = min(chMin[ch], Int(bgraBasePixels[nIdx + ch]))
                        chMax[ch] = max(chMax[ch], Int(bgraBasePixels[nIdx + ch]))
                    }
                }
            }
            let cIdx = (row * 320 + col) * 4
            for ch in 0..<3 {
                let v = Int(bgraSharpPixels[cIdx + ch])
                #expect(v >= max(0, chMin[ch] - haloAllowance))
                #expect(v <= min(255, chMax[ch] + haloAllowance))
            }
        }
    }

    @Test("Stage A NV12 chroma matches direct Pixel path when Pixel filter + Blend deinterlace is active")
    func stageANV12PixelChromaParity() throws {
        guard let renderer = MetalRenderer() else { return }

        let attrs: [String: Any] = [kCVPixelBufferMetalCompatibilityKey as String: true]
        var nv12Buf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(
            kCFAllocatorDefault, 160, 120,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            attrs as CFDictionary, &nv12Buf
        ) == kCVReturnSuccess)
        let nv12 = try #require(nv12Buf)
        CVPixelBufferLockBaseAddress(nv12, [])
        if let yBase = CVPixelBufferGetBaseAddressOfPlane(nv12, 0),
           let uvBase = CVPixelBufferGetBaseAddressOfPlane(nv12, 1) {
            let yStride = CVPixelBufferGetBytesPerRowOfPlane(nv12, 0)
            let uvStride = CVPixelBufferGetBytesPerRowOfPlane(nv12, 1)
            for row in 0..<120 {
                let yPtr = yBase.advanced(by: row * yStride).assumingMemoryBound(to: UInt8.self)
                for col in 0..<160 {
                    yPtr[col] = 160
                }
            }
            for row in 0..<60 {
                let uvPtr = uvBase.advanced(by: row * uvStride).assumingMemoryBound(to: UInt8.self)
                for col in 0..<80 {
                    // Alternating vertical chroma stripes (identical across rows so Blend deinterlace is a no-op).
                    let stripe = (col / 2) % 2 == 0
                    uvPtr[col * 2] = stripe ? 60 : 210
                    uvPtr[col * 2 + 1] = stripe ? 210 : 60
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(nv12, [])

        var outBuf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(
            kCFAllocatorDefault, 160, 120,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary, &outBuf
        ) == kCVReturnSuccess)
        let dst = try #require(outBuf)

        func readBGRA(_ pb: CVPixelBuffer) -> [UInt8] {
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
            let w = CVPixelBufferGetWidth(pb)
            let h = CVPixelBufferGetHeight(pb)
            let stride = CVPixelBufferGetBytesPerRow(pb)
            guard let base = CVPixelBufferGetBaseAddress(pb) else { return [] }
            var out = [UInt8](repeating: 0, count: w * h * 4)
            for row in 0..<h {
                let src = base.advanced(by: row * stride).assumingMemoryBound(to: UInt8.self)
                _ = out.withUnsafeMutableBufferPointer { dstPtr in
                    memcpy(dstPtr.baseAddress!.advanced(by: row * w * 4), src, w * 4)
                }
            }
            return out
        }

        renderer.apply(DisplaySettings(deinterlaceMode: .off, scalingFilter: .pixel), edrHeadroom: 1.0)
        #expect(renderer.renderOffscreenPixelBuffer(source: nv12, destination: dst))
        let directPixels = readBGRA(dst)

        renderer.apply(DisplaySettings(deinterlaceMode: .blend, scalingFilter: .pixel), edrHeadroom: 1.0)
        #expect(renderer.renderOffscreenPixelBuffer(source: nv12, destination: dst))
        let stageAPixels = readBGRA(dst)

        var maxDiff = 0
        for i in 0..<directPixels.count {
            maxDiff = max(maxDiff, abs(Int(directPixels[i]) - Int(stageAPixels[i])))
        }
        #expect(maxDiff <= 1)
    }
}

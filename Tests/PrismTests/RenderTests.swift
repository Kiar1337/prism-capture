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

    /// Holds every pipeline build of `renderer` back until `open()`, like a combination macOS has never built.
    /// Lets them through after 5 s, so that a frame waiting for a build fails the test instead of hanging it.
    private final class PipelineBuildGate: Sendable {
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

    /// Three looks whose pipelines nothing prepares at start-up.
    private static func looksNeedingNewPipelines() -> [DisplaySettings] {
        var bright = DisplaySettings()
        bright.effects.pictureEnabled = true
        bright.effects.pictureBrightness = 0.2
        var scanlines = bright
        scanlines.effects.crtScanlinesEnabled = true
        var everything = scanlines
        everything.effects.crtPhosphorEnabled = true
        everything.deinterlaceMode = .bob
        everything.compositeFilter = .strong
        return [bright, scanlines, everything]
    }

    @Test("Preview keeps the previous settings while new pipelines build, then shows the newest")
    func previewKeepsPreviousSettingsWhilePipelinesBuild() async throws {
        let renderer = try #require(MetalRenderer())
        let layer = CAMetalLayer()
        layer.drawableSize = CGSize(width: 64, height: 64)
        renderer.attach(metalLayer: layer)
        layer.displaySyncEnabled = false
        let pixelBuffer = try Self.makeBGRABuffer(width: 32, height: 32) { _ in (128, 128, 128) }
        func drawn() -> DisplaySettings? { renderer.previewPath.withLock { $0.lastDrawnConfig?.display } }

        let before = DisplaySettings()
        renderer.apply(before, edrHeadroom: 1)
        _ = renderer.render(pixelBuffer: pixelBuffer)
        #expect(drawn() == before)

        let gate = PipelineBuildGate(renderer)
        for look in Self.looksNeedingNewPipelines() {
            renderer.apply(look, edrHeadroom: 1)
            _ = renderer.render(pixelBuffer: pixelBuffer)
            #expect(drawn() == before)
        }
        gate.open()
        let newest = try #require(Self.looksNeedingNewPipelines().last)
        let boxed = UncheckedSendableBox(pixelBuffer)
        #expect(await waitUntil {
            _ = renderer.render(pixelBuffer: boxed.value)
            return renderer.previewPath.withLock { $0.lastDrawnConfig?.display == newest && $0.pipelineBuild == nil }
        })
    }

    @Test(
        "Recordings and replays keep the previous look while new pipelines build, then get the newest",
        arguments: [kCVPixelFormatType_32BGRA, kCVPixelFormatType_64RGBAHalf],
        [MetalRenderer.OffscreenOutputKind.recording, .replay]
    )
    func offscreenOutputKeepsPreviousLookWhilePipelinesBuild(
        format: OSType,
        kind: MetalRenderer.OffscreenOutputKind
    ) async throws {
        let isHDR = format == kCVPixelFormatType_64RGBAHalf
        let looks = Self.looksNeedingNewPipelines().map { look in
            var look = look
            look.colorSpaceMode = isHDR ? .hdr10PQ : .rec709
            return look
        }
        let source = try Self.makeBGRABuffer(width: 64, height: 64) { _ in (90, 120, 150) }
        func makeTarget() throws -> CVPixelBuffer {
            isHDR
                ? try Self.makeHalfBuffer(width: 64, height: 64) { _ in (0, 0, 0) }
                : try Self.makeBGRABuffer(width: 64, height: 64) { _ in (0, 0, 0) }
        }
        func bytes(_ buffer: CVPixelBuffer) throws -> Data {
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let base = try #require(CVPixelBufferGetBaseAddress(buffer))
            return Data(bytes: base, count: CVPixelBufferGetBytesPerRow(buffer) * 64)
        }

        let reference = try #require(MetalRenderer())
        let expected = try looks.map { look in
            reference.apply(look, edrHeadroom: 1)
            let target = try makeTarget()
            #expect(reference.renderOffscreenPixelBuffer(source: source, destination: target, outputKind: kind))
            return try bytes(target)
        }
        #expect(Set(expected).count == looks.count)

        let renderer = try #require(MetalRenderer())
        func draw() async throws -> Data {
            let target = try makeTarget()
            #expect(await withCheckedContinuation { continuation in
                let submitted = renderer.encodeOffscreenPixelBuffer(
                    source: source, destination: target, outputKind: kind
                ) { continuation.resume(returning: $0) }
                if !submitted { continuation.resume(returning: false) }
            })
            return try bytes(target)
        }

        // The first frame already has the right look, and isn't offered before it can be drawn.
        let target = try makeTarget()
        let firstGate = PipelineBuildGate(renderer)
        renderer.apply(looks[0], edrHeadroom: 1)
        #expect(!renderer.isReadyForFirstFrame(source: source, destination: target, outputKind: kind))
        firstGate.open()
        let boxed = UncheckedSendableBox((source: source, target: target))
        #expect(await waitUntil {
            renderer.isReadyForFirstFrame(source: boxed.value.source, destination: boxed.value.target, outputKind: kind)
        })
        #expect(try await draw() == expected[0])

        let gate = PipelineBuildGate(renderer)
        for look in looks[1...] {
            renderer.apply(look, edrHeadroom: 1)
            #expect(try await draw() == expected[0])
        }
        gate.open()
        let path = kind == .replay ? renderer.replayPath : renderer.recordingPath
        #expect(await waitUntil {
            path.withLock { $0.pipelineBuild?.group.wait(timeout: .now()) == .success }
        })
        #expect(try await draw() == expected[2])

        // A new recording never starts with the look of the one before.
        let laterGate = PipelineBuildGate(renderer)
        var other = looks[0]
        other.effects.monochromeEnabled = true
        other.effects.crtPhosphorEnabled = true
        renderer.apply(other, edrHeadroom: 1)
        if kind == .replay { renderer.resetReplayTemporalState() } else { renderer.resetRecordingTemporalState() }
        #expect(!renderer.isReadyForFirstFrame(source: source, destination: target, outputKind: kind))
        laterGate.open()
    }

    @Test("A failed pipeline build ends the wait for it and leaves the next settings usable")
    func failedPipelineBuildDoesNotKeepOldLook() async throws {
        let renderer = try #require(MetalRenderer())
        let looks = Self.looksNeedingNewPipelines()
        let source = UncheckedSendableBox(try Self.makeBGRABuffer(width: 64, height: 64) { _ in (90, 120, 150) })
        let target = UncheckedSendableBox(try Self.makeBGRABuffer(width: 64, height: 64) { _ in (0, 0, 0) })
        @Sendable func submit() -> Bool {
            renderer.encodeOffscreenPixelBuffer(source: source.value, destination: target.value) { _ in }
        }

        renderer.apply(looks[0], edrHeadroom: 1)
        #expect(submit())
        renderer.testPipelineBuildHook.withLock { $0 = { throw CancellationError() } }
        renderer.apply(looks[1], edrHeadroom: 1)
        #expect(await waitUntil { !submit() })
        #expect(!submit())
        #expect(renderer.recordingPath.withLock { $0.lastDrawnConfig?.display == looks[1] })

        renderer.apply(looks[0], edrHeadroom: 1)
        #expect(submit())
        renderer.testPipelineBuildHook.withLock { $0 = nil }
        renderer.apply(looks[1], edrHeadroom: 1)
        #expect(await waitUntil {
            submit() && renderer.recordingPath.withLock { $0.lastDrawnConfig?.display == looks[1] }
        })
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

        let renderer = try #require(MetalRenderer())
        guard renderer.isMetalFXSupported else {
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

    // MARK: - Stress & Edge Case Tests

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
        let renderer = try #require(MetalRenderer())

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

    @Test("HDR screenshots preserve 16-bit/10-bit PQ dynamic range across PNG, HEIC, and JPEG")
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
    }

    @Test("SDR screenshots remain standard 8-bit SDR across PNG, HEIC, and JPEG")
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

    @Test("T4 regression: custom .metal shaders receive full CustomEffectUniforms (intensity, time, resolution)")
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

    @Test("T6 regression: CRT Phosphor 0-32 gray ramp is monotonically non-decreasing at 50% and 100% in SDR")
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

    @Test("T15 regression: chroma edge aligns identically between packed 2vuy and planar 420v formats")
    func chromaEdgeAlignsBetweenPackedAndPlanarYUV() throws {
        let renderer = try #require(MetalRenderer())
        renderer.setScalingFilter(.smooth)
        renderer.setEffectSettings(EffectSettings())

        let width = 64
        let height = 32
        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        var uyvyBuf: CVPixelBuffer?
        var nv12Buf: CVPixelBuffer?
        var dstUYVYBuf: CVPixelBuffer?
        var dstNV12Buf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_422YpCbCr8, attrs as CFDictionary, &uyvyBuf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs as CFDictionary, &nv12Buf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &dstUYVYBuf) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &dstNV12Buf) == kCVReturnSuccess)

        let uyvy = try #require(uyvyBuf)
        let nv12 = try #require(nv12Buf)
        let dstUYVY = try #require(dstUYVYBuf)
        let dstNV12 = try #require(dstNV12Buf)

        // Left half neutral gray (Y=128, Cb=128, Cr=128), right half red chroma (Y=128, Cb=90, Cr=240) starting at x=32 (pair 16).
        CVPixelBufferLockBaseAddress(uyvy, [])
        let uBase = try #require(CVPixelBufferGetBaseAddress(uyvy)).assumingMemoryBound(to: UInt8.self)
        let uStride = CVPixelBufferGetBytesPerRow(uyvy)
        for y in 0..<height {
            let row = uBase.advanced(by: y * uStride)
            for pair in 0..<(width / 2) {
                let isRed = pair >= 16
                row[pair * 4 + 0] = isRed ? 90 : 128  // Cb
                row[pair * 4 + 1] = 128               // Y0
                row[pair * 4 + 2] = isRed ? 240 : 128 // Cr
                row[pair * 4 + 3] = 128               // Y1
            }
        }
        CVPixelBufferUnlockBaseAddress(uyvy, [])

        CVPixelBufferLockBaseAddress(nv12, [])
        let yBase = try #require(CVPixelBufferGetBaseAddressOfPlane(nv12, 0)).assumingMemoryBound(to: UInt8.self)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(nv12, 0)
        let uvBase = try #require(CVPixelBufferGetBaseAddressOfPlane(nv12, 1)).assumingMemoryBound(to: UInt8.self)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(nv12, 1)
        for y in 0..<height {
            memset(yBase.advanced(by: y * yStride), 128, width)
        }
        for y in 0..<(height / 2) {
            let row = uvBase.advanced(by: y * uvStride)
            for pair in 0..<(width / 2) {
                let isRed = pair >= 16
                row[pair * 2 + 0] = isRed ? 90 : 128
                row[pair * 2 + 1] = isRed ? 240 : 128
            }
        }
        CVPixelBufferUnlockBaseAddress(nv12, [])

        #expect(renderer.renderOffscreenPixelBuffer(source: uyvy, destination: dstUYVY))
        #expect(renderer.renderOffscreenPixelBuffer(source: nv12, destination: dstNV12))

        CVPixelBufferLockBaseAddress(dstUYVY, .readOnly)
        CVPixelBufferLockBaseAddress(dstNV12, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(dstUYVY, .readOnly)
            CVPixelBufferUnlockBaseAddress(dstNV12, .readOnly)
        }
        let rUYVY = try #require(CVPixelBufferGetBaseAddress(dstUYVY)).assumingMemoryBound(to: UInt8.self)
            .advanced(by: 16 * CVPixelBufferGetBytesPerRow(dstUYVY))
        let rNV12 = try #require(CVPixelBufferGetBaseAddress(dstNV12)).assumingMemoryBound(to: UInt8.self)
            .advanced(by: 16 * CVPixelBufferGetBytesPerRow(dstNV12))

        for x in 28...36 {
            let redUYVY = Int(rUYVY[x * 4 + 2])
            let redNV12 = Int(rNV12[x * 4 + 2])
            #expect(abs(redUYVY - redNV12) <= 4, "Chroma edge mismatch at x=\(x): 2vuy R=\(redUYVY) vs 420v R=\(redNV12)")
        }
    }

    @Test("T16 regression: CRT scanlines rotate onto the vertical axis in 90-degree TATE mode")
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

    @Test("Q3 regression: KeyedSingleFlight compiles distinct keys concurrently and deduplicates identical keys")
    func keyedSingleFlightDeduplicatesPerKeyWithoutBlockingOthers() {
        let flight = MetalRenderer.KeyedSingleFlight<String, Int>()
        let keyAEntered = DispatchSemaphore(value: 0)
        let releaseKeyA = DispatchSemaphore(value: 0)
        let buildCountA = OSAllocatedUnfairLock(initialState: 0)
        let buildCountB = OSAllocatedUnfairLock(initialState: 0)
        let doneGroup = DispatchGroup()

        let resultA1 = OSAllocatedUnfairLock<Int?>(initialState: nil)
        let resultA2 = OSAllocatedUnfairLock<Int?>(initialState: nil)

        doneGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let v = flight.getOrBuild(for: "A") {
                buildCountA.withLock { $0 += 1 }
                keyAEntered.signal()
                releaseKeyA.wait()
                return 42
            }
            resultA1.withLock { $0 = v }
            doneGroup.leave()
        }

        #expect(keyAEntered.wait(timeout: .now() + 2) == .success)

        // Second request for "A" should wait for the first build and share result without rebuilding.
        doneGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let v = flight.getOrBuild(for: "A") {
                buildCountA.withLock { $0 += 1 }
                return 99
            }
            resultA2.withLock { $0 = v }
            doneGroup.leave()
        }

        // Distinct key "B" MUST complete immediately while "A" is blocked.
        let valueB = flight.getOrBuild(for: "B") {
            buildCountB.withLock { $0 += 1 }
            return 7
        }
        #expect(valueB == 7)
        #expect(buildCountB.withLock { $0 } == 1)

        releaseKeyA.signal()
        #expect(doneGroup.wait(timeout: .now() + 2) == .success)
        #expect(resultA1.withLock { $0 } == 42)
        #expect(resultA2.withLock { $0 } == 42)
        #expect(buildCountA.withLock { $0 } == 1)
    }

    @Test("Q4 regression: 8-bit full-range 420f neutral grey (128,128,128) decodes with zero pink tint")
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

    @Test("Q5 regression: custom .cube LUT preserves 16-bit float precision (0.1234 within 1e-3)")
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

    @Test("P8 regression: Swift and C sizes match for RenderUniforms, CustomEffectUniforms, and CustomEffectHDRExtension")
    func shaderUniformTypesMatchCSizes() {
        #expect(MemoryLayout<RenderUniforms>.stride == Int(prism_render_uniforms_c_size()))
        #expect(MemoryLayout<CustomEffectUniforms>.stride == Int(prism_custom_effect_uniforms_c_size()))
        #expect(MemoryLayout<CustomEffectHDRExtension>.stride == Int(prism_custom_effect_hdr_extension_c_size()))
        #expect(MemoryLayout<RenderUniforms>.size == 176)
        #expect(MemoryLayout<CustomEffectUniforms>.size == 16)
        #expect(MemoryLayout<CustomEffectHDRExtension>.size == 16)
    }

    @Test("P5 regression: forceSDR snapshot tone-maps HDR10 PQ 203-nit grey to 8-bit SDR sRGB/P3")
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

    @Test("P1 regression: PipelineArchiveStore persists pipelines across reloads, recovers corrupt files, and keys by build")
    func pipelineArchiveStorePersistsAndRecovers() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("prism-archive-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        // 1. Key changes when buildVersion changes.
        let keyA = PipelineArchiveStore.computeArchiveKey(buildVersion: "19", deviceName: "GPU", registryID: 1, osVersion: "macOS 27")
        let keyB = PipelineArchiveStore.computeArchiveKey(buildVersion: "20", deviceName: "GPU", registryID: 1, osVersion: "macOS 27")
        #expect(keyA != keyB)

        // 2. Round-trip persist a real Metal pipeline and confirm `.failOnBinaryArchiveMiss` hits on reload.
        let store1 = try #require(PipelineArchiveStore(device: device, directory: tempDir, buildVersion: "19", osVersion: "test-os"))
        let renderer = try #require(MetalRenderer(archiveStore: store1))
        let displayKey = MetalRenderer.DisplayPipelineKey(
            pixelFormat: .bgr10a2Unorm,
            filterMode: ScalingFilter.bicubic.rawValue,
            hasColorConv: false,
            hasEffects: false,
            crtScanlines: false,
            crtPhosphor: false,
            hasTransform: false,
            hasSharpness: false,
            directYUV: false
        )
        #expect(renderer.displayPipeline(for: displayKey) != nil)
        store1.flushSync(timeout: 5.0)
        #expect(fm.fileExists(atPath: store1.archiveURL.path))

        let store2 = try #require(PipelineArchiveStore(device: device, directory: tempDir, buildVersion: "19", osVersion: "test-os"))
        let archive2 = try #require(store2.archive)
        let constants = MTLFunctionConstantValues()
        var zeroUint: UInt32 = 0
        var falseBool = false
        constants.setConstantValue(&zeroUint, type: .uint, index: Int(PRISM_FC_DEINTERLACE_MODE))
        constants.setConstantValue(&zeroUint, type: .uint, index: Int(PRISM_FC_COMPOSITE_MODE))
        constants.setConstantValue(&zeroUint, type: .uint, index: Int(PRISM_FC_FILTER_MODE))
        constants.setConstantValue(&falseBool, type: .bool, index: Int(PRISM_FC_HAS_COLOR_CONV))
        constants.setConstantValue(&falseBool, type: .bool, index: Int(PRISM_FC_HAS_EFFECTS))
        constants.setConstantValue(&falseBool, type: .bool, index: Int(PRISM_FC_CRT_SCANLINES))
        constants.setConstantValue(&falseBool, type: .bool, index: Int(PRISM_FC_CRT_PHOSPHOR))
        constants.setConstantValue(&falseBool, type: .bool, index: Int(PRISM_FC_HAS_TRANSFORM))
        constants.setConstantValue(&falseBool, type: .bool, index: Int(PRISM_FC_HAS_SHARPNESS))
        let fragFn = try renderer.shaderLibrary.makeFunction(name: "fragmentDisplayRGB", constantValues: constants)
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = renderer.vertexFunction
        desc.fragmentFunction = fragFn
        desc.colorAttachments[0].pixelFormat = .bgr10a2Unorm
        desc.binaryArchives = [archive2]
        let hitPSO = try device.makeRenderPipelineState(descriptor: desc, options: .failOnBinaryArchiveMiss, reflection: nil)
        #expect(hitPSO.device.registryID == device.registryID)

        // 3. Corrupt / zero-byte archive file is replaced cleanly with no error escaping.
        let corruptURL = tempDir.appendingPathComponent("pipelines-\(PipelineArchiveStore.computeArchiveKey(buildVersion: "99", deviceName: device.name, registryID: device.registryID, osVersion: "test-os")).metallib")
        try Data("not a valid metallib".utf8).write(to: corruptURL)
        let recoveredStore = try #require(PipelineArchiveStore(device: device, directory: tempDir, buildVersion: "99", osVersion: "test-os"))
        #expect(recoveredStore.archive != nil)
        #expect(!fm.fileExists(atPath: corruptURL.path))
    }

    @Test("Preview render with VSync on reports its GPU time without tripping the VSync buildup guard")
    @MainActor
    func previewRenderWithVSyncReportsGPUTime() throws {
        let renderer = try #require(MetalRenderer(useDefaultArchive: false))
        let layer = CAMetalLayer()
        layer.device = renderer.device
        layer.pixelFormat = .bgr10a2Unorm
        layer.drawableSize = CGSize(width: 64, height: 64)
        layer.displaySyncEnabled = true
        renderer.attach(metalLayer: layer)

        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            64,
            64,
            kCVPixelFormatType_32BGRA,
            [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
            &pb
        )
        let src = try #require(status == kCVReturnSuccess ? pb : nil)

        let gpuDone = OSAllocatedUnfairLock<Double?>(initialState: nil)
        let presentedFired = OSAllocatedUnfairLock(initialState: false)
        let elapsed = renderer.render(
            pixelBuffer: src,
            arrivalMediaTime: CACurrentMediaTime(),
            onGPUCompleted: { duration in
                gpuDone.withLock { $0 = duration }
            },
            onPresented: { _, _ in
                presentedFired.withLock { $0 = true }
            }
        )
        #expect(elapsed != nil)
        #expect(renderer.rendererDiagnostics().vsyncSkips == 0)

        let deadline = Date().addingTimeInterval(2.0)
        while gpuDone.withLock({ $0 }) == nil && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        let duration = gpuDone.withLock { $0 }
        #expect(duration != nil && (duration ?? -1).isFinite && (duration ?? -1) >= 0)
        _ = presentedFired.withLock { $0 }
    }

    // MARK: - P6 Option A HDR Effects & Custom Shader Tests

    private static func makeHalfBuffer(width: Int, height: Int, fill: (Int) -> (Float, Float, Float)) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_64RGBAHalf,
            [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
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
                let (r, g, b) = fill(x)
                row[x * 4 + 0] = Float16(r)
                row[x * 4 + 1] = Float16(g)
                row[x * 4 + 2] = Float16(b)
                row[x * 4 + 3] = Float16(1.0)
            }
        }
        return buffer
    }

    private static func readHalfPixel(_ buffer: CVPixelBuffer, x: Int, y: Int) -> (Float, Float, Float) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let row = CVPixelBufferGetBaseAddress(buffer)!.advanced(by: y * CVPixelBufferGetBytesPerRow(buffer)).assumingMemoryBound(to: Float16.self)
        return (Float(row[x * 4 + 0]), Float(row[x * 4 + 1]), Float(row[x * 4 + 2]))
    }

    private static func pqToSDRReferred(_ pq: Float) -> Float {
        let m1 = 2610.0 / 16384.0
        let m2 = (2523.0 / 4096.0) * 128.0
        let c1 = 3424.0 / 4096.0
        let c2 = (2413.0 / 4096.0) * 32.0
        let c3 = (2392.0 / 4096.0) * 32.0
        let v = pow(min(max(Double(pq), 0.0), 1.0), 1.0 / m2)
        let nits01 = pow(max(v - c1, 0.0) / max(c2 - c3 * v, 1e-12), 1.0 / m1)
        let edr = nits01 * (10000.0 / 203.0)
        return Float(edr <= 0.0031308 ? edr * 12.92 : 1.055 * pow(edr, 1.0 / 2.4) - 0.055)
    }

    private static func srgbToPQ(_ srgb: Float) -> Float {
        let s = min(max(Double(srgb), 0.0), 1.0)
        let lin = s <= 0.04045 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
        let nits01 = min(max(lin * (203.0 / 10000.0), 0.0), 1.0)
        let m1 = 2610.0 / 16384.0
        let m2 = (2523.0 / 4096.0) * 128.0
        let c1 = 3424.0 / 4096.0
        let c2 = (2413.0 / 4096.0) * 32.0
        let c3 = (2392.0 / 4096.0) * 32.0
        let y = pow(nits01, m1)
        return Float(pow((c1 + c2 * y) / (1.0 + c3 * y), m2))
    }

    @Test("P6 regression: HDR Picture identity preserves full 0-4000 nit PQ ramp unclipped")
    func hdrPictureIdentityPreservesFullPQRamp() throws {
        let renderer = try #require(MetalRenderer(useDefaultArchive: false))
        let pqSteps: [Float] = [0.10, 0.35, 0.58069, 0.75183, 0.90257] // up to 4000 nits
        let src = try Self.makeHalfBuffer(width: 40, height: 8) { x in
            let v = pqSteps[min(x / 8, pqSteps.count - 1)]
            return (v, v, v)
        }
        let dstOff = try Self.makeHalfBuffer(width: 40, height: 8) { _ in (0, 0, 0) }
        let dstOn = try Self.makeHalfBuffer(width: 40, height: 8) { _ in (0, 0, 0) }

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
            let a = Self.readHalfPixel(dstOff, x: x, y: 4)
            let b = Self.readHalfPixel(dstOn, x: x, y: 4)
            #expect(abs(a.0 - b.0) <= 0.002, "step \(i): off=\(a.0) on=\(b.0)")
            #expect(abs(a.1 - b.1) <= 0.002)
            #expect(abs(a.2 - b.2) <= 0.002)
        }
    }

    @Test("P6 regression: SDR and HDR Picture adjustments match within 1/255 below diffuse white and keep highlights > 203 nits")
    func hdrAndSDRPictureAdjustmentsMatchWithinOneLevel() throws {
        let renderer = try #require(MetalRenderer(useDefaultArchive: false))
        let sdrLevels: [Float] = [0.10, 0.25, 0.45, 0.65]
        let pqLevels: [Float] = sdrLevels.map(Self.srgbToPQ) + [0.75183] // 5th band = 1000 nits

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
        let hdrSrc = try Self.makeHalfBuffer(width: 40, height: 8) { x in
            let v = pqLevels[min(x / 8, pqLevels.count - 1)]
            return (v, v, v)
        }
        let hdrDst = try Self.makeHalfBuffer(width: 40, height: 8) { _ in (0, 0, 0) }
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
            let hdrVal = Self.pqToSDRReferred(Self.readHalfPixel(hdrDst, x: x, y: 4).0)
            #expect(abs(hdrVal - sdrVal) <= (1.0 / 255.0 + 0.001), "band \(i): hdr=\(hdrVal) sdr=\(sdrVal)")
        }

        // 1000-nit highlight remains well above diffuse white (0.5807 PQ)
        let hi = Self.readHalfPixel(hdrDst, x: 4 * 8 + 4, y: 4).0
        #expect(hi > 0.65, "Expected 1000-nit highlight > 0.65 PQ, got \(hi)")
    }

    @Test("P6 regression: HDR .cube LUT preserves highlights above 203 nits")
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

        let src = try Self.makeHalfBuffer(width: 16, height: 8) { x in
            x < 8 ? (0.58069, 0.58069, 0.58069) : (0.75183, 0.75183, 0.75183)
        }
        let dst = try Self.makeHalfBuffer(width: 16, height: 8) { _ in (0, 0, 0) }
        var d = DisplaySettings()
        d.scalingFilter = .pixel
        d.colorSpaceMode = .hdr10PQ
        d.effects.customCubeEnabled = true
        d.effects.customCubeIntensity = 1.0
        renderer.apply(d, edrHeadroom: 1.0)
        #expect(renderer.renderOffscreenPixelBuffer(source: src, destination: dst))

        let hi = Self.readHalfPixel(dst, x: 12, y: 4)
        #expect(hi.0 > 0.72, "Expected 1000-nit R > 0.72 PQ, got \(hi.0)")
        #expect(hi.0 > hi.1 && hi.1 > hi.2, "Expected warm tint R > G > B, got \(hi)")
    }

    @Test("P6 regression: Custom .metal shaders run in HDR and receive optional buffer(1) HDR metadata")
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

        let hdrSrc = try Self.makeHalfBuffer(width: 16, height: 8) { _ in (0.75183, 0.0, 0.0) }
        let hdrDst = try Self.makeHalfBuffer(width: 16, height: 8) { _ in (0, 0, 0) }
        var d = DisplaySettings()
        d.scalingFilter = .pixel
        d.colorSpaceMode = .hdr10PQ
        d.effects.customMetalEnabled = true
        d.effects.customMetalIntensity = 1.0
        renderer.apply(d, edrHeadroom: 1.0)
        #expect(renderer.renderOffscreenPixelBuffer(source: hdrSrc, destination: hdrDst))
        let swapped = Self.readHalfPixel(hdrDst, x: 8, y: 4)
        // The shader runs in linear Display P3, so compare the swap there.
        let peak = Self.pqToLinearEDR(0.75183)
        let swappedP3 = Self.bt2020LinearToP3Linear(Self.pqPixelToLinear(swapped))
        let inputP3 = Self.bt2020LinearToP3Linear((Double(peak), 0, 0))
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
        let pqMeta = Self.readHalfPixel(hdrDst, x: 8, y: 4)
        let (pqMetaLinR, pqMetaLinG, pqMetaLinB) = Self.bt2020LinearToP3Linear(Self.pqPixelToLinear(pqMeta))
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

    private static func linearEDRToPQ(_ edr: Double) -> Double {
        let m1 = 2610.0 / 16384.0
        let m2 = (2523.0 / 4096.0) * 128.0
        let c1 = 3424.0 / 4096.0
        let c2 = (2413.0 / 4096.0) * 32.0
        let c3 = (2392.0 / 4096.0) * 32.0
        let y = max(edr * (203.0 / 10000.0), 0.0)
        let ym1 = pow(y, m1)
        return pow((c1 + c2 * ym1) / (1.0 + c3 * ym1), m2)
    }

    private static func pqToLinearEDR(_ pq: Float) -> Float {
        let m1 = 2610.0 / 16384.0
        let m2 = (2523.0 / 4096.0) * 128.0
        let c1 = 3424.0 / 4096.0
        let c2 = (2413.0 / 4096.0) * 32.0
        let c3 = (2392.0 / 4096.0) * 32.0
        let v = pow(min(max(Double(pq), 0.0), 1.0), 1.0 / m2)
        let nits01 = pow(max(v - c1, 0.0) / max(c2 - c3 * v, 1e-12), 1.0 / m1)
        return Float(nits01 * (10000.0 / 203.0))
    }

    private static func srgbToLinear(_ c: Double) -> Double {
        c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }

    private static func rec709LinearToBT2020Linear(_ rgb: (Double, Double, Double)) -> (Double, Double, Double) {
        let (r, g, b) = rgb
        return (
            0.6274039 * r + 0.3292830 * g + 0.0433131 * b,
            0.0690973 * r + 0.9195404 * g + 0.0113623 * b,
            0.0163914 * r + 0.0880133 * g + 0.8955953 * b
        )
    }

    private static func pqPixelToLinear(_ px: (Float, Float, Float)) -> (Double, Double, Double) {
        (Double(pqToLinearEDR(px.0)), Double(pqToLinearEDR(px.1)), Double(pqToLinearEDR(px.2)))
    }

    private static func bt2020LinearToP3Linear(_ rgb: (Double, Double, Double)) -> (Double, Double, Double) {
        let (r, g, b) = rgb
        return (
            1.3435783 * r - 0.2821797 * g - 0.0613986 * b,
            -0.0652975 * r + 1.0757879 * g - 0.0104905 * b,
            0.0028218 * r - 0.0195985 * g + 1.0167767 * b
        )
    }

    private static func bt2020LinearToRec709Linear(_ rgb: (Double, Double, Double)) -> (Double, Double, Double) {
        let (r, g, b) = rgb
        return (
            1.6604910 * r - 0.5876411 * g - 0.0728499 * b,
            -0.1245505 * r + 1.1328999 * g - 0.0083494 * b,
            -0.0181508 * r - 0.1005789 * g + 1.1187297 * b
        )
    }

    private static func linearToSRGB(_ c: Double) -> Float {
        let clamped = min(max(c, 0.0), 1.0)
        let s = clamped <= 0.0031308 ? clamped * 12.92 : 1.055 * pow(clamped, 1.0 / 2.4) - 0.055
        return Float(s)
    }

    private static func makeBGRABuffer(width: Int, height: Int, fill: (Int) -> (UInt8, UInt8, UInt8)) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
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
                let (r, g, b) = fill(x)
                row[x * 4 + 0] = b
                row[x * 4 + 1] = g
                row[x * 4 + 2] = r
                row[x * 4 + 3] = 255
            }
        }
        return buffer
    }

    private static func readBGRAPixel(_ buffer: CVPixelBuffer, x: Int, y: Int) -> (Float, Float, Float) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let row = CVPixelBufferGetBaseAddress(buffer)!.advanced(by: y * CVPixelBufferGetBytesPerRow(buffer)).assumingMemoryBound(to: UInt8.self)
        return (Float(row[x * 4 + 2]) / 255.0, Float(row[x * 4 + 1]) / 255.0, Float(row[x * 4 + 0]) / 255.0)
    }

    private static func makeX420Buffer(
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
            [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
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

    private static func make420vBuffer(width: Int, height: Int, luma: UInt8) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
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

    private static func readCGImageCornerPixel(_ image: CGImage, x: Int = 0, y: Int = 0) -> (Int, Int, Int)? {
        let cs = CGColorSpaceCreateDeviceRGB()
        var px = [UInt8](repeating: 0, count: 4)
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: cs, bitmapInfo: bitmapInfo) else {
            return nil
        }
        ctx.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
        return (Int(px[0]), Int(px[1]), Int(px[2]))
    }

    @Test("R1 regression: Help chapter 4 warm-tint custom shader matches within 1% between HDR preview and PQ recording")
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

        let pq203 = Float(Self.linearEDRToPQ(1.0))
        let pq400 = Float(Self.linearEDRToPQ(400.0 / 203.0))
        let src = try Self.makeHalfBuffer(width: 16, height: 8) { x in
            let v = x < 8 ? pq203 : pq400
            return (v, v, v)
        }
        let pqDst = try Self.makeHalfBuffer(width: 16, height: 8) { _ in (0, 0, 0) }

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
            let pqPx = Self.readHalfPixel(pqDst, x: x, y: 4)
            // Compare in the preview's primaries (linear Display P3).
            let pqP3 = Self.bt2020LinearToP3Linear(Self.pqPixelToLinear(pqPx))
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
        let ghostPx = Self.readHalfPixel(pqDst, x: 4, y: 4)
        #expect(ghostPx.0.isFinite && ghostPx.1.isFinite && ghostPx.2.isFinite && ghostPx.0 > ghostPx.1 && ghostPx.1 > ghostPx.2)
    }

    @Test("R14 regression: releasing a renderer while the GPU finishes its frames never crashes")
    func rendererReleasedWhileFramesFinish() async throws {
        // The picture doesn't matter here, so the buffers stay unfilled to keep the test fast.
        @Sendable func makeBuffer() -> CVPixelBuffer? {
            var buffer: CVPixelBuffer?
            let attributes = [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
            CVPixelBufferCreate(kCFAllocatorDefault, 640, 360, kCVPixelFormatType_32BGRA, attributes, &buffer)
            return buffer
        }
        let submitted = OSAllocatedUnfairLock(initialState: 0)
        let finished = OSAllocatedUnfairLock(initialState: 0)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<6 {
                group.addTask {
                    guard let source = makeBuffer() else { return }
                    for _ in 0..<100 {
                        autoreleasepool {
                            guard let renderer = MetalRenderer(useDefaultArchive: false) else { return }
                            for _ in 0..<3 {
                                guard let destination = makeBuffer() else { return }
                                let ok = renderer.encodeOffscreenPixelBuffer(source: source, destination: destination) { _ in
                                    finished.withLock { $0 += 1 }
                                }
                                if ok { submitted.withLock { $0 += 1 } }
                            }
                        } // The renderer is released here with frames still in flight.
                    }
                }
            }
        }
        let expected = submitted.withLock { $0 }
        #expect(expected == 1800)
        for _ in 0..<200 where finished.withLock({ $0 }) < expected {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(finished.withLock { $0 } == expected, "Every submitted frame must complete after its renderer is gone")
    }

    @Test("R17 regression: the PQ encode pipeline is kept alive for frames in flight")
    func pqEncodePipelineIsPinnedForFramesInFlight() throws {
        let renderer = try #require(MetalRenderer(useDefaultArchive: false))
        func makeTexture(_ usage: MTLTextureUsage) throws -> MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 16, height: 16, mipmapped: false)
            descriptor.usage = usage
            return try #require(renderer.device.makeTexture(descriptor: descriptor))
        }
        let input = try makeTexture(.shaderRead)
        let queue = try #require(renderer.device.makeCommandQueue())
        let commandBuffer = try #require(queue.makeCommandBufferWithUnretainedReferences())
        var frame = MetalRenderer.FrameEncoding(commandBuffer: commandBuffer, uniforms: RenderUniforms(), lut: input, pinnedObjects: [])
        let target = try makeTexture([.renderTarget, .shaderRead])
        renderer.encodePQStage(from: input, into: target, postPass: MTLRenderPassDescriptor(), frame: &frame)
        #expect(frame.pinnedObjects.contains { $0 === renderer.pqEncodePipeline })
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        #expect(commandBuffer.error == nil)
        withExtendedLifetime((input, target)) {}
    }

    @Test("R10 regression: custom shaders see the same primaries in HDR preview and PQ recording")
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
            Self.rec709LinearToBT2020Linear((1, 0, 0)),
            Self.rec709LinearToBT2020Linear((0, 1, 0)),
            Self.rec709LinearToBT2020Linear((0, 0, 1)),
            Self.rec709LinearToBT2020Linear((1, 0.3, 0.02)),
            (0, 1, 0)
        ]
        let width = colors2020.count * 4
        let src = try Self.makeHalfBuffer(width: width, height: 4) { x in
            let c = colors2020[x / 4]
            return (Float(Self.linearEDRToPQ(c.0)), Float(Self.linearEDRToPQ(c.1)), Float(Self.linearEDRToPQ(c.2)))
        }
        let pqDst = try Self.makeHalfBuffer(width: width, height: 4) { _ in (0, 0, 0) }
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
            let rec = Self.bt2020LinearToP3Linear(Self.pqPixelToLinear(Self.readHalfPixel(pqDst, x: x, y: 2)))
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
            let want = Self.bt2020LinearToP3Linear(c)
            var px = [Float16](repeating: 0, count: 4)
            edrTex.getBytes(&px, bytesPerRow: width * 8, from: MTLRegionMake2D(i * 4 + 2, 2, 1, 1), mipmapLevel: 0)
            for (got, w) in [(Double(px[0]), want.0), (Double(px[1]), want.1), (Double(px[2]), want.2)] {
                #expect(abs(got - w) < 0.005, "Preview changed color \(i): \(px) vs \(want)")
            }
        }
        #expect(renderer.renderOffscreenPixelBuffer(source: src, destination: pqDst))
        for (i, c) in colors2020.enumerated() {
            let out = Self.pqPixelToLinear(Self.readHalfPixel(pqDst, x: i * 4 + 2, y: 2))
            for (got, want) in [(out.0, c.0), (out.1, c.1), (out.2, c.2)] {
                #expect(abs(got - want) < 0.005, "Identity shader changed color \(i): \(out) vs \(c)")
            }
        }
    }

    @Test("R2 regression: HDR effects match SDR on saturated Rec.709 primaries")
    func hdrEffectsMatchSDROnSaturatedRec709Primaries() throws {
        let renderer = try #require(MetalRenderer(useDefaultArchive: false))
        let primaries: [(Double, Double, Double)] = [
            (0.90, 0.10, 0.10),
            (0.10, 0.90, 0.10),
            (0.10, 0.10, 0.90),
            (0.85, 0.35, 0.05)
        ]
        let sdrSrc = try Self.makeBGRABuffer(width: 16, height: 4) { x in
            let p = primaries[min(x / 4, 3)]
            return (UInt8((p.0 * 255.0).rounded()), UInt8((p.1 * 255.0).rounded()), UInt8((p.2 * 255.0).rounded()))
        }
        let sdrDst = try Self.makeBGRABuffer(width: 16, height: 4) { _ in (0, 0, 0) }
        let hdrSrc = try Self.makeHalfBuffer(width: 16, height: 4) { x in
            let p = primaries[min(x / 4, 3)]
            let lin709 = (Self.srgbToLinear(p.0), Self.srgbToLinear(p.1), Self.srgbToLinear(p.2))
            let lin2020 = Self.rec709LinearToBT2020Linear(lin709)
            return (
                Float(Self.linearEDRToPQ(lin2020.0)),
                Float(Self.linearEDRToPQ(lin2020.1)),
                Float(Self.linearEDRToPQ(lin2020.2))
            )
        }
        let hdrDst = try Self.makeHalfBuffer(width: 16, height: 4) { _ in (0, 0, 0) }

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
                let sdrPx = Self.readBGRAPixel(sdrDst, x: x, y: 2)
                let hdrPQ = Self.readHalfPixel(hdrDst, x: x, y: 2)
                let lin2020 = (
                    Double(Self.pqToLinearEDR(hdrPQ.0)),
                    Double(Self.pqToLinearEDR(hdrPQ.1)),
                    Double(Self.pqToLinearEDR(hdrPQ.2))
                )
                let lin709 = Self.bt2020LinearToRec709Linear(lin2020)
                let hdrSRGB = (Self.linearToSRGB(lin709.0), Self.linearToSRGB(lin709.1), Self.linearToSRGB(lin709.2))
                // Near-black channels under saturated primaries experience 1-ULP Float16 PQ
                // amplification through the BT.2020->Rec.709 inverse and 12.92x sRGB slope.
                for (ch, hdrVal, sdrVal, hdrLin) in [
                    ("R", hdrSRGB.0, sdrPx.0, lin709.0),
                    ("G", hdrSRGB.1, sdrPx.1, lin709.1),
                    ("B", hdrSRGB.2, sdrPx.2, lin709.2)
                ] {
                    let clampedLin = min(max(hdrLin, 0.0), 1.0)
                    let sdrLin = Self.srgbToLinear(Double(sdrVal))
                    #expect(abs(clampedLin - sdrLin) <= 0.010,
                            "\(name) primary \(idx) \(ch) linear mismatch: HDR=\(clampedLin) vs SDR=\(sdrLin)")
                    let tol: Float = sdrVal >= 0.20 ? Float(1.0 / 255.0 + 0.002) : Float(0.025)
                    #expect(abs(hdrVal - sdrVal) <= tol,
                            "\(name) primary \(idx) \(ch) sRGB mismatch: HDR=\(hdrVal) vs SDR=\(sdrVal) (tol=\(tol))")
                }
            }
        }
    }

    @Test("R2 regression: neutral Picture + identity .cube LUT preserve pure BT.2020 green and extreme Picture stays finite")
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

        let baseDst = try Self.makeHalfBuffer(width: 16, height: 4) { _ in (0, 0, 0) }
        let fxDst = try Self.makeHalfBuffer(width: 16, height: 4) { _ in (0, 0, 0) }

        let modes: [(ColorSpaceMode, [(Float, Float, Float)])] = [
            (.hdr10PQ, [(0, 0.58069, 0), (0, 0.75183, 0)]),
            (.hlg, [(0, 0.75, 0), (0, 1.0, 0)])
        ]
        for (mode, greens) in modes {
            let src = try Self.makeHalfBuffer(width: 16, height: 4) { x in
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
                let b = Self.readHalfPixel(baseDst, x: x, y: 2)
                let f = Self.readHalfPixel(fxDst, x: x, y: 2)
                #expect(abs(f.0 - b.0) <= 0.002 && abs(f.1 - b.1) <= 0.002 && abs(f.2 - b.2) <= 0.002,
                        "\(mode) neutral identity mismatch at x=\(x): \(f) vs \(b)")
            }
        }

        // Extreme Picture settings on pure BT.2020 green must stay finite and within [0, 1]
        let pqGreen = try Self.makeHalfBuffer(width: 16, height: 4) { x in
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
                let p = Self.readHalfPixel(fxDst, x: x, y: 2)
                for c in [p.0, p.1, p.2] {
                    #expect(c.isFinite && c >= 0.0 && c <= 1.0, "Extreme picture output out of range: \(p)")
                }
            }
        }
    }

    @Test("R9 regression: NaN/Inf from custom shader is sanitized before PQ encode and LCD ghosting")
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

        let pq203 = Float(Self.linearEDRToPQ(1.0))
        let hdrSrc = try Self.makeHalfBuffer(width: 16, height: 8) { _ in (pq203, pq203, pq203) }
        let hdrDst = try Self.makeHalfBuffer(width: 16, height: 8) { _ in (0, 0, 0) }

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
        let pqFrame1 = Self.readHalfPixel(hdrDst, x: 8, y: 4)
        #expect(pqFrame1.0.isFinite && pqFrame1.1.isFinite && pqFrame1.2.isFinite, "PQ frame 1 not finite: \(pqFrame1)")

        d.effects.customMetalIntensity = 0.0
        renderer.apply(d, edrHeadroom: 4.0)
        #expect(renderer.renderOffscreenPixelBuffer(source: hdrSrc, destination: hdrDst))
        let pqFrame2 = Self.readHalfPixel(hdrDst, x: 8, y: 4)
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

    @Test("R3 regression: untagged forced HDR10/HLG snapshots and bypassEffects match expected color space and framing")
    func untaggedForcedHDRSnapshotsAndBypassEffectsWorkCleanly() throws {
        let renderer = try #require(MetalRenderer(useDefaultArchive: false))
        let ciContext = CIContext()

        // 1. Untagged x420 + forced HDR10 PQ (203-nit Y = 573 << 6)
        let untaggedPQ = try Self.makeX420Buffer(width: 64, height: 32, luma10: { _, _ in 573 }, attachPQ: false)
        var d = DisplaySettings()
        d.colorSpaceMode = .hdr10PQ
        renderer.apply(d, edrHeadroom: 1.0)
        let pqSDR = try #require(VideoSampleDelegate.renderCGImage(from: untaggedPQ, includeEffects: false, forceSDR: true, renderer: renderer, ciContext: ciContext))
        #expect(pqSDR.bitsPerComponent == 8)
        let pqSDRCorner = try #require(Self.readCGImageCornerPixel(pqSDR))
        #expect(pqSDRCorner.0 >= 220, "Forced PQ SDR snapshot should tone-map 203-nit white >= 220, got \(pqSDRCorner)")

        let pqHDR = try #require(VideoSampleDelegate.renderCGImage(from: untaggedPQ, includeEffects: false, forceSDR: false, renderer: renderer, ciContext: ciContext))
        #expect(pqHDR.bitsPerComponent == 16)
        #expect(pqHDR.colorSpace?.name == CGColorSpace.itur_2100_PQ)

        // 2. Untagged x420 + forced HLG (0.75 white Y = 721 << 6)
        let untaggedHLG = try Self.makeX420Buffer(width: 64, height: 32, luma10: { _, _ in 721 }, attachPQ: false)
        d.colorSpaceMode = .hlg
        renderer.apply(d, edrHeadroom: 1.0)
        let hlgSDR = try #require(VideoSampleDelegate.renderCGImage(from: untaggedHLG, includeEffects: false, forceSDR: true, renderer: renderer, ciContext: ciContext))
        #expect(hlgSDR.bitsPerComponent == 8)
        let hlgSDRCorner = try #require(Self.readCGImageCornerPixel(hlgSDR))
        #expect(hlgSDRCorner.0 >= 225, "Forced HLG SDR snapshot should tone-map 0.75 white >= 225, got \(hlgSDRCorner)")

        let hlgHDR = try #require(VideoSampleDelegate.renderCGImage(from: untaggedHLG, includeEffects: false, forceSDR: false, renderer: renderer, ciContext: ciContext))
        #expect(hlgHDR.bitsPerComponent == 16)
        #expect(hlgHDR.colorSpace?.name == CGColorSpace.itur_2100_PQ)

        // 3. Tagged PQ x420 with white border / black interior and heavy geometry/filter settings
        let framed = try Self.makeX420Buffer(width: 64, height: 32, luma10: { x, y in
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
        let copyCorner = try #require(Self.readCGImageCornerPixel(copyImg, x: 0, y: 0))
        let saveCorner = try #require(Self.readCGImageCornerPixel(saveImg, x: 0, y: 0))
        #expect(copyCorner.0 >= 200 && saveCorner.0 >= 200, "bypassEffects must clear overscan/aspect/rotation; got copy=\(copyCorner) save=\(saveCorner)")
    }

    @Test("R4 regression: prewarmDisplayKeys matches makeFramePlan keys across formats, sharpness, and MetalFX")
    func prewarmDisplayKeysCoversActiveFramePlanVariants() throws {
        let renderer = try #require(MetalRenderer(useDefaultArchive: false))
        let sdr420v = try Self.make420vBuffer(width: 64, height: 32, luma: 128)

        var display = DisplaySettings()
        display.effects.vividEnabled = true
        renderer.apply(display, edrHeadroom: 1.0)
        let config = renderer.captureFrameConfig()

        let keys = Set(MetalRenderer.prewarmDisplayKeys(
            for: display,
            includeEffectsInRecordings: true,
            isMetalFXSupported: renderer.isMetalFXSupported
        ))

        let resolvedSDR: (matrix: UInt32, primaries: UInt32, transfer: UInt32, isHDR: Bool) = (0, 0, 0, false)
        for fmt in [MTLPixelFormat.bgr10a2Unorm, .bgra8Unorm] {
            let plan = renderer.makeFramePlan(
                source: .init(sdr420v),
                target: .init(pixelFormat: fmt, width: 64, height: 32) { nil },
                config: config,
                resolvedColor: resolvedSDR,
                options: .init()
            )
            #expect(plan.pipelines.display.hasColorConv == false)
            #expect(plan.pipelines.display.directYUV == true)
            #expect(keys.contains(plan.pipelines.display), "Missing prewarm key for \(fmt): \(plan.pipelines.display)")
        }

        let rgba16Keys = keys.filter { $0.pixelFormat == .rgba16Float }
        #expect(!rgba16Keys.isEmpty && rgba16Keys.allSatisfy { $0.hasColorConv })

        // Pixel + sharpness must have hasSharpness == false
        var pixelSharp = DisplaySettings()
        pixelSharp.scalingFilter = .pixel
        pixelSharp.sharpness = 0.8
        let pixelKeys = MetalRenderer.prewarmDisplayKeys(
            for: pixelSharp,
            includeEffectsInRecordings: false,
            isMetalFXSupported: renderer.isMetalFXSupported
        )
        #expect(!pixelKeys.isEmpty && pixelKeys.allSatisfy { !$0.hasSharpness })

        // 2x MetalFX upscale matches .smooth + directYUV == false
        if renderer.isMetalFXSupported {
            var mfxDisplay = DisplaySettings()
            mfxDisplay.scalingFilter = .metalFX
            renderer.apply(mfxDisplay, edrHeadroom: 1.0)
            let mfxConfig = renderer.captureFrameConfig()
            let mfxKeys = Set(MetalRenderer.prewarmDisplayKeys(
                for: mfxDisplay,
                includeEffectsInRecordings: false,
                isMetalFXSupported: true
            ))
            let mfxPlan = renderer.makeFramePlan(
                source: .init(sdr420v),
                target: .init(pixelFormat: .bgr10a2Unorm, width: 128, height: 64) { nil },
                config: mfxConfig,
                resolvedColor: resolvedSDR,
                options: .init()
            )
            #expect(mfxPlan.pipelines.display.directYUV == false)
            #expect(mfxKeys.contains(mfxPlan.pipelines.display), "Missing MetalFX prewarm key: \(mfxPlan.pipelines.display)")
        }
    }

    @Test("R5 regression: PipelineArchiveStore isolates test runs from the user's ShaderCache directory")
    func pipelineArchiveStoreIsolatesTestsFromUserShaderCache() throws {
        #expect(PipelineArchiveStore.isRunningUnderTests)
        let defaultDir = PipelineArchiveStore.defaultCacheDirectory().standardizedFileURL
        let beforeEntries = (try? FileManager.default.contentsOfDirectory(atPath: defaultDir.path)) ?? []

        let renderer = try #require(MetalRenderer())
        #expect(renderer.archiveStore == nil)

        let isolated = try #require(PipelineArchiveStore(device: renderer.device))
        #expect(!isolated.archiveURL.standardizedFileURL.path.hasPrefix(defaultDir.path),
                "Test PipelineArchiveStore must redirect away from user ShaderCache: \(isolated.archiveURL.path)")

        let afterEntries = (try? FileManager.default.contentsOfDirectory(atPath: defaultDir.path)) ?? []
        #expect(beforeEntries == afterEntries, "Test runs must not mutate user ShaderCache")
    }
}

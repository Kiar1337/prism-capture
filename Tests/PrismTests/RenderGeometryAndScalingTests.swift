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

    @Test("Chroma edge aligns identically between packed 2vuy and planar 420v formats")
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
}

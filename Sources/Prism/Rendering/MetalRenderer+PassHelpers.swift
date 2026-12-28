import CoreVideo
import Foundation
import Metal
import PrismShaderTypes

extension MetalRenderer {
    // MARK: - Display, Post-Processing & Texture Helpers

    /// Stage 2: quarter-resolution CRT faceplate halation (~0.04 ms on M1). Returns a 1x1 black
    /// texture when the stage doesn't run, so Stage B can always bind something.
    func encodeHalationStage(
        source: FrameSource,
        plan: FramePlan,
        sourceTexture: MTLTexture,
        pathState: inout RenderPathState,
        slot: Int,
        frame: inout FrameEncoding
    ) -> MTLTexture {
        var halationTexture: MTLTexture = dummyHalationTexture
        if let haloKey = plan.pipelines.halation,
           let haloAlloc = ensureOffscreenTexture(&pathState.passState.halation[slot],
                                                  width: max(source.width / 4, 2),
                                                  height: max(source.height / 4, 2),
                                                  pixelFormat: .rgba16Float),
           let haloPipe = halationPipeline(for: haloKey) {
            frame.pinnedObjects.append(haloPipe)
            frame.pinnedObjects.append(haloAlloc.texture)
            pathState.halationPass.colorAttachments[0].texture = haloAlloc.texture
            if let encoder = frame.commandBuffer.makeRenderCommandEncoder(descriptor: pathState.halationPass) {
                var haloUniforms = frame.fullFrameUniforms
                encoder.setRenderPipelineState(haloPipe)
                encoder.setVertexBytes(&haloUniforms, length: MemoryLayout<RenderUniforms>.stride, index: 0)
                encoder.setFragmentBytes(&haloUniforms, length: MemoryLayout<RenderUniforms>.stride, index: 0)
                encoder.setFragmentTexture(sourceTexture, index: 0)
                encoder.setFragmentTexture(frame.lut, index: 2)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                encoder.endEncoding()
            }
            halationTexture = haloAlloc.texture
        }
        frame.pinnedObjects.append(halationTexture)
        return halationTexture
    }

    /// Stage 3 (Stage B): display-resolution scaling, colour conversion, effects, LUT and CRT optics.
    func encodeDisplayStage(
        _ pipeline: MTLRenderPipelineState,
        into destination: MTLTexture,
        source: StageSource,
        halation: MTLTexture,
        scale: SIMD2<Float>,
        displayPass: MTLRenderPassDescriptor,
        frame: inout FrameEncoding
    ) -> Bool {
        // When the picture doesn't cover the whole target (letterbox/pillarbox), clear the bars.
        let coversFullTarget = (scale.x >= 0.9999 && scale.y >= 0.9999)
        displayPass.colorAttachments[0].loadAction = coversFullTarget ? .dontCare : .clear
        displayPass.colorAttachments[0].texture = destination
        guard let encoder = frame.commandBuffer.makeRenderCommandEncoder(descriptor: displayPass) else {
            return false
        }
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(&frame.uniforms, length: MemoryLayout<RenderUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&frame.uniforms, length: MemoryLayout<RenderUniforms>.stride, index: 0)
        encoder.setFragmentTexture(source.texture, index: 0)
        encoder.setFragmentTexture(halation, index: 1)
        encoder.setFragmentTexture(frame.lut, index: 2)
        if let chroma = source.chroma {
            encoder.setFragmentTexture(chroma, index: 3)
        }
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
        return true
    }

    /// Stage 4: the user's `fragmentCustomEffect` shader over the finished display image.
    func encodeCustomShaderStage(
        _ pipeline: MTLRenderPipelineState,
        from input: MTLTexture,
        into destination: MTLTexture,
        intensity: Float,
        plan: FramePlan,
        postPass: MTLRenderPassDescriptor,
        frame: inout FrameEncoding
    ) {
        frame.pinnedObjects.append(pipeline)
        postPass.colorAttachments[0].loadAction = .dontCare
        postPass.colorAttachments[0].texture = destination
        postPass.colorAttachments[1].texture = nil
        guard let encoder = frame.commandBuffer.makeRenderCommandEncoder(descriptor: postPass) else {
            return
        }
        var uniforms = frame.fullFrameUniforms
        var customUniforms = CustomEffectUniforms(
            intensity: intensity,
            time: frame.uniforms.timeSeconds,
            resolution: SIMD2<Float>(Float(destination.width), Float(destination.height))
        )
        var hdrExt = CustomEffectHDRExtension(
            isLinearHDR: plan.isLinearHDROutput ? 1 : 0,
            // Shaders see the documented modes: internal modes 4 and 5 are reported as 3 and 2.
            outputMode: plan.encodesPQ
                ? PRISM_OUTPUT_BT2020_PQ
                : (plan.isLinearHDROutput ? PRISM_OUTPUT_EDR_P3 : plan.outputMode),
            edrHeadroom: frame.uniforms.edrHeadroom,
            _reserved: 0
        )
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<RenderUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&customUniforms, length: MemoryLayout<CustomEffectUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&hdrExt, length: MemoryLayout<CustomEffectHDRExtension>.stride, index: 1)
        encoder.setFragmentTexture(input, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
    }

    /// Stage 6: deferred ST.2084 PQ encode when a custom shader runs on an HDR10 PQ target.
    func encodePQStage(
        from input: MTLTexture,
        into destination: MTLTexture,
        postPass: MTLRenderPassDescriptor,
        frame: inout FrameEncoding
    ) {
        postPass.colorAttachments[0].loadAction = .dontCare
        postPass.colorAttachments[0].texture = destination
        postPass.colorAttachments[1].texture = nil
        guard let encoder = frame.commandBuffer.makeRenderCommandEncoder(descriptor: postPass) else {
            return
        }
        frame.pinnedObjects.append(pqEncodePipeline)
        var uniforms = frame.fullFrameUniforms
        encoder.setRenderPipelineState(pqEncodePipeline)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<RenderUniforms>.stride, index: 0)
        encoder.setFragmentTexture(input, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
    }

    /// Stage 5: blends the current image with last frame's history, writing the visible result and
    /// the next history texture in one pass (ping-ponged between `previous` and `historyBack`).
    func encodeGhostingStage(
        from input: MTLTexture,
        into destination: MTLTexture,
        pixelFormat: MTLPixelFormat,
        intensity: Float,
        plan: FramePlan,
        pathState: inout RenderPathState,
        frame: inout FrameEncoding
    ) {
        guard let prevAllocation = ensureOffscreenTexture(&pathState.passState.previous,
                                                          width: input.width, height: input.height,
                                                          pixelFormat: pixelFormat),
              let nextAllocation = ensureOffscreenTexture(&pathState.passState.historyBack,
                                                          width: input.width, height: input.height,
                                                          pixelFormat: pixelFormat) else {
            return
        }
        if prevAllocation.wasRecreated || nextAllocation.wasRecreated {
            pathState.passState.hasPrevious = false
        }
        let previous = pathState.passState.hasPrevious ? prevAllocation.texture : input
        let nextHistory = nextAllocation.texture
        frame.pinnedObjects.append(plan.ghostBlendPipeline)
        frame.pinnedObjects.append(previous)
        frame.pinnedObjects.append(nextHistory)

        pathState.postPass.colorAttachments[0].loadAction = .dontCare
        pathState.postPass.colorAttachments[0].texture = destination
        pathState.postPass.colorAttachments[1].texture = nextHistory
        pathState.postPass.colorAttachments[1].loadAction = .dontCare
        pathState.postPass.colorAttachments[1].storeAction = .store
        if let encoder = frame.commandBuffer.makeRenderCommandEncoder(descriptor: pathState.postPass) {
            var uniforms = frame.fullFrameUniforms
            var intensity = intensity
            encoder.setRenderPipelineState(plan.ghostBlendPipeline)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<RenderUniforms>.stride, index: 0)
            encoder.setFragmentBytes(&intensity, length: MemoryLayout<Float>.stride, index: 0)
            encoder.setFragmentTexture(input, index: 0)
            encoder.setFragmentTexture(previous, index: 1)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            encoder.endEncoding()
        }
        pathState.postPass.colorAttachments[1].texture = nil
        swap(&pathState.passState.previous, &pathState.passState.historyBack)
        pathState.passState.hasPrevious = true
    }

    // MARK: - Color Detection, Texture Wrapping & Aspect Scaling

    /// Resolves YCbCr matrix, primaries, and transfer for one frame without modifying preview caches.
    func resolveColorPipeline(
        pixelBuffer: CVPixelBuffer,
        width: Int,
        height: Int,
        mode: ColorSpaceMode
    ) -> (matrix: UInt32, primaries: UInt32, transfer: UInt32, isHDR: Bool) {
        var unused = ColorDetectionCache()
        return resolveColorPipeline(
            pixelBuffer: pixelBuffer,
            width: width,
            height: height,
            mode: mode,
            colorCache: &unused,
            useCache: false
        )
    }

    /// Resolves YCbCr matrix, primaries, and transfer, caching CoreFoundation attachment lookups on
    /// the preview path (re-verifying every 30 frames for dynamic HDR switches).
    func resolveColorPipeline(
        pixelBuffer: CVPixelBuffer,
        width: Int,
        height: Int,
        mode: ColorSpaceMode,
        colorCache: inout ColorDetectionCache,
        useCache: Bool = true
    ) -> (matrix: UInt32, primaries: UInt32, transfer: UInt32, isHDR: Bool) {
        if mode != .auto, useCache {
            let shouldInspect = (colorCache.checkCounter % 30) == 0
                || colorCache.lastObservedChromaOffset == nil
            colorCache.checkCounter &+= 1
            colorCache.shouldInspectChroma = shouldInspect
        }
        switch mode {
        case .rec709:
            return (PRISM_MATRIX_BT709, PRISM_PRIMARIES_REC709, PRISM_TRANSFER_SDR, false)
        case .rec601:
            return (PRISM_MATRIX_BT601, PRISM_PRIMARIES_REC709, PRISM_TRANSFER_SDR, false)
        case .displayP3:
            return (PRISM_MATRIX_BT709, PRISM_PRIMARIES_P3, PRISM_TRANSFER_SDR, false)
        case .rec2020:
            return (PRISM_MATRIX_BT2020, PRISM_PRIMARIES_REC2020, PRISM_TRANSFER_SDR, false)
        case .hdr10PQ:
            return (PRISM_MATRIX_BT2020, PRISM_PRIMARIES_REC2020, PRISM_TRANSFER_PQ, true)
        case .hlg:
            return (PRISM_MATRIX_BT2020, PRISM_PRIMARIES_REC2020, PRISM_TRANSFER_HLG, true)
        case .auto:
            // Avoid 180 CoreFoundation CVBufferCopyAttachment lookups/sec on the hot loop:
            // inspect attachments on the first frame, on any resolution/format/reset change,
            // and re-verify periodically every 30 frames (~0.5 s) for dynamic HDR switches.
            if useCache {
                let shouldInspect = (colorCache.checkCounter % 30) == 0
                    || colorCache.lastObservedMatrixMode == nil
                colorCache.checkCounter &+= 1
                colorCache.shouldInspectChroma = shouldInspect || colorCache.lastObservedChromaOffset == nil
                if !shouldInspect,
                   let m = colorCache.lastObservedMatrixMode,
                   let p = colorCache.lastObservedPrimariesMode,
                   let t = colorCache.lastObservedTransferMode {
                    return (m, p, t, t != PRISM_TRANSFER_SDR)
                }
            }

            let matrix: UInt32 = {
                if let m = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, nil) {
                    let val: UInt32
                    if CFEqual(m, kCVImageBufferYCbCrMatrix_ITU_R_601_4) {
                        val = PRISM_MATRIX_BT601
                    } else if CFEqual(m, kCVImageBufferYCbCrMatrix_ITU_R_2020) {
                        val = PRISM_MATRIX_BT2020
                    } else {
                        val = PRISM_MATRIX_BT709
                    }
                    if useCache { colorCache.lastObservedMatrixMode = val }
                    return val
                }
                let fallback: UInt32 = (useCache ? colorCache.lastObservedMatrixMode : nil)
                    ?? (height <= 576 ? PRISM_MATRIX_BT601 : PRISM_MATRIX_BT709)
                if useCache { colorCache.lastObservedMatrixMode = fallback }
                return fallback
            }()

            let primaries: UInt32 = {
                if let p = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, nil) {
                    let val: UInt32
                    if CFEqual(p, kCVImageBufferColorPrimaries_P3_D65) {
                        val = PRISM_PRIMARIES_P3
                    } else if CFEqual(p, kCVImageBufferColorPrimaries_ITU_R_2020) {
                        val = PRISM_PRIMARIES_REC2020
                    } else {
                        val = PRISM_PRIMARIES_REC709
                    }
                    if useCache { colorCache.lastObservedPrimariesMode = val }
                    return val
                }
                let fallback: UInt32 = (useCache ? colorCache.lastObservedPrimariesMode : nil)
                    ?? (matrix == PRISM_MATRIX_BT2020 ? PRISM_PRIMARIES_REC2020 : PRISM_PRIMARIES_REC709)
                if useCache { colorCache.lastObservedPrimariesMode = fallback }
                return fallback
            }()

            let transfer: UInt32 = {
                if let tf = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, nil) {
                    let val: UInt32
                    if CFEqual(tf, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ) {
                        val = PRISM_TRANSFER_PQ
                    } else if CFEqual(tf, kCVImageBufferTransferFunction_ITU_R_2100_HLG) {
                        val = PRISM_TRANSFER_HLG
                    } else {
                        val = PRISM_TRANSFER_SDR
                    }
                    if useCache { colorCache.lastObservedTransferMode = val }
                    return val
                }
                let fallback: UInt32 = (useCache ? colorCache.lastObservedTransferMode : nil) ?? PRISM_TRANSFER_SDR
                if useCache { colorCache.lastObservedTransferMode = fallback }
                return fallback
            }()

            return (matrix, primaries, transfer, transfer != PRISM_TRANSFER_SDR)
        }
    }

    /// Resolves normalized UV offset from luma pixel center to chroma sample site from
    /// `kCVImageBufferChromaLocationTopFieldKey` (defaulting to Left siting for HDMI/BT.709/BT.2020
    /// subsampled YCbCr so packed 4:2:2 and planar 4:2:0/4:2:2 chroma align identically).
    func resolveChromaOffset(
        pixelBuffer: CVPixelBuffer,
        width: Int,
        height: Int,
        pixelFormat: OSType
    ) -> SIMD2<Float> {
        let is420 = pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            || pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            || pixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || pixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let is422 = pixelFormat == kCVPixelFormatType_422YpCbCr8
            || pixelFormat == kCVPixelFormatType_422YpCbCr8_yuvs
            || pixelFormat == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
            || pixelFormat == kCVPixelFormatType_422YpCbCr10BiPlanarFullRange
        guard is420 || is422, width > 0, height > 0 else {
            return SIMD2<Float>(0, 0)
        }

        let halfW = 0.5 / Float(width)
        let halfH = is420 ? (0.5 / Float(height)) : 0.0

        guard let loc = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferChromaLocationTopFieldKey, nil) else {
            // Standard HDMI / BT.709 / BT.2020 default: horizontally left-sited (cosited with even luma columns).
            return SIMD2<Float>(halfW, 0)
        }
        if CFEqual(loc, kCVImageBufferChromaLocation_Center) {
            return SIMD2<Float>(0, 0)
        }
        if CFEqual(loc, kCVImageBufferChromaLocation_TopLeft) {
            return SIMD2<Float>(halfW, halfH)
        }
        if CFEqual(loc, kCVImageBufferChromaLocation_Top) {
            return SIMD2<Float>(0, halfH)
        }
        if CFEqual(loc, kCVImageBufferChromaLocation_BottomLeft) {
            return SIMD2<Float>(halfW, -halfH)
        }
        if CFEqual(loc, kCVImageBufferChromaLocation_Bottom) {
            return SIMD2<Float>(0, -halfH)
        }
        // kCVImageBufferChromaLocation_Left (and DV420 / unknown -> left-sited horizontal)
        return SIMD2<Float>(halfW, 0)
    }

    func ensureOffscreenTexture(
        _ storage: inout MTLTexture?,
        width: Int,
        height: Int,
        pixelFormat: MTLPixelFormat,
        storageMode: MTLStorageMode = .private,
        usage: MTLTextureUsage = [.renderTarget, .shaderRead]
    ) -> (texture: MTLTexture, wasRecreated: Bool)? {
        if let existing = storage,
           existing.width == width,
           existing.height == height,
           existing.pixelFormat == pixelFormat,
           existing.storageMode == storageMode,
           existing.usage.isSuperset(of: usage) {
            return (existing, false)
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat,
            width: max(width, 1),
            height: max(height, 1),
            mipmapped: false
        )
        desc.usage = usage
        desc.storageMode = storageMode
        guard let created = device.makeTexture(descriptor: desc) else {
            storage = nil
            return nil
        }
        storage = created
        return (created, true)
    }

    func wrapBiPlanarYUV(
        pixelBuffer: CVPixelBuffer,
        textureCache: CVMetalTextureCache,
        width: Int,
        height: Int,
        is10Bit: Bool,
        is422: Bool
    ) -> (tex0: MTLTexture, tex1: MTLTexture?, retained: [CVMetalTexture])? {
        var yCVTex: CVMetalTexture?
        var uvCVTex: CVMetalTexture?

        let yFmt: MTLPixelFormat = is10Bit ? .r16Unorm : .r8Unorm
        let uvFmt: MTLPixelFormat = is10Bit ? .rg16Unorm : .rg8Unorm
        let uvHeight = is422 ? height : (height / 2)

        let yStatus = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, textureCache, pixelBuffer, nil,
            yFmt, width, height, 0, &yCVTex
        )
        let uvStatus = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, textureCache, pixelBuffer, nil,
            uvFmt, width / 2, uvHeight, 1, &uvCVTex
        )

        guard yStatus == kCVReturnSuccess, uvStatus == kCVReturnSuccess,
              let yCVTex, let uvCVTex,
              let yTex = CVMetalTextureGetTexture(yCVTex),
              let uvTex = CVMetalTextureGetTexture(uvCVTex) else {
            return nil
        }
        return (yTex, uvTex, [yCVTex, uvCVTex])
    }

    func wrapSinglePlane(
        pixelBuffer: CVPixelBuffer,
        textureCache: CVMetalTextureCache,
        mtlPixelFormat: MTLPixelFormat,
        width: Int,
        height: Int
    ) -> (tex0: MTLTexture, tex1: MTLTexture?, retained: [CVMetalTexture])? {
        var cvTex: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, textureCache, pixelBuffer, nil,
            mtlPixelFormat, width, height, 0, &cvTex
        )

        guard status == kCVReturnSuccess,
              let cvTex,
              let tex = CVMetalTextureGetTexture(cvTex) else {
            return nil
        }
        return (tex, nil, [cvTex])
    }

    public static func computeAspectScale(
        videoWidth: Float,
        videoHeight: Float,
        viewWidth: Float,
        viewHeight: Float,
        mode: ScalingMode,
        aspectOverride: AspectRatioOverride = .auto,
        swapsAxes: Bool = false
    ) -> SIMD2<Float> {
        guard videoWidth > 0, videoHeight > 0, viewWidth > 0, viewHeight > 0 else {
            return SIMD2<Float>(1, 1)
        }
        let baseAspect = aspectOverride.numericRatio ?? (videoWidth / videoHeight)
        let videoAspect = swapsAxes ? (1.0 / baseAspect) : baseAspect
        let viewAspect = viewWidth / viewHeight

        switch mode {
        case .fit:
            if videoAspect > viewAspect {
                return SIMD2<Float>(1.0, viewAspect / videoAspect)
            } else {
                return SIMD2<Float>(videoAspect / viewAspect, 1.0)
            }
        case .fill:
            if videoAspect > viewAspect {
                return SIMD2<Float>(videoAspect / viewAspect, 1.0)
            } else {
                return SIMD2<Float>(1.0, viewAspect / videoAspect)
            }
        case .integer:
            var srcW = videoWidth
            var srcH = videoHeight
            if let ratio = aspectOverride.numericRatio, ratio > 0 {
                srcW = (srcH * ratio).rounded()
            }
            if swapsAxes {
                swap(&srcW, &srcH)
            }
            let factor = floor(min(viewWidth / max(srcW, 1), viewHeight / max(srcH, 1)))
            if factor >= 1.0 {
                return SIMD2<Float>((srcW * factor) / viewWidth, (srcH * factor) / viewHeight)
            }
            // Fall back cleanly to Fit when the window is smaller than 1x native resolution.
            if videoAspect > viewAspect {
                return SIMD2<Float>(1.0, viewAspect / videoAspect)
            } else {
                return SIMD2<Float>(videoAspect / viewAspect, 1.0)
            }
        }
    }
}

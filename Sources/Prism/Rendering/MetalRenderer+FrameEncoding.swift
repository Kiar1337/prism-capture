import CoreMedia
import CoreVideo
import Foundation
import Metal
import MetalFX

extension MetalRenderer {
    // MARK: - Frame Encoding
    //
    // Every output (preview, snapshot, recording) encodes a frame as the same fixed sequence of
    // stages into one command buffer:
    //
    //   1. source    wrap the capture buffer; Stage A unpacks it to RGB at source resolution when
    //                needed, otherwise Stage B samples it directly (BGRA, or bi-planar YUV)
    //   2. halation  quarter-resolution CRT glow prepass (CRT Phosphor with glow only)
    //   3. display   Stage B: scaling, colour, effects, LUT and CRT optics, into the target or a scratch
    //   4. custom    the user's .metal shader (SDR only)
    //   5. ghosting  LCD persistence blend with the previous frame's history (+1 frame)
    //
    // `makeFramePlan` decides which stages run; the stage functions share a `FrameEncoding`.

    /// The capture buffer being drawn.
    struct FrameSource {
        let pixelBuffer: CVPixelBuffer
        let width: Int
        let height: Int
        let pixelFormat: OSType

        init(_ pixelBuffer: CVPixelBuffer) {
            self.pixelBuffer = pixelBuffer
            self.width = CVPixelBufferGetWidth(pixelBuffer)
            self.height = CVPixelBufferGetHeight(pixelBuffer)
            self.pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        }
    }

    /// Where a frame is drawn. `acquire` runs as late as possible (just before Stage B), so a
    /// drawable is never held while the prepasses are encoded.
    struct FrameTarget {
        let pixelFormat: MTLPixelFormat
        let width: Int
        let height: Int
        let acquire: () -> MTLTexture?

        init(pixelFormat: MTLPixelFormat, width: Int, height: Int, acquire: @escaping () -> MTLTexture?) {
            self.pixelFormat = pixelFormat
            self.width = width
            self.height = height
            self.acquire = acquire
        }

        init(texture: MTLTexture) {
            self.init(pixelFormat: texture.pixelFormat, width: texture.width, height: texture.height) { texture }
        }
    }

    struct FrameOptions {
        /// LCD ghosting needs frame-to-frame history; still snapshots turn it off.
        var allowGhosting = true
        /// HDR recordings store BT.2020 PQ code values instead of extended-linear Display P3.
        var encodePQForRecording = false
    }

    /// Which stages run and with which pipelines, decided once per frame.
    private struct FramePlan {
        let isLinearHDROutput: Bool
        let encodesPQ: Bool
        let outputMode: UInt32
        let isFullRange: UInt32
        let effectFlags: UInt32
        let hasColorConv: Bool
        let hasEffects: Bool
        let useDirectYUV: Bool
        let needsSourcePrepass: Bool
        let useMetalFX: Bool
        let metalFXOutputWidth: Int
        let metalFXOutputHeight: Int
        let needsHalationPass: Bool
        /// Non-nil only when the custom-shader stage runs.
        let customPipeline: MTLRenderPipelineState?
        let useGhosting: Bool
        let displayPipeline: MTLRenderPipelineState
        let ghostBlendPipeline: MTLRenderPipelineState

        var needsTwoPass: Bool { customPipeline != nil || useGhosting }
    }

    /// What the stages of one frame share.
    private struct FrameEncoding {
        let commandBuffer: MTLCommandBuffer
        var uniforms: RenderUniforms
        let lut: MTLTexture
        /// Objects the unretained command buffer uses; kept alive until the GPU finishes.
        var pinnedObjects: [AnyObject]
        var retainedTextures: [CVMetalTexture] = []

        /// The uniforms for a pass that covers its whole target with no crop, scale or rotation.
        var fullFrameUniforms: RenderUniforms {
            var u = uniforms
            u.scale = SIMD2<Float>(1, 1)
            u.uvOrigin = SIMD2<Float>(0, 0)
            u.uvSize = SIMD2<Float>(1, 1)
            u.transformFlags = 0
            return u
        }
    }

    /// The texture(s) Stage B samples: RGB, or Y plus CbCr when sampling bi-planar YUV directly.
    private struct StageSource {
        let texture: MTLTexture
        let chroma: MTLTexture?
    }

    func encodeFrame(
        source: FrameSource,
        target: FrameTarget,
        scale: SIMD2<Float>,
        timeSeconds: Float,
        config: FrameConfig,
        resolvedColor: (matrix: UInt32, primaries: UInt32, transfer: UInt32, isHDR: Bool),
        textureCache: CVMetalTextureCache,
        path: RenderPath,
        options: FrameOptions
    ) -> MTLCommandBuffer? {
        var passState = path.passState
        defer { path.passState = passState }
        passState.slot ^= 1
        let slot = passState.slot

        if config.ghostingGen != path.ghostingGeneration {
            path.ghostingGeneration = config.ghostingGen
            passState.hasPrevious = false
        }

        guard let plan = makeFramePlan(source: source, target: target, config: config,
                                       resolvedColor: resolvedColor, options: options),
              // Unretained references avoid per-draw retain/release traffic; everything the GPU
              // touches is pinned in the completion handler at the end.
              let commandBuffer = path.queue.makeCommandBufferWithUnretainedReferences() else {
            return nil
        }
        if path === previewPath {
            let label: String = if plan.useMetalFX {
                "MetalFX 2×"
            } else if plan.useDirectYUV {
                "Direct YUV"
            } else if plan.needsSourcePrepass {
                "2-Stage RGB"
            } else {
                "Direct RGB"
            }
            presentStateLock.withLock { $0.pathLabel = label }
        }
        let lut = config.lutTexture ?? dummyLUTTexture
        var frame = FrameEncoding(
            commandBuffer: commandBuffer,
            uniforms: makeUniforms(source: source, target: target, scale: scale, timeSeconds: timeSeconds,
                                   config: config, resolvedColor: resolvedColor, plan: plan),
            lut: lut,
            pinnedObjects: [lut, plan.displayPipeline]
        )

        // 1-2. Source, optional MetalFX spatial upscale, and halation prepasses run before the target is acquired.
        guard let rawStageSource = encodeSourceStage(source: source, plan: plan, config: config,
                                                     textureCache: textureCache, path: path, slot: slot,
                                                     passState: &passState, frame: &frame) else {
            return nil
        }
        let stageSource = encodeMetalFXStage(source: rawStageSource, plan: plan,
                                             slot: slot, passState: &passState, frame: &frame)
        let halation = encodeHalationStage(source: source, plan: plan, sourceTexture: stageSource.texture,
                                           path: path, slot: slot, passState: &passState, frame: &frame)

        guard let targetTexture = target.acquire(),
              targetTexture.pixelFormat == target.pixelFormat else {
            return nil
        }
        frame.pinnedObjects.append(targetTexture)
        frame.uniforms.targetWidth = UInt32(max(targetTexture.width, 2))
        frame.uniforms.targetHeight = UInt32(max(targetTexture.height, 2))

        // Ghosting history is only meaningful for one target size and format.
        let postKey = PostTargetKey(width: targetTexture.width, height: targetTexture.height,
                                    pixelFormat: target.pixelFormat)
        if passState.postTargetKey != postKey {
            passState.postTargetKey = postKey
            passState.hasPrevious = false
        }

        // 3. Display pass, straight into the target unless a later stage still has to run.
        let displayTarget: MTLTexture
        if plan.needsTwoPass {
            guard let scratch = ensureOffscreenTexture(&passState.intermediate[slot],
                                                       width: targetTexture.width, height: targetTexture.height,
                                                       pixelFormat: target.pixelFormat) else {
                return nil
            }
            displayTarget = scratch.texture
            frame.pinnedObjects.append(displayTarget)
        } else {
            displayTarget = targetTexture
        }
        guard encodeDisplayStage(into: displayTarget, source: stageSource, halation: halation,
                                 scale: scale, path: path, plan: plan, frame: &frame) else {
            return nil
        }

        // 4. Custom shader: into the target, or into a second scratch when ghosting follows.
        var latest = displayTarget
        if let customPipeline = plan.customPipeline {
            let customTarget: MTLTexture
            if plan.useGhosting {
                guard let scratch = ensureOffscreenTexture(&passState.postCustomIntermediate[slot],
                                                           width: targetTexture.width, height: targetTexture.height,
                                                           pixelFormat: target.pixelFormat) else {
                    return nil
                }
                customTarget = scratch.texture
                frame.pinnedObjects.append(customTarget)
            } else {
                customTarget = targetTexture
            }
            encodeCustomShaderStage(customPipeline, from: latest, into: customTarget,
                                    intensity: config.display.effects.customMetalIntensity, path: path, frame: &frame)
            latest = customTarget
        }

        // 5. Ghosting writes the final image and the next frame's history in one pass.
        if plan.useGhosting {
            encodeGhostingStage(from: latest, into: targetTexture, pixelFormat: target.pixelFormat,
                                intensity: config.display.effects.ghostingIntensity, plan: plan,
                                path: path, passState: &passState, frame: &frame)
        }

        // Pin the capture buffer, its Metal wrappers and every unretained resource until the GPU is done.
        nonisolated(unsafe) let gpuPixelBuffer = source.pixelBuffer
        nonisolated(unsafe) let gpuTextures = frame.retainedTextures
        nonisolated(unsafe) let gpuResources = frame.pinnedObjects
        commandBuffer.addCompletedHandler { _ in
            _ = (gpuPixelBuffer, gpuTextures, gpuResources)
        }
        return commandBuffer
    }

    private func makeFramePlan(
        source: FrameSource,
        target: FrameTarget,
        config: FrameConfig,
        resolvedColor: (matrix: UInt32, primaries: UInt32, transfer: UInt32, isHDR: Bool),
        options: FrameOptions
    ) -> FramePlan? {
        let display = config.display
        let effects = display.effects
        let isLinearHDROutput = (target.pixelFormat == .rgba16Float)
        let encodesPQ = options.encodePQForRecording && isLinearHDROutput
        let outputMode: UInt32 = if encodesPQ {
            3 // BT.2020 PQ (HDR10 recordings)
        } else if isLinearHDROutput {
            2 // Extended Linear Display P3 (EDR preview, HDR snapshots)
        } else if display.colorSpaceMode == .displayP3 || resolvedColor.primaries == 1 {
            1 // SDR Display P3
        } else {
            0 // SDR Rec.709 / sRGB
        }
        let isFullRange: UInt32 = switch display.colorRangeOverride {
        case .auto: PixelFormatClassifier.isFullRangeFormat(source.pixelFormat) ? 1 : 0
        case .limited: 0
        case .full: 1
        }

        var effectFlags: UInt32 = 0
        if effects.crtScanlinesEnabled { effectFlags |= 1 << 0 }
        if effects.crtPhosphorEnabled { effectFlags |= 1 << 1 }
        if effects.lcdGridEnabled { effectFlags |= 1 << 2 }
        if effects.monochromeEnabled { effectFlags |= 1 << 3 }
        if effects.vividEnabled { effectFlags |= 1 << 4 }
        if effects.customCubeEnabled && config.lutTexture != nil { effectFlags |= 1 << 5 }
        if effects.pictureEnabled { effectFlags |= 1 << 6 }

        let hasColorConv = !(resolvedColor.transfer == 0 && resolvedColor.primaries == 0 && outputMode == 0)
        let hasEffects = (effectFlags & (64 | 32 | 16 | 8 | 4)) != 0
        let crtScanlines = effects.crtScanlinesEnabled && effects.scanlineIntensity > 0.001
        let crtPhosphor = effects.crtPhosphorEnabled
            && (effects.phosphorIntensity > 0.001 || effects.phosphorGlow > 0.001)
        let needsHalationPass = crtPhosphor && effects.phosphorGlow > 0.001

        // Apple MetalFX spatial upscaling runs in the same command buffer (0 added frames) up to 2x
        // source resolution when the display target is larger than the incoming video frame.
        let maxMetalTextureDim = 16384
        let wantsMetalFX = display.scalingFilter == .metalFX
            && isMetalFXSupported
            && (target.width > source.width || target.height > source.height)
        let metalFXOutputWidth = wantsMetalFX ? max(source.width, min(target.width, min(source.width * 2, maxMetalTextureDim))) : 0
        let metalFXOutputHeight = wantsMetalFX ? max(source.height, min(target.height, min(source.height * 2, maxMetalTextureDim))) : 0
        let useMetalFX = wantsMetalFX && (metalFXOutputWidth > source.width || metalFXOutputHeight > source.height)

        // When MetalFX already upscaled the source, Stage B samples with hardware bilinear (.smooth)
        // for zero double-sharpening and minimal Retina fragment cost. If MetalFX is selected on a
        // 1:1 or downscaled target, fall back cleanly to Bicubic.
        let stageBFilterMode: UInt32 = if useMetalFX {
            ScalingFilter.smooth.rawValue
        } else if display.scalingFilter == .metalFX {
            ScalingFilter.bicubic.rawValue
        } else {
            display.scalingFilter.rawValue
        }

        let hasSharpness = display.sharpness > 0.001 && stageBFilterMode != ScalingFilter.pixel.rawValue

        // Bi-planar YUV is sampled straight from its planes unless deinterlacing, composite
        // sharpening, MetalFX upscaling, or the halation prepass need an RGB source texture.
        let useDirectYUV = Self.biPlanarYUVFormats.contains(source.pixelFormat)
            && display.deinterlaceMode == .off
            && display.compositeFilter == .off
            && !needsHalationPass
            && !useMetalFX
        let isDirectRGB = source.pixelFormat == kCVPixelFormatType_32BGRA
            || source.pixelFormat == kCVPixelFormatType_ARGB2101010LEPacked
            || source.pixelFormat == kCVPixelFormatType_64RGBAHalf
        let needsSourcePrepass = !useDirectYUV
            && (useMetalFX || !isDirectRGB || display.deinterlaceMode != .off || display.compositeFilter != .off)

        let customCandidate = (target.pixelFormat == .bgra8Unorm) ? config.customOffscreenPipeline : config.customPipeline
        let customPipeline = (effects.customMetalEnabled && !isLinearHDROutput) ? customCandidate : nil

        let ghostBlendPipeline: MTLRenderPipelineState = if isLinearHDROutput {
            hdrGhostBlendPipeline
        } else if target.pixelFormat == .bgra8Unorm {
            offscreenGhostBlendPipeline
        } else {
            sdrGhostBlendPipeline
        }

        guard let displayPipe = displayPipeline(for: DisplayPipelineKey(
            pixelFormat: target.pixelFormat,
            filterMode: stageBFilterMode,
            hasColorConv: hasColorConv,
            hasEffects: hasEffects,
            crtScanlines: crtScanlines,
            crtPhosphor: crtPhosphor,
            hasTransform: effects.transformFlags != 0,
            hasSharpness: hasSharpness,
            directYUV: useDirectYUV
        )) else {
            return nil
        }

        return FramePlan(
            isLinearHDROutput: isLinearHDROutput,
            encodesPQ: encodesPQ,
            outputMode: outputMode,
            isFullRange: isFullRange,
            effectFlags: effectFlags,
            hasColorConv: hasColorConv,
            hasEffects: hasEffects,
            useDirectYUV: useDirectYUV,
            needsSourcePrepass: needsSourcePrepass,
            useMetalFX: useMetalFX,
            metalFXOutputWidth: metalFXOutputWidth,
            metalFXOutputHeight: metalFXOutputHeight,
            needsHalationPass: needsHalationPass,
            customPipeline: customPipeline,
            useGhosting: options.allowGhosting && effects.lcdGhostingEnabled,
            displayPipeline: displayPipe,
            ghostBlendPipeline: ghostBlendPipeline
        )
    }

    private func makeUniforms(
        source: FrameSource,
        target: FrameTarget,
        scale: SIMD2<Float>,
        timeSeconds: Float,
        config: FrameConfig,
        resolvedColor: (matrix: UInt32, primaries: UInt32, transfer: UInt32, isHDR: Bool),
        plan: FramePlan
    ) -> RenderUniforms {
        let display = config.display
        let effects = display.effects
        let uvCrop = display.aspectRatioOverride.uvCrop(overscanX: display.overscanX, overscanY: display.overscanY)
        return RenderUniforms(
            scale: scale,
            uvOrigin: uvCrop.origin,
            uvSize: uvCrop.size,
            videoWidth: UInt32(source.width),
            videoHeight: UInt32(source.height),
            targetWidth: UInt32(max(target.width, 2)),
            targetHeight: UInt32(max(target.height, 2)),
            isFullRange: plan.isFullRange,
            deinterlaceMode: display.deinterlaceMode.rawValue,
            ycbcrMatrixMode: resolvedColor.matrix,
            filterMode: display.scalingFilter.rawValue,
            compositeMode: display.compositeFilter.rawValue,
            effectFlags: plan.effectFlags,
            transformFlags: effects.transformFlags,
            colorPrimariesMode: resolvedColor.primaries,
            transferMode: resolvedColor.transfer,
            outputMode: plan.outputMode,
            // PQ recordings target a 1000-nit mastering peak (SDR white = 203 nits) rather than the
            // headroom of whichever display the window happens to be on.
            edrHeadroom: plan.encodesPQ ? Float(1000.0 / 203.0) : config.edrHeadroom,
            scanlineIntensity: effects.scanlineIntensity,
            scanlineWeight: effects.scanlineWeight,
            phosphorIntensity: effects.phosphorIntensity,
            phosphorGlow: effects.phosphorGlow,
            lcdGridIntensity: effects.lcdGridIntensity,
            monochromeIntensity: effects.monochromeIntensity,
            monochromeTint: effects.monochromeTint,
            vividIntensity: effects.vividIntensity,
            vividContrast: effects.vividContrast,
            cubeIntensity: effects.customCubeIntensity,
            lutSize: config.lutSize,
            timeSeconds: timeSeconds,
            pictureBrightness: effects.pictureBrightness,
            pictureContrast: effects.pictureContrast,
            pictureGamma: effects.pictureGamma,
            pictureSaturation: effects.pictureSaturation,
            lutDomainMinR: config.lutDomainMin.x,
            lutDomainMinG: config.lutDomainMin.y,
            lutDomainMinB: config.lutDomainMin.z,
            lutDomainInvRangeR: config.lutDomainInvRange.x,
            lutDomainInvRangeG: config.lutDomainInvRange.y,
            lutDomainInvRangeB: config.lutDomainInvRange.z,
            sharpness: display.sharpness
        )
    }

    /// Stage 1: wraps the capture buffer without copying and, when needed, unpacks it to an RGB
    /// texture at source resolution (Stage A).
    private func encodeSourceStage(
        source: FrameSource,
        plan: FramePlan,
        config: FrameConfig,
        textureCache: CVMetalTextureCache,
        path: RenderPath,
        slot: Int,
        passState: inout PassState,
        frame: inout FrameEncoding
    ) -> StageSource? {
        let pixelBuffer = source.pixelBuffer
        let width = source.width
        let height = source.height
        let pixelFormat = source.pixelFormat

        if plan.useDirectYUV {
            let is422 = pixelFormat == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
                || pixelFormat == kCVPixelFormatType_422YpCbCr10BiPlanarFullRange
            guard let bound = wrapBiPlanarYUV(pixelBuffer: pixelBuffer, textureCache: textureCache,
                                              width: width, height: height,
                                              is10Bit: PixelFormatClassifier.is10BitFormat(pixelFormat),
                                              is422: is422),
                  let chroma = bound.tex1 else {
                return nil
            }
            frame.retainedTextures = bound.retained
            return StageSource(texture: bound.tex0, chroma: chroma)
        }

        guard plan.needsSourcePrepass else {
            let mtlFormat: MTLPixelFormat = switch pixelFormat {
            case kCVPixelFormatType_ARGB2101010LEPacked: .bgr10a2Unorm
            case kCVPixelFormatType_64RGBAHalf: .rgba16Float
            default: .bgra8Unorm
            }
            guard let bound = wrapSinglePlane(pixelBuffer: pixelBuffer, textureCache: textureCache,
                                              mtlPixelFormat: mtlFormat, width: width, height: height) else {
                return nil
            }
            frame.retainedTextures = bound.retained
            return StageSource(texture: bound.tex0, chroma: nil)
        }

        // Stage A outputs transfer-encoded [0, 1] RGB (Stage B performs HDR/EDR linearization),
        // so 10-bit .bgr10a2Unorm preserves full 8/10-bit YUV/HLG/PQ precision at half the bandwidth
        // of .rgba16Float. Only 64RGBAHalf extended-range float sources need .rgba16Float here.
        let sourceRGBFormat: MTLPixelFormat = (pixelFormat == kCVPixelFormatType_64RGBAHalf)
            ? .rgba16Float
            : .bgr10a2Unorm
        guard let sourceAlloc = ensureOffscreenTexture(&passState.sourceRGB[slot],
                                                       width: width, height: height,
                                                       pixelFormat: sourceRGBFormat) else {
            return nil
        }

        let sourceKind: UnpackSourceKind
        let boundTextures: (tex0: MTLTexture, tex1: MTLTexture?, retained: [CVMetalTexture])?
        switch pixelFormat {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            sourceKind = .nv12
            boundTextures = wrapBiPlanarYUV(pixelBuffer: pixelBuffer, textureCache: textureCache,
                                            width: width, height: height, is10Bit: false, is422: false)
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
            sourceKind = .nv12
            boundTextures = wrapBiPlanarYUV(pixelBuffer: pixelBuffer, textureCache: textureCache,
                                            width: width, height: height, is10Bit: true, is422: false)
        case kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarFullRange:
            sourceKind = .nv12
            boundTextures = wrapBiPlanarYUV(pixelBuffer: pixelBuffer, textureCache: textureCache,
                                            width: width, height: height, is10Bit: true, is422: true)
        case kCVPixelFormatType_422YpCbCr8: // '2vuy' (UYVY)
            sourceKind = .uyvy
            boundTextures = wrapSinglePlane(pixelBuffer: pixelBuffer, textureCache: textureCache,
                                            mtlPixelFormat: .rgba8Unorm, width: width / 2, height: height)
        case kCVPixelFormatType_422YpCbCr8_yuvs: // 'yuvs' (YUY2)
            sourceKind = .yuy2
            boundTextures = wrapSinglePlane(pixelBuffer: pixelBuffer, textureCache: textureCache,
                                            mtlPixelFormat: .rgba8Unorm, width: width / 2, height: height)
        case kCVPixelFormatType_ARGB2101010LEPacked:
            sourceKind = .bgra
            boundTextures = wrapSinglePlane(pixelBuffer: pixelBuffer, textureCache: textureCache,
                                            mtlPixelFormat: .bgr10a2Unorm, width: width, height: height)
        case kCVPixelFormatType_64RGBAHalf:
            sourceKind = .bgra
            boundTextures = wrapSinglePlane(pixelBuffer: pixelBuffer, textureCache: textureCache,
                                            mtlPixelFormat: .rgba16Float, width: width, height: height)
        case kCVPixelFormatType_32BGRA:
            sourceKind = .bgra
            boundTextures = wrapSinglePlane(pixelBuffer: pixelBuffer, textureCache: textureCache,
                                            mtlPixelFormat: .bgra8Unorm, width: width, height: height)
        default:
            return nil
        }

        let unpackFilterMode: UInt32 = (sourceKind == .nv12 && config.display.compositeFilter == .off)
            ? (config.display.scalingFilter == .metalFX ? ScalingFilter.bicubic.rawValue : config.display.scalingFilter.rawValue)
            : 0
        guard let boundTextures,
              let unpackPipe = unpackPipeline(for: UnpackPipelineKey(
                  sourceKind: sourceKind,
                  pixelFormat: sourceRGBFormat,
                  deinterlaceMode: config.display.deinterlaceMode.rawValue,
                  compositeMode: config.display.compositeFilter.rawValue,
                  filterMode: unpackFilterMode
              )) else {
            return nil
        }
        frame.retainedTextures = boundTextures.retained
        frame.pinnedObjects.append(unpackPipe)
        frame.pinnedObjects.append(sourceAlloc.texture)

        path.unpackPass.colorAttachments[0].texture = sourceAlloc.texture
        guard let encoder = frame.commandBuffer.makeRenderCommandEncoder(descriptor: path.unpackPass) else {
            return nil
        }
        var unpackUniforms = frame.fullFrameUniforms
        encoder.setRenderPipelineState(unpackPipe)
        encoder.setVertexBytes(&unpackUniforms, length: MemoryLayout<RenderUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&unpackUniforms, length: MemoryLayout<RenderUniforms>.stride, index: 0)
        encoder.setFragmentTexture(boundTextures.tex0, index: 0)
        if let tex1 = boundTextures.tex1 {
            encoder.setFragmentTexture(tex1, index: 1)
        }
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
        return StageSource(texture: sourceAlloc.texture, chroma: nil)
    }

    /// Stage 1b: Apple MetalFX spatial upscaling (`MTLFXSpatialScaler`) up to 2× source resolution
    /// inside the same command buffer (0 added frames). Falls back to the unmodified source texture
    /// if disabled or if scaler creation fails.
    private func encodeMetalFXStage(
        source: StageSource,
        plan: FramePlan,
        slot: Int,
        passState: inout PassState,
        frame: inout FrameEncoding
    ) -> StageSource {
        guard plan.useMetalFX, source.chroma == nil else {
            return source
        }
        let inTex = source.texture
        let outW = plan.metalFXOutputWidth
        let outH = plan.metalFXOutputHeight
        let format = inTex.pixelFormat
        guard let outAlloc = ensureOffscreenTexture(
            &passState.upscaledRGB[slot],
            width: outW,
            height: outH,
            pixelFormat: format,
            usage: [.renderTarget, .shaderRead, .shaderWrite]
        ) else {
            return source
        }

        let isFloatHDR = (format == .rgba16Float)
        let key = SpatialScalerKey(
            inputWidth: inTex.width,
            inputHeight: inTex.height,
            outputWidth: outW,
            outputHeight: outH,
            pixelFormat: format,
            isHDR: isFloatHDR
        )
        let scaler: MTLFXSpatialScaler
        if let existing = passState.spatialScaler, passState.spatialScalerKey == key {
            scaler = existing
        } else {
            let desc = MTLFXSpatialScalerDescriptor()
            desc.inputWidth = inTex.width
            desc.inputHeight = inTex.height
            desc.outputWidth = outW
            desc.outputHeight = outH
            desc.colorTextureFormat = format
            desc.outputTextureFormat = format
            desc.colorProcessingMode = isFloatHDR ? .hdr : .perceptual
            guard let created = desc.makeSpatialScaler(device: device) else {
                return source
            }
            passState.spatialScaler = created
            passState.spatialScalerKey = key
            scaler = created
        }

        scaler.colorTexture = inTex
        scaler.outputTexture = outAlloc.texture
        scaler.encode(commandBuffer: frame.commandBuffer)
        frame.pinnedObjects.append(scaler)
        frame.pinnedObjects.append(outAlloc.texture)
        return StageSource(texture: outAlloc.texture, chroma: nil)
    }

    /// Stage 2: quarter-resolution CRT faceplate halation (~0.04 ms on M1). Returns a 1x1 black
    /// texture when the stage doesn't run, so Stage B can always bind something.
    private func encodeHalationStage(
        source: FrameSource,
        plan: FramePlan,
        sourceTexture: MTLTexture,
        path: RenderPath,
        slot: Int,
        passState: inout PassState,
        frame: inout FrameEncoding
    ) -> MTLTexture {
        var halationTexture: MTLTexture = dummyHalationTexture
        if plan.needsHalationPass,
           let haloAlloc = ensureOffscreenTexture(&passState.halation[slot],
                                                  width: max(source.width / 4, 2),
                                                  height: max(source.height / 4, 2),
                                                  pixelFormat: .rgba16Float),
           let haloPipe = halationPipeline(for: HalationPipelineKey(
               pixelFormat: .rgba16Float,
               hasColorConv: plan.hasColorConv,
               hasEffects: plan.hasEffects
           )) {
            frame.pinnedObjects.append(haloPipe)
            frame.pinnedObjects.append(haloAlloc.texture)
            path.halationPass.colorAttachments[0].texture = haloAlloc.texture
            if let encoder = frame.commandBuffer.makeRenderCommandEncoder(descriptor: path.halationPass) {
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
    private func encodeDisplayStage(
        into destination: MTLTexture,
        source: StageSource,
        halation: MTLTexture,
        scale: SIMD2<Float>,
        path: RenderPath,
        plan: FramePlan,
        frame: inout FrameEncoding
    ) -> Bool {
        // When the picture doesn't cover the whole target (letterbox/pillarbox), clear the bars.
        let coversFullTarget = (scale.x >= 0.9999 && scale.y >= 0.9999)
        path.displayPass.colorAttachments[0].loadAction = coversFullTarget ? .dontCare : .clear
        path.displayPass.colorAttachments[0].texture = destination
        guard let encoder = frame.commandBuffer.makeRenderCommandEncoder(descriptor: path.displayPass) else {
            return false
        }
        encoder.setRenderPipelineState(plan.displayPipeline)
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
    private func encodeCustomShaderStage(
        _ pipeline: MTLRenderPipelineState,
        from input: MTLTexture,
        into destination: MTLTexture,
        intensity: Float,
        path: RenderPath,
        frame: inout FrameEncoding
    ) {
        frame.pinnedObjects.append(pipeline)
        path.postPass.colorAttachments[0].loadAction = .dontCare
        path.postPass.colorAttachments[0].texture = destination
        path.postPass.colorAttachments[1].texture = nil
        guard let encoder = frame.commandBuffer.makeRenderCommandEncoder(descriptor: path.postPass) else {
            return
        }
        var uniforms = frame.fullFrameUniforms
        var intensity = intensity
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<RenderUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&intensity, length: MemoryLayout<Float>.stride, index: 0)
        encoder.setFragmentTexture(input, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
    }

    /// Stage 5: blends the current image with last frame's history, writing the visible result and
    /// the next history texture in one pass (ping-ponged between `previous` and `historyBack`).
    private func encodeGhostingStage(
        from input: MTLTexture,
        into destination: MTLTexture,
        pixelFormat: MTLPixelFormat,
        intensity: Float,
        plan: FramePlan,
        path: RenderPath,
        passState: inout PassState,
        frame: inout FrameEncoding
    ) {
        guard let prevAllocation = ensureOffscreenTexture(&passState.previous,
                                                          width: input.width, height: input.height,
                                                          pixelFormat: pixelFormat),
              let nextAllocation = ensureOffscreenTexture(&passState.historyBack,
                                                          width: input.width, height: input.height,
                                                          pixelFormat: pixelFormat) else {
            return
        }
        if prevAllocation.wasRecreated || nextAllocation.wasRecreated {
            passState.hasPrevious = false
        }
        let previous = passState.hasPrevious ? prevAllocation.texture : input
        let nextHistory = nextAllocation.texture
        frame.pinnedObjects.append(plan.ghostBlendPipeline)
        frame.pinnedObjects.append(previous)
        frame.pinnedObjects.append(nextHistory)

        path.postPass.colorAttachments[0].loadAction = .dontCare
        path.postPass.colorAttachments[0].texture = destination
        path.postPass.colorAttachments[1].texture = nextHistory
        path.postPass.colorAttachments[1].loadAction = .dontCare
        path.postPass.colorAttachments[1].storeAction = .store
        if let encoder = frame.commandBuffer.makeRenderCommandEncoder(descriptor: path.postPass) {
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
        path.postPass.colorAttachments[1].texture = nil
        swap(&passState.previous, &passState.historyBack)
        passState.hasPrevious = true
    }

    // MARK: - Texture & Pass Encoding Helpers

    func resolveColorPipeline(
        pixelBuffer: CVPixelBuffer,
        width: Int,
        height: Int,
        mode: ColorSpaceMode,
        updateObservedCache: Bool = true
    ) -> (matrix: UInt32, primaries: UInt32, transfer: UInt32, isHDR: Bool) {
        switch mode {
        case .rec709:
            return (0, 0, 0, false)
        case .rec601:
            return (1, 0, 0, false)
        case .displayP3:
            return (0, 1, 0, false)
        case .rec2020:
            return (2, 2, 0, false)
        case .hdr10PQ:
            return (2, 2, 1, true)
        case .hlg:
            return (2, 2, 2, true)
        case .auto:
            // Avoid 180 CoreFoundation CVBufferCopyAttachment lookups/sec on the hot loop:
            // inspect attachments on the first frame, on any resolution/format/reset change,
            // and re-verify periodically every 30 frames (~0.5 s) for dynamic HDR switches.
            if updateObservedCache {
                let shouldInspect = (colorAttachmentCheckCounter % 30) == 0
                    || lastObservedMatrixMode == nil
                colorAttachmentCheckCounter &+= 1
                if !shouldInspect,
                   let m = lastObservedMatrixMode,
                   let p = lastObservedPrimariesMode,
                   let t = lastObservedTransferMode {
                    return (m, p, t, t != 0)
                }
            }

            let matrix: UInt32 = {
                if let m = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, nil) {
                    let val: UInt32
                    if CFEqual(m, kCVImageBufferYCbCrMatrix_ITU_R_601_4) {
                        val = 1
                    } else if CFEqual(m, kCVImageBufferYCbCrMatrix_ITU_R_2020) {
                        val = 2
                    } else {
                        val = 0
                    }
                    if updateObservedCache { lastObservedMatrixMode = val }
                    return val
                }
                let fallback: UInt32 = (updateObservedCache ? lastObservedMatrixMode : nil) ?? (height <= 576 ? 1 : 0)
                if updateObservedCache { lastObservedMatrixMode = fallback }
                return fallback
            }()

            let primaries: UInt32 = {
                if let p = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, nil) {
                    let val: UInt32
                    if CFEqual(p, kCVImageBufferColorPrimaries_P3_D65) {
                        val = 1
                    } else if CFEqual(p, kCVImageBufferColorPrimaries_ITU_R_2020) {
                        val = 2
                    } else {
                        val = 0
                    }
                    if updateObservedCache { lastObservedPrimariesMode = val }
                    return val
                }
                let fallback: UInt32 = (updateObservedCache ? lastObservedPrimariesMode : nil) ?? (matrix == 2 ? 2 : 0)
                if updateObservedCache { lastObservedPrimariesMode = fallback }
                return fallback
            }()

            let transfer: UInt32 = {
                if let tf = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, nil) {
                    let val: UInt32
                    if CFEqual(tf, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ) {
                        val = 1
                    } else if CFEqual(tf, kCVImageBufferTransferFunction_ITU_R_2100_HLG) {
                        val = 2
                    } else {
                        val = 0
                    }
                    if updateObservedCache { lastObservedTransferMode = val }
                    return val
                }
                let fallback: UInt32 = (updateObservedCache ? lastObservedTransferMode : nil) ?? 0
                if updateObservedCache { lastObservedTransferMode = fallback }
                return fallback
            }()

            return (matrix, primaries, transfer, transfer != 0)
        }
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

    private func wrapBiPlanarYUV(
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

    private func wrapSinglePlane(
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

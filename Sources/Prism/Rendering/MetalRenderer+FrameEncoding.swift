import CoreVideo
import Foundation
import Metal
import MetalFX
import PrismShaderTypes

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
    //   4. custom    the user's .metal shader (SDR transfer-encoded or HDR extended linear)
    //   5. ghosting  LCD persistence blend with the previous frame's history (+1 frame)
    //   6. pqEncode  deferred ST.2084 PQ encode when a custom shader runs on an HDR10 PQ target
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

    /// Which stages run and with which pipelines, decided once per frame. Making it builds nothing.
    struct FramePlan {
        let isLinearHDROutput: Bool
        let encodesPQ: Bool
        let defersPQEncode: Bool
        let outputMode: UInt32
        let ycbcrRangeMode: UInt32
        let effectFlags: UInt32
        let useDirectYUV: Bool
        let useMetalFX: Bool
        let metalFXOutputWidth: Int
        let metalFXOutputHeight: Int
        /// Non-nil only when the custom-shader stage runs.
        let customPipeline: MTLRenderPipelineState?
        let useGhosting: Bool
        let pipelines: FramePipelineKeys
        let ghostBlendPipeline: MTLRenderPipelineState

        var needsTwoPass: Bool { customPipeline != nil || useGhosting }
    }

    /// CoreVideo textures a submitted frame still uses, plus the cache that made them.
    ///
    /// Completion handlers must hold this instead of bare `CVMetalTexture`s. If the renderer goes away
    /// while the GPU is finishing, destroying the cache on one thread while Metal's completion thread
    /// releases its textures crashes inside CoreVideo.
    final class InFlightTextures {
        private var textures: [CVMetalTexture]
        private let cache: CVMetalTextureCache

        init(_ textures: [CVMetalTexture], cache: CVMetalTextureCache) {
            self.textures = textures
            self.cache = cache
        }

        deinit {
            textures.removeAll() // Before `cache` is released.
        }
    }

    /// What the stages of one frame share.
    struct FrameEncoding {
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
    struct StageSource {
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
        pathState: inout RenderPathState,
        isPreviewPath: Bool,
        options: FrameOptions
    ) -> MTLCommandBuffer? {
        pathState.passState.slot ^= 1
        let slot = pathState.passState.slot

        if config.ghostingGen != pathState.ghostingGeneration {
            pathState.ghostingGeneration = config.ghostingGen
            pathState.passState.hasPrevious = false
        }

        let plan = makeFramePlan(source: source, target: target, config: config,
                                 resolvedColor: resolvedColor, options: options)
        guard let displayPipeline = displayPipeline(for: plan.pipelines.display),
              // Unretained references avoid per-draw retain/release traffic; everything the GPU
              // touches is pinned in the completion handler at the end.
              let commandBuffer = pathState.queue.makeCommandBufferWithUnretainedReferences() else {
            return nil
        }
        let lut = config.lutTexture ?? dummyLUTTexture
        let chromaOffset: SIMD2<Float>
        if isPreviewPath,
           !pathState.colorCache.shouldInspectChroma,
           let cached = pathState.colorCache.lastObservedChromaOffset {
            chromaOffset = cached
        } else {
            let computed = resolveChromaOffset(
                pixelBuffer: source.pixelBuffer,
                width: source.width,
                height: source.height,
                pixelFormat: source.pixelFormat
            )
            if isPreviewPath {
                pathState.colorCache.lastObservedChromaOffset = computed
                pathState.colorCache.shouldInspectChroma = false
            }
            chromaOffset = computed
        }
        var frame = FrameEncoding(
            commandBuffer: commandBuffer,
            uniforms: makeUniforms(source: source, target: target, scale: scale, chromaOffset: chromaOffset,
                                   timeSeconds: timeSeconds, config: config, resolvedColor: resolvedColor, plan: plan),
            lut: lut,
            pinnedObjects: [lut, displayPipeline]
        )

        // 1-2. Source, optional MetalFX spatial upscale, and halation prepasses run before the target is acquired.
        guard let rawStageSource = encodeSourceStage(source: source, plan: plan,
                                                     pathState: &pathState, slot: slot, frame: &frame) else {
            return nil
        }
        let (stageSource, didUseMetalFX) = encodeMetalFXStage(source: rawStageSource, plan: plan,
                                                              slot: slot, passState: &pathState.passState, frame: &frame)
        if isPreviewPath {
            let label: String = if didUseMetalFX {
                "MetalFX 2×"
            } else if plan.useDirectYUV {
                "Direct YUV"
            } else if plan.pipelines.unpack != nil {
                "2-Stage RGB"
            } else {
                "Direct RGB"
            }
            presentStateLock.withLock {
                $0.pathLabel = label
                $0.metalFXActive = didUseMetalFX
            }
        }
        let halation = encodeHalationStage(source: source, plan: plan, sourceTexture: stageSource.texture,
                                           pathState: &pathState, slot: slot, frame: &frame)

        guard let targetTexture = target.acquire(),
              targetTexture.pixelFormat == target.pixelFormat else {
            return nil
        }
        frame.pinnedObjects.append(targetTexture)
        frame.uniforms.targetWidth = UInt32(max(targetTexture.width, 2))
        frame.uniforms.targetHeight = UInt32(max(targetTexture.height, 2))

        // Ghosting history is only meaningful for one target size, format, and PQ/linear domain.
        let postKey = PostTargetKey(width: targetTexture.width, height: targetTexture.height,
                                    pixelFormat: target.pixelFormat, deferredPQ: plan.defersPQEncode)
        if pathState.passState.postTargetKey != postKey {
            pathState.passState.postTargetKey = postKey
            pathState.passState.hasPrevious = false
        }

        // 3. Display pass, straight into the target unless a later stage still has to run.
        let displayTarget: MTLTexture
        if plan.needsTwoPass {
            guard let scratch = ensureOffscreenTexture(&pathState.passState.intermediate[slot],
                                                       width: targetTexture.width, height: targetTexture.height,
                                                       pixelFormat: target.pixelFormat) else {
                return nil
            }
            displayTarget = scratch.texture
            frame.pinnedObjects.append(displayTarget)
        } else {
            displayTarget = targetTexture
        }
        guard encodeDisplayStage(displayPipeline, into: displayTarget, source: stageSource, halation: halation,
                                 scale: scale, displayPass: pathState.displayPass, frame: &frame) else {
            return nil
        }

        // 4. Custom shader: into the target, or into a second scratch when ghosting or deferred PQ follows.
        var latest = displayTarget
        if let customPipeline = plan.customPipeline {
            let customTarget: MTLTexture
            if plan.useGhosting || plan.defersPQEncode {
                guard let scratch = ensureOffscreenTexture(&pathState.passState.postCustomIntermediate[slot],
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
                                    intensity: config.display.effects.customMetalIntensity,
                                    plan: plan,
                                    postPass: pathState.postPass, frame: &frame)
            latest = customTarget
        }

        // 5. Ghosting writes the blended image and next history in one pass (reusing displayTarget when deferred PQ follows).
        if plan.useGhosting {
            let ghostTarget = plan.defersPQEncode ? displayTarget : targetTexture
            encodeGhostingStage(from: latest, into: ghostTarget, pixelFormat: target.pixelFormat,
                                intensity: config.display.effects.ghostingIntensity, plan: plan,
                                pathState: &pathState, frame: &frame)
            latest = ghostTarget
        }

        // 6. Deferred ST.2084 PQ encode after custom HDR shader (and optional ghosting).
        if plan.defersPQEncode {
            encodePQStage(from: latest, into: targetTexture, postPass: pathState.postPass, frame: &frame)
        }

        // Pin the capture buffer, its Metal wrappers and every unretained resource until the GPU is done.
        let boxedPixelBuffer = UncheckedSendableBox(source.pixelBuffer)
        let boxedTextures = UncheckedSendableBox(InFlightTextures(frame.retainedTextures, cache: pathState.textureCache))
        let boxedResources = UncheckedSendableBox(frame.pinnedObjects)
        commandBuffer.addCompletedHandler { _ in
            _ = (boxedPixelBuffer.value, boxedTextures.value, boxedResources.value)
        }
        return commandBuffer
    }

    func makeFramePlan(
        source: FrameSource,
        target: FrameTarget,
        config: FrameConfig,
        resolvedColor: (matrix: UInt32, primaries: UInt32, transfer: UInt32, isHDR: Bool),
        options: FrameOptions
    ) -> FramePlan {
        let display = config.display
        let effects = display.effects
        let isLinearHDROutput = (target.pixelFormat == .rgba16Float)
        let encodesPQ = options.encodePQForRecording && isLinearHDROutput
        let customCandidate: MTLRenderPipelineState? = switch target.pixelFormat {
        case .rgba16Float: config.customHDRPipeline
        case .bgra8Unorm: config.customOffscreenPipeline
        default: config.customPipeline
        }
        let customPipeline = effects.customMetalEnabled ? customCandidate : nil
        let defersPQEncode = encodesPQ && customPipeline != nil
        let outputMode: UInt32 = if defersPQEncode {
            PRISM_OUTPUT_LINEAR_P3_DEFERRED_PQ // Extended Linear Display P3 (BT.2020 + PQ-encoded in Stage 6 after custom shader / ghosting)
        } else if encodesPQ {
            PRISM_OUTPUT_BT2020_PQ // BT.2020 PQ (HDR10 recordings and HDR snapshots)
        } else if isLinearHDROutput {
            // Extended Linear Display P3 (EDR live preview); signed mode keeps out-of-P3 colors for a custom shader
            customPipeline != nil ? PRISM_OUTPUT_EDR_P3_SIGNED : PRISM_OUTPUT_EDR_P3
        } else if display.colorSpaceMode == .displayP3 || resolvedColor.primaries == PRISM_PRIMARIES_P3 {
            PRISM_OUTPUT_SDR_P3 // SDR Display P3
        } else {
            PRISM_OUTPUT_SDR_SRGB // SDR Rec.709 / sRGB
        }
        let isFullRange: Bool = switch display.colorRangeOverride {
        case .auto: PixelFormatClassifier.isFullRangeFormat(source.pixelFormat)
        case .limited: false
        case .full: true
        }
        let isTenBitBiPlanarYUV =
            source.pixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || source.pixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            || source.pixelFormat == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
            || source.pixelFormat == kCVPixelFormatType_422YpCbCr10BiPlanarFullRange
        let ycbcrRangeMode: UInt32 = if isTenBitBiPlanarYUV {
            isFullRange ? PRISM_RANGE_FULL_10BIT : PRISM_RANGE_VIDEO_10BIT
        } else {
            isFullRange ? PRISM_RANGE_FULL_8BIT : PRISM_RANGE_VIDEO_8BIT
        }

        var effectFlags: UInt32 = 0
        if effects.crtScanlinesEnabled { effectFlags |= PRISM_FX_SCANLINES }
        if effects.crtPhosphorEnabled { effectFlags |= PRISM_FX_CRT_PHOSPHOR }
        if effects.lcdGridEnabled { effectFlags |= PRISM_FX_LCD_GRID }
        if effects.monochromeEnabled { effectFlags |= PRISM_FX_MONOCHROME }
        if effects.vividEnabled { effectFlags |= PRISM_FX_VIVID }
        if effects.customCubeEnabled && config.lutTexture != nil { effectFlags |= PRISM_FX_CUBE_LUT }
        if effects.pictureEnabled { effectFlags |= PRISM_FX_PICTURE }

        let hasColorConv = !(resolvedColor.transfer == PRISM_TRANSFER_SDR
            && resolvedColor.primaries == PRISM_PRIMARIES_REC709
            && outputMode == PRISM_OUTPUT_SDR_SRGB)
        let needsHalationPass = Self.needsHalationPass(for: effects)

        // Apple MetalFX spatial upscaling runs in the same command buffer (0 added frames) up to 2x
        // source resolution when the display target is larger than the incoming video frame.
        let maxMetalTextureDim = 16384
        let wantsMetalFX = display.scalingFilter == .metalFX
            && isMetalFXSupported
            && (target.width > source.width || target.height > source.height)
        let metalFXOutputWidth = wantsMetalFX ? max(source.width, min(target.width, min(source.width * 2, maxMetalTextureDim))) : 0
        let metalFXOutputHeight = wantsMetalFX ? max(source.height, min(target.height, min(source.height * 2, maxMetalTextureDim))) : 0
        let useMetalFX = wantsMetalFX && (metalFXOutputWidth > source.width || metalFXOutputHeight > source.height)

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

        let ghostBlendPipeline: MTLRenderPipelineState = if isLinearHDROutput {
            hdrGhostBlendPipeline
        } else if target.pixelFormat == .bgra8Unorm {
            offscreenGhostBlendPipeline
        } else {
            sdrGhostBlendPipeline
        }

        let displayKey = Self.makeDisplayPipelineKey(
            for: display,
            targetPixelFormat: target.pixelFormat,
            hasColorConv: hasColorConv,
            hasCustomLUT: config.lutTexture != nil,
            useMetalFX: useMetalFX,
            directYUV: useDirectYUV
        )
        return FramePlan(
            isLinearHDROutput: isLinearHDROutput,
            encodesPQ: encodesPQ,
            defersPQEncode: defersPQEncode,
            outputMode: outputMode,
            ycbcrRangeMode: ycbcrRangeMode,
            effectFlags: effectFlags,
            useDirectYUV: useDirectYUV,
            useMetalFX: useMetalFX,
            metalFXOutputWidth: metalFXOutputWidth,
            metalFXOutputHeight: metalFXOutputHeight,
            customPipeline: customPipeline,
            useGhosting: options.allowGhosting && effects.lcdGhostingEnabled,
            pipelines: FramePipelineKeys(
                display: displayKey,
                halation: needsHalationPass
                    ? HalationPipelineKey(pixelFormat: .rgba16Float, hasColorConv: hasColorConv, hasEffects: displayKey.hasEffects)
                    : nil,
                unpack: needsSourcePrepass
                    ? Self.makeUnpackPipelineKey(sourcePixelFormat: source.pixelFormat, display: display)
                    : nil
            ),
            ghostBlendPipeline: ghostBlendPipeline
        )
    }

    // MARK: - Settings Changes Without Late Frames

    /// `latest`, or the settings of the last drawn frame while the pipelines for `latest` are still being
    /// built in the background. A frame that waited for them would be late on screen, and a recording
    /// would lose the frames that arrive meanwhile. If a build fails, the frame uses `latest` anyway.
    func configToDraw(
        latest: FrameConfig,
        source: FrameSource,
        target: FrameTarget,
        options: FrameOptions,
        pathState: inout RenderPathState
    ) -> FrameConfig {
        if let previous = pathState.lastDrawnConfig,
           previous.display != latest.display || (previous.lutTexture == nil) != (latest.lutTexture == nil),
           isBuildingPipelines(for: latest, source: source, target: target, options: options, pathState: &pathState),
           arePipelinesBuilt(pipelineKeys(for: previous, source: source, target: target, options: options)) {
            return previous
        }
        pathState.pipelineBuild = nil
        pathState.lastDrawnConfig = latest
        pathState.lastDrawnConfig?.layer = nil // Never keep the layer alive from here.
        return latest
    }

    /// True while pipelines this frame needs are being built. Starts that build if necessary.
    func isBuildingPipelines(
        for config: FrameConfig,
        source: FrameSource,
        target: FrameTarget,
        options: FrameOptions,
        pathState: inout RenderPathState
    ) -> Bool {
        let keys = pipelineKeys(for: config, source: source, target: target, options: options)
        guard !arePipelinesBuilt(keys) else { return false }
        if let build = pathState.pipelineBuild, build.keys == keys {
            return build.group.wait(timeout: .now()) == .timedOut
        }
        pathState.pipelineBuild = (keys, buildPipelinesInBackground(keys))
        return true
    }

    private func pipelineKeys(
        for config: FrameConfig,
        source: FrameSource,
        target: FrameTarget,
        options: FrameOptions
    ) -> FramePipelineKeys {
        let color = resolveColorPipeline(pixelBuffer: source.pixelBuffer, width: source.width,
                                         height: source.height, mode: config.display.colorSpaceMode)
        return makeFramePlan(source: source, target: target, config: config,
                             resolvedColor: color, options: options).pipelines
    }

    private static func sourceRGBFormat(for pixelFormat: OSType) -> MTLPixelFormat {
        pixelFormat == kCVPixelFormatType_64RGBAHalf ? .rgba16Float : .bgr10a2Unorm
    }

    private static func unpackSourceKind(for pixelFormat: OSType) -> UnpackSourceKind {
        switch pixelFormat {
        case kCVPixelFormatType_422YpCbCr8: .uyvy
        case kCVPixelFormatType_422YpCbCr8_yuvs: .yuy2
        case let format where biPlanarYUVFormats.contains(format): .nv12
        default: .bgra
        }
    }

    private static func makeUnpackPipelineKey(
        sourcePixelFormat: OSType,
        display: DisplaySettings
    ) -> UnpackPipelineKey {
        let sourceKind = unpackSourceKind(for: sourcePixelFormat)
        let filterMode: UInt32 = (sourceKind == .nv12 && display.compositeFilter == .off)
            ? (display.scalingFilter == .metalFX ? ScalingFilter.bicubic.rawValue : display.scalingFilter.rawValue)
            : 0
        return UnpackPipelineKey(
            sourceKind: sourceKind,
            pixelFormat: sourceRGBFormat(for: sourcePixelFormat),
            deinterlaceMode: display.deinterlaceMode.rawValue,
            compositeMode: display.compositeFilter.rawValue,
            filterMode: filterMode
        )
    }

    private func makeUniforms(
        source: FrameSource,
        target: FrameTarget,
        scale: SIMD2<Float>,
        chromaOffset: SIMD2<Float>,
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
            chromaOffset: chromaOffset,
            videoWidth: UInt32(source.width),
            videoHeight: UInt32(source.height),
            targetWidth: UInt32(max(target.width, 2)),
            targetHeight: UInt32(max(target.height, 2)),
            ycbcrRangeMode: plan.ycbcrRangeMode,
            ycbcrMatrixMode: resolvedColor.matrix,
            effectFlags: plan.effectFlags,
            transformFlags: effects.transformFlags,
            colorPrimariesMode: resolvedColor.primaries,
            transferMode: resolvedColor.transfer,
            outputMode: plan.outputMode,
            // PQ recordings (outputMode 3 and deferred-PQ 4) preserve full ST.2084 range up to 10,000 nits.
            // Extended-linear HDR targets (outputMode 2 and 5) tone-map to the live display's EDR headroom.
            // SDR targets (outputMode 0/1, e.g. 32BGRA recordings/snapshots on an XDR display) always
            // tone-map to 1.0 so HDR inputs roll off smoothly instead of hard-clipping at linearToSRGB.
            edrHeadroom: plan.encodesPQ
                ? Float(10000.0 / 203.0)
                : (plan.isLinearHDROutput ? config.edrHeadroom : 1.0),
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
        pathState: inout RenderPathState,
        slot: Int,
        frame: inout FrameEncoding
    ) -> StageSource? {
        let pixelBuffer = source.pixelBuffer
        let width = source.width
        let height = source.height
        let pixelFormat = source.pixelFormat
        let textureCache = pathState.textureCache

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

        guard let unpackKey = plan.pipelines.unpack else {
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
        let sourceRGBFormat = Self.sourceRGBFormat(for: pixelFormat)
        guard let sourceAlloc = ensureOffscreenTexture(&pathState.passState.sourceRGB[slot],
                                                       width: width, height: height,
                                                       pixelFormat: sourceRGBFormat) else {
            return nil
        }

        let boundTextures: (tex0: MTLTexture, tex1: MTLTexture?, retained: [CVMetalTexture])?
        switch pixelFormat {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            boundTextures = wrapBiPlanarYUV(pixelBuffer: pixelBuffer, textureCache: textureCache,
                                            width: width, height: height, is10Bit: false, is422: false)
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
            boundTextures = wrapBiPlanarYUV(pixelBuffer: pixelBuffer, textureCache: textureCache,
                                            width: width, height: height, is10Bit: true, is422: false)
        case kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarFullRange:
            boundTextures = wrapBiPlanarYUV(pixelBuffer: pixelBuffer, textureCache: textureCache,
                                            width: width, height: height, is10Bit: true, is422: true)
        case kCVPixelFormatType_422YpCbCr8: // '2vuy' (UYVY)
            boundTextures = wrapSinglePlane(pixelBuffer: pixelBuffer, textureCache: textureCache,
                                            mtlPixelFormat: .rgba8Unorm, width: width / 2, height: height)
        case kCVPixelFormatType_422YpCbCr8_yuvs: // 'yuvs' (YUY2)
            boundTextures = wrapSinglePlane(pixelBuffer: pixelBuffer, textureCache: textureCache,
                                            mtlPixelFormat: .rgba8Unorm, width: width / 2, height: height)
        case kCVPixelFormatType_ARGB2101010LEPacked:
            boundTextures = wrapSinglePlane(pixelBuffer: pixelBuffer, textureCache: textureCache,
                                            mtlPixelFormat: .bgr10a2Unorm, width: width, height: height)
        case kCVPixelFormatType_64RGBAHalf:
            boundTextures = wrapSinglePlane(pixelBuffer: pixelBuffer, textureCache: textureCache,
                                            mtlPixelFormat: .rgba16Float, width: width, height: height)
        case kCVPixelFormatType_32BGRA:
            boundTextures = wrapSinglePlane(pixelBuffer: pixelBuffer, textureCache: textureCache,
                                            mtlPixelFormat: .bgra8Unorm, width: width, height: height)
        default:
            return nil
        }

        guard let boundTextures,
              let unpackPipe = unpackPipeline(for: unpackKey) else {
            return nil
        }
        frame.retainedTextures = boundTextures.retained
        frame.pinnedObjects.append(unpackPipe)
        frame.pinnedObjects.append(sourceAlloc.texture)

        pathState.unpackPass.colorAttachments[0].texture = sourceAlloc.texture
        guard let encoder = frame.commandBuffer.makeRenderCommandEncoder(descriptor: pathState.unpackPass) else {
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
    ) -> (source: StageSource, didUseMetalFX: Bool) {
        guard plan.useMetalFX, source.chroma == nil else {
            return (source, false)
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
            return (source, false)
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
                return (source, false)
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
        return (StageSource(texture: outAlloc.texture, chroma: nil), true)
    }
}

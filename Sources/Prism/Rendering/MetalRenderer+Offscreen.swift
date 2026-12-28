import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import Metal
import os
import PrismShaderTypes

extension MetalRenderer {
    // MARK: - Offscreen Snapshots & Processed Recording

    /// Computes even-aligned output dimensions matching active aspect ratio override and rotation for processed exports.
    public func processedOutputSize(videoWidth: Int, videoHeight: Int) -> (width: Int, height: Int) {
        let config = captureFrameConfig()
        let outHeight = max(2, (videoHeight + 1) & ~1)
        let outWidth: Int
        if let ratio = config.display.aspectRatioOverride.numericRatio, ratio > 0 {
            let scaled = max(2, Int((Float(outHeight) * ratio).rounded()))
            outWidth = max(2, (scaled + 1) & ~1)
        } else {
            outWidth = max(2, (videoWidth + 1) & ~1)
        }
        if config.display.effects.isQuarterTurnRotated {
            return (outHeight, outWidth)
        }
        return (outWidth, outHeight)
    }

    public func resetRecordingTemporalState() {
        recordingPath.withLock { $0.startOver() }
    }

    public func resetReplayTemporalState() {
        replayPath.withLock { $0.startOver() }
    }

    /// Returns the resolved HDR transfer (0 = SDR, 1 = PQ, 2 = HLG) for `pixelBuffer` using the
    /// renderer's active `colorSpaceMode` (forced `.hdr10PQ`/`.hlg` or buffer attachment in `.auto`).
    func resolvedSnapshotHDRTransfer(for pixelBuffer: CVPixelBuffer) -> UInt32 {
        let mode = configState.withLock { $0.display.colorSpaceMode }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        return resolveColorPipeline(pixelBuffer: pixelBuffer, width: width, height: height, mode: mode).transfer
    }

    /// Renders a processed offscreen CGImage matching the active aspect override, color pipeline, and GPU filters/LUTs.
    /// - Parameters:
    ///   - forceSDR: Forces 8-bit SDR output with `edrHeadroom = 1.0` tone-mapping for clipboard compatibility.
    ///   - bypassEffects: Disables filters/LUTs/custom shaders while preserving color-space conversion and SDR tone-mapping.
    public func renderSnapshotCGImage(
        pixelBuffer: CVPixelBuffer,
        forceSDR: Bool = false,
        bypassEffects: Bool = false
    ) -> CGImage? {
        snapshotPath.withLock { pathState in
            let width = CVPixelBufferGetWidth(pixelBuffer)
            let height = CVPixelBufferGetHeight(pixelBuffer)
            let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
            guard width >= 2, height >= 2,
                  PixelFormatClassifier.zeroCopySupportedFormats.contains(pixelFormat) else {
                return nil
            }

            var config = captureFrameConfig()
            if bypassEffects {
                config.display = DisplaySettings(
                    colorRangeOverride: config.display.colorRangeOverride,
                    colorSpaceMode: config.display.colorSpaceMode
                )
                config.lutTexture = nil
                config.customPipeline = nil
                config.customOffscreenPipeline = nil
                config.customHDRPipeline = nil
            }
            var outHeight = height
            var outWidth: Int
            if let ratio = config.display.aspectRatioOverride.numericRatio, ratio > 0 {
                outWidth = max(2, Int((Float(outHeight) * ratio).rounded()))
            } else {
                outWidth = width
            }
            if config.display.effects.isQuarterTurnRotated {
                swap(&outWidth, &outHeight)
            }

            let resolvedColor = resolveColorPipeline(
                pixelBuffer: pixelBuffer,
                width: width,
                height: height,
                mode: config.display.colorSpaceMode
            )
            let useHDR = !forceSDR && (config.display.colorSpaceMode.isHDR || (config.display.colorSpaceMode == .auto && resolvedColor.isHDR))
            if forceSDR {
                config.edrHeadroom = 1.0
            }
            let targetPixelFormat: MTLPixelFormat = useHDR ? .rgba16Float : .bgra8Unorm

            // Upscale 2x (capped at 4K) when pixel-grid filters are active so CRT scanlines, aperture grilles,
            // and LCD grids resolve crisply instead of aliasing at 1:1 native pixel centers.
            let needsPixelGridHeadroom = config.display.effects.crtScanlinesEnabled
                || config.display.effects.crtPhosphorEnabled
                || config.display.effects.lcdGridEnabled
            if needsPixelGridHeadroom && outWidth <= 1920 && outHeight <= 1080 {
                outWidth *= 2
                outHeight *= 2
            }

            guard let targetAllocation = ensureOffscreenTexture(
                &pathState.snapshotTexture,
                width: outWidth,
                height: outHeight,
                pixelFormat: targetPixelFormat,
                storageMode: .shared
            ) else {
                return nil
            }
            let targetTexture = targetAllocation.texture

            guard let commandBuffer = encodeFrame(
                source: FrameSource(pixelBuffer),
                target: FrameTarget(texture: targetTexture),
                scale: SIMD2<Float>(1, 1),
                timeSeconds: 0,
                config: config,
                resolvedColor: resolvedColor,
                pathState: &pathState,
                isPreviewPath: false,
                options: FrameOptions(
                    allowGhosting: false,
                    encodePQForRecording: useHDR
                )
            ) else {
                return nil
            }

            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            CVMetalTextureCacheFlush(pathState.textureCache, 0)
            guard commandBuffer.status == .completed else {
                PrismLog.render.error(
                    "Snapshot GPU render failed: \(commandBuffer.error?.localizedDescription ?? "status=\(commandBuffer.status.rawValue)", privacy: .private)"
                )
                return nil
            }

            let csName: CFString = if useHDR {
                CGColorSpace.itur_2100_PQ
            } else if config.display.colorSpaceMode == .displayP3 || resolvedColor.primaries == PRISM_PRIMARIES_P3 {
                CGColorSpace.displayP3
            } else {
                CGColorSpace.sRGB
            }
            let colorSpace = CGColorSpace(name: csName) ?? CGColorSpaceCreateDeviceRGB()

            guard let ciImage = CIImage(mtlTexture: targetTexture, options: [.colorSpace: colorSpace])?
                .oriented(.downMirrored) else {
                return nil
            }
            if useHDR {
                // Render into 16-bit RGBA with ITU-R BT.2100 PQ so full HDR dynamic range
                // (up to 10,000 nits) is preserved instead of clamping to 8-bit SDR.
                return snapshotCIContext.createCGImage(
                    ciImage,
                    from: ciImage.extent,
                    format: .RGBA16,
                    colorSpace: colorSpace
                )
            }
            return snapshotCIContext.createCGImage(
                ciImage,
                from: ciImage.extent,
                format: .RGBA8,
                colorSpace: colorSpace
            )
        }
    }

    /// Describes the colour of a processed recording frame so the encoder doesn't have to guess:
    /// HDR frames hold BT.2020 PQ code values, Display P3 SDR frames hold P3-D65 primaries, and
    /// standard SDR frames hold Rec.709 primaries.
    private static func tagProcessedRecordingBuffer(_ buffer: CVPixelBuffer, isHDR: Bool, isDisplayP3: Bool = false) {
        if isHDR {
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
        } else if isDisplayP3 {
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_P3_D65, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        } else {
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        }
    }

    /// Renders a processed frame on GPU directly into a pooled `CVPixelBuffer` (`32BGRA` or `64RGBAHalf`)
    /// and blocks until the GPU finishes. Prefer `encodeOffscreenPixelBuffer` on hot paths.
    public func renderOffscreenPixelBuffer(
        source: CVPixelBuffer,
        destination: CVPixelBuffer,
        presentationTime: CMTime = .invalid,
        outputKind: OffscreenOutputKind = .recording
    ) -> Bool {
        let done = DispatchSemaphore(value: 0)
        let result = OSAllocatedUnfairLock(initialState: false)
        let submitted = encodeOffscreenPixelBuffer(
            source: source,
            destination: destination,
            presentationTime: presentationTime,
            outputKind: outputKind,
            waitsForPipelines: true
        ) { success in
            result.withLock { $0 = success }
            done.signal()
        }
        guard submitted else { return false }
        done.wait()
        return result.withLock { $0 }
    }

    private static func offscreenTextureFormat(for pixelFormat: OSType) -> MTLPixelFormat? {
        switch pixelFormat {
        case kCVPixelFormatType_32BGRA: .bgra8Unorm
        case kCVPixelFormatType_64RGBAHalf: .rgba16Float
        default: nil
        }
    }

    private static func offscreenFrameOptions(for pixelFormat: OSType) -> FrameOptions {
        FrameOptions(allowGhosting: true, encodePQForRecording: pixelFormat == kCVPixelFormatType_64RGBAHalf)
    }

    /// False while the pipelines for the first frame of a recording or replay are being built. Leave such
    /// frames out: before the first frame that is no gap, but waiting would lose frames after it.
    func isReadyForFirstFrame(
        source: CVPixelBuffer,
        destination: CVPixelBuffer,
        outputKind: OffscreenOutputKind = .recording
    ) -> Bool {
        let dstFormat = CVPixelBufferGetPixelFormatType(destination)
        guard let dstMTLPixelFormat = Self.offscreenTextureFormat(for: dstFormat) else { return true }
        let path = (outputKind == .replay) ? replayPath : recordingPath
        return path.withLock { pathState in
            guard pathState.lastDrawnConfig == nil else { return true }
            return !isBuildingPipelines(
                for: captureFrameConfig(),
                source: FrameSource(source),
                target: FrameTarget(
                    pixelFormat: dstMTLPixelFormat,
                    width: CVPixelBufferGetWidth(destination),
                    height: CVPixelBufferGetHeight(destination),
                    acquire: { nil }
                ),
                options: Self.offscreenFrameOptions(for: dstFormat),
                pathState: &pathState
            )
        }
    }

    /// Encodes a processed frame into `destination` on the offscreen command queue without waiting.
    /// Returns `false` if nothing was submitted (and `completion` will not be called); otherwise
    /// `completion` runs on a Metal callback thread once the GPU has finished writing `destination`.
    /// New settings may show a few frames later (see `configToDraw`) unless `waitsForPipelines` is set.
    public func encodeOffscreenPixelBuffer(
        source: CVPixelBuffer,
        destination: CVPixelBuffer,
        presentationTime: CMTime = .invalid,
        outputKind: OffscreenOutputKind = .recording,
        waitsForPipelines: Bool = false,
        completion: @escaping @Sendable (Bool) -> Void
    ) -> Bool {
        let path = (outputKind == .replay) ? replayPath : recordingPath
        return path.withLock { pathState in
            let textureCache = pathState.textureCache
            let srcWidth = CVPixelBufferGetWidth(source)
            let srcHeight = CVPixelBufferGetHeight(source)
            let srcFormat = CVPixelBufferGetPixelFormatType(source)
            let dstWidth = CVPixelBufferGetWidth(destination)
            let dstHeight = CVPixelBufferGetHeight(destination)
            let dstFormat = CVPixelBufferGetPixelFormatType(destination)

            guard srcWidth >= 2, srcHeight >= 2, dstWidth >= 2, dstHeight >= 2,
                  PixelFormatClassifier.zeroCopySupportedFormats.contains(srcFormat) else {
                return false
            }

            guard let dstMTLPixelFormat = Self.offscreenTextureFormat(for: dstFormat) else {
                return false
            }

            var dstCVTex: CVMetalTexture?
            let status = CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault,
                textureCache,
                destination,
                nil,
                dstMTLPixelFormat,
                dstWidth,
                dstHeight,
                0,
                &dstCVTex
            )
            guard status == kCVReturnSuccess,
                  let dstCVTex,
                  let dstTexture = CVMetalTextureGetTexture(dstCVTex) else {
                return false
            }

            let frameSource = FrameSource(source)
            let target = FrameTarget(texture: dstTexture)
            let options = Self.offscreenFrameOptions(for: dstFormat)
            if waitsForPipelines {
                pathState.lastDrawnConfig = nil
            }
            let config = configToDraw(latest: captureFrameConfig(), source: frameSource, target: target,
                                      options: options, pathState: &pathState)

            let resolvedColor = resolveColorPipeline(
                pixelBuffer: source,
                width: srcWidth,
                height: srcHeight,
                mode: config.display.colorSpaceMode
            )

            let baseTargetAspect = config.display.aspectRatioOverride.numericRatio ?? (Float(srcWidth) / Float(srcHeight))
            let targetAspect = config.display.effects.isQuarterTurnRotated ? (1.0 / baseTargetAspect) : baseTargetAspect
            let canvasAspect = Float(dstWidth) / Float(dstHeight)
            let recordingScale: SIMD2<Float> = abs(targetAspect - canvasAspect) < 0.01
                ? SIMD2<Float>(1, 1)
                : Self.computeAspectScale(
                    videoWidth: Float(srcWidth),
                    videoHeight: Float(srcHeight),
                    viewWidth: Float(dstWidth),
                    viewHeight: Float(dstHeight),
                    mode: .fit,
                    aspectOverride: config.display.aspectRatioOverride,
                    swapsAxes: config.display.effects.isQuarterTurnRotated
                )

            let timeSec: Float
            if presentationTime.isValid, presentationTime.isNumeric {
                let s = CMTimeGetSeconds(presentationTime)
                timeSec = (s.isFinite && s > 0) ? Float(s.truncatingRemainder(dividingBy: 3600)) : 0
            } else {
                timeSec = 0
            }

            guard let commandBuffer = encodeFrame(
                source: frameSource,
                target: target,
                scale: recordingScale,
                timeSeconds: timeSec,
                config: config,
                resolvedColor: resolvedColor,
                pathState: &pathState,
                isPreviewPath: false,
                options: options
            ) else {
                return false
            }

            let isHDRBuffer = (dstFormat == kCVPixelFormatType_64RGBAHalf)
            let isDisplayP3Buffer = !isHDRBuffer
                && (config.display.colorSpaceMode == .displayP3 || resolvedColor.primaries == PRISM_PRIMARIES_P3)
            Self.tagProcessedRecordingBuffer(destination, isHDR: isHDRBuffer, isDisplayP3: isDisplayP3Buffer)

            let boxedDst = UncheckedSendableBox(destination)
            let boxedTex = UncheckedSendableBox(InFlightTextures([dstCVTex], cache: textureCache))
            commandBuffer.addCompletedHandler { buffer in
                _ = (boxedDst.value, boxedTex.value)
                completion(buffer.status == .completed)
            }
            commandBuffer.commit()
            CVMetalTextureCacheFlush(textureCache, 0)
            return true
        }
    }
}

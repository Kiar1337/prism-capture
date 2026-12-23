import CoreVideo
import Foundation
import Metal
import QuartzCore

extension MetalRenderer {
    // MARK: - Layer & Configuration

    public func attach(metalLayer: CAMetalLayer) {
        metalLayer.device = device
        metalLayer.pixelFormat = .bgr10a2Unorm
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = true
        metalLayer.presentsWithTransaction = false
        // Triple-buffering (macOS default) is required in composited windows because WindowServer
        // holds 2 drawables simultaneously (1 scanning out + 1 latched for the next VSync).
        // Using 2 drawables starves nextDrawable(), stalling videoQueue by up to 16.7 ms per frame.
        metalLayer.maximumDrawableCount = 3
        presentStateLock.withLock { st in
            st.pending = 0
            st.lastCommit = 0
            st.vsyncSkips = 0
            st.renderSkips = 0
            st.pathLabel = "—"
            st.metalFXActive = false
        }
        let weakLayer = WeakBox(metalLayer)
        configState.withLock { $0.metalLayer = weakLayer }
    }

    public func rendererDiagnostics() -> (vsyncSkips: Int, renderSkips: Int, pathLabel: String, metalFXActive: Bool) {
        presentStateLock.withLock { ($0.vsyncSkips, $0.renderSkips, $0.pathLabel, $0.metalFXActive) }
    }

    /// Resets the VSync Trim and Render Skips counters (called when a capture session starts).
    public func resetVSyncSkipCount() {
        presentStateLock.withLock { st in
            st.vsyncSkips = 0
            st.renderSkips = 0
        }
    }

    /// Applies all display options in one step (what `MetalVideoView` calls on every update).
    public func apply(_ settings: DisplaySettings, edrHeadroom: Float) {
        let clampedHeadroom = max(1.0, edrHeadroom)
        configState.withLock { state in
            let wasGhosting = state.display.effects.lcdGhostingEnabled
            state.display = settings
            state.display.overscanX = min(max(state.display.overscanX, 0), 0.15)
            state.display.overscanY = min(max(state.display.overscanY, 0), 0.15)
            if !wasGhosting && state.display.effects.lcdGhostingEnabled {
                state.ghostingResetGeneration &+= 1
            }
            state.edrHeadroom = clampedHeadroom
        }
    }

    public func setAspectRatioOverride(_ ratio: AspectRatioOverride) {
        updateDisplay { $0.aspectRatioOverride = ratio }
    }

    public func setOverscan(x: Float, y: Float) {
        updateDisplay {
            $0.overscanX = x
            $0.overscanY = y
        }
    }

    public func setScalingFilter(_ filter: ScalingFilter) {
        updateDisplay { $0.scalingFilter = filter }
    }

    public func setColorRangeOverride(_ range: ColorRangeOverride) {
        updateDisplay { $0.colorRangeOverride = range }
    }

    public func setColorSpaceMode(_ mode: ColorSpaceMode) {
        updateDisplay { $0.colorSpaceMode = mode }
    }

    public func setEDRHeadroom(_ headroom: Float) {
        let clamped = max(1.0, headroom)
        configState.withLock { $0.edrHeadroom = clamped }
    }

    public func setCompositeFilter(_ mode: CompositeFilterMode) {
        updateDisplay { $0.compositeFilter = mode }
    }

    public func setEffectSettings(_ settings: EffectSettings) {
        updateDisplay { $0.effects = settings }
    }

    /// Mutates the display settings under the lock, clamping overscan and noting when LCD ghosting
    /// is switched on (its history must restart rather than blend in a stale frame).
    private func updateDisplay(_ change: @Sendable (inout DisplaySettings) -> Void) {
        configState.withLock { state in
            let wasGhosting = state.display.effects.lcdGhostingEnabled
            change(&state.display)
            state.display.overscanX = min(max(state.display.overscanX, 0), 0.15)
            state.display.overscanY = min(max(state.display.overscanY, 0), 0.15)
            if !wasGhosting && state.display.effects.lcdGhostingEnabled {
                state.ghostingResetGeneration &+= 1
            }
        }
    }

    public var isHDRSignalDetected: Bool {
        configState.withLock { $0.detectedHDRSignal || $0.display.colorSpaceMode.isHDR }
    }

    public var isDisplayP3SignalDetected: Bool {
        configState.withLock {
            $0.display.colorSpaceMode == .displayP3
                || ($0.display.colorSpaceMode == .auto && $0.detectedDisplayP3Primaries)
        }
    }

    /// The HDR transfer of the live signal: the explicit Color Space choice if it is HDR, otherwise the
    /// detected one (`.hdr10PQ` or `.hlg`), or `nil` for SDR.
    public var activeHDRMode: ColorSpaceMode? {
        configState.withLock { state in
            if state.display.colorSpaceMode.isHDR { return state.display.colorSpaceMode }
            guard state.detectedHDRSignal else { return nil }
            return state.detectedHDRTransfer == 2 ? .hlg : .hdr10PQ
        }
    }

    public func resetColorDetection() {
        configState.withLock { state in
            state.detectedHDRSignal = false
            state.detectedHDRTransfer = 0
            state.detectedDisplayP3Primaries = false
            state.colorResetGeneration &+= 1
        }
    }

    /// A consistent copy of everything a frame needs, taken under `configState` once per frame.
    struct FrameConfig {
        let layer: CAMetalLayer?
        var display: DisplaySettings
        var edrHeadroom: Float
        var lutTexture: MTLTexture?
        let lutSize: Float
        let lutDomainMin: SIMD3<Float>
        let lutDomainInvRange: SIMD3<Float>
        var customPipeline: MTLRenderPipelineState?
        var customOffscreenPipeline: MTLRenderPipelineState?
        var customHDRPipeline: MTLRenderPipelineState?
        let ghostingGen: UInt64
        let colorResetGen: UInt64
        let prevDetectedHDR: Bool
        let prevDetectedTransfer: UInt32
        let prevDetectedDisplayP3: Bool
    }

    func captureFrameConfig() -> FrameConfig {
        let state = configState.withLock { $0 }
        return FrameConfig(
            layer: state.metalLayer.value,
            display: state.display,
            edrHeadroom: state.edrHeadroom,
            lutTexture: state.customLUTTexture?.value,
            lutSize: state.customLUTSize,
            lutDomainMin: state.customLUTDomainMin,
            lutDomainInvRange: state.customLUTDomainInvRange,
            customPipeline: state.customEffectPipeline?.value,
            customOffscreenPipeline: state.customEffectOffscreenPipeline?.value,
            customHDRPipeline: state.customEffectHDRPipeline?.value,
            ghostingGen: state.ghostingResetGeneration,
            colorResetGen: state.colorResetGeneration,
            prevDetectedHDR: state.detectedHDRSignal,
            prevDetectedTransfer: state.detectedHDRTransfer,
            prevDetectedDisplayP3: state.detectedDisplayP3Primaries
        )
    }

    // MARK: - Live Preview Rendering

    /// Renders a CVPixelBuffer immediately to the attached CAMetalLayer with zero-copy texture wrapping.
    /// Returns the CPU encode/submit duration in seconds, or nil if no drawable was available.
    /// When `onGPUCompleted` is supplied, invokes it upon GPU completion with total render latency
    /// (`nextDrawable()` wait + CPU encode + GPU execution).
    @discardableResult
    public func render(
        pixelBuffer: CVPixelBuffer,
        arrivalMediaTime: Double? = nil,
        preacquiredDrawable: CAMetalDrawable? = nil,
        onGPUCompleted: (@Sendable (Double) -> Void)? = nil,
        onPresented: (@Sendable (_ presentedTime: Double, _ arrivalTime: Double) -> Void)? = nil
    ) -> Double? {
        // Non-blocking in-flight cap: if 2 GPU frames are still executing, drop this frame
        // immediately rather than piling up command buffers and building GPU latency.
        guard previewInFlightSemaphore.wait(timeout: .now()) == .success else {
            presentStateLock.withLock { $0.renderSkips += 1 }
            return nil
        }
        var semaphoreTransferred = false
        defer {
            if !semaphoreTransferred {
                previewInFlightSemaphore.signal()
            }
        }

        let startTime = CFAbsoluteTimeGetCurrent()
        let startMediaTime = CACurrentMediaTime()
        let frameArrival = arrivalMediaTime ?? startMediaTime
        let config = captureFrameConfig()

        let layer = config.layer
        if preacquiredDrawable == nil && layer == nil {
            return nil
        }

        // VSync anti-buildup guard: when capture clock drifts slightly faster than the display's
        // VSync (~80 ppm = 1 extra frame every ~3 minutes), a FIFO swapchain fills all 3 drawables
        // and blocks nextDrawable() for ~14-17 ms on every frame. Skipping that 1 excess drift frame
        // drains the swapchain immediately while preserving smooth 60 FPS output.
        // CAMetalDisplayLink already paces commits to <=1 per VSync and supplies its own drawable.
        let trackVSyncBuildup = (preacquiredDrawable == nil) && (layer?.displaySyncEnabled ?? false)
        if trackVSyncBuildup {
            let shouldSkipForVSyncBuildup = presentStateLock.withLock { st -> Bool in
                if st.pending >= 3 && (startMediaTime - st.lastCommit) > 0.25 {
                    st.pending = 0
                }
                if st.pending >= 3 {
                    st.vsyncSkips += 1
                    return true
                }
                return false
            }
            if shouldSkipForVSyncBuildup {
                return nil
            }
        }

        let targetPixelFormat: MTLPixelFormat
        let drawableSize: CGSize
        if let preacquired = preacquiredDrawable {
            targetPixelFormat = preacquired.texture.pixelFormat
            drawableSize = CGSize(width: preacquired.texture.width, height: preacquired.texture.height)
        } else if let layer {
            targetPixelFormat = layer.pixelFormat
            drawableSize = layer.drawableSize
        } else {
            return nil
        }
        guard drawableSize.width > 0, drawableSize.height > 0 else {
            return nil
        }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard width >= 2, height >= 2,
              PixelFormatClassifier.zeroCopySupportedFormats.contains(pixelFormat) else {
            return nil
        }

        let scale = Self.computeAspectScale(
            videoWidth: Float(width),
            videoHeight: Float(height),
            viewWidth: Float(drawableSize.width),
            viewHeight: Float(drawableSize.height),
            mode: config.display.scalingMode,
            aspectOverride: config.display.aspectRatioOverride,
            swapsAxes: config.display.effects.isQuarterTurnRotated
        )

        return previewPath.withLock { pathState -> Double? in
            if config.colorResetGen != pathState.colorCache.renderedColorResetGeneration {
                pathState.colorCache = ColorDetectionCache(renderedColorResetGeneration: config.colorResetGen)
            }

            if width != pathState.colorCache.lastMatrixWidth
                || height != pathState.colorCache.lastMatrixHeight
                || pixelFormat != pathState.colorCache.lastMatrixPixelFormat {
                pathState.colorCache.lastMatrixWidth = width
                pathState.colorCache.lastMatrixHeight = height
                pathState.colorCache.lastMatrixPixelFormat = pixelFormat
                pathState.colorCache.checkCounter = 0
                pathState.colorCache.lastObservedMatrixMode = nil
                pathState.colorCache.lastObservedPrimariesMode = nil
                pathState.colorCache.lastObservedTransferMode = nil
                pathState.colorCache.lastObservedChromaOffset = nil
                pathState.passState.hasPrevious = false
            }

            let resolvedColor = resolveColorPipeline(
                pixelBuffer: pixelBuffer,
                width: width,
                height: height,
                mode: config.display.colorSpaceMode,
                colorCache: &pathState.colorCache
            )

            let detectedP3 = (!resolvedColor.isHDR && resolvedColor.primaries == 1)
            if resolvedColor.isHDR != config.prevDetectedHDR
                || resolvedColor.transfer != config.prevDetectedTransfer
                || detectedP3 != config.prevDetectedDisplayP3 {
                configState.withLock { state in
                    state.detectedHDRSignal = resolvedColor.isHDR
                    state.detectedHDRTransfer = resolvedColor.transfer
                    state.detectedDisplayP3Primaries = detectedP3
                }
            }

            // Acquire CAMetalDrawable as late as possible (after Stage A unpack + Stage A2 halation)
            // so the drawable is never held during setup or offscreen prepasses.
            var acquiredDrawable: CAMetalDrawable?
            guard let commandBuffer = encodeFrame(
                source: FrameSource(pixelBuffer),
                target: FrameTarget(
                    pixelFormat: targetPixelFormat,
                    width: Int(drawableSize.width),
                    height: Int(drawableSize.height),
                    acquire: {
                        if let preacquired = preacquiredDrawable {
                            acquiredDrawable = preacquired
                            return preacquired.texture
                        }
                        guard let layer, let drawable = layer.nextDrawable() else { return nil }
                        acquiredDrawable = drawable
                        return drawable.texture
                    }
                ),
                scale: scale,
                timeSeconds: Float(max(0, startTime - renderStartTime)),
                config: config,
                resolvedColor: resolvedColor,
                pathState: &pathState,
                isPreviewPath: true,
                options: FrameOptions(allowGhosting: true)
            ), let drawable = acquiredDrawable else {
                // No drawable (nextDrawable() timed out or failed) or encoding failed: this frame never
                // reaches the screen.
                presentStateLock.withLock { $0.renderSkips += 1 }
                return nil
            }

            let sem = previewInFlightSemaphore
            commandBuffer.addCompletedHandler { buffer in
                sem.signal()
                guard let onGPUCompleted else { return }
                let gpuEnd = buffer.gpuEndTime
                if gpuEnd > startMediaTime, (gpuEnd - startMediaTime) < 1.0 {
                    onGPUCompleted(gpuEnd - startMediaTime)
                } else if buffer.gpuEndTime > buffer.gpuStartTime, (buffer.gpuEndTime - buffer.gpuStartTime) < 1.0 {
                    onGPUCompleted(buffer.gpuEndTime - buffer.gpuStartTime)
                }
            }
            semaphoreTransferred = true

            if trackVSyncBuildup {
                presentStateLock.withLock { st in
                    st.pending += 1
                    st.lastCommit = startMediaTime
                }
            }
            if trackVSyncBuildup || onPresented != nil {
                let presentLock = presentStateLock
                drawable.addPresentedHandler { presentedDrawable in
                    if trackVSyncBuildup {
                        presentLock.withLock { st in
                            st.pending = max(0, st.pending - 1)
                        }
                    }
                    onPresented?(presentedDrawable.presentedTime, frameArrival)
                }
            }

            commandBuffer.present(drawable)
            commandBuffer.commit()

            // Flush unused entries every frame so completed CVPixelBuffers return immediately
            // to AVCaptureVideoDataOutput's IOSurface pool (active frame stays pinned until GPU completes).
            CVMetalTextureCacheFlush(pathState.textureCache, 0)

            let encodeElapsed = CFAbsoluteTimeGetCurrent() - startTime
            let shouldLogFirst = hasLoggedFirstPreviewFrame.withLock { logged -> Bool in
                guard !logged else { return false }
                logged = true
                return true
            }
            if shouldLogFirst {
                PrismLog.render.info(
                    "First preview frame encoded in \(encodeElapsed * 1000.0, format: .fixed(precision: 2)) ms"
                )
            }
            return encodeElapsed
        }
    }
}

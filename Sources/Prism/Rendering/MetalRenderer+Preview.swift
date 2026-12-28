import CoreVideo
import Foundation
import Metal
import PrismShaderTypes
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
            st.queue = VSyncQueueGuard()
            st.drawableSize = .zero
            st.pixelFormat = .invalid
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

    /// Resets VSync queue timing so lead times and refresh rate are re-learned after a display change.
    /// A VSync toggle only empties the queue; what is known about the display still holds.
    func relearnVSyncTiming(because event: DisplayDelayLog.Event) {
        let now = CACurrentMediaTime()
        presentStateLock.withLock { st in
            if case .vsync = event {
                st.queue.restartQueue()
            } else {
                st.queue.startOver(sameSource: true)
            }
            st.delayLog.restart(event, at: now)
        }
    }

    /// Something that may matter if the delay goes up soon (see `DisplayDelayLog`).
    func noteForDelayLog(_ event: DisplayDelayLog.Event) {
        let now = CACurrentMediaTime()
        presentStateLock.withLock { $0.delayLog.note(event, at: now) }
    }

    func displayDelayReport() -> [String] {
        let log = presentStateLock.withLock { $0.delayLog }
        return log.reportLines(now: CACurrentMediaTime())
    }

    /// Resets the VSync Trim and Render Skips counters (called when a capture session starts).
    public func resetVSyncSkipCount() {
        let now = CACurrentMediaTime()
        presentStateLock.withLock { st in
            st.queue.startOver(sameSource: false)
            st.delayLog.restart(.captureStarted, at: now)
            st.vsyncSkips = 0
            st.renderSkips = 0
        }
    }

    /// Applies all display options in one step (what `MetalVideoView` calls on every update).
    public func apply(_ settings: DisplaySettings, edrHeadroom: Float) {
        updateDisplay(edrHeadroom: max(1.0, edrHeadroom)) { $0 = settings }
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

    /// Shows the preview without filters. Screenshots, recordings and Instant Replay keep them.
    func setShowsOriginal(_ isOn: Bool) {
        let didChange = configState.withLock { state in
            defer { state.showsOriginal = isOn }
            return state.showsOriginal != isOn && state.display.effects.hasAnyFilter
        }
        if didChange { noteForDelayLog(.effectsChanged) }
    }

    /// Mutates the display settings under the lock, clamping overscan and noting when LCD ghosting
    /// is switched on (its history must restart rather than blend in a stale frame).
    private func updateDisplay(edrHeadroom: Float? = nil, _ change: @Sendable (inout DisplaySettings) -> Void) {
        let didChangeEffects = configState.withLock { state in
            let oldEffects = state.display.effects
            change(&state.display)
            state.display.overscanX = min(max(state.display.overscanX, 0), 0.15)
            state.display.overscanY = min(max(state.display.overscanY, 0), 0.15)
            if !oldEffects.lcdGhostingEnabled && state.display.effects.lcdGhostingEnabled {
                state.ghostingResetGeneration &+= 1
            }
            if let edrHeadroom { state.edrHeadroom = edrHeadroom }
            return state.display.effects.changesPicture(from: oldEffects)
        }
        if didChangeEffects { noteForDelayLog(.effectsChanged) }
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
            return state.detectedHDRTransfer == PRISM_TRANSFER_HLG ? .hlg : .hdr10PQ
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
        var layer: CAMetalLayer?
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
        let showsOriginal: Bool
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
            prevDetectedDisplayP3: state.detectedDisplayP3Primaries,
            showsOriginal: state.showsOriginal
        )
    }

    func previewFrameConfig() -> FrameConfig {
        var config = captureFrameConfig()
        if config.showsOriginal {
            config.display.effects = config.display.effects.withoutFilters
        }
        return config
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
        onGPUCompleted: (@Sendable (Double) -> Void)? = nil,
        onPresented: (@Sendable (_ presentedTime: Double, _ arrivalTime: Double) -> Void)? = nil
    ) -> Double? {
        // Non-blocking in-flight cap: if 2 GPU frames are still executing, drop this frame
        // immediately rather than piling up command buffers and building GPU latency.
        guard previewInFlightSemaphore.wait(timeout: .now()) == .success else {
            let now = CACurrentMediaTime()
            presentStateLock.withLock { st in
                st.renderSkips += 1
                st.delayLog.note(.rendererBusy, at: now)
            }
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
        let latestConfig = previewFrameConfig()

        guard let layer = latestConfig.layer else {
            return nil
        }

        let drawableSize = layer.drawableSize
        guard drawableSize.width > 0, drawableSize.height > 0 else {
            return nil
        }

        // With VSync on, a source slightly faster than the display makes frames wait in line longer and
        // longer. Leaving out the frame that is one too many keeps the delay down (see VSyncQueueGuard).
        let trackVSyncBuildup = layer.displaySyncEnabled
        if trackVSyncBuildup,
           shouldTrimBeforeRender(layerFormat: layer.pixelFormat, drawableSize: drawableSize,
                                  frameArrival: frameArrival, startMediaTime: startMediaTime) {
            return nil
        }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard width >= 2, height >= 2,
              PixelFormatClassifier.zeroCopySupportedFormats.contains(pixelFormat) else {
            return nil
        }

        return previewPath.withLock { pathState -> Double? in
            syncColorCache(colorResetGen: latestConfig.colorResetGen, width: width, height: height,
                           pixelFormat: pixelFormat, pathState: &pathState)

            // Acquire CAMetalDrawable as late as possible (after Stage A unpack + Stage A2 halation)
            // so the drawable is never held during setup or offscreen prepasses.
            var acquiredDrawable: CAMetalDrawable?
            let source = FrameSource(pixelBuffer)
            let target = FrameTarget(
                pixelFormat: layer.pixelFormat,
                width: Int(drawableSize.width),
                height: Int(drawableSize.height),
                acquire: {
                    guard let drawable = layer.nextDrawable() else { return nil }
                    acquiredDrawable = drawable
                    return drawable.texture
                }
            )
            let options = FrameOptions(allowGhosting: true)
            let config = configToDraw(latest: latestConfig, source: source, target: target,
                                      options: options, pathState: &pathState)
            let scale = Self.computeAspectScale(
                videoWidth: Float(width),
                videoHeight: Float(height),
                viewWidth: Float(drawableSize.width),
                viewHeight: Float(drawableSize.height),
                mode: config.display.scalingMode,
                aspectOverride: config.display.aspectRatioOverride,
                swapsAxes: config.display.effects.isQuarterTurnRotated
            )

            let resolvedColor = resolveColorPipeline(
                pixelBuffer: pixelBuffer,
                width: width,
                height: height,
                mode: config.display.colorSpaceMode,
                colorCache: &pathState.colorCache
            )

            let detectedP3 = (!resolvedColor.isHDR && resolvedColor.primaries == PRISM_PRIMARIES_P3)
            if resolvedColor.isHDR != latestConfig.prevDetectedHDR
                || resolvedColor.transfer != latestConfig.prevDetectedTransfer
                || detectedP3 != latestConfig.prevDetectedDisplayP3 {
                configState.withLock { state in
                    state.detectedHDRSignal = resolvedColor.isHDR
                    state.detectedHDRTransfer = resolvedColor.transfer
                    state.detectedDisplayP3Primaries = detectedP3
                }
            }

            guard let commandBuffer = encodeFrame(
                source: source,
                target: target,
                scale: scale,
                timeSeconds: Float(max(0, startTime - renderStartTime)),
                config: config,
                resolvedColor: resolvedColor,
                pathState: &pathState,
                isPreviewPath: true,
                options: options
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

            guard commitAndTrackPresentation(
                commandBuffer: commandBuffer,
                drawable: drawable,
                frameArrival: frameArrival,
                trackVSyncBuildup: trackVSyncBuildup,
                pathState: &pathState,
                onPresented: onPresented
            ) else {
                return nil
            }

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

    private func shouldTrimBeforeRender(
        layerFormat: MTLPixelFormat,
        drawableSize: CGSize,
        frameArrival: Double,
        startMediaTime: Double
    ) -> Bool {
        presentStateLock.withLock { st -> Bool in
            if st.drawableSize != drawableSize {
                // Full screen and windows need different lead times, so learn it again.
                st.drawableSize = drawableSize
                st.queue.startOver(sameSource: true)
                st.delayLog.restart(.sizeChanged, at: startMediaTime)
            }
            if st.pixelFormat != layerFormat {
                if st.pixelFormat != .invalid { st.queue.didSwitchFormat(at: startMediaTime) }
                st.pixelFormat = layerFormat
            }
            st.delayLog.didArrive(at: frameArrival)
            guard st.queue.shouldTrim(arrival: frameArrival, now: startMediaTime) else { return false }
            st.vsyncSkips += 1
            return true
        }
    }

    private func syncColorCache(
        colorResetGen: UInt64,
        width: Int,
        height: Int,
        pixelFormat: OSType,
        pathState: inout RenderPathState
    ) {
        if colorResetGen != pathState.colorCache.renderedColorResetGeneration {
            pathState.colorCache = ColorDetectionCache(renderedColorResetGeneration: colorResetGen)
            pathState.lastDrawnConfig = nil
        }

        if width != pathState.colorCache.lastMatrixWidth
            || height != pathState.colorCache.lastMatrixHeight
            || pixelFormat != pathState.colorCache.lastMatrixPixelFormat {
            pathState.colorCache.lastMatrixWidth = width
            pathState.colorCache.lastMatrixHeight = height
            pathState.colorCache.lastMatrixPixelFormat = pixelFormat
            pathState.colorCache.checkCounter = 0
            pathState.colorCache.shouldInspectChroma = true
            pathState.colorCache.lastObservedMatrixMode = nil
            pathState.colorCache.lastObservedPrimariesMode = nil
            pathState.colorCache.lastObservedTransferMode = nil
            pathState.colorCache.lastObservedChromaOffset = nil
            pathState.passState.hasPrevious = false
        }
    }

    /// Commits `commandBuffer`, tracks VSync presentation/probes, and flushes the texture cache.
    /// Returns `false` if the frame missed its VSync deadline and was committed without presenting.
    private func commitAndTrackPresentation(
        commandBuffer: MTLCommandBuffer,
        drawable: CAMetalDrawable,
        frameArrival: Double,
        trackVSyncBuildup: Bool,
        pathState: inout RenderPathState,
        onPresented: (@Sendable (_ presentedTime: Double, _ arrivalTime: Double) -> Void)?
    ) -> Bool {
        if trackVSyncBuildup {
            let commitNow = CACurrentMediaTime()
            let decision = presentStateLock.withLock { st -> (isTooLate: Bool, probe: (time: Double, refresh: Double)?) in
                if st.queue.missesDeadline(arrival: frameArrival, now: commitNow) {
                    st.vsyncSkips += 1
                    return (true, nil)
                }
                st.queue.didCommit(arrival: frameArrival, now: commitNow)
                let probe = st.queue.nextProbe(now: commitNow).map { ($0, st.queue.refreshSeconds) }
                return (false, probe)
            }
            if decision.isTooLate {
                // Still rendered, because effects such as ghosting build on the previous frame; just not shown.
                commandBuffer.commit()
                CVMetalTextureCacheFlush(pathState.textureCache, 0)
                return false
            }
            if let probe = decision.probe {
                let presentLock = presentStateLock
                presentProbe?.send(at: probe.time, refresh: probe.refresh) { sentAt, shownAt in
                    presentLock.withLock { $0.queue.didProbe(sentAt: sentAt, shownAt: shownAt) }
                }
            }
        }
        if trackVSyncBuildup || onPresented != nil {
            let presentLock = presentStateLock
            drawable.addPresentedHandler { presentedDrawable in
                let shownAt = presentedDrawable.presentedTime
                if trackVSyncBuildup {
                    presentLock.withLock { st in
                        st.queue.didShow(arrival: frameArrival, shownAt: shownAt)
                        st.delayLog.didShow(
                            arrival: frameArrival, shownAt: shownAt, refresh: st.queue.refreshSeconds
                        )
                    }
                }
                onPresented?(shownAt, frameArrival)
            }
        }

        commandBuffer.present(drawable)
        commandBuffer.commit()

        // Flush unused entries every frame so completed CVPixelBuffers return immediately
        // to AVCaptureVideoDataOutput's IOSurface pool (active frame stays pinned until GPU completes).
        CVMetalTextureCacheFlush(pathState.textureCache, 0)
        return true
    }
}

import AppKit
import CoreImage
import Foundation
import ImageIO
import os
import UniformTypeIdentifiers

private let screenshotEncoderCIContext = UncheckedSendableBox(CIContext(options: [.cacheIntermediates: false]))

extension CaptureEngine {
    // MARK: - Screenshots, Clipboard & Freeze

    public func toggleVideoFreeze() {
        guard isRunning else { return }
        isVideoFrozen.toggle()
    }

    /// A small picture of the game without effects, for the Effects panel.
    func requestSmallPicture(covering size: CGSize, _ completion: @escaping @Sendable (CGImage?) -> Void) {
        #if PRISM_DEMO
        if DemoModeConfig.active != nil {
            completion(lastDemoPixelBuffer.flatMap(DemoFrameGenerator.makeCGImage(from:)))
            return
        }
        #endif
        guard isRunning else {
            completion(nil)
            return
        }
        videoDelegate.requestSmallPicture(covering: size, completion)
    }

    public func takeScreenshot() {
        guard isRunning else { return }
        let targetDir = recordingConfig.effectiveDirectory
        let format = recordingConfig.screenshotFormat
        let includeEffects = recordingConfig.includeEffectsInScreenshots
        let writeCountLock = self.inFlightScreenshotWrites
        let writeGroup = self.screenshotWriteGroup
        let snapshotDelivery: (@escaping @Sendable (CGImage?) -> Void) -> Void = { [weak self] completion in
            #if PRISM_DEMO
            if DemoModeConfig.active != nil, let self {
                guard let buffer = self.lastDemoPixelBuffer else {
                    completion(nil)
                    return
                }
                let img = includeEffects
                    ? self.renderer?.renderSnapshotCGImage(pixelBuffer: buffer)
                    : DemoFrameGenerator.makeCGImage(from: buffer)
                completion(img)
                return
            }
            #endif
            self?.videoDelegate.requestSnapshot(includeEffects: includeEffects, completion)
        }
        snapshotDelivery { [weak self] cgImage in
            guard let cgImage else {
                Task { @MainActor [weak self] in
                    guard let self, self.isRunning else { return }
                    self.postNotice("Screenshot failed: no video frame available.", source: .recording, severity: .warning)
                }
                return
            }
            writeCountLock.withLock { $0 += 1 }
            writeGroup.enter()
            RecordingManager.screenshotQueue.async { [weak self] in
                defer {
                    writeCountLock.withLock { $0 = max(0, $0 - 1) }
                    writeGroup.leave()
                }
                do {
                    try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
                } catch {
                    let message = error.localizedDescription
                    Task { @MainActor [weak self] in
                        self?.postNotice("Screenshot failed: \(message)", source: .recording, severity: .error)
                    }
                    return
                }
                guard FileManager.default.isWritableFile(atPath: targetDir.path) else {
                    let folderName = targetDir.lastPathComponent
                    Task { @MainActor [weak self] in
                        self?.postNotice("Screenshot failed: Save folder is not writable (\(folderName)).", source: .recording, severity: .error)
                    }
                    return
                }
                // Allocate filename inside the serial queue so sub-second bursts never collide.
                let targetURL = RecordingManager.makeCaptureURL(
                    directory: targetDir,
                    prefix: "Prism",
                    fileExtension: format.fileExtension
                )
                let ok = CaptureEngine.writeScreenshot(cgImage: cgImage, format: format, to: targetURL)
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if ok {
                        self.lastSavedMediaURL = targetURL
                    } else {
                        self.postNotice("Screenshot failed: could not write image file.", source: .recording, severity: .error)
                    }
                }
            }
        }
    }

    public nonisolated static let hdrPNGPasteboardType = NSPasteboard.PasteboardType("com.prism.capture.hdr-png")

    @discardableResult
    public nonisolated static func writeClipboardImages(
        sdrImage: CGImage,
        hdrImage: CGImage?,
        preencodedSDRPNG: Data? = nil,
        preencodedHDRPNG: Data? = nil,
        to pasteboard: NSPasteboard
    ) -> Bool {
        let sdrPNG = preencodedSDRPNG ?? encodePNGData(cgImage: sdrImage)
        let hdrPNG = preencodedHDRPNG ?? hdrImage.flatMap { encodePNGData(cgImage: $0) }
        pasteboard.clearContents()
        let image = NSImage(cgImage: sdrImage, size: NSSize(width: sdrImage.width, height: sdrImage.height))
        var wrote = pasteboard.writeObjects([image])
        if let sdrPNG {
            wrote = pasteboard.setData(sdrPNG, forType: .png) || wrote
        }
        if let hdrPNG {
            wrote = pasteboard.setData(hdrPNG, forType: hdrPNGPasteboardType) || wrote
        }
        return wrote
    }

    public func copyScreenshotToClipboard() {
        guard isRunning else { return }
        let includeEffects = recordingConfig.includeEffectsInScreenshots
        let isHDRCapture = isHDRSignalDetected || recordingConfig.colorSpaceMode.isHDR
        let snapshotDelivery: (@escaping @Sendable (CGImage?, CGImage?) -> Void) -> Void = { [weak self] completion in
            #if PRISM_DEMO
            if DemoModeConfig.active != nil, let self {
                guard let buffer = self.lastDemoPixelBuffer else {
                    completion(nil, nil)
                    return
                }
                let sdr = includeEffects
                    ? self.renderer?.renderSnapshotCGImage(pixelBuffer: buffer, forceSDR: true)
                    : DemoFrameGenerator.makeCGImage(from: buffer)
                let hdr = (isHDRCapture && includeEffects)
                    ? self.renderer?.renderSnapshotCGImage(pixelBuffer: buffer, forceSDR: false)
                    : nil
                completion(sdr, hdr)
                return
            }
            #endif
            self?.videoDelegate.requestClipboardSnapshot(
                includeEffects: includeEffects,
                isHDRCapture: isHDRCapture,
                completion
            )
        }
        snapshotDelivery { [weak self] sdrImage, hdrImage in
            guard let sdrImage else {
                Task { @MainActor [weak self] in
                    guard let self, self.isRunning else { return }
                    self.postNotice("Copy failed: no video frame available.", source: .recording, severity: .warning)
                }
                return
            }
            RecordingManager.screenshotQueue.async { [weak self] in
                let sdrPNG = CaptureEngine.encodePNGData(cgImage: sdrImage)
                let hdrPNG = hdrImage.flatMap { CaptureEngine.encodePNGData(cgImage: $0) }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let wrote = Self.writeClipboardImages(
                        sdrImage: sdrImage,
                        hdrImage: hdrImage,
                        preencodedSDRPNG: sdrPNG,
                        preencodedHDRPNG: hdrPNG,
                        to: .general
                    )
                    if wrote {
                        self.clipboardCopyCount &+= 1
                    } else {
                        self.postNotice("Copy failed: could not write image to clipboard.", source: .recording, severity: .error)
                    }
                }
            }
        }
    }

    public nonisolated static func encodePNGData(cgImage: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data as CFMutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    /// Scans the live video frame off-thread to detect black pillarbox/overscan borders and compute
    /// exact normalized X/Y overscan trim values relative to `aspectOverride`.
    public func detectOverscan(
        for aspectOverride: AspectRatioOverride,
        completion: @escaping @MainActor (Float, Float) -> Void
    ) {
        guard isRunning else { return }
        videoDelegate.requestOverscanDetection(aspectOverride: aspectOverride) { result in
            guard let (x, y) = result else { return }
            Task { @MainActor in
                completion(x, y)
            }
        }
    }

    public nonisolated static func isHDRImage(_ cgImage: CGImage) -> Bool {
        guard let cs = cgImage.colorSpace else { return false }
        return CGColorSpaceUsesITUR_2100TF(cs) || CGColorSpaceUsesExtendedRange(cs)
    }

    public nonisolated static func writeScreenshot(
        cgImage: CGImage,
        format: ScreenshotFormat,
        to url: URL,
        forceLegacyHDRJPEG: Bool = false
    ) -> Bool {
        let isHDR = isHDRImage(cgImage)

        if isHDR {
            switch format {
            case .heic:
                // Encode true 10-bit HDR HEIC preserving ITU-R BT.2100 PQ/HLG signaling.
                let targetCS: CGColorSpace? = if cgImage.colorSpace?.name == CGColorSpace.itur_2100_HLG {
                    CGColorSpace(name: CGColorSpace.itur_2100_HLG)
                } else {
                    CGColorSpace(name: CGColorSpace.itur_2100_PQ)
                }
                if let targetCS,
                   let data = try? screenshotEncoderCIContext.value.heif10Representation(
                       of: CIImage(cgImage: cgImage),
                       colorSpace: targetCS,
                       options: [
                           kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.92
                       ]
                   ) {
                    do {
                        try data.write(to: url, options: .atomic)
                        return true
                    } catch {
                        // Fall through to ImageIO destination below.
                    }
                }
            case .jpeg:
                // On macOS 15+, write a Display P3 SDR base paired with an ISO 21496-1 HDR gain map
                // so SDR viewers see clean tone-mapped highlights while HDR displays render full EDR.
                if !forceLegacyHDRJPEG,
                   #available(macOS 15.0, *),
                   let displayP3 = CGColorSpace(name: CGColorSpace.displayP3) {
                    let hdrCI = CIImage(cgImage: cgImage)
                    let sdrBase = hdrCI.applyingFilter(
                        "CIToneMapHeadroom",
                        parameters: ["inputTargetHeadroom": 1.0]
                    )
                    if let data = screenshotEncoderCIContext.value.jpegRepresentation(
                        of: sdrBase,
                        colorSpace: displayP3,
                        options: [
                            CIImageRepresentationOption.hdrImage: hdrCI,
                            kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.94
                        ]
                    ) {
                        do {
                            try data.write(to: url, options: .atomic)
                            return true
                        } catch {
                            // Fall through to ImageIO destination below.
                        }
                    }
                }
            case .png, .avif:
                // 16-bit ITU-R BT.2100 PQ/HLG CGImage writes a standard HDR PNG (cICP)
                // or 10-bit HDR AVIF (CICP) via ImageIO.
                break
            }
        }

        guard let dest = CGImageDestinationCreateWithURL(
            url as CFURL,
            format.utTypeIdentifier,
            1,
            nil
        ) else {
            return false
        }
        let options: [CFString: Any]? = switch format {
        case .png:
            nil
        case .jpeg:
            [kCGImageDestinationLossyCompressionQuality: 0.94]
        case .heic, .avif:
            // Quality 0.92 keeps AVIF visually lossless and 10-bit HDR-capable;
            // macOS ImageIO's AVIF encoder rejects quality 1.0.
            [kCGImageDestinationLossyCompressionQuality: 0.92]
        }
        CGImageDestinationAddImage(dest, cgImage, options as CFDictionary?)
        return CGImageDestinationFinalize(dest)
    }

    // MARK: - Recording & Instant Replay

    public func toggleRecording() {
        if isRecording {
            stopRecording()
        } else if isSplittingRecordingForHDR {
            cancelPendingHDRSplitRestart = true
        } else if !isFinalizingRecording {
            startRecording()
        }
    }

    func resolvedMediaOutputSize() -> (width: Int, height: Int) {
        let selectedFmt = videoDevices
            .first(where: { $0.id == selectedVideoDeviceID })?
            .formats.first(where: { $0.id == selectedFormatID })
        let liveDims = latencyTracker.activeDimensions()
        let rawWidth = liveDims?.width ?? Int(selectedFmt?.width ?? 1920)
        let rawHeight = liveDims?.height ?? Int(selectedFmt?.height ?? 1080)
        return (recordingConfig.includeEffectsInRecordings ? renderer?.processedOutputSize(videoWidth: rawWidth, videoHeight: rawHeight) : nil)
            ?? (width: rawWidth, height: rawHeight)
    }

    func stopActiveMediaForTransition() {
        if isSplittingRecordingForHDR {
            cancelPendingHDRSplitRestart = true
        }
        if isRecording {
            stopRecording()
        }
        if isReplayBufferActive || replayBufferManager.isArmed {
            stopOrDeferReplayBuffer()
        }
    }

    public func startRecording() {
        guard isRunning, !isRecording, !isFinalizingRecording else { return }
        let outSize = resolvedMediaOutputSize()
        if recordingConfig.includeEffectsInRecordings {
            renderer?.resetRecordingTemporalState()
        }
        let hasAudio = selectedAudioDeviceID != nil

        recordingStartDate = Date()
        recordingDuration = 0
        recordingDroppedFrames = 0
        didReportRecordingError = false
        recordingStartedInHDR = recordingConfig.colorSpaceMode.isHDR
            || (recordingConfig.colorSpaceMode == .auto && isHDRSignalDetected)
        isRecording = true

        recordingManager.startRecording(
            width: outSize.width,
            height: outSize.height,
            hasAudio: hasAudio,
            config: recordingConfig,
            hdrSignalDetected: isHDRSignalDetected,
            detectedHDRMode: renderer?.activeHDRMode,
            displayP3SignalDetected: isDisplayP3SignalDetected
        ) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if case .failure(let error) = result {
                    self.isRecording = false
                    self.recordingStartedInHDR = false
                    self.recordingStartDate = nil
                    self.postNotice("Recording failed: \(error.localizedDescription)", source: .recording, severity: .error)
                }
            }
        }
    }

    public func stopRecording() {
        if isSplittingRecordingForHDR {
            cancelPendingHDRSplitRestart = true
        }
        guard isRecording else { return }
        isRecording = false
        recordingStartedInHDR = false
        isFinalizingRecording = true
        recordingStartDate = nil
        recordingDuration = 0

        recordingManager.stopRecording { [weak self] url in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isFinalizingRecording = false
                if let url {
                    self.lastSavedMediaURL = url
                } else if !self.didReportRecordingError {
                    self.postNotice(
                        "Recording was not saved (no frames were recorded or finalization failed).",
                        source: .recording,
                        severity: .error
                    )
                }
            }
        }
    }

    /// Handles an SDR -> HDR transition while a recording is already open.
    /// When `autoSplitRecordingOnHDRSwitch` is enabled, finalizes the open SDR clip and
    /// immediately starts a new 10-bit HDR recording; otherwise keeps one tone-mapped SDR clip
    /// and posts an informational notice.
    func handleHDRTransitionDuringRecording(isManualOverride: Bool) {
        guard isRecording, !recordingStartedInHDR, !isSplittingRecordingForHDR else { return }

        guard recordingConfig.autoSplitRecordingOnHDRSwitch else {
            let message = isManualOverride
                ? "Switched to HDR mid-recording—current clip stays SDR (tone-mapped). Start a new recording for 10-bit HDR."
                : "HDR signal detected mid-recording—current clip stays SDR (tone-mapped). Start a new recording for 10-bit HDR."
            postNotice(message, source: .recording, severity: .info)
            return
        }

        isSplittingRecordingForHDR = true
        cancelPendingHDRSplitRestart = false
        isRecording = false
        recordingStartedInHDR = false
        isFinalizingRecording = true
        recordingStartDate = nil
        recordingDuration = 0

        recordingManager.beginHDRSplitWithhold()
        recordingManager.stopRecording { [weak self] url in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isFinalizingRecording = false
                self.isSplittingRecordingForHDR = false
                if let url {
                    self.lastSavedMediaURL = url
                } else if !self.didReportRecordingError {
                    self.postNotice(
                        "Previous SDR clip could not be saved before switching to HDR.",
                        source: .recording,
                        severity: .error
                    )
                }
                let cancelled = self.cancelPendingHDRSplitRestart
                self.cancelPendingHDRSplitRestart = false
                guard !cancelled, self.isRunning else { return }
                self.startRecording()
                let isNowHDR = self.recordingStartedInHDR
                let message: String = switch (url != nil, isNowHDR) {
                case (true, true):
                    "Saved SDR clip and restarted recording in 10-bit HDR."
                case (false, true):
                    "Restarted recording in 10-bit HDR."
                case (true, false):
                    "Saved previous clip and restarted recording."
                case (false, false):
                    "Restarted recording."
                }
                self.postNotice(message, source: .recording, severity: .info)
            }
        }
    }

    public var hasActiveOrFinalizingRecording: Bool {
        isRecording || isSplittingRecordingForHDR || recordingManager.hasActiveOrFinalizingRecording
    }

    public var hasPendingMediaFinalization: Bool {
        hasActiveOrFinalizingRecording
            || isSavingReplay
            || replayBufferManager.hasActiveExport
            || inFlightScreenshotWrites.withLock { $0 > 0 }
    }

    func scheduleDebouncedReplayRestart(delayMs: Int = 500) {
        replayBitrateRestartTask?.cancel()
        replayBitrateRestartTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard !Task.isCancelled, let self, self.isReplayBufferActive else { return }
            self.replayBitrateRestartTask = nil
            self.syncReplayBufferState(forceRestart: true)
        }
    }

    /// Restarts Instant Replay when rotation or aspect ratio changes while "Apply Filters & Color" is active,
    /// so processed replay segments match the new canvas dimensions.
    public func notifyDisplayGeometryChanged() {
        guard isRunning, isReplayBufferActive, recordingConfig.includeEffectsInRecordings else { return }
        syncReplayBufferState(forceRestart: true)
    }

    /// Stops Instant Replay immediately unless a save is already in progress, in which case
    /// frame ingress stops right away and teardown waits until the save completes.
    func stopOrDeferReplayBuffer() {
        replayBitrateRestartTask?.cancel()
        replayBitrateRestartTask = nil
        isReplayBufferActive = false
        if isSavingReplay || replayBufferManager.hasActiveExport {
            replayBufferManager.disarmIngress()
            pendingReplayRestartAfterSave = false
            pendingReplayStopAfterSave = true
        } else {
            pendingReplayRestartAfterSave = false
            pendingReplayStopAfterSave = false
            replayBufferManager.stop()
        }
    }

    public func syncReplayBufferState(forceRestart: Bool = false) {
        guard isRunning, replayBufferEnabled, !isReplaySuspendedForMemoryPressure else {
            if isReplayBufferActive || replayBufferManager.isArmed || isSavingReplay || replayBufferManager.hasActiveExport {
                stopOrDeferReplayBuffer()
            } else {
                pendingReplayRestartAfterSave = false
                pendingReplayStopAfterSave = false
            }
            return
        }
        if isSavingReplay || replayBufferManager.hasActiveExport {
            if forceRestart || !isReplayBufferActive {
                pendingReplayRestartAfterSave = true
                pendingReplayStopAfterSave = false
            }
            return
        }
        if isReplayBufferActive && !forceRestart {
            return
        }
        pendingReplayRestartAfterSave = false
        pendingReplayStopAfterSave = false
        let outSize = resolvedMediaOutputSize()
        if recordingConfig.includeEffectsInRecordings {
            renderer?.resetReplayTemporalState()
        }
        let hasAudio = selectedAudioDeviceID != nil
        replayStartedWithAudio = hasAudio
        isReplayBufferActive = true
        replayBufferManager.start(
            width: outSize.width,
            height: outSize.height,
            hasAudio: hasAudio,
            durationSeconds: replayBufferSeconds,
            config: recordingConfig,
            hdrSignalDetected: isHDRSignalDetected,
            detectedHDRMode: renderer?.activeHDRMode,
            displayP3SignalDetected: isDisplayP3SignalDetected
        )
    }

    public func saveInstantReplay() {
        if isReplaySuspendedForMemoryPressure {
            postNotice(
                "Instant Replay is currently paused due to low system memory and will resume automatically once memory recovers.",
                source: .replay,
                severity: .warning
            )
            return
        }
        guard isRunning, isReplayBufferActive, !isSavingReplay else { return }
        let targetDir = recordingConfig.effectiveDirectory
        isSavingReplay = true
        replayBufferManager.saveReplay(to: targetDir) { [weak self] result in
            Task { @MainActor [weak self] in
                self?.finishInstantReplaySave(result)
            }
        }
    }

    func finishInstantReplaySave(_ result: Result<URL, Error>) {
        isSavingReplay = false
        switch result {
        case .success(let url):
            lastSavedMediaURL = url
            if let audioIssue = replayBufferManager.lastSaveAudioIssue {
                postNotice("Instant Replay saved without audio: \(audioIssue).", source: .replay, severity: .warning)
            } else {
                clearNotices(for: .replay)
            }
        case .failure(let error):
            postNotice("Instant Replay failed: \(error.localizedDescription)", source: .replay, severity: .warning)
        }
        if pendingReplayRestartAfterSave {
            pendingReplayRestartAfterSave = false
            pendingReplayStopAfterSave = false
            syncReplayBufferState(forceRestart: true)
        } else if pendingReplayStopAfterSave {
            pendingReplayStopAfterSave = false
            replayBufferManager.stop()
        }
    }

    /// Stops active capture and awaits any in-flight movie finalization or Instant Replay export
    /// (bounded by `timeoutSeconds`) so quitting (`⌘Q`) never corrupts an open `.mp4` or `.mov` container.
    /// The bound is generous because cutting finalization short leaves an MP4 without its index
    /// (unplayable); it only exists so a wedged writer can't block quitting forever.
    public func prepareForTermination(
        timeoutSeconds: Double = 60.0,
        completion: @escaping @MainActor @Sendable () -> Void
    ) {
        let shouldWait = hasPendingMediaFinalization
        let preserveReplayForExport = isSavingReplay || replayBufferManager.hasActiveExport
        stopSession(preserveActiveReplayExport: preserveReplayForExport)
        guard shouldWait else {
            completion()
            return
        }

        let completed = OSAllocatedUnfairLock(initialState: false)
        let finishOnce: @MainActor @Sendable () -> Void = {
            let first = completed.withLock { done -> Bool in
                if done { return false }
                done = true
                return true
            }
            if first {
                completion()
            }
        }

        Task { @MainActor in
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            finishOnce()
        }

        let group = DispatchGroup()
        group.enter()
        recordingManager.whenIdle {
            group.leave()
        }
        group.enter()
        let replay = replayBufferManager
        replay.whenIdle {
            if preserveReplayForExport {
                replay.stop {
                    group.leave()
                }
            } else {
                group.leave()
            }
        }
        group.enter()
        screenshotWriteGroup.notify(queue: .main) {
            group.leave()
        }
        group.notify(queue: .main) {
            Task { @MainActor in
                finishOnce()
            }
        }
    }

}

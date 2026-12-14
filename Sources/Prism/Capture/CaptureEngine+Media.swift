import AppKit
import CoreImage
import Foundation
import ImageIO
import os
import UniformTypeIdentifiers

extension CaptureEngine {
    // MARK: - Screenshots, Clipboard & Freeze

    public func toggleVideoFreeze() {
        guard isRunning else { return }
        isVideoFrozen.toggle()
    }

    public func takeScreenshot() {
        guard isRunning else { return }
        let targetDir = recordingConfig.effectiveDirectory
        do {
            try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        } catch {
            postNotice("Screenshot failed: \(error.localizedDescription)", source: .recording, severity: .error)
            return
        }
        guard FileManager.default.isWritableFile(atPath: targetDir.path) else {
            postNotice("Screenshot failed: Save folder is not writable (\(targetDir.lastPathComponent)).", source: .recording, severity: .error)
            return
        }

        let format = recordingConfig.screenshotFormat
        let includeEffects = recordingConfig.includeEffectsInScreenshots
        videoDelegate.requestSnapshot(includeEffects: includeEffects) { [weak self] cgImage in
            guard let cgImage else {
                Task { @MainActor [weak self] in
                    guard let self, self.isRunning else { return }
                    self.postNotice("Screenshot failed: no video frame available.", source: .recording, severity: .warning)
                }
                return
            }
            RecordingManager.screenshotQueue.async { [weak self] in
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

    public func copyScreenshotToClipboard() {
        guard isRunning else { return }
        let includeEffects = recordingConfig.includeEffectsInScreenshots
        videoDelegate.requestSnapshot(includeEffects: includeEffects) { [weak self] cgImage in
            guard let cgImage else {
                Task { @MainActor [weak self] in
                    guard let self, self.isRunning else { return }
                    self.postNotice("Copy failed: no video frame available.", source: .recording, severity: .warning)
                }
                return
            }
            RecordingManager.screenshotQueue.async { [weak self] in
                let pngData = CaptureEngine.encodePNGData(cgImage: cgImage)
                let size = NSSize(width: cgImage.width, height: cgImage.height)
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    let image = NSImage(cgImage: cgImage, size: size)
                    var wrote = pasteboard.writeObjects([image])
                    if let pngData {
                        wrote = pasteboard.setData(pngData, forType: .png) || wrote
                    }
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

    public nonisolated static func writeScreenshot(
        cgImage: CGImage,
        format: ScreenshotFormat,
        to url: URL
    ) -> Bool {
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
        case .heic:
            [kCGImageDestinationLossyCompressionQuality: 0.92]
        }
        CGImageDestinationAddImage(dest, cgImage, options as CFDictionary?)
        return CGImageDestinationFinalize(dest)
    }

    // MARK: - Recording & Instant Replay

    public func toggleRecording() {
        if isRecording {
            stopRecording()
        } else if !isFinalizingRecording {
            startRecording()
        }
    }

    public func startRecording() {
        guard isRunning, !isRecording, !isFinalizingRecording else { return }
        let selectedFmt = videoDevices
            .first(where: { $0.id == selectedVideoDeviceID })?
            .formats.first(where: { $0.id == selectedFormatID })
        let liveDims = latencyTracker.activeDimensions()
        let rawWidth = liveDims?.width ?? Int(selectedFmt?.width ?? 1920)
        let rawHeight = liveDims?.height ?? Int(selectedFmt?.height ?? 1080)
        let outSize = (recordingConfig.includeEffectsInRecordings ? renderer?.processedOutputSize(videoWidth: rawWidth, videoHeight: rawHeight) : nil)
            ?? (width: rawWidth, height: rawHeight)
        if recordingConfig.includeEffectsInRecordings {
            renderer?.resetRecordingTemporalState()
        }
        let hasAudio = selectedAudioDeviceID != nil

        recordingStartDate = Date()
        recordingDuration = 0
        recordingDroppedFrames = 0
        isRecording = true

        recordingManager.startRecording(
            width: outSize.width,
            height: outSize.height,
            hasAudio: hasAudio,
            config: recordingConfig,
            hdrSignalDetected: isHDRSignalDetected,
            detectedHDRMode: renderer?.activeHDRMode
        ) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if case .failure(let error) = result {
                    self.isRecording = false
                    self.recordingStartDate = nil
                    self.postNotice("Recording failed: \(error.localizedDescription)", source: .recording, severity: .error)
                }
            }
        }
    }

    public func stopRecording() {
        guard isRecording else { return }
        isRecording = false
        isFinalizingRecording = true
        recordingStartDate = nil
        recordingDuration = 0

        recordingManager.stopRecording { [weak self] url in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isFinalizingRecording = false
                if let url {
                    self.lastSavedMediaURL = url
                }
            }
        }
    }

    public var hasActiveOrFinalizingRecording: Bool {
        isRecording || recordingManager.hasActiveOrFinalizingRecording
    }

    public var hasPendingMediaFinalization: Bool {
        hasActiveOrFinalizingRecording || isSavingReplay || replayBufferManager.hasActiveExport
    }

    public func syncReplayBufferState(forceRestart: Bool = false) {
        guard isRunning, replayBufferEnabled, !isReplaySuspendedForMemoryPressure else {
            if isReplayBufferActive || replayBufferManager.isArmed {
                isReplayBufferActive = false
                replayBufferManager.stop()
            }
            return
        }
        if isReplayBufferActive && !forceRestart {
            return
        }
        let selectedFmt = videoDevices
            .first(where: { $0.id == selectedVideoDeviceID })?
            .formats.first(where: { $0.id == selectedFormatID })
        let liveDims = latencyTracker.activeDimensions()
        let rawWidth = liveDims?.width ?? Int(selectedFmt?.width ?? 1920)
        let rawHeight = liveDims?.height ?? Int(selectedFmt?.height ?? 1080)
        let outSize = (recordingConfig.includeEffectsInRecordings ? renderer?.processedOutputSize(videoWidth: rawWidth, videoHeight: rawHeight) : nil)
            ?? (width: rawWidth, height: rawHeight)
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
            detectedHDRMode: renderer?.activeHDRMode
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
                guard let self else { return }
                self.isSavingReplay = false
                switch result {
                case .success(let url):
                    self.lastSavedMediaURL = url
                    if let audioIssue = self.replayBufferManager.lastSaveAudioIssue {
                        self.postNotice("Instant Replay saved without audio: \(audioIssue).", source: .replay, severity: .warning)
                    } else {
                        self.clearNotices(for: .replay)
                    }
                case .failure(let error):
                    self.postNotice("Instant Replay failed: \(error.localizedDescription)", source: .replay, severity: .warning)
                }
            }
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
        group.notify(queue: .main) {
            Task { @MainActor in
                finishOnce()
            }
        }
    }

}

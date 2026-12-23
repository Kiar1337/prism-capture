import AppKit
@preconcurrency import AVFoundation
import Foundation
import os

extension CaptureEngine {
    // MARK: - Telemetry & Automatic Latency Compensator

    func startStatsLoop() {
        statsTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self else { break }
                #if PRISM_DEMO
                if DemoModeConfig.active != nil {
                    continue
                }
                #endif
                if let diag = self.renderer?.rendererDiagnostics() {
                    self.latencyTracker.updateRendererDiagnostics(
                        vsyncSkips: diag.vsyncSkips,
                        renderSkips: diag.renderSkips,
                        pathLabel: diag.pathLabel,
                        metalFXActive: diag.metalFXActive
                    )
                }
                let newStats = self.latencyTracker.snapshot()
                if newStats != self.stats {
                    self.stats = newStats
                }
                let newPeak = self.audioEngine.peakLevel
                if abs(newPeak - self.audioPeakLevel) > 0.002 || (newPeak == 0 && self.audioPeakLevel != 0) {
                    self.audioPeakLevel = newPeak
                }
                if let renderer = self.renderer {
                    let hdrDetected = renderer.isHDRSignalDetected
                    let p3Detected = renderer.isDisplayP3SignalDetected
                    let p3Changed = p3Detected != self.isDisplayP3SignalDetected
                    if p3Changed {
                        self.isDisplayP3SignalDetected = p3Detected
                    }
                    if hdrDetected != self.isHDRSignalDetected {
                        self.isHDRSignalDetected = hdrDetected
                        if self.recordingConfig.colorSpaceMode == .auto && self.isReplayBufferActive {
                            self.syncReplayBufferState(forceRestart: true)
                        }
                        if hdrDetected && self.recordingConfig.colorSpaceMode == .auto {
                            self.handleHDRTransitionDuringRecording(isManualOverride: false)
                        }
                    } else if p3Changed, !hdrDetected,
                              self.recordingConfig.colorSpaceMode == .auto,
                              self.recordingConfig.includeEffectsInRecordings,
                              self.isReplayBufferActive {
                        // Processed replay segments are tagged when the buffer starts, which is before
                        // the first frame reveals a Display P3 source. Raw segments use frame tags.
                        self.syncReplayBufferState(forceRestart: true)
                    }
                }
                if self.isRecording, let start = self.recordingStartDate {
                    self.recordingDuration = Date().timeIntervalSince(start)
                    let dropped = self.recordingManager.droppedVideoFrameCount
                    if dropped != self.recordingDroppedFrames {
                        self.recordingDroppedFrames = dropped
                    }
                    self.diskSpaceCheckTickCounter += 1
                    if self.diskSpaceCheckTickCounter >= 10 {
                        self.diskSpaceCheckTickCounter = 0
                        self.checkRecordingDiskSpace()
                    }
                } else {
                    self.diskSpaceCheckTickCounter = 0
                }
                if self.collectAudioDiagnostics {
                    let ringDiag = self.audioEngine.ringBufferDiagnostics
                    if ringDiag != self.audioDiagnostics {
                        self.audioDiagnostics = ringDiag
                    }
                    let sound = self.audioEngine.soundLatency
                    if sound != self.soundLatency {
                        self.soundLatency = sound
                    }
                    let rate = self.audioEngine.activeSampleRate
                    if abs(rate - self.audioSampleRate) >= 1.0 {
                        self.audioSampleRate = rate
                    }
                }
                if self.runtimeErrorRetryCount > 0,
                   newStats.totalFrames > 0,
                   let restartDate = self.lastRuntimeErrorRestartDate,
                   Date().timeIntervalSince(restartDate) >= 3.0 {
                    self.runtimeErrorRetryCount = 0
                    self.lastRuntimeErrorRestartDate = nil
                }
                self.evaluateBandwidthBottleneck(with: newStats)
            }
        }
    }

    /// Queries free space off the main actor (volume queries can block for tens of ms on external
    /// or network drives) and stops the recording if the destination is critically low.
    private func checkRecordingDiskSpace() {
        guard !isDiskSpaceCheckInFlight else { return }
        isDiskSpaceCheckInFlight = true
        // Watch the directory of the file actually being written, even if the user changed Save Folder mid-recording.
        let saveDir = recordingManager.activeOutputURL?.deletingLastPathComponent() ?? recordingConfig.effectiveDirectory
        Task.detached(priority: .utility) { [weak self] in
            let hasSpace = RecordingManager.hasSufficientDiskSpace(
                at: saveDir,
                minimumBytes: RecordingManager.criticalLowDiskSpaceBytes
            )
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isDiskSpaceCheckInFlight = false
                if !hasSpace && self.isRecording {
                    PrismLog.recording.warning("Stopping recording due to critically low disk space (< 128 MB free) at \(saveDir.path, privacy: .private)")
                    self.stopRecording()
                    self.postNotice("Recording stopped: destination disk is critically low on space (< 128 MB free).", source: .recording, severity: .warning)
                }
            }
        }
    }

    func evaluateBandwidthBottleneck(with s: LatencySnapshot) {
        // Switching formats would end the recording, also while it is being split for HDR.
        if isRecording || isSplittingRecordingForHDR {
            bandwidthMonitor.resetWindow()
            return
        }
        guard isRunning,
              autoBandwidthAdaptation,
              !isFormatManuallyOverridden else {
            return
        }
        let selectedDevice = selectedVideoDeviceID.flatMap { id in
            videoDevices.first(where: { $0.id == id })
        }
        let selectedFormat = selectedDevice?.formats.first(where: { $0.id == selectedFormatID })
        if let reason = bandwidthMonitor.evaluate(
            snapshot: s,
            connectionKind: selectedDevice?.connectionKind,
            estimatedFormatMbps: selectedFormat?.estimatedBandwidthMbps,
            usbLink: selectedDevice?.usbLink
        ) {
            attemptBandwidthFallback(reason: reason)
        }
    }

    private func attemptBandwidthFallback(reason: String) {
        guard let videoID = selectedVideoDeviceID,
              let deviceInfo = videoDevices.first(where: { $0.id == videoID }),
              let current = deviceInfo.formats.first(where: { $0.id == selectedFormatID }),
              let fallback = Self.pickBottleneckFallbackFormat(from: deviceInfo.formats, current: current) else {
            return
        }

        let attempt = bandwidthMonitor.recordFallbackAttempt()
        PrismLog.capture.warning(
            "Bandwidth fallback #\(attempt): reason=\(reason, privacy: .public) -> \(fallback.displayName, privacy: .public) (\(fallback.bandwidthLabel, privacy: .public))"
        )
        bottleneckStatusMessage = "\(reason) — switched to \(fallback.displayName) (~\(fallback.bandwidthLabel))"
        selectFormatInternal(id: fallback.id, isManualOverride: false)
        postNotice("\(reason). Switched to \(fallback.displayName) to keep up.", source: .system, severity: .warning)
    }

    // MARK: - System, Sleep & Power Observers

    func observeDeviceNotifications() {
        let connectedTask = Task { @MainActor [weak self] in
            for await note in NotificationCenter.default.notifications(named: AVCaptureDevice.wasConnectedNotification) {
                let device = note.object as? AVCaptureDevice
                let kind = device?.hasMediaType(.video) == true ? "video" : "audio"
                PrismLog.capture.info("Capture device connected (\(kind, privacy: .public)): \(device?.localizedName ?? "unknown", privacy: .private)")
                self?.refreshDevices(autoSelectIfNeeded: false)
            }
        }
        let disconnectedTask = Task { @MainActor [weak self] in
            for await note in NotificationCenter.default.notifications(named: AVCaptureDevice.wasDisconnectedNotification) {
                let device = note.object as? AVCaptureDevice
                let kind = device?.hasMediaType(.video) == true ? "video" : "audio"
                PrismLog.capture.info("Capture device disconnected (\(kind, privacy: .public)): \(device?.localizedName ?? "unknown", privacy: .private)")
                self?.refreshDevices(autoSelectIfNeeded: false)
            }
        }
        let wakeTask = Task { @MainActor [weak self] in
            for await _ in NSWorkspace.shared.notificationCenter.notifications(named: NSWorkspace.didWakeNotification) {
                // Allow USB/UVC interfaces a brief window to re-enumerate after Mac sleep.
                try? await Task.sleep(for: .milliseconds(450))
                guard !Task.isCancelled else { break }
                self?.recoverCaptureAfterSystemEvent()
            }
        }
        // Video and audio run in separate sessions, so each observer is scoped to its own session:
        // an audio-session hiccup must never stop the recording or restart the video session.
        let videoSession = session
        let audioSession = self.audioSession
        let interruptedTask = Task { @MainActor [weak self] in
            for await _ in NotificationCenter.default.notifications(named: AVCaptureSession.wasInterruptedNotification, object: videoSession) {
                guard let self, self.isRunning else { continue }
                // No frames arrive while interrupted, and the Stop control is unavailable while
                // capture isn't running, so finalize any recording now rather than leave it open.
                if self.isRecording {
                    self.stopRecording()
                    self.postNotice("Capture was interrupted, so the recording was stopped and saved.", source: .recording, severity: .warning)
                }
                self.isRunning = false
                self.latencyTracker.reset()
            }
        }
        let interruptionEndedTask = Task { @MainActor [weak self] in
            for await _ in NotificationCenter.default.notifications(named: AVCaptureSession.interruptionEndedNotification, object: videoSession) {
                self?.recoverCaptureAfterSystemEvent()
            }
        }
        let audioInterruptedTask = Task { @MainActor [weak self] in
            for await _ in NotificationCenter.default.notifications(named: AVCaptureSession.wasInterruptedNotification, object: audioSession) {
                guard let self, self.isRunning, self.selectedAudioDeviceID != nil else { continue }
                self.postNotice("Audio input was interrupted. Video capture continues.", source: .audio, severity: .warning)
            }
        }
        let audioInterruptionEndedTask = Task { @MainActor [weak self] in
            for await _ in NotificationCenter.default.notifications(named: AVCaptureSession.interruptionEndedNotification, object: audioSession) {
                self?.restartAudioCapture(reason: nil)
            }
        }
        let audioRuntimeErrorTask = Task { @MainActor [weak self] in
            for await note in NotificationCenter.default.notifications(named: AVCaptureSession.runtimeErrorNotification, object: audioSession) {
                let message = (note.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.localizedDescription
                PrismLog.capture.error("Audio capture session runtime error: \(message ?? "unknown", privacy: .private)")
                self?.restartAudioCapture(reason: message)
            }
        }
        let runtimeErrorTask = Task { @MainActor [weak self] in
            let maxRetryAttempts = 3
            for await note in NotificationCenter.default.notifications(named: AVCaptureSession.runtimeErrorNotification, object: videoSession) {
                guard let self, let videoID = self.selectedVideoDeviceID,
                      self.rawVideoDevices[videoID] != nil else { continue }
                let capturedError = (note.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.localizedDescription
                let activeGen = self.sessionGeneration
                if self.runtimeErrorRetryGeneration != activeGen {
                    self.runtimeErrorRetryGeneration = activeGen
                    self.runtimeErrorRetryCount = 0
                }
                if self.runtimeErrorRetryCount >= maxRetryAttempts {
                    PrismLog.capture.error("Video session runtime error exhausted \(maxRetryAttempts) retries: \(capturedError ?? "unknown", privacy: .private)")
                    self.isRunning = false
                    if self.isRecording {
                        self.stopRecording()
                    }
                    self.postNotice(
                        "Capture stopped after \(maxRetryAttempts) recovery attempts: \(capturedError ?? "Video session stopped unexpectedly.")",
                        source: .capture,
                        severity: .error
                    )
                    continue
                }
                self.runtimeErrorRetryCount += 1
                self.lastRuntimeErrorRestartDate = nil
                self.latencyTracker.reset()
                let backoffSeconds = 0.5 * pow(2.0, Double(self.runtimeErrorRetryCount - 1)) // 0.5 s, 1.0 s, 2.0 s
                PrismLog.capture.warning(
                    "Video session runtime error (attempt \(self.runtimeErrorRetryCount)/\(maxRetryAttempts), backoff \(backoffSeconds, format: .fixed(precision: 1))s): \(capturedError ?? "unknown", privacy: .private)"
                )
                try? await Task.sleep(for: .seconds(backoffSeconds))
                guard !Task.isCancelled,
                      self.sessionGeneration == activeGen,
                      self.selectedVideoDeviceID == videoID,
                      let videoDevice = self.rawVideoDevices[videoID] else { continue }

                let formatIndex = self.videoDevices
                    .first(where: { $0.id == videoID })?
                    .formats.first(where: { $0.id == self.selectedFormatID })?
                    .formatIndex
                let session = self.session
                let latencyTracker = self.latencyTracker
                self.lastRuntimeErrorRestartDate = Date()
                self.sessionQueue.async { [weak self] in
                    if !session.isRunning {
                        session.startRunning()
                    }
                    if session.isRunning,
                       let targetFPS = try? Self.applyVideoFormatLock(to: videoDevice, formatIndex: formatIndex) {
                        latencyTracker.setTargetFPS(targetFPS)
                    }
                    let running = session.isRunning
                    Task { @MainActor [weak self] in
                        guard let self, self.sessionGeneration == activeGen else { return }
                        self.isRunning = running
                        if running {
                            self.syncReplayBufferState()
                        }
                        if !running {
                            if self.isRecording {
                                self.stopRecording()
                            }
                            self.postNotice("Capture interrupted: \(capturedError ?? "Video session stopped unexpectedly.")", source: .capture, severity: .error)
                        }
                    }
                }
            }
        }
        notificationTasks = [
            connectedTask,
            disconnectedTask,
            wakeTask,
            interruptedTask,
            interruptionEndedTask,
            runtimeErrorTask,
            audioInterruptedTask,
            audioInterruptionEndedTask,
            audioRuntimeErrorTask
        ]
    }

    /// Rebuilds only the audio session after an audio-side error or interruption, then reports
    /// whether audio came back. Video capture and any recording keep running throughout.
    private func restartAudioCapture(reason: String?) {
        guard isRunning, let audioID = selectedAudioDeviceID else { return }
        reconfigureAudio(deviceID: audioID)
        let audioSession = self.audioSession
        sessionQueue.async { [weak self] in
            let running = audioSession.isRunning
            Task { @MainActor [weak self] in
                guard let self else { return }
                if running {
                    self.clearNotices(for: .audio)
                } else {
                    let detail = reason.map { ": \($0)" } ?? ""
                    self.postNotice("Audio input stopped\(detail). Choose the audio device again to retry.", source: .audio, severity: .warning)
                }
            }
        }
    }

    private func recoverCaptureAfterSystemEvent() {
        refreshDevices(autoSelectIfNeeded: false)
        guard let videoID = selectedVideoDeviceID,
              let deviceInfo = videoDevices.first(where: { $0.id == videoID }) else {
            return
        }
        if isSplittingRecordingForHDR {
            cancelPendingHDRSplitRestart = true
        }
        if isRecording {
            stopRecording()
        }
        if isReplayBufferActive || replayBufferManager.isArmed {
            stopOrDeferReplayBuffer()
        }
        bandwidthMonitor.resetWindow()
        let formatIndex = deviceInfo.formats.first(where: { $0.id == selectedFormatID })?.formatIndex
        configureAndStartSession(
            videoDeviceID: videoID,
            formatIndex: formatIndex,
            audioDeviceID: selectedAudioDeviceID
        )
    }

}

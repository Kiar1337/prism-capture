@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import os

extension CaptureEngine {
    // MARK: - Session Configuration

    public func stopSession() {
        stopSession(preserveActiveReplayExport: false)
    }

    func stopSession(preserveActiveReplayExport: Bool) {
        sessionGeneration &+= 1
        #if PRISM_DEMO
        demoFrameTask?.cancel()
        demoFrameTask = nil
        demoVideoPlayer?.stop()
        demoVideoPlayer = nil
        lastDemoPixelBuffer = nil
        demoVideoFadeOpacity = 1.0
        #endif
        cancelPendingHDRSplitRestart = true
        if isRecording {
            stopRecording()
        }
        if !preserveActiveReplayExport && (isReplayBufferActive || replayBufferManager.isArmed || isSavingReplay || replayBufferManager.hasActiveExport) {
            stopOrDeferReplayBuffer()
        } else if preserveActiveReplayExport {
            isReplayBufferActive = false
        }
        isVideoFrozen = false
        videoDelegate.cancelPendingScreenshots()
        latencyTracker.reset()
        renderer?.resetVSyncSkipCount()
        renderer?.resetColorDetection()
        audioEngine.stopAsync()
        isHDRSignalDetected = false
        isDisplayP3SignalDetected = false
        bottleneckStatusMessage = nil
        isFormatManuallyOverridden = false
        bandwidthMonitor.resetAll()
        updateCaptureActivity(isCapturing: false)
        let session = self.session
        let audioSession = self.audioSession
        let audioEngine = self.audioEngine
        sessionQueue.async {
            if session.isRunning {
                session.stopRunning()
            }
            if audioSession.isRunning {
                audioSession.stopRunning()
            }
            audioEngine.stop()
        }
        isRunning = false
    }

    public nonisolated static func activityOptions(preventDisplaySleep: Bool) -> ProcessInfo.ActivityOptions {
        var options: ProcessInfo.ActivityOptions = [.userInitiated, .latencyCritical]
        if preventDisplaySleep {
            options.insert(.idleDisplaySleepDisabled)
        }
        return options
    }

    func updateCaptureActivity(isCapturing: Bool) {
        guard isCapturing else {
            if let latencyActivity {
                ProcessInfo.processInfo.endActivity(latencyActivity)
                self.latencyActivity = nil
                self.activeActivityOptions = nil
            }
            return
        }

        let desired = Self.activityOptions(preventDisplaySleep: preventDisplaySleep)
        if latencyActivity != nil && activeActivityOptions == desired {
            return
        }

        if let existing = latencyActivity {
            ProcessInfo.processInfo.endActivity(existing)
        }
        latencyActivity = ProcessInfo.processInfo.beginActivity(
            options: desired,
            reason: preventDisplaySleep
                ? "Low-latency video capture with display sleep disabled"
                : "Low-latency USB-C video and audio capture"
        )
        activeActivityOptions = desired
    }

    func configureAndStartSession(
        videoDeviceID: String,
        formatIndex: Int?,
        audioDeviceID: String?
    ) {
        #if PRISM_DEMO
        if DemoModeConfig.active != nil {
            startDemoPlaybackForCurrentSelection()
            return
        }
        #endif
        guard let videoDevice = rawVideoDevices[videoDeviceID], videoDevice.isConnected else {
            if rawVideoDevices[videoDeviceID] != nil {
                postNotice("Capture setup failed: Video device was disconnected.", source: .capture, severity: .error)
            }
            return
        }
        let audioDevice = audioDeviceID.flatMap { rawAudioDevices[$0] }

        sessionGeneration &+= 1
        let activeGen = sessionGeneration
        clearNotices(for: .capture)
        latencyTracker.reset()
        renderer?.resetVSyncSkipCount()
        renderer?.resetColorDetection()
        isHDRSignalDetected = false
        isDisplayP3SignalDetected = false
        videoDelegate.armStartupBlankFilter()

        updateCaptureActivity(isCapturing: true)

        let session = self.session
        let audioSession = self.audioSession
        let videoOutput = self.videoOutput
        let audioOutput = self.audioOutput
        let audioEngine = self.audioEngine
        let videoDelegate = self.videoDelegate
        let videoQueue = self.videoQueue
        let audioQueue = self.audioQueue

        audioEngine.isMuted = isMuted
        audioEngine.volume = volume
        audioEngine.resetStream()

        sessionQueue.async { [weak self] in
            var inConfiguration = true
            // The old source keeps running until the new configuration is committed. Its late frames
            // would undo the resets above, so stop delivery until then.
            VideoSampleDelegate.detach(from: videoOutput)
            session.beginConfiguration()

            // Remove existing inputs (video session stays 100% video-only)
            for input in session.inputs {
                session.removeInput(input)
            }
            if session.outputs.contains(audioOutput) {
                session.removeOutput(audioOutput)
            }

            do {
                let vInput = try AVCaptureDeviceInput(device: videoDevice)
                guard session.canAddInput(vInput) else {
                    throw NSError(
                        domain: "com.prism.capture",
                        code: -10,
                        userInfo: [NSLocalizedDescriptionKey: "Could not add video input for \(videoDevice.localizedName)."]
                    )
                }
                session.addInput(vInput)

                // Configure video format & lock maximum frame rate
                _ = try Self.applyVideoFormatLock(to: videoDevice, formatIndex: formatIndex)

                // Configure zero-copy video output
                videoOutput.alwaysDiscardsLateVideoFrames = true
                let nativeSubType = CMFormatDescriptionGetMediaSubType(videoDevice.activeFormat.formatDescription)
                let preferredFmt = PixelFormatClassifier.preferredPixelFormat(
                    nativeSubType: nativeSubType,
                    available: videoOutput.availableVideoPixelFormatTypes
                )
                videoOutput.videoSettings = [
                    kCVPixelBufferPixelFormatTypeKey as String: preferredFmt
                ]

                if !session.outputs.contains(videoOutput) {
                    guard session.canAddOutput(videoOutput) else {
                        throw NSError(
                            domain: "com.prism.capture",
                            code: -11,
                            userInfo: [NSLocalizedDescriptionKey: "Could not add video output to capture session."]
                        )
                    }
                    session.addOutput(videoOutput)
                }

                session.commitConfiguration()
                inConfiguration = false
                videoDelegate.attachForNewSource(to: videoOutput, queue: videoQueue)

                if !session.isRunning {
                    session.startRunning()
                }

                // Re-apply format & frame rate lock after commitConfiguration/startRunning,
                // as macOS AVCaptureSession can reset activeVideoMinFrameDuration during commit.
                let finalTargetFPS = try Self.applyVideoFormatLock(
                    to: videoDevice,
                    formatIndex: formatIndex
                )
                self?.latencyTracker.setTargetFPS(finalTargetFPS)

                // Configure audio in its own independent AVCaptureSession so USB audio crystal
                // drift never slaves or stalls the video session's synchronizationClock.
                Self.configureAudioSession(
                    audioSession,
                    device: audioDevice,
                    audioOutput: audioOutput,
                    audioEngine: audioEngine,
                    audioQueue: audioQueue
                )

                let running = session.isRunning
                let activeFormatDesc = videoDevice.activeFormat.formatDescription
                let dims = CMVideoFormatDescriptionGetDimensions(activeFormatDesc)
                let pixFmt = PixelFormatClassifier.fourCCString(preferredFmt)
                let deviceName = videoDevice.localizedName
                if running {
                    PrismLog.capture.info(
                        "Capture session started: device=\(deviceName, privacy: .private) \(dims.width)x\(dims.height) @ \(finalTargetFPS, format: .fixed(precision: 2)) fps pixelFormat=\(pixFmt, privacy: .public)"
                    )
                } else {
                    PrismLog.capture.error(
                        "Capture session did not enter running state: device=\(deviceName, privacy: .private)"
                    )
                }
                Task { @MainActor [weak self] in
                    guard let self,
                          self.sessionGeneration == activeGen,
                          self.selectedVideoDeviceID == videoDeviceID else {
                        return
                    }
                    self.isRunning = running
                    if running {
                        // Frame counters restarted with the new source, so measure drops from here.
                        self.bandwidthMonitor.resetWindow()
                        self.syncReplayBufferState()
                    }
                }
            } catch {
                if inConfiguration {
                    session.commitConfiguration()
                    videoDelegate.attachForNewSource(to: videoOutput, queue: videoQueue)
                }
                let msg = error.localizedDescription
                let deviceName = videoDevice.localizedName
                PrismLog.capture.error(
                    "Capture session setup failed: device=\(deviceName, privacy: .private) error=\(msg, privacy: .private)"
                )
                Task { @MainActor [weak self] in
                    guard let self, self.sessionGeneration == activeGen else { return }
                    self.postNotice("Capture setup failed: \(msg)", source: .capture, severity: .error)
                    self.isRunning = false
                    // No frame will arrive to answer these; don't let a later source do it.
                    self.videoDelegate.cancelPendingScreenshots()
                }
            }
        }
    }

    func reconfigureAudio(deviceID: String?) {
        let audioDevice = deviceID.flatMap { rawAudioDevices[$0] }
        let audioSession = self.audioSession
        let audioOutput = self.audioOutput
        let audioEngine = self.audioEngine
        let audioQueue = self.audioQueue

        audioEngine.isMuted = isMuted
        audioEngine.volume = volume
        audioEngine.resetStream()

        sessionQueue.async {
            // Only touches the dedicated audioSession — live video capture is never interrupted.
            Self.configureAudioSession(
                audioSession,
                device: audioDevice,
                audioOutput: audioOutput,
                audioEngine: audioEngine,
                audioQueue: audioQueue
            )
        }
    }

    private nonisolated static func configureAudioSession(
        _ audioSession: AVCaptureSession,
        device audioDevice: AVCaptureDevice?,
        audioOutput: AVCaptureAudioDataOutput,
        audioEngine: AudioEngine,
        audioQueue: DispatchQueue
    ) {
        audioSession.beginConfiguration()
        for input in audioSession.inputs {
            audioSession.removeInput(input)
        }

        var audioInput: AVCaptureDeviceInput?
        if let audioDevice {
            do {
                audioInput = try AVCaptureDeviceInput(device: audioDevice)
            } catch {
                let deviceName = audioDevice.localizedName
                PrismLog.capture.warning(
                    "Could not open audio input device \(deviceName, privacy: .private): \(error.localizedDescription, privacy: .private)"
                )
            }
        }

        if let audioDevice,
           let aInput = audioInput,
           audioSession.canAddInput(aInput) {
            audioSession.addInput(aInput)
            audioOutput.setSampleBufferDelegate(audioEngine, queue: audioQueue)
            if !audioSession.outputs.contains(audioOutput), audioSession.canAddOutput(audioOutput) {
                audioSession.addOutput(audioOutput)
            }
            audioSession.commitConfiguration()
            if let deviceID = AudioEngine.deviceID(forInputUID: audioDevice.uniqueID) {
                AudioEngine.requestSmallBuffers(on: deviceID, preferred: AudioEngine.preferredCaptureFrames)
            }
            audioEngine.beginAcceptingInput()
            if !audioSession.isRunning {
                audioSession.startRunning()
            }
        } else {
            if audioSession.outputs.contains(audioOutput) {
                audioSession.removeOutput(audioOutput)
            }
            audioSession.commitConfiguration()
            if audioSession.isRunning {
                audioSession.stopRunning()
            }
            audioEngine.stop()
        }
    }

    nonisolated static func applyVideoFormatLock(
        to videoDevice: AVCaptureDevice,
        formatIndex: Int?
    ) throws -> Double {
        var chosenFormat: AVCaptureDevice.Format?
        var targetDuration: CMTime?
        var targetFPS: Double = 0

        if let formatIndex, formatIndex >= 0, formatIndex < videoDevice.formats.count {
            let fmt = videoDevice.formats[formatIndex]
            chosenFormat = fmt
            if let bestRange = fmt.videoSupportedFrameRateRanges.max(by: { $0.maxFrameRate < $1.maxFrameRate }) {
                targetDuration = bestRange.minFrameDuration
                targetFPS = bestRange.maxFrameRate
            }
        } else if let bestRange = videoDevice.activeFormat.videoSupportedFrameRateRanges.max(by: { $0.maxFrameRate < $1.maxFrameRate }) {
            targetDuration = bestRange.minFrameDuration
            targetFPS = bestRange.maxFrameRate
        }

        try videoDevice.lockForConfiguration()
        defer { videoDevice.unlockForConfiguration() }

        if let chosenFormat, videoDevice.activeFormat != chosenFormat {
            videoDevice.activeFormat = chosenFormat
        }
        if let targetDuration,
           targetDuration.isValid,
           targetDuration.isNumeric,
           CMTimeGetSeconds(targetDuration) > 0 {
            let supportedRanges = videoDevice.activeFormat.videoSupportedFrameRateRanges
            let isSupported = supportedRanges.contains { range in
                CMTimeCompare(targetDuration, range.minFrameDuration) >= 0
                    && CMTimeCompare(targetDuration, range.maxFrameDuration) <= 0
            }
            if isSupported {
                videoDevice.activeVideoMinFrameDuration = targetDuration
                videoDevice.activeVideoMaxFrameDuration = targetDuration
            }
        }

        if targetFPS > 0 {
            return targetFPS
        }
        let activeMin = videoDevice.activeVideoMinFrameDuration
        if activeMin.isValid, activeMin.isNumeric {
            let seconds = CMTimeGetSeconds(activeMin)
            if seconds > 0 {
                return 1.0 / seconds
            }
        }
        return 60.0
    }
}

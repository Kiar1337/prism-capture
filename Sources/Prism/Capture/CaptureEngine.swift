import AppKit
@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Observation
import os

/// Manages hardware capture device discovery, AVCaptureSession configuration,
/// low-latency audio routing, snapshots, and recording lifecycle.
@MainActor
@Observable
public final class CaptureEngine {
    public enum PermissionState: Sendable, Equatable {
        case unknown
        case authorized
        case denied
    }

    public private(set) var videoDevices: [VideoDeviceOption] = []
    public private(set) var audioDevices: [AudioDeviceOption] = []
    public private(set) var audioOutputDevices: [AudioOutputDeviceOption] = []
    public private(set) var defaultAudioOutputName: String = "System Default"
    public private(set) var selectedVideoDeviceID: String?
    public private(set) var selectedFormatID: String?
    public private(set) var selectedAudioDeviceID: String? // nil means muted / no audio
    public private(set) var selectedOutputDeviceID: String? // nil means follow Mac default output

    public internal(set) var isRunning = false
    public private(set) var permissionState: PermissionState = .unknown
    public private(set) var audioPermissionState: PermissionState = .unknown
    public private(set) var notices: [CaptureNotice] = []
    public var activeNotice: CaptureNotice? {
        notices.max { lhs, rhs in
            lhs.severity < rhs.severity
        }
    }
    public internal(set) var stats = LatencySnapshot()
    public internal(set) var audioPeakLevel: Float = 0
    public internal(set) var isRecording = false
    public internal(set) var isFinalizingRecording = false
    public internal(set) var recordingDuration: TimeInterval = 0
    /// Video frames the recorder skipped in the current recording (encoder, GPU or disk behind).
    public internal(set) var recordingDroppedFrames = 0
    public internal(set) var lastSavedMediaURL: URL?
    public internal(set) var clipboardCopyCount: UInt64 = 0
    public internal(set) var isHDRSignalDetected = false
    public internal(set) var isDisplayP3SignalDetected = false
    public var lastAutoOverscan: SIMD2<Float>?

    public var isVideoFrozen = false {
        didSet {
            if isVideoFrozen != oldValue {
                videoDelegate.setFrozen(isVideoFrozen)
            }
        }
    }

    public var autoBandwidthAdaptation = true {
        didSet {
            guard autoBandwidthAdaptation != oldValue else { return }
            bandwidthMonitor.resetAll()
            if !autoBandwidthAdaptation {
                bottleneckStatusMessage = nil
            }
        }
    }
    public var preventDisplaySleep = true {
        didSet {
            if preventDisplaySleep != oldValue {
                updateCaptureActivity(isCapturing: selectedVideoDeviceID != nil)
            }
        }
    }
    public private(set) var isFormatManuallyOverridden = false
    public internal(set) var bottleneckStatusMessage: String?

    public var isMuted = false {
        didSet { audioEngine.isMuted = isMuted }
    }

    public var volume: Float = 1.0 {
        didSet { audioEngine.volume = volume }
    }

    public var audioDelayMs: Int = 0 {
        didSet { audioEngine.audioDelayMs = audioDelayMs }
    }

    public var recordingConfig = RecordingConfig() {
        didSet {
            guard isReplayBufferActive else { return }
            let replayRelevantChanged =
                recordingConfig.codec != oldValue.codec ||
                recordingConfig.effectiveBitrateMbps != oldValue.effectiveBitrateMbps ||
                recordingConfig.includeAudio != oldValue.includeAudio ||
                recordingConfig.includeEffectsInRecordings != oldValue.includeEffectsInRecordings ||
                recordingConfig.colorSpaceMode != oldValue.colorSpaceMode
            if replayRelevantChanged {
                syncReplayBufferState(forceRestart: true)
            }
        }
    }
    public var replayBufferEnabled = false {
        didSet {
            if replayBufferEnabled != oldValue {
                isReplaySuspendedForMemoryPressure = false
                replayMemoryRecoveryTask?.cancel()
                replayMemoryRecoveryTask = nil
                syncReplayBufferState()
            }
        }
    }
    public private(set) var isReplaySuspendedForMemoryPressure = false
    /// Only polled while the Debug HUD is visible so the 10 Hz stats loop doesn't touch the
    /// audio ring-buffer lock during normal capture.
    public var collectAudioDiagnostics = false {
        didSet {
            if collectAudioDiagnostics && !oldValue {
                audioDiagnostics = audioEngine.ringBufferDiagnostics
            }
        }
    }
    public internal(set) var audioDiagnostics = AudioRingBuffer.Diagnostics(trylockMisses: 0, underruns: 0, driftDrops: 0, rewindCount: 0)
    public var replayBufferSeconds: Int = 30 {
        didSet {
            let clamped = ReplayBufferManager.supportedDurations.contains(replayBufferSeconds) ? replayBufferSeconds : 30
            if replayBufferSeconds != clamped {
                replayBufferSeconds = clamped
                return
            }
            if replayBufferSeconds != oldValue, isReplayBufferActive {
                syncReplayBufferState(forceRestart: true)
            }
        }
    }
    public internal(set) var isReplayBufferActive = false
    var replayStartedWithAudio = false
    public internal(set) var isSavingReplay = false

    public let renderer: MetalRenderer?
    let latencyTracker = LatencyTracker()
    let audioEngine = AudioEngine()
    let recordingManager = RecordingManager()
    let replayBufferManager = ReplayBufferManager()
    var recordingStartDate: Date?
    var bandwidthMonitor = BandwidthMonitor()

    let session = AVCaptureSession()
    /// Dedicated audio-only capture session so USB audio crystal drift never slaves or stalls
    /// the video `AVCaptureSession`'s `synchronizationClock` or frame pacing.
    let audioSession = AVCaptureSession()
    let sessionQueue = DispatchQueue(label: "com.prism.capture.session", qos: .userInitiated)
    private let videoQueue = DispatchQueue(
        label: "com.prism.capture.video",
        qos: .userInteractive,
        autoreleaseFrequency: .workItem
    )
    private let audioQueue = DispatchQueue(
        label: "com.prism.capture.audio",
        qos: .userInteractive,
        autoreleaseFrequency: .workItem
    )

    private let videoOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()
    let videoDelegate: VideoSampleDelegate

    private let deviceDiscovery = CaptureDeviceDiscovery()
    var rawVideoDevices: [String: AVCaptureDevice] { deviceDiscovery.rawVideoDevices }
    var rawAudioDevices: [String: AVCaptureDevice] { deviceDiscovery.rawAudioDevices }

    var notificationTasks: [Task<Void, Never>] = []
    var statsTask: Task<Void, Never>?
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var replayMemoryRecoveryTask: Task<Void, Never>?
    private var latencyActivity: NSObjectProtocol?
    private var activeActivityOptions: ProcessInfo.ActivityOptions?
    var sessionGeneration: UInt64 = 0
    var runtimeErrorRetryCount = 0
    var runtimeErrorRetryGeneration: UInt64 = 0
    var lastRuntimeErrorRestartDate: Date?
    private var userSelectedNoAudio = false
    var diskSpaceCheckTickCounter = 0
    var isDiskSpaceCheckInFlight = false

    public init() {
        let renderer = MetalRenderer()
        self.renderer = renderer
        self.videoDelegate = VideoSampleDelegate(
            session: session,
            renderer: renderer,
            latencyTracker: latencyTracker,
            recordingManager: recordingManager,
            replayBufferManager: replayBufferManager
        )
        self.audioEngine.recordingManager = recordingManager
        self.audioEngine.replayBufferManager = replayBufferManager
        self.audioEngine.sourceAudioSession = audioSession
        self.audioEngine.targetVideoSession = session
        self.audioEngine.onOutputConfigurationChanged = { [weak self] in
            Task { @MainActor [weak self] in
                self?.refreshOutputDevices()
            }
        }
        self.recordingManager.onRecordingError = { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isRecording = false
                self.recordingStartDate = nil
                self.recordingDuration = 0
                self.postNotice("Recording failed: \(error.localizedDescription)", source: .recording, severity: .error)
            }
        }
        refreshOutputDevices()
        startStatsLoop()
        observeDeviceNotifications()
        observeMemoryPressure()
    }

    isolated deinit {
        for task in notificationTasks {
            task.cancel()
        }
        statsTask?.cancel()
        replayMemoryRecoveryTask?.cancel()
        memoryPressureSource?.cancel()
        if let latencyActivity {
            ProcessInfo.processInfo.endActivity(latencyActivity)
        }
    }

    private func observeMemoryPressure() {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.normal, .warning, .critical],
            queue: .main
        )
        source.setEventHandler { [weak self, weak source] in
            let event = source?.data ?? []
            MainActor.assumeIsolated {
                self?.handleMemoryPressureEvent(event)
            }
        }
        source.resume()
        memoryPressureSource = source
    }

    /// Handles macOS memory pressure transitions for Instant Replay:
    /// - `.critical`: suspends Instant Replay for the current session without modifying the saved
    ///   `replayBufferEnabled` preference, freeing in-memory PCM/segment buffers immediately.
    /// - `.warning`: cancels any pending auto-resume stability timer.
    /// - `.normal`: waits `recoveryDelay` (default 15 s) to confirm pressure has stabilized, then
    ///   automatically resumes Instant Replay if still enabled.
    public func handleMemoryPressureEvent(
        _ event: DispatchSource.MemoryPressureEvent,
        recoveryDelay: Duration = .seconds(15)
    ) {
        if event.contains(.critical) {
            replayMemoryRecoveryTask?.cancel()
            replayMemoryRecoveryTask = nil
            guard replayBufferEnabled, !isReplaySuspendedForMemoryPressure else { return }
            isReplaySuspendedForMemoryPressure = true
            PrismLog.capture.warning("Instant Replay paused due to critical memory pressure")
            syncReplayBufferState()
            postNotice(
                "Instant Replay paused due to critical system memory pressure. It will resume automatically once memory recovers.",
                source: .replay,
                severity: .warning
            )
        } else if event.contains(.warning) {
            replayMemoryRecoveryTask?.cancel()
            replayMemoryRecoveryTask = nil
        } else if event.contains(.normal) {
            guard isReplaySuspendedForMemoryPressure, replayBufferEnabled, replayMemoryRecoveryTask == nil else {
                return
            }
            replayMemoryRecoveryTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: recoveryDelay)
                guard !Task.isCancelled, let self else { return }
                self.replayMemoryRecoveryTask = nil
                guard self.isReplaySuspendedForMemoryPressure, self.replayBufferEnabled else { return }
                self.isReplaySuspendedForMemoryPressure = false
                PrismLog.capture.info("Instant Replay resumed after memory pressure returned to normal")
                self.syncReplayBufferState()
                self.postNotice(
                    "Instant Replay resumed after system memory returned to normal.",
                    source: .replay,
                    severity: .info
                )
            }
        }
    }

    // MARK: - Lifecycle & Device Discovery

    public func start() async {
        await refreshPermissions(requestIfNotDetermined: true)
    }

    public func refreshPermissions(requestIfNotDetermined: Bool = false) async {
        let videoStatus = AVCaptureDevice.authorizationStatus(for: .video)
        if videoStatus == .notDetermined && requestIfNotDetermined {
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            permissionState = granted ? .authorized : .denied
        } else {
            permissionState = Self.mapAuthorizationStatus(videoStatus)
        }

        let audioStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        if permissionState == .authorized && audioStatus == .notDetermined && requestIfNotDetermined {
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            audioPermissionState = granted ? .authorized : .denied
        } else {
            audioPermissionState = Self.mapAuthorizationStatus(audioStatus)
        }

        guard permissionState == .authorized else {
            if permissionState == .denied {
                postNotice("Camera permission is required to read USB-C capture card video feeds.", source: .capture, severity: .error)
            }
            return
        }

        clearNotices(for: .capture)
        refreshDevices(autoSelectIfNeeded: false)
        // Wait for the initial off-main-thread IOKit link inspection so first-launch format
        // selection already knows each capture card's USB link budget without blocking the UI.
        await deviceDiscovery.awaitPendingUSBInspection()
    }

    private static func mapAuthorizationStatus(_ status: AVAuthorizationStatus) -> PermissionState {
        switch status {
        case .authorized: .authorized
        case .denied, .restricted: .denied
        case .notDetermined: .unknown
        @unknown default: .denied
        }
    }

    public func refreshDevices(autoSelectIfNeeded: Bool = false) {
        let discovered = deviceDiscovery.discover(
            extractFormats: Self.extractFormats(from:),
            onUSBLinksUpdated: { [weak self] links in
                guard let self else { return }
                self.videoDevices = CaptureDeviceDiscovery.applyingUSBLinks(links, to: self.videoDevices)
            }
        )
        let mappedVideo = discovered.videoDevices
        let mappedAudio = discovered.audioDevices
        self.videoDevices = mappedVideo
        self.audioDevices = mappedAudio

        // If the currently selected video device was unplugged, clear or switch
        if let currentID = selectedVideoDeviceID, rawVideoDevices[currentID] == nil {
            selectedVideoDeviceID = nil
            selectedFormatID = nil
            stopSession()
        }

        if let currentAudioID = selectedAudioDeviceID, rawAudioDevices[currentAudioID] == nil {
            selectedAudioDeviceID = nil
            reconfigureAudio(deviceID: nil)
            if isReplayBufferActive && replayStartedWithAudio {
                syncReplayBufferState(forceRestart: true)
            }
        } else if let currentVideoID = selectedVideoDeviceID,
                  selectedAudioDeviceID == nil,
                  !userSelectedNoAudio,
                  let videoInfo = mappedVideo.first(where: { $0.id == currentVideoID }),
                  let delayedAudio = Self.matchAudioDevice(for: videoInfo, in: mappedAudio) {
            selectedAudioDeviceID = delayedAudio.id
            reconfigureAudio(deviceID: delayedAudio.id)
            if isReplayBufferActive && !replayStartedWithAudio {
                syncReplayBufferState(forceRestart: true)
            }
        }

        if autoSelectIfNeeded && selectedVideoDeviceID == nil {
            if let preferred = mappedVideo.first(where: { $0.isExternal }) ?? mappedVideo.first {
                selectVideoDevice(id: preferred.id)
            }
        }

        refreshOutputDevices()
    }

    public func refreshOutputDevices() {
        let outputs = AudioEngine.availableOutputDevices()
        let defaultName = AudioEngine.defaultOutputDeviceName()
        if outputs != audioOutputDevices {
            audioOutputDevices = outputs
        }
        if defaultName != defaultAudioOutputName {
            defaultAudioOutputName = defaultName
        }
        if let selectedOutputDeviceID, !outputs.contains(where: { $0.id == selectedOutputDeviceID }) {
            self.selectedOutputDeviceID = nil
            audioEngine.setOutputDeviceUID(nil)
        }
    }

    // MARK: - Device, Format & Audio Selection

    public func selectVideoDevice(
        id: String?,
        formatID: String? = nil,
        overrideAudio: Bool = false,
        audioDeviceID: String? = nil
    ) {
        guard let id, let deviceInfo = videoDevices.first(where: { $0.id == id }) else {
            selectedVideoDeviceID = nil
            selectedFormatID = nil
            isFormatManuallyOverridden = false
            bottleneckStatusMessage = nil
            stopSession()
            return
        }

        if isRecording {
            stopRecording()
        }
        if isReplayBufferActive || replayBufferManager.isArmed {
            isReplayBufferActive = false
            replayBufferManager.stop()
        }
        isVideoFrozen = false
        selectedVideoDeviceID = id
        bandwidthMonitor.resetAll()

        let chosenFormat: VideoFormatOption?
        if let formatID, let manualFormat = deviceInfo.formats.first(where: { $0.id == formatID }) {
            chosenFormat = manualFormat
            isFormatManuallyOverridden = true
            bottleneckStatusMessage = nil
        } else {
            chosenFormat = Self.pickLowestLatencyFormat(
                from: deviceInfo.formats,
                usbLink: deviceInfo.usbLink,
                respectLinkBudget: autoBandwidthAdaptation
            )
            isFormatManuallyOverridden = false
            if autoBandwidthAdaptation,
               let link = deviceInfo.usbLink,
               link.isBottleneckedFor1080p60,
               let chosenFormat {
                bottleneckStatusMessage = "\(link.label) detected — selected \(chosenFormat.displayName) (~\(chosenFormat.bandwidthLabel)) to prevent drops"
            } else {
                bottleneckStatusMessage = nil
            }
        }
        selectedFormatID = chosenFormat?.id

        let resolvedAudioID: String?
        if overrideAudio {
            resolvedAudioID = audioDevices.contains(where: { $0.id == audioDeviceID }) ? audioDeviceID : nil
            userSelectedNoAudio = (audioDeviceID == nil)
        } else {
            // Auto-match associated USB-C capture audio device if none selected or switching cards
            resolvedAudioID = Self.matchAudioDevice(for: deviceInfo, in: audioDevices)?.id
            userSelectedNoAudio = false
        }
        selectedAudioDeviceID = resolvedAudioID

        configureAndStartSession(
            videoDeviceID: id,
            formatIndex: chosenFormat?.formatIndex,
            audioDeviceID: resolvedAudioID
        )
    }

    public func selectFormat(id: String) {
        selectFormatInternal(id: id, isManualOverride: true)
    }

    func selectFormatInternal(id: String, isManualOverride: Bool) {
        guard let videoID = selectedVideoDeviceID,
              let deviceInfo = videoDevices.first(where: { $0.id == videoID }),
              let format = deviceInfo.formats.first(where: { $0.id == id }) else {
            return
        }

        if isRecording && id != selectedFormatID {
            stopRecording()
        }
        // The replay encoder is sized for the old format; stop it here and let the post-start
        // sync restart it for the new format (the buffered clip can't span two resolutions).
        if id != selectedFormatID, isReplayBufferActive || replayBufferManager.isArmed {
            isReplayBufferActive = false
            replayBufferManager.stop()
        }
        isVideoFrozen = false
        isFormatManuallyOverridden = isManualOverride
        if isManualOverride {
            bottleneckStatusMessage = nil
        }
        bandwidthMonitor.resetWindow()
        selectedFormatID = id
        configureAndStartSession(
            videoDeviceID: videoID,
            formatIndex: format.formatIndex,
            audioDeviceID: selectedAudioDeviceID
        )
    }

    public func selectAudioDevice(id: String?) {
        userSelectedNoAudio = (id == nil)
        selectedAudioDeviceID = id
        reconfigureAudio(deviceID: id)
        // Replay segments get an audio track only if audio existed when the buffer started, so
        // adding or removing the audio device restarts the buffer with the right track layout.
        if isReplayBufferActive, replayStartedWithAudio != (id != nil) {
            syncReplayBufferState(forceRestart: true)
        }
    }

    public func selectOutputDevice(id: String?) {
        selectedOutputDeviceID = id
        audioEngine.setOutputDeviceUID(id)
    }

    // MARK: - Notices

    public func postNotice(
        _ message: String,
        source: CaptureNotice.Source = .system,
        severity: CaptureNotice.Severity = .error,
        isDismissible: Bool = true
    ) {
        notices.removeAll { $0.source == source }
        notices.append(CaptureNotice(source: source, severity: severity, message: message, isDismissible: isDismissible))
    }

    public func dismissNotice(id: UUID) {
        notices.removeAll { $0.id == id }
    }

    public func clearNotices(for source: CaptureNotice.Source) {
        notices.removeAll { $0.source == source }
    }

    /// Shows a problem from elsewhere in the app (for example a custom asset that failed to load).
    public func reportError(_ message: String, source: CaptureNotice.Source = .effects) {
        postNotice(message, source: source, severity: .error)
    }

    // MARK: - Session Configuration

    public func stopSession() {
        stopSession(preserveActiveReplayExport: false)
    }

    func stopSession(preserveActiveReplayExport: Bool) {
        sessionGeneration &+= 1
        if isRecording {
            stopRecording()
        }
        if !preserveActiveReplayExport && (isReplayBufferActive || replayBufferManager.isArmed) {
            isReplayBufferActive = false
            replayBufferManager.stop()
        } else if preserveActiveReplayExport {
            isReplayBufferActive = false
        }
        isVideoFrozen = false
        videoDelegate.cancelPendingScreenshots()
        latencyTracker.reset()
        renderer?.resetVSyncSkipCount()
        renderer?.resetColorDetection()
        audioEngine.stop()
        isHDRSignalDetected = false
        isDisplayP3SignalDetected = false
        bottleneckStatusMessage = nil
        isFormatManuallyOverridden = false
        bandwidthMonitor.resetAll()
        updateCaptureActivity(isCapturing: false)
        let session = self.session
        let audioSession = self.audioSession
        sessionQueue.async {
            if session.isRunning {
                session.stopRunning()
            }
            if audioSession.isRunning {
                audioSession.stopRunning()
            }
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

    private func updateCaptureActivity(isCapturing: Bool) {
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
                if session.canAddInput(vInput) {
                    session.addInput(vInput)
                }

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
                videoOutput.setSampleBufferDelegate(videoDelegate, queue: videoQueue)

                if !session.outputs.contains(videoOutput), session.canAddOutput(videoOutput) {
                    session.addOutput(videoOutput)
                }

                session.commitConfiguration()
                inConfiguration = false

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
                        self.syncReplayBufferState()
                    }
                }
            } catch {
                if inConfiguration {
                    session.commitConfiguration()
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

        if let audioDevice,
           let aInput = try? AVCaptureDeviceInput(device: audioDevice),
           audioSession.canAddInput(aInput) {
            audioSession.addInput(aInput)
            audioOutput.setSampleBufferDelegate(audioEngine, queue: audioQueue)
            if !audioSession.outputs.contains(audioOutput), audioSession.canAddOutput(audioOutput) {
                audioSession.addOutput(audioOutput)
            }
            audioSession.commitConfiguration()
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

import AppKit
@preconcurrency import AVFoundation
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

    public internal(set) var videoDevices: [VideoDeviceOption] = []
    public internal(set) var audioDevices: [AudioDeviceOption] = []
    public internal(set) var audioOutputDevices: [AudioOutputDeviceOption] = []
    public internal(set) var defaultAudioOutputName: String = "System Default"
    public internal(set) var selectedVideoDeviceID: String?
    public internal(set) var selectedFormatID: String?
    public internal(set) var selectedAudioDeviceID: String? // nil means muted / no audio
    public private(set) var selectedOutputDeviceID: String? // nil means currently using Mac default output
    /// User's chosen output device UID, preserved across unplug/replug even while fallen back to System Default.
    public private(set) var preferredOutputDeviceID: String?

    public internal(set) var isRunning = false
    public internal(set) var permissionState: PermissionState = .unknown
    public internal(set) var audioPermissionState: PermissionState = .unknown
    public private(set) var notices: [CaptureNotice] = []
    /// Why there is no picture. Stays after its notice has left, until capture starts again.
    public private(set) var captureFailureMessage: String?
    public var activeNotice: CaptureNotice? {
        notices.max { lhs, rhs in
            lhs.severity < rhs.severity
        }
    }
    public internal(set) var stats = LatencySnapshot()
    public internal(set) var audioPeakLevel: Float = 0
    public internal(set) var isRecording = false {
        didSet {
            if isRecording != oldValue { renderer?.noteForDelayLog(.recording(started: isRecording)) }
        }
    }
    var recordingStartedInHDR = false
    var isSplittingRecordingForHDR = false
    var cancelPendingHDRSplitRestart = false
    var didReportRecordingError = false
    public internal(set) var isFinalizingRecording = false
    public internal(set) var recordingDuration: TimeInterval = 0 {
        didSet {
            let minutes = Int(max(0, recordingDuration)) / 60
            if minutes != recordingMinutes { recordingMinutes = minutes }
        }
    }
    /// Whole minutes, for views that must not change more often than that.
    public private(set) var recordingMinutes = 0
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
    public internal(set) var isFormatManuallyOverridden = false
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

    public var adaptiveAudioLatencyEnabled = false {
        didSet {
            audioEngine.adaptiveAudioLatencyEnabled = adaptiveAudioLatencyEnabled
            audioDiagnostics = audioEngine.ringBufferDiagnostics
        }
    }
    public internal(set) var audioSampleRate: Double = 48_000
    public internal(set) var soundLatency = SoundLatency()

    public var recordingConfig = RecordingConfig() {
        didSet {
            if !oldValue.colorSpaceMode.isHDR && recordingConfig.colorSpaceMode.isHDR {
                handleHDRTransitionDuringRecording(isManualOverride: true)
            }
            guard isReplayBufferActive else { return }
            let structuralChange =
                recordingConfig.codec != oldValue.codec ||
                recordingConfig.bitrate != oldValue.bitrate ||
                recordingConfig.includeAudio != oldValue.includeAudio ||
                recordingConfig.includeEffectsInRecordings != oldValue.includeEffectsInRecordings ||
                recordingConfig.colorSpaceMode != oldValue.colorSpaceMode
            let bitrateOnlyChange = !structuralChange
                && recordingConfig.effectiveBitrateMbps != oldValue.effectiveBitrateMbps
            if structuralChange {
                replayBitrateRestartTask?.cancel()
                replayBitrateRestartTask = nil
                syncReplayBufferState(forceRestart: true)
            } else if bitrateOnlyChange {
                scheduleDebouncedReplayRestart()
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
    /// Only polled while the HUD is visible so the 10 Hz stats loop doesn't touch
    /// audio ring-buffer diagnostics during normal capture.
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
            }
            if replayBufferSeconds != oldValue, isReplayBufferActive {
                syncReplayBufferState(forceRestart: true)
            }
        }
    }
    /// Captures the disconnected source's state so a brief cable bump (<= 10 s awake time)
    /// can resume capture without losing manual-format or audio-routing choices (V2/V3).
    struct PendingDeviceReconnect: Equatable {
        let deviceID: String
        let deviceName: String
        let formatID: String?
        let wasFormatManuallyOverridden: Bool
        var bottleneckMessage: String?
        var fallbackAttempts = 0
        let audioDeviceID: String?
        let userSelectedNoAudio: Bool
        let noticeID: UUID
        let disconnectedAt: SuspendingClock.Instant
    }

    static let autoReconnectWindow: Duration = .seconds(10)

    /// Also set to `true` again when Instant Replay restarts.
    public internal(set) var isReplayBufferActive = false {
        didSet {
            if isReplayBufferActive || oldValue { renderer?.noteForDelayLog(.instantReplay(started: isReplayBufferActive)) }
        }
    }
    var replayStartedWithAudio = false
    public internal(set) var isSavingReplay = false
    var pendingReplayRestartAfterSave = false
    var pendingReplayStopAfterSave = false
    var replayBitrateRestartTask: Task<Void, Never>?
    let screenshotWriteGroup = DispatchGroup()
    let inFlightScreenshotWrites = OSAllocatedUnfairLock(initialState: 0)
    /// Injectable sleep-pausing clock (`SuspendingClock`) so sleep time does not count toward
    /// the 10-second auto-reconnect window and unit tests can control elapsed time deterministically.
    var suspendingNow: () -> SuspendingClock.Instant = { SuspendingClock.now }
    /// Injectable TCC authorization status providers so permission-refresh tests run deterministically on CI.
    var videoAuthorizationStatusProvider: () -> AVAuthorizationStatus = {
        AVCaptureDevice.authorizationStatus(for: .video)
    }
    var audioAuthorizationStatusProvider: () -> AVAuthorizationStatus = {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }
    var pendingDeviceReconnect: PendingDeviceReconnect?
    /// The current capture resumed by itself after its card was briefly unplugged.
    public internal(set) var didResumeAfterReconnect = false
    var reconnectExpiryTask: Task<Void, Never>?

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
    let videoQueue = DispatchQueue(
        label: "com.prism.capture.video",
        qos: .userInteractive,
        autoreleaseFrequency: .workItem
    )
    let audioQueue = DispatchQueue(
        label: "com.prism.capture.audio",
        qos: .userInteractive,
        autoreleaseFrequency: .workItem
    )

    let videoOutput = AVCaptureVideoDataOutput()
    let audioOutput = AVCaptureAudioDataOutput()
    let videoDelegate: VideoSampleDelegate

    private let deviceDiscovery = CaptureDeviceDiscovery()
    var rawVideoDevices: [String: AVCaptureDevice] { deviceDiscovery.rawVideoDevices }
    var rawAudioDevices: [String: AVCaptureDevice] { deviceDiscovery.rawAudioDevices }

    var notificationTasks: [Task<Void, Never>] = []
    var statsTask: Task<Void, Never>?
    #if PRISM_DEMO
    var demoFrameTask: Task<Void, Never>?
    var demoVideoPlayer: DemoVideoPlayer?
    var lastDemoPixelBuffer: CVPixelBuffer?
    public internal(set) var demoVideoFadeOpacity: Double = 1.0
    #endif
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var replayMemoryRecoveryTask: Task<Void, Never>?
    var latencyActivity: NSObjectProtocol?
    var activeActivityOptions: ProcessInfo.ActivityOptions?
    var sessionGeneration: UInt64 = 0
    var runtimeErrorRetryCount = 0
    var runtimeErrorRetryGeneration: UInt64 = 0
    var lastRuntimeErrorRestartDate: Date?
    var userSelectedNoAudio = false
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
                self.didReportRecordingError = true
                self.isRecording = false
                self.recordingStartedInHDR = false
                self.recordingStartDate = nil
                self.recordingDuration = 0
                if let partialURL = RecordingManager.partialFileURL(from: error) {
                    self.postNotice(
                        "Recording failed: \(error.localizedDescription) A playable partial file was saved.",
                        source: .recording,
                        severity: .error,
                        revealURL: partialURL
                    )
                } else {
                    self.postNotice("Recording failed: \(error.localizedDescription)", source: .recording, severity: .error)
                }
            }
        }
        self.replayBufferManager.onReplayError = { [weak self] message in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isReplayBufferActive = false
                self.postNotice(message, source: .replay, severity: .warning)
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
        replayBitrateRestartTask?.cancel()
        reconnectExpiryTask?.cancel()
        memoryPressureSource?.cancel()
        if let latencyActivity {
            ProcessInfo.processInfo.endActivity(latencyActivity)
        }
    }

    public func setLatencyLoopbackProbe(_ probe: LatencyLoopbackProbe?) {
        videoDelegate.setLatencyLoopbackProbe(probe)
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
        let wasAuthorized = (permissionState == .authorized)
        let videoStatus = videoAuthorizationStatusProvider()
        if videoStatus == .notDetermined && requestIfNotDetermined {
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            permissionState = granted ? .authorized : .denied
        } else {
            permissionState = Self.mapAuthorizationStatus(videoStatus)
        }

        let audioStatus = audioAuthorizationStatusProvider()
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

        // Only clear capture notices when camera access has just been granted; repeated
        // refreshPermissions() calls on app activation or Settings open must not cancel an active
        // 10-second reconnect window or wipe unrelated capture notices (X1).
        if !wasAuthorized {
            clearNotices(for: .capture)
        }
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
        applyDiscoveredDevices(
            video: discovered.videoDevices,
            audio: discovered.audioDevices,
            presentVideoIDs: Set(rawVideoDevices.keys),
            presentAudioIDs: Set(rawAudioDevices.keys),
            autoSelectIfNeeded: autoSelectIfNeeded
        )

        refreshOutputDevices()
    }

    /// Reconciles newly discovered device lists with the active session, bounded 10-second
    /// auto-reconnect state (V2/V3), and delayed audio enumeration. Separated from IOKit/AVFoundation
    /// discovery so unit tests can exercise unplug/reconnect flows deterministically.
    func applyDiscoveredDevices(
        video mappedVideo: [VideoDeviceOption],
        audio mappedAudio: [AudioDeviceOption],
        presentVideoIDs: Set<String>,
        presentAudioIDs: Set<String>,
        autoSelectIfNeeded: Bool
    ) {
        let previousVideoDevices = self.videoDevices
        self.videoDevices = mappedVideo
        self.audioDevices = mappedAudio

        // If the currently selected video device was unplugged, explain why capture stopped and
        // allow automatic resume only if the same non-Continuity device returns within 10 s awake time.
        if let currentID = selectedVideoDeviceID, !presentVideoIDs.contains(currentID) {
            let previousDevice = previousVideoDevices.first(where: { $0.id == currentID })
            let deviceName = previousDevice?.localizedName ?? "Video source"
            let savedFormatID = selectedFormatID
            let savedManualOverride = isFormatManuallyOverridden
            let savedBottleneckMessage = bottleneckStatusMessage
            let savedFallbackAttempts = bandwidthMonitor.autoFallbackAttempts
            let savedAudioID = selectedAudioDeviceID
            let savedNoAudio = userSelectedNoAudio

            selectedVideoDeviceID = nil
            selectedFormatID = nil
            stopSession()

            if previousDevice?.connectionKind == .continuityCamera {
                // Never auto-resume a wireless Continuity Camera (iPhone can drop off and return on its own).
                cancelPendingDeviceReconnect()
                postNotice("\"\(deviceName)\" was disconnected.", source: .capture, severity: .warning)
            } else {
                let noticeID = UUID()
                postNotice(
                    "\"\(deviceName)\" was disconnected. Reconnect it within 10 seconds to resume capture.",
                    source: .capture,
                    severity: .warning,
                    id: noticeID
                )
                armPendingDeviceReconnect(PendingDeviceReconnect(
                    deviceID: currentID,
                    deviceName: deviceName,
                    formatID: savedFormatID,
                    wasFormatManuallyOverridden: savedManualOverride,
                    bottleneckMessage: savedBottleneckMessage,
                    fallbackAttempts: savedFallbackAttempts,
                    audioDeviceID: savedAudioID,
                    userSelectedNoAudio: savedNoAudio,
                    noticeID: noticeID,
                    disconnectedAt: suspendingNow()
                ))
            }
        } else if selectedVideoDeviceID == nil, let pending = pendingDeviceReconnect {
            let elapsed = pending.disconnectedAt.duration(to: suspendingNow())
            if elapsed > Self.autoReconnectWindow {
                expirePendingDeviceReconnect()
            } else if mappedVideo.contains(where: { $0.id == pending.deviceID }) {
                cancelPendingDeviceReconnect()
                clearNotices(for: .capture)
                // Restore exact format override flag and audio routing choice (V3).
                let overrideAudio: Bool
                let targetAudioID: String?
                if pending.userSelectedNoAudio {
                    overrideAudio = true
                    targetAudioID = nil
                } else if let prevAudioID = pending.audioDeviceID,
                          mappedAudio.contains(where: { $0.id == prevAudioID }) {
                    overrideAudio = true
                    targetAudioID = prevAudioID
                } else {
                    overrideAudio = false
                    targetAudioID = nil
                }
                selectVideoDeviceInternal(
                    id: pending.deviceID,
                    formatID: pending.formatID,
                    markFormatAsManual: pending.wasFormatManuallyOverridden,
                    overrideAudio: overrideAudio,
                    audioDeviceID: targetAudioID,
                    isReconnect: true
                )
                if selectedFormatID == pending.formatID, !isFormatManuallyOverridden, autoBandwidthAdaptation {
                    // Still on the format the compensator chose: keep saying so, and keep its limit.
                    bottleneckStatusMessage = pending.bottleneckMessage
                    bandwidthMonitor.restoreFallbackAttempts(pending.fallbackAttempts)
                }
            }
        }

        if let currentAudioID = selectedAudioDeviceID, !presentAudioIDs.contains(currentAudioID) {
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
            if let preferred = VideoDeviceOption.preferredDefault(from: mappedVideo) {
                selectVideoDevice(id: preferred.id)
            }
        }
    }

    private func armPendingDeviceReconnect(_ pending: PendingDeviceReconnect) {
        reconnectExpiryTask?.cancel()
        pendingDeviceReconnect = pending
        let expectedNoticeID = pending.noticeID
        reconnectExpiryTask = Task { @MainActor [weak self] in
            try? await SuspendingClock().sleep(for: Self.autoReconnectWindow)
            guard !Task.isCancelled,
                  let self,
                  self.pendingDeviceReconnect?.noticeID == expectedNoticeID else {
                return
            }
            self.expirePendingDeviceReconnect()
        }
    }

    /// Cancels any pending auto-reconnect window (for example when the user dismisses the
    /// disconnect notice, starts a Home preview, or selects another source).
    public func cancelPendingDeviceReconnect(updateNotice: Bool = false) {
        reconnectExpiryTask?.cancel()
        reconnectExpiryTask = nil
        guard let pending = pendingDeviceReconnect else { return }
        pendingDeviceReconnect = nil
        if updateNotice, notices.contains(where: { $0.id == pending.noticeID }) {
            postNotice(
                "\"\(pending.deviceName)\" was disconnected.",
                source: .capture,
                severity: .warning,
                id: pending.noticeID
            )
        }
    }

    func expirePendingDeviceReconnect() {
        cancelPendingDeviceReconnect(updateNotice: true)
    }

    public func refreshOutputDevices() {
        let outputs = AudioEngine.availableOutputDevices()
        let defaultName = AudioEngine.defaultOutputDeviceName()
        applyAvailableOutputDevices(outputs, defaultName: defaultName)
    }

    func applyAvailableOutputDevices(_ outputs: [AudioOutputDeviceOption], defaultName: String) {
        #if PRISM_DEMO
        if DemoModeConfig.active != nil {
            return
        }
        #endif
        if outputs != audioOutputDevices {
            audioOutputDevices = outputs
        }
        if defaultName != defaultAudioOutputName {
            defaultAudioOutputName = defaultName
        }
        if let preferred = preferredOutputDeviceID {
            if outputs.contains(where: { $0.id == preferred }) {
                if selectedOutputDeviceID != preferred {
                    selectedOutputDeviceID = preferred
                    audioEngine.setOutputDeviceUID(preferred)
                }
            } else if selectedOutputDeviceID != nil {
                // Keep preferredOutputDeviceID so the device is automatically restored when reconnected.
                selectedOutputDeviceID = nil
                audioEngine.setOutputDeviceUID(nil)
            }
        } else if selectedOutputDeviceID != nil {
            selectedOutputDeviceID = nil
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
        selectVideoDeviceInternal(
            id: id,
            formatID: formatID,
            markFormatAsManual: nil,
            overrideAudio: overrideAudio,
            audioDeviceID: audioDeviceID
        )
    }

    private func selectVideoDeviceInternal(
        id: String?,
        formatID: String?,
        markFormatAsManual: Bool?,
        overrideAudio: Bool,
        audioDeviceID: String?,
        isReconnect: Bool = false
    ) {
        cancelPendingDeviceReconnect()

        guard let id, let deviceInfo = videoDevices.first(where: { $0.id == id }) else {
            selectedVideoDeviceID = nil
            selectedFormatID = nil
            isFormatManuallyOverridden = false
            bottleneckStatusMessage = nil
            stopSession()
            return
        }

        // Clicking the already-running source with no format/audio override must not interrupt capture,
        // active recording, Instant Replay, or a manual format selection.
        if id == selectedVideoDeviceID, isRunning, formatID == nil, !overrideAudio {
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
        isVideoFrozen = false
        didResumeAfterReconnect = isReconnect
        selectedVideoDeviceID = id
        bandwidthMonitor.resetAll()

        let chosenFormat: VideoFormatOption?
        if let formatID, let manualFormat = deviceInfo.formats.first(where: { $0.id == formatID }) {
            chosenFormat = manualFormat
            isFormatManuallyOverridden = markFormatAsManual ?? true
            bottleneckStatusMessage = nil
        } else {
            chosenFormat = Self.pickLowestLatencyFormat(
                from: deviceInfo.formats,
                usbLink: deviceInfo.usbLink,
                respectLinkBudget: autoBandwidthAdaptation
            )
            // A saved format that no longer exists is not a manual choice.
            isFormatManuallyOverridden = formatID == nil && (markFormatAsManual ?? false)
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
            if let audioDeviceID, !audioDevices.contains(where: { $0.id == audioDeviceID }) {
                // Saved preset audio UID often embeds the USB port location; when the card moves
                // to another port, fall back to the card's matched audio device instead of silence (X2).
                resolvedAudioID = Self.matchAudioDevice(for: deviceInfo, in: audioDevices)?.id
            } else {
                resolvedAudioID = audioDeviceID
            }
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

        // Picking the format that is already running must not restart capture: that would interrupt a
        // recording and discard the Instant Replay buffer. Only note that the user chose it.
        if id == selectedFormatID, isRunning {
            isFormatManuallyOverridden = isManualOverride
            if isManualOverride {
                bottleneckStatusMessage = nil
            }
            return
        }

        if id != selectedFormatID {
            if isSplittingRecordingForHDR {
                cancelPendingHDRSplitRestart = true
            }
            if isRecording {
                stopRecording()
            }
        }
        // The replay encoder is sized for the old format; stop (or defer while saving) and let the
        // post-start sync restart it for the new format (a buffered clip can't span two resolutions).
        if id != selectedFormatID, isReplayBufferActive || replayBufferManager.isArmed {
            stopOrDeferReplayBuffer()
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
        preferredOutputDeviceID = id
        if let id, !audioOutputDevices.contains(where: { $0.id == id }) {
            selectedOutputDeviceID = nil
            audioEngine.setOutputDeviceUID(nil)
        } else {
            selectedOutputDeviceID = id
            audioEngine.setOutputDeviceUID(id)
        }
    }

    // MARK: - Notices

    public func postNotice(
        _ message: String,
        source: CaptureNotice.Source = .system,
        severity: CaptureNotice.Severity = .error,
        isDismissible: Bool = true,
        revealURL: URL? = nil,
        id: UUID = UUID()
    ) {
        if source == .capture, severity == .error {
            captureFailureMessage = message
        }
        if severity == .info, notices.contains(where: { $0.source == source && $0.severity > .info }) {
            // Preserve unread warnings/errors from the same subsystem instead of letting an info notice erase them.
            notices.removeAll { $0.source == source && $0.severity == .info }
            notices.append(CaptureNotice(id: id, source: source, severity: severity, message: message, isDismissible: isDismissible, revealURL: revealURL))
            return
        }
        notices.removeAll { $0.source == source && $0.severity <= severity }
        notices.append(CaptureNotice(id: id, source: source, severity: severity, message: message, isDismissible: isDismissible, revealURL: revealURL))
    }

    public func dismissNotice(id: UUID) {
        if pendingDeviceReconnect?.noticeID == id {
            cancelPendingDeviceReconnect()
        }
        notices.removeAll { $0.id == id }
    }

    /// Hides a notice nobody reacted to. Unlike `dismissNotice`, a card that was just unplugged is
    /// still awaited.
    public func hideIgnoredNotice(id: UUID) {
        notices.removeAll { $0.id == id }
    }

    public func clearNotices(for source: CaptureNotice.Source) {
        if source == .capture {
            cancelPendingDeviceReconnect()
            captureFailureMessage = nil
        }
        notices.removeAll { $0.source == source }
    }

    /// Shows a problem from elsewhere in the app (for example a custom asset that failed to load).
    public func reportError(_ message: String, source: CaptureNotice.Source = .effects) {
        postNotice(message, source: source, severity: .error)
    }
}

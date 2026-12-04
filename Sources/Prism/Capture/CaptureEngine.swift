import AppKit
@preconcurrency import AVFoundation
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import Observation
import os
import UniformTypeIdentifiers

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

    public private(set) var isRunning = false
    public private(set) var permissionState: PermissionState = .unknown
    public private(set) var audioPermissionState: PermissionState = .unknown
    public private(set) var notices: [CaptureNotice] = []
    public var activeNotice: CaptureNotice? {
        notices.max { lhs, rhs in
            lhs.severity < rhs.severity
        }
    }
    public private(set) var stats = LatencySnapshot()
    public private(set) var audioPeakLevel: Float = 0
    public private(set) var isRecording = false
    public private(set) var isFinalizingRecording = false
    public private(set) var recordingDuration: TimeInterval = 0
    /// Video frames the recorder skipped in the current recording (encoder, GPU or disk behind).
    public private(set) var recordingDroppedFrames = 0
    public private(set) var lastSavedMediaURL: URL?
    public private(set) var clipboardCopyCount: UInt64 = 0
    public private(set) var isHDRSignalDetected = false
    public private(set) var isDisplayP3SignalDetected = false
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
            autoFallbackAttempts = 0
            resetBottleneckMonitors()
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
    public private(set) var bottleneckStatusMessage: String?

    public var isMuted = false {
        didSet { audioEngine.isMuted = isMuted }
    }

    public var volume: Float = 1.0 {
        didSet { audioEngine.volume = volume }
    }

    public var audioDelayMs: Int = 0 {
        didSet { audioEngine.audioDelayMs = audioDelayMs }
    }

    public var recordingConfig = RecordingConfig()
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
    public private(set) var audioDiagnostics = AudioRingBuffer.Diagnostics(trylockMisses: 0, underruns: 0, driftDrops: 0, rewindCount: 0)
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
    public private(set) var isReplayBufferActive = false
    private var replayStartedWithAudio = false
    public private(set) var isSavingReplay = false

    public let renderer: MetalRenderer?
    private let latencyTracker = LatencyTracker()
    private let audioEngine = AudioEngine()
    private let recordingManager = RecordingManager()
    private let replayBufferManager = ReplayBufferManager()
    private var recordingStartDate: Date?
    private var sessionStartDate: Date?
    private var lowFPSConsecutiveTicks = 0
    private var dropWindowStartDate: Date?
    private var dropWindowStartDrops = 0
    private var dropWindowStartFrames = 0
    private var autoFallbackAttempts = 0

    private let session = AVCaptureSession()
    /// Dedicated audio-only capture session so USB audio crystal drift never slaves or stalls
    /// the video `AVCaptureSession`'s `synchronizationClock` or frame pacing.
    private let audioSession = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.prism.capture.session", qos: .userInitiated)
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
    private let videoDelegate: VideoSampleDelegate

    private var rawVideoDevices: [String: AVCaptureDevice] = [:]
    private var rawAudioDevices: [String: AVCaptureDevice] = [:]
    /// Cached IOKit USB link info keyed by `AVCaptureDevice.uniqueID` (which encodes locationID + VID/PID).
    private var usbLinkCache: [String: USBLinkInfo] = [:]
    private var usbInspectionTask: Task<Void, Never>?

    private var notificationTasks: [Task<Void, Never>] = []
    private var statsTask: Task<Void, Never>?
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var replayMemoryRecoveryTask: Task<Void, Never>?
    private var latencyActivity: NSObjectProtocol?
    private var activeActivityOptions: ProcessInfo.ActivityOptions?
    private var sessionGeneration: UInt64 = 0
    private var runtimeErrorRetryCount = 0
    private var runtimeErrorRetryGeneration: UInt64 = 0
    private var lastRuntimeErrorRestartDate: Date?
    private var userSelectedNoAudio = false
    private var diskSpaceCheckTickCounter = 0
    private var isDiskSpaceCheckInFlight = false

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
        await usbInspectionTask?.value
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
        let videoDiscovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.external, .builtInWideAngleCamera, .continuityCamera],
            mediaType: .video,
            position: .unspecified
        )

        let audioDiscovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        )

        var newRawVideo: [String: AVCaptureDevice] = [:]
        var uncachedExternal: [(id: String, name: String)] = []
        let mappedVideo: [VideoDeviceOption] = videoDiscovery.devices
            .sorted { lhs, rhs in
                let lhsExt = lhs.deviceType == .external
                let rhsExt = rhs.deviceType == .external
                if lhsExt != rhsExt { return lhsExt && !rhsExt }
                return lhs.localizedName.localizedCaseInsensitiveCompare(rhs.localizedName) == .orderedAscending
            }
            .map { device in
                newRawVideo[device.uniqueID] = device
                let isExt = device.deviceType == .external
                let usbLink = isExt ? usbLinkCache[device.uniqueID] : nil
                if isExt, usbLink == nil {
                    uncachedExternal.append((id: device.uniqueID, name: device.localizedName))
                }
                let connectionKind: VideoConnectionKind
                if device.deviceType == .continuityCamera {
                    connectionKind = .continuityCamera
                } else if device.localizedName.localizedCaseInsensitiveContains("virtual")
                    || device.manufacturer.localizedCaseInsensitiveContains("obs")
                    || device.manufacturer.localizedCaseInsensitiveContains("virtual") {
                    connectionKind = .virtualCamera
                } else if usbLink != nil {
                    connectionKind = .usbCapture
                } else if device.deviceType == .builtInWideAngleCamera {
                    connectionKind = .builtInCamera
                } else {
                    connectionKind = isExt ? .externalOther : .builtInCamera
                }
                return VideoDeviceOption(
                    id: device.uniqueID,
                    localizedName: device.localizedName,
                    manufacturer: device.manufacturer,
                    isExternal: isExt,
                    connectionKind: connectionKind,
                    usbLink: usbLink,
                    formats: Self.extractFormats(from: device)
                )
            }

        // Prune disconnected devices from the USB link cache.
        let connectedIDs = Set(newRawVideo.keys)
        usbLinkCache = usbLinkCache.filter { connectedIDs.contains($0.key) }

        var newRawAudio: [String: AVCaptureDevice] = [:]
        let mappedAudio: [AudioDeviceOption] = audioDiscovery.devices.map { device in
            newRawAudio[device.uniqueID] = device
            return AudioDeviceOption(
                id: device.uniqueID,
                localizedName: device.localizedName,
                manufacturer: device.manufacturer
            )
        }

        self.rawVideoDevices = newRawVideo
        self.rawAudioDevices = newRawAudio
        self.videoDevices = mappedVideo
        self.audioDevices = mappedAudio

        // Inspect newly-seen external devices via IOKit off the main thread.
        usbInspectionTask?.cancel()
        if !uncachedExternal.isEmpty {
            let pending = uncachedExternal
            usbInspectionTask = Task { @MainActor [weak self] in
                let discovered: [(id: String, link: USBLinkInfo?)] = await Task.detached(priority: .utility) {
                    pending.map { item in
                        (item.id, USBLinkInspector.inspectLinkSpeed(uniqueID: item.id, localizedName: item.name))
                    }
                }.value
                guard !Task.isCancelled, let self else { return }
                var updated = false
                for entry in discovered {
                    if let link = entry.link {
                        self.usbLinkCache[entry.id] = link
                        updated = true
                    }
                }
                guard updated else { return }
                self.videoDevices = self.videoDevices.map { option in
                    guard let link = self.usbLinkCache[option.id], option.usbLink != link else {
                        return option
                    }
                    let kind: VideoConnectionKind = (option.connectionKind == .externalOther) ? .usbCapture : option.connectionKind
                    return VideoDeviceOption(
                        id: option.id,
                        localizedName: option.localizedName,
                        manufacturer: option.manufacturer,
                        isExternal: option.isExternal,
                        connectionKind: kind,
                        usbLink: link,
                        formats: option.formats
                    )
                }
            }
        } else {
            usbInspectionTask = nil
        }

        // If the currently selected video device was unplugged, clear or switch
        if let currentID = selectedVideoDeviceID, newRawVideo[currentID] == nil {
            selectedVideoDeviceID = nil
            selectedFormatID = nil
            stopSession()
        }

        if let currentAudioID = selectedAudioDeviceID, newRawAudio[currentAudioID] == nil {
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
        autoFallbackAttempts = 0
        resetBottleneckMonitors()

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

    private func selectFormatInternal(id: String, isManualOverride: Bool) {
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
        resetBottleneckMonitors()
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
        let width = liveDims?.width ?? Int(selectedFmt?.width ?? 1920)
        let height = liveDims?.height ?? Int(selectedFmt?.height ?? 1080)
        let hasAudio = selectedAudioDeviceID != nil
        replayStartedWithAudio = hasAudio
        isReplayBufferActive = true
        replayBufferManager.start(
            width: width,
            height: height,
            hasAudio: hasAudio,
            durationSeconds: replayBufferSeconds,
            config: recordingConfig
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

    // MARK: - Session Configuration

    public func stopSession() {
        stopSession(preserveActiveReplayExport: false)
    }

    private func stopSession(preserveActiveReplayExport: Bool) {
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
        renderer?.resetColorDetection()
        audioEngine.stop()
        isHDRSignalDetected = false
        isDisplayP3SignalDetected = false
        bottleneckStatusMessage = nil
        isFormatManuallyOverridden = false
        autoFallbackAttempts = 0
        resetBottleneckMonitors()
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

    private func configureAndStartSession(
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

    private func reconfigureAudio(deviceID: String?) {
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

    private nonisolated static func applyVideoFormatLock(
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

    // MARK: - Telemetry & Automatic Latency Compensator

    private func startStatsLoop() {
        statsTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self else { break }
                if let diag = self.renderer?.rendererDiagnostics() {
                    self.latencyTracker.updateRendererDiagnostics(
                        vsyncSkips: diag.vsyncSkips,
                        pathLabel: diag.pathLabel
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
                let hdrDetected = self.renderer?.isHDRSignalDetected ?? false
                if hdrDetected != self.isHDRSignalDetected {
                    self.isHDRSignalDetected = hdrDetected
                }
                let p3Detected = self.renderer?.isDisplayP3SignalDetected ?? false
                if p3Detected != self.isDisplayP3SignalDetected {
                    self.isDisplayP3SignalDetected = p3Detected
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
        let saveDir = recordingConfig.effectiveDirectory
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

    private func resetBottleneckMonitors() {
        sessionStartDate = Date()
        lowFPSConsecutiveTicks = 0
        dropWindowStartDate = nil
        dropWindowStartDrops = 0
        dropWindowStartFrames = 0
    }

    private func evaluateBandwidthBottleneck(with s: LatencySnapshot) {
        guard isRunning,
              !isRecording,
              autoBandwidthAdaptation,
              !isFormatManuallyOverridden,
              autoFallbackAttempts < 2,
              let start = sessionStartDate,
              Date().timeIntervalSince(start) >= 2.0 else {
            return
        }

        // Check sustained FPS throttling (< 72% of target for 3.0 seconds).
        // Skip built-in, Continuity, and virtual cameras because they legitimately lower FPS
        // in low light or match their host app's render cadence rather than hitting USB bandwidth limits.
        let activeConnectionKind = selectedVideoDeviceID.flatMap { id in
            videoDevices.first(where: { $0.id == id })?.connectionKind
        }
        let allowLowFPSFallback = activeConnectionKind != .builtInCamera
            && activeConnectionKind != .continuityCamera
            && activeConnectionKind != .virtualCamera
        if allowLowFPSFallback, s.targetFPS >= 45, s.totalFrames > 60, s.fps > 0, s.fps < (s.targetFPS * 0.72) {
            lowFPSConsecutiveTicks += 1
        } else {
            lowFPSConsecutiveTicks = 0
        }

        if lowFPSConsecutiveTicks >= 30 {
            attemptBandwidthFallback(
                reason: String(format: "Low capture rate (%.1f / %.0f FPS)", s.fps, s.targetFPS)
            )
            return
        }

        // Check sustained drop surge over a 3.0-second sliding window
        let now = Date()
        if let wStart = dropWindowStartDate {
            if now.timeIntervalSince(wStart) >= 3.0 {
                let deltaDrops = s.droppedFrames - dropWindowStartDrops
                let deltaFrames = s.totalFrames - dropWindowStartFrames
                let totalInWindow = deltaDrops + deltaFrames
                let dropRatio = totalInWindow > 0 ? Double(deltaDrops) / Double(totalInWindow) : 0
                if deltaDrops >= 12 && dropRatio > 0.12 {
                    attemptBandwidthFallback(reason: "\(deltaDrops) dropped frames detected")
                    return
                }
                dropWindowStartDate = now
                dropWindowStartDrops = s.droppedFrames
                dropWindowStartFrames = s.totalFrames
            }
        } else {
            dropWindowStartDate = now
            dropWindowStartDrops = s.droppedFrames
            dropWindowStartFrames = s.totalFrames
        }
    }

    private func attemptBandwidthFallback(reason: String) {
        guard let videoID = selectedVideoDeviceID,
              let deviceInfo = videoDevices.first(where: { $0.id == videoID }),
              let current = deviceInfo.formats.first(where: { $0.id == selectedFormatID }),
              let fallback = Self.pickBottleneckFallbackFormat(from: deviceInfo.formats, current: current) else {
            return
        }

        autoFallbackAttempts += 1
        PrismLog.capture.warning(
            "Bandwidth fallback #\(self.autoFallbackAttempts): reason=\(reason, privacy: .public) -> \(fallback.displayName, privacy: .public) (\(fallback.bandwidthLabel, privacy: .public))"
        )
        bottleneckStatusMessage = "\(reason) — switched to \(fallback.displayName) (~\(fallback.bandwidthLabel))"
        selectFormatInternal(id: fallback.id, isManualOverride: false)
    }

    // MARK: - System, Sleep & Power Observers

    private func observeDeviceNotifications() {
        let connectedTask = Task { @MainActor [weak self] in
            for await note in NotificationCenter.default.notifications(named: AVCaptureDevice.wasConnectedNotification) {
                let name = (note.object as? AVCaptureDevice)?.localizedName ?? "unknown"
                PrismLog.capture.info("Capture device connected: \(name, privacy: .private)")
                self?.refreshDevices(autoSelectIfNeeded: false)
            }
        }
        let disconnectedTask = Task { @MainActor [weak self] in
            for await note in NotificationCenter.default.notifications(named: AVCaptureDevice.wasDisconnectedNotification) {
                let name = (note.object as? AVCaptureDevice)?.localizedName ?? "unknown"
                PrismLog.capture.info("Capture device disconnected: \(name, privacy: .private)")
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
        if isRecording {
            stopRecording()
        }
        if isReplayBufferActive || replayBufferManager.isArmed {
            isReplayBufferActive = false
            replayBufferManager.stop()
        }
        resetBottleneckMonitors()
        let formatIndex = deviceInfo.formats.first(where: { $0.id == selectedFormatID })?.formatIndex
        configureAndStartSession(
            videoDeviceID: videoID,
            formatIndex: formatIndex,
            audioDeviceID: selectedAudioDeviceID
        )
    }

}

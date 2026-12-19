@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import Observation
import os

enum LauncherPreviewStartResult: Sendable {
    case started(resolutionLabel: String?)
    case stopped
    case disconnected
    case unavailable(String)
    case transientFailure(String)
}

protocol LauncherPreviewSessionDriver: Sendable {
    func start(deviceID: String) -> LauncherPreviewStartResult
    func teardown()
}

private final class AVFoundationPreviewSessionDriver: LauncherPreviewSessionDriver, Sendable {
    private let sessionBox: UncheckedSendableBox<AVCaptureSession>

    init(session: AVCaptureSession) {
        self.sessionBox = UncheckedSendableBox(session)
    }

    func start(deviceID: String) -> LauncherPreviewStartResult {
        let session = sessionBox.value
        teardown()

        guard let device = AVCaptureDevice(uniqueID: deviceID), device.isConnected else {
            return .disconnected
        }

        session.beginConfiguration()
        if session.canSetSessionPreset(.high) {
            session.sessionPreset = .high
        }

        do {
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input) else {
                session.commitConfiguration()
                return .unavailable("Preview unavailable")
            }
            session.addInput(input)
            session.commitConfiguration()
            session.startRunning()

            guard session.isRunning else {
                return .stopped
            }
            let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
            let resLabel = (dims.width > 0 && dims.height > 0) ? "\(dims.width)×\(dims.height)" : nil
            return .started(resolutionLabel: resLabel)
        } catch {
            session.commitConfiguration()
            let reason = error.localizedDescription
            PrismLog.capture.debug("Launcher preview setup failed for \(device.localizedName, privacy: .private): \(reason, privacy: .private)")
            return .transientFailure(reason)
        }
    }

    func teardown() {
        let session = sessionBox.value
        if session.isRunning {
            session.stopRunning()
        }
        if !session.inputs.isEmpty {
            session.beginConfiguration()
            for input in session.inputs {
                session.removeInput(input)
            }
            session.commitConfiguration()
        }
    }
}

/// Lightweight, video-only `AVCaptureSession` controller powering the live capture-device
/// preview card on the Home launcher without touching `CaptureEngine`'s audio, recording,
/// or Metal pipelines.
///
/// Guarantees single-owner UVC handoff: callers invoke `stop { ... }` before launching a full
/// `CaptureEngine` session so the preview `AVCaptureDeviceInput` is always detached first.
@MainActor
@Observable
public final class LauncherPreviewController {
    public enum State: Equatable, Sendable {
        case idle
        case connecting
        case live
        case unavailable(String)
    }

    public private(set) var state: State = .idle
    public private(set) var activeDeviceID: String?
    public private(set) var liveResolutionLabel: String?
    /// True only after the user explicitly clicks to preview the current Home source.
    /// Always starts `false` in memory so Home never turns on a camera or capture card on its own.
    public private(set) var isPreviewRequested = false
    public private(set) var targetDeviceID: String?

    @ObservationIgnored private var isAuthorized = false
    @ObservationIgnored private var isWindowOccluded = false

    /// Video-only session bound to `AVCaptureVideoPreviewLayer`.
    @ObservationIgnored public let session: AVCaptureSession

    @ObservationIgnored private let driver: any LauncherPreviewSessionDriver
    @ObservationIgnored private let previewQueue = DispatchQueue(
        label: "com.prism.launcher.preview",
        qos: .userInitiated
    )
    @ObservationIgnored private var requestGeneration: UInt64 = 0
    @ObservationIgnored private var debounceTask: Task<Void, Never>?

    public convenience init() {
        let session = AVCaptureSession()
        self.init(session: session, driver: AVFoundationPreviewSessionDriver(session: session))
    }

    init(
        session: AVCaptureSession = AVCaptureSession(),
        driver: any LauncherPreviewSessionDriver
    ) {
        self.session = session
        self.driver = driver
    }

    /// Updates the currently selected Home source and camera authorization state.
    /// Never starts a camera/capture preview automatically; changing sources or losing authorization
    /// stops any active preview and requires a fresh click.
    public func setTargetDevice(_ deviceID: String?, authorized: Bool) {
        let deviceChanged = (targetDeviceID != deviceID)
        targetDeviceID = deviceID
        isAuthorized = authorized

        if deviceChanged || !authorized || deviceID == nil {
            if isPreviewRequested || activeDeviceID != nil || state != .idle {
                stop()
            } else {
                isPreviewRequested = false
            }
        }
    }

    /// Pauses hardware capture while the Home window is occluded and resumes only a preview
    /// the user had already requested.
    public func setWindowOccluded(_ occluded: Bool) {
        guard isWindowOccluded != occluded else { return }
        isWindowOccluded = occluded
        if occluded {
            pauseHardwarePreservingRequest()
        } else if isPreviewRequested, isAuthorized, let deviceID = targetDeviceID {
            updatePreview(deviceID: deviceID, enabled: true, debounceMs: 120)
        }
    }

    /// Starts the muted Home preview in response to an explicit user click.
    public func startUserPreview(debounceMs: Int = 220) {
        guard isAuthorized, let deviceID = targetDeviceID else { return }
        isPreviewRequested = true
        if !isWindowOccluded {
            updatePreview(deviceID: deviceID, enabled: true, debounceMs: debounceMs)
        }
    }

    /// Stops the muted Home preview in response to the user clicking the eye button.
    public func stopUserPreview() {
        stop()
    }

    /// Starts or switches the muted Home-screen preview to `deviceID` (debounced to avoid USB thrashing).
    public func updatePreview(deviceID: String?, enabled: Bool, debounceMs: Int = 140) {
        debounceTask?.cancel()
        debounceTask = nil

        guard enabled, let deviceID else {
            stop()
            return
        }

        if activeDeviceID == deviceID {
            switch state {
            case .live, .connecting:
                return
            case .idle, .unavailable:
                break
            }
        }

        requestGeneration &+= 1
        let gen = requestGeneration
        activeDeviceID = deviceID
        liveResolutionLabel = nil
        state = .connecting

        debounceTask = Task { @MainActor [weak self] in
            if debounceMs > 0 {
                try? await Task.sleep(for: .milliseconds(debounceMs))
            }
            guard let self, !Task.isCancelled, self.requestGeneration == gen else { return }
            self.startPreviewSession(deviceID: deviceID, generation: gen, allowRetry: true)
        }
    }

    private func pauseHardwarePreservingRequest() {
        debounceTask?.cancel()
        debounceTask = nil
        requestGeneration &+= 1
        let hadActiveWork = (activeDeviceID != nil || state != .idle)
        activeDeviceID = nil
        liveResolutionLabel = nil
        state = .idle
        guard hadActiveWork else { return }
        let driver = self.driver
        previewQueue.async {
            driver.teardown()
        }
    }

    /// Stops the preview session, detaches its `AVCaptureDeviceInput`, and runs `completion`
    /// on the main actor once the hardware device has been released.
    public func stop(completion: (@MainActor @Sendable () -> Void)? = nil) {
        debounceTask?.cancel()
        debounceTask = nil
        requestGeneration &+= 1
        isPreviewRequested = false
        activeDeviceID = nil
        liveResolutionLabel = nil
        state = .idle

        let driver = self.driver
        previewQueue.async {
            driver.teardown()
            if let completion {
                Task { @MainActor in
                    completion()
                }
            }
        }
    }

    private func startPreviewSession(deviceID: String, generation: UInt64, allowRetry: Bool) {
        let driver = self.driver
        let queue = self.previewQueue
        queue.async { [weak self] in
            let outcome = driver.start(deviceID: deviceID)

            Task { @MainActor [weak self] in
                guard let self else {
                    // Controller was deallocated while starting; tear down on the same serial queue.
                    queue.async { driver.teardown() }
                    return
                }
                // Do not enqueue a late teardown when superseded: both `stop()` and every newer
                // `startPreviewSession` already tear down first on `previewQueue`, so a late
                // teardown here would stop the newer session.
                guard self.requestGeneration == generation else {
                    return
                }
                switch outcome {
                case .started(let resLabel):
                    self.liveResolutionLabel = resLabel
                    self.state = .live
                case .stopped:
                    if allowRetry {
                        self.scheduleRetry(deviceID: deviceID, generation: generation)
                    } else {
                        self.state = .unavailable("No video signal")
                    }
                case .disconnected:
                    self.state = .unavailable("Device disconnected")
                case .unavailable(let message):
                    self.state = .unavailable(message)
                case .transientFailure:
                    if allowRetry {
                        self.scheduleRetry(deviceID: deviceID, generation: generation)
                    } else {
                        self.state = .unavailable("Preview unavailable")
                    }
                }
            }
        }
    }

    private func scheduleRetry(deviceID: String, generation: UInt64) {
        debounceTask?.cancel()
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(280))
            guard let self, !Task.isCancelled, self.requestGeneration == generation else { return }
            self.startPreviewSession(deviceID: deviceID, generation: generation, allowRetry: false)
        }
    }
}

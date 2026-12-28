@preconcurrency import AVFoundation
import CoreAudio
import Foundation
import os

/// Receives UAC / capture audio sample buffers and plays them with low latency through `AVAudioEngine`.
///
/// Synchronization & lock hierarchy (strictly outer -> inner to prevent deadlocks):
/// - `engineState` (`MutexBox<EngineState>`): outermost lock; guards `AVAudioEngine` lifecycle,
///   route/device state, rebuild backoff, and CoreAudio/NotificationCenter observers.
/// - `monitorState` (`OSAllocatedUnfairLock`): inner/leaf lock; guards `volume`, `isMuted`,
///   `audioDelayMs`, `peakLevel`, `outputDeviceLatency` (real-time render callback only uses
///   `withLockIfAvailable`).
/// - `fastStartState` (`OSAllocatedUnfairLock`): inner/leaf lock; guards `isAcceptingInput`,
///   `isRunning`, `activeSampleRate`, `delayDirty` for the `captureOutput` steady-state fast path.
/// - `routingState` (`OSAllocatedUnfairLock<RoutingState>`): leaf lock; guards recording/replay
///   references, weak capture sessions for clock retiming, and `onOutputConfigurationChanged`.
/// - `captureScratch` (`OSAllocatedUnfairLock<CaptureScratch>`): leaf lock; reusable scratch buffers
///   on `com.prism.capture.audio` (uncontended in normal operation).
/// Never acquire `engineState` while holding `monitorState` or `fastStartState`.
public final class AudioEngine: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, Sendable {
    struct MonitorState: Sendable {
        var volume: Float = 1.0
        var isMuted = false
        var audioDelayMs = 0
        var peakLevel: Float = 0.0
        /// What macOS reports the output device adds by itself (large for Bluetooth).
        var outputDeviceLatency: Double = 0
    }

    struct FastStartState: Sendable {
        var isAcceptingInput = false
        var isRunning = false
        var activeSampleRate: Double = 0
        var delayDirty = true
    }

    struct RoutingState: Sendable {
        var recordingManager: RecordingManager?
        var replayBufferManager: ReplayBufferManager?
        var sourceAudioSession = WeakBox<AVCaptureSession>()
        var targetVideoSession = WeakBox<AVCaptureSession>()
        var onOutputConfigurationChanged: (@Sendable () -> Void)?
    }

    struct CaptureScratch: Sendable {
        var scratchStereo: [Float] = []
        var ablStorage: [UInt8] = []
    }

    struct EngineState {
        var audioEngine: AVAudioEngine?
        var sourceNode: AVAudioSourceNode?
        var activeSampleRate: Double = 0
        var activeOutputDeviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
        var activeOutputHardwareSampleRate: Double = 0
        var desiredSampleRate: Double = 48000
        var selectedOutputDeviceUID: String?
        var isAcceptingInput = false
        var shouldBeRunning = false
        var isRebuildScheduled = false
        var isRebuildInProgress = false
        var needsPostBuildRebuild = false
        var buildingSampleRate: Double = 0
        var startupRetryCount = 0
        /// After the retries run out, no new build is attempted before this uptime (ns). Without it,
        /// every incoming audio buffer (~50-100/s) would start another doomed AVAudioEngine build.
        var rebuildBackoffUntil: UInt64 = 0
        var consecutiveFailedBuilds = 0
        var appliedDelayFrames = -1
        var configObserver: NSObjectProtocol?
        var defaultOutputListenerBlock: AudioObjectPropertyListenerBlock?
        var devicesListenerBlock: AudioObjectPropertyListenerBlock?
        var adaptiveController = AdaptiveAudioLatencyController()
        var adaptiveTimer: UncheckedSendableBox<DispatchSourceTimer>?
    }

    private static let maxFormatUnavailableRetries = 6
    private static let maxEngineStartRetries = 4
    private static let startupRetryDelayMs = 150

    /// Large enough for the 250 ms sync delay at 192 kHz.
    let ringBuffer = AudioRingBuffer(capacityFrames: 65_536)
    public var ringBufferDiagnostics: AudioRingBuffer.Diagnostics {
        ringBuffer.diagnostics
    }

    /// Shared with the real-time render thread, which only uses `withLockIfAvailable` (never blocks).
    let monitorState = OSAllocatedUnfairLock(initialState: MonitorState())
    /// Lightweight fast-path check for `captureOutput` so steady-state audio buffers (~50-100/s)
    /// avoid taking `engineState`, locking `monitorState`, or messaging `AVAudioEngine.isRunning`.
    let fastStartState = OSAllocatedUnfairLock(initialState: FastStartState())
    let engineQueue = DispatchQueue(label: "com.prism.audio.engine", qos: .userInitiated)
    let engineState = MutexBox(EngineState())
    let routingState = OSAllocatedUnfairLock(initialState: RoutingState())
    let captureScratch = OSAllocatedUnfairLock(initialState: CaptureScratch())

    public var recordingManager: RecordingManager? {
        get { routingState.withLock { $0.recordingManager } }
        set { routingState.withLock { $0.recordingManager = newValue } }
    }

    public var replayBufferManager: ReplayBufferManager? {
        get { routingState.withLock { $0.replayBufferManager } }
        set { routingState.withLock { $0.replayBufferManager = newValue } }
    }

    public var sourceAudioSession: AVCaptureSession? {
        get { routingState.withLock { $0.sourceAudioSession.value } }
        set {
            let box = WeakBox(newValue)
            routingState.withLock { $0.sourceAudioSession = box }
        }
    }

    public var targetVideoSession: AVCaptureSession? {
        get { routingState.withLock { $0.targetVideoSession.value } }
        set {
            let box = WeakBox(newValue)
            routingState.withLock { $0.targetVideoSession = box }
        }
    }

    public var onOutputConfigurationChanged: (@Sendable () -> Void)? {
        get { routingState.withLock { $0.onOutputConfigurationChanged } }
        set { routingState.withLock { $0.onOutputConfigurationChanged = newValue } }
    }

    public override init() {
        super.init()
        installSystemAudioListeners()
    }

    deinit {
        removeSystemAudioListeners()
        engineState.withLock { state in
            state.adaptiveTimer?.value.cancel()
            state.adaptiveTimer = nil
            if let observer = state.configObserver {
                NotificationCenter.default.removeObserver(observer)
                state.configObserver = nil
            }
        }
    }

    // MARK: - Monitoring Controls & Output Selection

    public var volume: Float {
        get { monitorState.withLock { $0.volume } }
        set {
            let clamped = newValue.isFinite ? max(0, min(newValue, 2.0)) : 1.0
            monitorState.withLock { $0.volume = clamped }
        }
    }

    public var isMuted: Bool {
        get { monitorState.withLock { $0.isMuted } }
        set { monitorState.withLock { $0.isMuted = newValue } }
    }

    public var audioDelayMs: Int {
        get { monitorState.withLock { $0.audioDelayMs } }
        set {
            let clamped = min(max(newValue, 0), 250)
            monitorState.withLock { $0.audioDelayMs = clamped }
            let (frames, hasActiveRate) = engineState.withLock { state -> (Int, Bool) in
                let sr = state.activeSampleRate > 0 ? state.activeSampleRate : state.desiredSampleRate
                let computed = Int((Double(clamped) / 1000.0 * sr).rounded())
                state.appliedDelayFrames = computed
                return (computed, state.activeSampleRate > 0)
            }
            ringBuffer.setDelayFrames(frames)
            if !hasActiveRate {
                fastStartState.withLock { $0.delayDirty = true }
            }
        }
    }

    public var peakLevel: Float {
        monitorState.withLock { $0.peakLevel }
    }

    /// Measured on the live stream: Prism's own share, plus what macOS reports for the output device.
    public var soundLatency: SoundLatency {
        let measured = ringBuffer.soundLatencySeconds
        guard measured > 0 else { return SoundLatency() }
        let device = monitorState.withLock { $0.outputDeviceLatency }
        return SoundLatency(prismMs: measured * 1000, outputDeviceMs: device * 1000)
    }

    public var activeSampleRate: Double {
        let rate = fastStartState.withLock { $0.activeSampleRate }
        return rate > 0 ? rate : 48_000
    }

    public var adaptiveAudioLatencyEnabled: Bool {
        get { engineState.withLock { $0.adaptiveController.isEnabled } }
        set {
            let diag = ringBuffer.diagnostics
            engineState.withLock { state in
                let resetTargets = state.adaptiveController.setEnabled(newValue, currentDiagnostics: diag)
                if newValue {
                    ensureAdaptiveTimerLocked(&state)
                } else {
                    cancelAdaptiveTimerLocked(&state)
                }
                // Applied inside the lock so a tick that is just finishing can't put a lowered target back.
                if let resetTargets {
                    ringBuffer.setAdaptiveTargets(
                        targetClamp: resetTargets.targetClampFrames,
                        maxClamp: resetTargets.maxClampFrames
                    )
                }
            }
        }
    }

    private func ensureAdaptiveTimerLocked(_ state: inout EngineState) {
        guard state.adaptiveTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: engineQueue)
        timer.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1), leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            self?.runAdaptiveAudioLatencyTick()
        }
        timer.resume()
        state.adaptiveTimer = UncheckedSendableBox(timer)
    }

    private func cancelAdaptiveTimerLocked(_ state: inout EngineState) {
        state.adaptiveTimer?.value.cancel()
        state.adaptiveTimer = nil
    }

    func resetAdaptiveAudioLatencyLocked(_ state: inout EngineState) {
        let targets = state.adaptiveController.resetForRouteChange(currentDiagnostics: ringBuffer.diagnostics)
        ringBuffer.setAdaptiveTargets(
            targetClamp: targets.targetClampFrames,
            maxClamp: targets.maxClampFrames
        )
    }

    private func runAdaptiveAudioLatencyTick() {
        let isRunning = fastStartState.withLock { $0.isRunning }
        let diag = ringBuffer.diagnostics
        let action = engineState.withLock { state -> AdaptiveAudioLatencyController.Action? in
            let action = state.adaptiveController.tick(diagnostics: diag, isRunning: isRunning)
            switch action {
            case .updateTargets(let targets), .restoreDefaultDueToUnderrun(let targets):
                ringBuffer.setAdaptiveTargets(
                    targetClamp: targets.targetClampFrames,
                    maxClamp: targets.maxClampFrames
                )
            case nil:
                break
            }
            return action
        }
        switch action {
        case .updateTargets(let targets):
            PrismLog.audio.info(
                "Adaptive audio ring target updated: \(targets.targetClampFrames)/\(targets.maxClampFrames) frames"
            )
        case .restoreDefaultDueToUnderrun(let targets):
            PrismLog.audio.info(
                "Adaptive audio ring restored default \(targets.targetClampFrames)/\(targets.maxClampFrames) frames after the sound broke up (5 min cooldown)"
            )
        case nil:
            break
        }
    }

    public func setOutputDeviceUID(_ uid: String?) {
        engineState.withLock { state in
            let changed = (state.selectedOutputDeviceUID != uid)
            state.selectedOutputDeviceUID = uid
            if changed && state.shouldBeRunning {
                resetRouteAndScheduleRebuildLocked(&state, delayMs: 0)
            }
        }
    }

    // MARK: - Engine Lifecycle & Route Recovery

    /// Enables incoming capture audio buffers to start and feed the output engine.
    /// Cleared by `stop()` so late buffers arriving after session teardown cannot restart audio.
    public func beginAcceptingInput() {
        engineState.withLock { state in
            state.isAcceptingInput = true
            fastStartState.withLock { $0.isAcceptingInput = true }
        }
    }

    public var isAcceptingInput: Bool {
        fastStartState.withLock { $0.isAcceptingInput }
    }

    /// True while the engine is running, scheduled to start, or actively rebuilding.
    var isRunningOrScheduled: Bool {
        engineState.withLock { state in
            state.shouldBeRunning
                || state.isRebuildScheduled
                || state.isRebuildInProgress
                || (state.audioEngine?.isRunning == true)
        }
    }

    func drainEngineQueue() async {
        await withCheckedContinuation { cont in
            engineQueue.async {
                cont.resume()
            }
        }
    }

    public func startIfNeeded(sampleRate: Double = 48000) {
        let fastDecision: (accepting: Bool, steady: Bool) = fastStartState.withLock { state in
            (
                state.isAcceptingInput,
                state.isRunning && !state.delayDirty && abs(state.activeSampleRate - sampleRate) < 1.0
            )
        }
        guard fastDecision.accepting else {
            return
        }
        if fastDecision.steady {
            return
        }

        engineState.withLock { state in
            guard state.isAcceptingInput else {
                return
            }
            state.shouldBeRunning = true
            state.desiredSampleRate = sampleRate
            let delayMs = audioDelayMs
            let delayFrames = Int((Double(delayMs) / 1000.0 * sampleRate).rounded())
            if delayFrames != state.appliedDelayFrames {
                state.appliedDelayFrames = delayFrames
                ringBuffer.setDelayFrames(delayFrames)
            }

            if let engine = state.audioEngine, engine.isRunning, abs(state.activeSampleRate - sampleRate) < 1.0 {
                let currentRate = state.activeSampleRate
                fastStartState.withLock { fast in
                    fast.isRunning = true
                    fast.activeSampleRate = currentRate
                    fast.delayDirty = false
                }
                return
            }

            if !state.isRebuildInProgress, !state.isRebuildScheduled,
               DispatchTime.now().uptimeNanoseconds < state.rebuildBackoffUntil {
                return
            }

            if state.isRebuildInProgress {
                if abs(state.buildingSampleRate - sampleRate) >= 1.0 {
                    state.needsPostBuildRebuild = true
                }
                return
            }

            scheduleRebuildLocked(&state, delayMs: 0)
        }
    }

    public func stop() {
        let detached = detachForStop()
        detached.engine?.stop()
        if let node = detached.node {
            detached.engine?.detach(node)
        }
    }

    /// Resets audio state immediately and tears down `AVAudioEngine` on `engineQueue` so callers
    /// on `@MainActor` never block on CoreAudio teardown.
    public func stopAsync() {
        let detached = detachForStop()
        guard let engine = detached.engine else { return }
        let boxedEngine = UncheckedSendableBox(engine)
        let boxedNode = detached.node.map(UncheckedSendableBox.init)
        engineQueue.async {
            boxedEngine.value.stop()
            if let node = boxedNode?.value {
                boxedEngine.value.detach(node)
            }
        }
    }

    private func detachForStop() -> (engine: AVAudioEngine?, node: AVAudioSourceNode?) {
        engineState.withLock { state in
            state.isAcceptingInput = false
            state.shouldBeRunning = false
            state.desiredSampleRate = 0
            state.isRebuildScheduled = false
            state.needsPostBuildRebuild = false
            state.buildingSampleRate = 0
            state.startupRetryCount = 0
            resetRebuildBackoffLocked(&state)
            cancelAdaptiveTimerLocked(&state)
            resetAdaptiveAudioLatencyLocked(&state)
            fastStartState.withLock { $0.isAcceptingInput = false }
            return detachEngineLocked(&state, clearRingBuffer: true)
        }
    }

    public func resetStream() {
        ringBuffer.clear()
        engineState.withLock { state in
            resetAdaptiveAudioLatencyLocked(&state)
        }
        monitorState.withLock { $0.peakLevel = 0 }
    }

    /// Waits 2 s, then 4, 8, ... up to 30 s between build attempts while the output can't start.
    func enterRebuildBackoffLocked(_ state: inout EngineState) {
        state.consecutiveFailedBuilds += 1
        state.startupRetryCount = 0
        let seconds = min(30.0, 2.0 * pow(2.0, Double(state.consecutiveFailedBuilds - 1)))
        state.rebuildBackoffUntil = DispatchTime.now().uptimeNanoseconds + UInt64(seconds * 1_000_000_000)
        let failedCount = state.consecutiveFailedBuilds
        PrismLog.audio.warning(
            "Audio engine entering rebuild backoff for \(seconds, format: .fixed(precision: 1))s after \(failedCount) failed builds"
        )
    }

    /// An output or device change may have fixed whatever stopped the engine starting: try again now.
    func resetRebuildBackoffLocked(_ state: inout EngineState) {
        state.consecutiveFailedBuilds = 0
        state.rebuildBackoffUntil = 0
    }

    func scheduleRebuildLocked(_ state: inout EngineState, delayMs: Int) {
        if state.isRebuildInProgress {
            state.needsPostBuildRebuild = true
            return
        }
        guard !state.isRebuildScheduled else { return }
        state.isRebuildScheduled = true
        let work: @Sendable () -> Void = { [weak self] in
            self?.rebuildEngineOnQueue()
        }
        if delayMs > 0 {
            engineQueue.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: work)
        } else {
            engineQueue.async(execute: work)
        }
    }

    func resetRouteAndScheduleRebuildLocked(_ state: inout EngineState, delayMs: Int) {
        ringBuffer.clear()
        resetAdaptiveAudioLatencyLocked(&state)
        state.startupRetryCount = 0
        resetRebuildBackoffLocked(&state)
        scheduleRebuildLocked(&state, delayMs: delayMs)
    }

    private func handleRebuildFailureLocked(_ state: inout EngineState, maxRetries: Int) {
        state.isRebuildInProgress = false
        guard state.shouldBeRunning else { return }
        if state.needsPostBuildRebuild || state.startupRetryCount < maxRetries {
            state.needsPostBuildRebuild = false
            state.startupRetryCount += 1
            scheduleRebuildLocked(&state, delayMs: Self.startupRetryDelayMs)
        } else {
            enterRebuildBackoffLocked(&state)
        }
    }

    private func makeSourceNode(format: AVAudioFormat, sampleRate: Double) -> AVAudioSourceNode {
        let ring = self.ringBuffer
        let state = self.monitorState
        // Last gain seen by the render thread, reused on the rare cycle where the state lock is busy.
        nonisolated(unsafe) var lastGain: Float = state.withLock { $0.isMuted ? 0 : $0.volume }
        ring.setRateScale(Self.rateScale(sampleRate))
        let secondsPerHostTick = AVAudioTime.seconds(forHostTime: 1 << 40) / Double(UInt64(1) << 40)
        return AVAudioSourceNode(format: format) { _, timestamp, frameCount, audioBufferList -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            guard abl.count >= 2,
                  let leftPtr = abl[0].mData?.assumingMemoryBound(to: Float.self),
                  let rightPtr = abl[1].mData?.assumingMemoryBound(to: Float.self) else {
                return noErr
            }

            // Real-time thread: never wait on a lock.
            if let current = state.withLockIfAvailable({ $0.isMuted ? Float(0) : $0.volume }) {
                lastGain = current
            }
            let gain = lastGain

            let peak = ring.readNonInterleaved(
                left: leftPtr,
                right: rightPtr,
                frameCount: Int(frameCount),
                gain: gain
            )
            if timestamp.pointee.mFlags.contains(.hostTimeValid) {
                ring.noteOutput(
                    hostSeconds: Double(timestamp.pointee.mHostTime) * secondsPerHostTick,
                    frameCount: Int(frameCount),
                    sampleRate: sampleRate
                )
            }

            _ = state.withLockIfAvailable { $0.peakLevel = $0.peakLevel * 0.7 + peak * 0.3 }

            return noErr
        }
    }

    private func installRunningEngineLocked(
        _ state: inout EngineState,
        engine: AVAudioEngine,
        node: AVAudioSourceNode,
        sampleRate: Double,
        preferredUID: String?,
        targetDeviceID: AudioDeviceID?,
        hwFormat: AVAudioFormat
    ) -> Bool {
        state.isRebuildInProgress = false
        guard state.shouldBeRunning else {
            state.needsPostBuildRebuild = false
            return true
        }

        if let oldObserver = state.configObserver {
            NotificationCenter.default.removeObserver(oldObserver)
            state.configObserver = nil
        }
        state.configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self, weak engine] _ in
            guard let self, let engine else { return }
            let boxedEngine = WeakBox(engine)
            self.engineQueue.async { [weak self] in
                guard let self, let changed = boxedEngine.value else { return }
                self.handleEngineConfigurationChange(from: changed)
            }
        }

        state.audioEngine = engine
        state.sourceNode = node
        state.activeSampleRate = sampleRate
        state.activeOutputDeviceID = targetDeviceID ?? AudioDeviceID(kAudioObjectUnknown)
        state.activeOutputHardwareSampleRate = hwFormat.sampleRate
        state.startupRetryCount = 0
        resetRebuildBackoffLocked(&state)
        let outputName = targetDeviceID.flatMap { Self.stringProperty(selector: kAudioObjectPropertyName, on: $0) } ?? "System Default"
        PrismLog.audio.info(
            "Audio engine started: captureRate=\(sampleRate, format: .fixed(precision: 0)) Hz outputRate=\(hwFormat.sampleRate, format: .fixed(precision: 0)) Hz output=\(outputName, privacy: .private)"
        )

        let delayMs = monitorState.withLock { $0.audioDelayMs }
        let expectedDelayFrames = Int((Double(delayMs) / 1000.0 * sampleRate).rounded())
        if expectedDelayFrames != state.appliedDelayFrames {
            state.appliedDelayFrames = expectedDelayFrames
            ringBuffer.setDelayFrames(expectedDelayFrames)
        }

        if state.needsPostBuildRebuild || state.selectedOutputDeviceUID != preferredUID || abs(state.desiredSampleRate - sampleRate) >= 1.0 {
            state.needsPostBuildRebuild = false
            fastStartState.withLock { fast in
                fast.isRunning = false
                fast.activeSampleRate = 0
                fast.delayDirty = true
            }
            scheduleRebuildLocked(&state, delayMs: 50)
        } else {
            fastStartState.withLock { fast in
                fast.isRunning = true
                fast.activeSampleRate = sampleRate
                fast.delayDirty = false
            }
            if state.adaptiveController.isEnabled {
                ensureAdaptiveTimerLocked(&state)
            }
        }
        return false
    }

    private func rebuildEngineOnQueue() {
        let params: (sampleRate: Double, preferredUID: String?, previousDeviceID: AudioDeviceID, oldEngine: AVAudioEngine?, oldNode: AVAudioSourceNode?)? = engineState.withLock { state in
            guard state.shouldBeRunning else {
                state.isRebuildScheduled = false
                state.needsPostBuildRebuild = false
                return nil
            }
            let sampleRate = state.desiredSampleRate > 0 ? state.desiredSampleRate : 48000
            let preferredUID = state.selectedOutputDeviceUID
            let previousDeviceID = state.activeOutputDeviceID
            let detached = detachEngineLocked(&state, clearRingBuffer: false)
            state.isRebuildScheduled = false
            state.isRebuildInProgress = true
            state.needsPostBuildRebuild = false
            state.buildingSampleRate = sampleRate
            return (sampleRate, preferredUID, previousDeviceID, detached.engine, detached.node)
        }
        guard let (sampleRate, preferredUID, previousDeviceID, oldEngine, oldNode) = params else { return }
        oldEngine?.stop()
        if let oldNode {
            oldEngine?.detach(oldNode)
        }

        let explicitDeviceID = preferredUID.flatMap(Self.deviceID(forUID:))
        let targetDeviceID = explicitDeviceID ?? Self.defaultOutputDeviceID()
        if previousDeviceID != AudioDeviceID(kAudioObjectUnknown),
           let targetDeviceID,
           previousDeviceID != targetDeviceID {
            ringBuffer.clear()
        }

        let engine = AVAudioEngine()
        if let explicitDeviceID {
            Self.setOutputDevice(explicitDeviceID, on: engine.outputNode)
        }

        if let targetDeviceID {
            Self.requestSmallBuffers(on: targetDeviceID, preferred: Self.preferredOutputFrames)
        }

        let hwFormat = engine.outputNode.outputFormat(forBus: 0)
        if hwFormat.sampleRate <= 0 || hwFormat.channelCount == 0 {
            PrismLog.audio.warning(
                "Audio output format unavailable (rate=\(hwFormat.sampleRate, format: .fixed(precision: 0)) Hz, channels=\(hwFormat.channelCount)); scheduling retry"
            )
            engineState.withLock { handleRebuildFailureLocked(&$0, maxRetries: Self.maxFormatUnavailableRetries) }
            return
        }

        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) else {
            engineState.withLock { $0.isRebuildInProgress = false }
            return
        }

        let node = makeSourceNode(format: format, sampleRate: sampleRate)
        engine.attach(node)

        do {
            try Self.connectAudioGraph(engine, source: node, format: format)
            try engine.start()
        } catch {
            PrismLog.audio.error("AVAudioEngine failed to start: \(error.localizedDescription, privacy: .private)")
            engine.stop()
            engineState.withLock { handleRebuildFailureLocked(&$0, maxRetries: Self.maxEngineStartRetries) }
            return
        }

        let presentationLatency = engine.outputNode.presentationLatency
        monitorState.withLock {
            $0.outputDeviceLatency = presentationLatency.isFinite ? min(max(presentationLatency, 0), 5) : 0
        }

        let stopDiscardedEngine = engineState.withLock { state in
            installRunningEngineLocked(
                &state,
                engine: engine,
                node: node,
                sampleRate: sampleRate,
                preferredUID: preferredUID,
                targetDeviceID: targetDeviceID,
                hwFormat: hwFormat
            )
        }
        if stopDiscardedEngine {
            engine.stop()
        }
    }

    private func handleEngineConfigurationChange(from changedEngine: AVAudioEngine) {
        engineState.withLock { state in
            guard state.shouldBeRunning, state.audioEngine === changedEngine else { return }

            let engineStopped = !changedEngine.isRunning
            let defaultChanged = (state.selectedOutputDeviceUID == nil)
                && ((Self.defaultOutputDeviceID() ?? AudioDeviceID(kAudioObjectUnknown)) != state.activeOutputDeviceID)
            let formatChanged = abs(changedEngine.outputNode.outputFormat(forBus: 0).sampleRate - state.activeOutputHardwareSampleRate) > 1.0

            if engineStopped || defaultChanged || formatChanged {
                PrismLog.audio.info(
                    "Audio engine configuration change (stopped=\(engineStopped), defaultChanged=\(defaultChanged), formatChanged=\(formatChanged)); rebuilding"
                )
                fastStartState.withLock { fast in
                    fast.isRunning = false
                    fast.activeSampleRate = 0
                    fast.delayDirty = true
                }
                resetRouteAndScheduleRebuildLocked(&state, delayMs: 100)
            }
        }
    }

    static func setOutputDevice(
        _ deviceID: AudioDeviceID,
        on outputNode: AVAudioOutputNode,
        forceLegacy: Bool = false
    ) {
        var devID = deviceID
        #if compiler(>=6.3)
        if !forceLegacy, #available(macOS 27.0, *) {
            outputNode.withAudioUnit { audioUnit in
                guard let audioUnit else { return }
                AudioUnitSetProperty(
                    audioUnit,
                    kAudioOutputUnitProperty_CurrentDevice,
                    kAudioUnitScope_Global,
                    0,
                    &devID,
                    UInt32(MemoryLayout<AudioDeviceID>.size)
                )
            }
            return
        }
        #endif
        if let audioUnit = outputNode.audioUnit {
            AudioUnitSetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &devID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
        }
    }

    static func connectAudioGraph(
        _ engine: AVAudioEngine,
        source node: AVAudioSourceNode,
        format: AVAudioFormat,
        forceLegacy: Bool = false
    ) throws {
        #if compiler(>=6.3)
        if !forceLegacy, #available(macOS 27.0, *) {
            try engine.connectNode(node, to: engine.mainMixerNode, format: format)
            try engine.connectNode(engine.mainMixerNode, to: engine.outputNode, format: nil)
            return
        }
        #endif
        engine.connect(node, to: engine.mainMixerNode, format: format)
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: nil)
    }

    private func detachEngineLocked(_ state: inout EngineState, clearRingBuffer: Bool) -> (engine: AVAudioEngine?, node: AVAudioSourceNode?) {
        fastStartState.withLock { fast in
            fast.isRunning = false
            fast.activeSampleRate = 0
            fast.delayDirty = true
        }
        if let observer = state.configObserver {
            NotificationCenter.default.removeObserver(observer)
            state.configObserver = nil
        }
        let oldEngine = state.audioEngine
        let oldNode = state.sourceNode
        state.audioEngine = nil
        state.sourceNode = nil
        state.activeSampleRate = 0
        state.activeOutputDeviceID = AudioDeviceID(kAudioObjectUnknown)
        state.activeOutputHardwareSampleRate = 0
        monitorState.withLock { $0.peakLevel = 0 }
        if clearRingBuffer {
            ringBuffer.clear()
        }
        return (oldEngine, oldNode)
    }
}

/// Delay of the monitored sound, from the capture card to the output device.
public struct SoundLatency: Equatable, Sendable {
    public var prismMs: Double = 0
    public var outputDeviceMs: Double = 0

    public init(prismMs: Double = 0, outputDeviceMs: Double = 0) {
        self.prismMs = prismMs
        self.outputDeviceMs = outputDeviceMs
    }

    public var isKnown: Bool { prismMs > 0 }
    public var totalMs: Double { prismMs + outputDeviceMs }
}

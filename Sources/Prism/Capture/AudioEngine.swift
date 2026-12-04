@preconcurrency import AVFoundation
import CoreAudio
import CoreMedia
import Foundation
import os

// MARK: - Real-Time Audio Ring Buffer

/// Low-latency stereo circular buffer with jitter prebuffering and smooth drift clamping.
///
/// The reader is CoreAudio's real-time render thread, so it never blocks: it takes the lock with
/// `os_unfair_lock_trylock` (with a bounded 100 µs retry) and outputs silence for that one cycle
/// if the writer happens to hold it. The lock is an `os_unfair_lock` (which donates priority to
/// its owner, unlike `NSLock`), and the writer's critical section is a bounded two-segment copy.
///
/// Synchronization:
/// - `lockPtr` (`os_unfair_lock`): guards `storage`, `writeIndex`, `readIndex`, `availableFrames`,
///   `extraDelayFrames`, `isPrimed`, `smoothedGain`, `underrunCount`, `driftDropCount`,
///   `rewindCount`, `trylockMissCount`, `framesPlayedSinceClear`, `framesWrittenSinceRewind`,
///   `lastRawLeft`, `lastRawRight`.
/// - Real-time reader thread only: `pendingTrylockMisses` (flushed into `trylockMissCount` under
///   `lockPtr` on the next acquired read).
public final class AudioRingBuffer: @unchecked Sendable {
    public struct Diagnostics: Sendable, Equatable {
        public let trylockMisses: UInt64
        public let underruns: UInt64
        public let driftDrops: UInt64
        public let rewindCount: UInt64
    }

    private static let trylockRetryBudgetNanoseconds: UInt64 = 100_000 // ~100 µs (<1% of a 10.7 ms quantum)
    private static let rewindFrames = 512
    private static let rewindCrossfadeFrames = 32

    private let capacityFrames: Int
    private let prebufferFrames: Int
    private let maxBufferedFrames: Int
    private let targetClampFrames: Int
    private var extraDelayFrames = 0
    /// Interleaved stereo samples, `capacityFrames * 2` floats.
    private let storage: UnsafeMutablePointer<Float>
    private var writeIndex = 0
    private var readIndex = 0
    private var availableFrames = 0
    private var isPrimed = false
    /// De-zipped gain state for click-free volume drags & mute toggles (`< 0` = uninitialized).
    private var smoothedGain: Float = -1
    private var underrunCount: UInt64 = 0
    private var driftDropCount: UInt64 = 0
    private var rewindCount: UInt64 = 0
    /// Frames played since the last `clear()`, capped at `rewindFrames`; prevents replaying stale storage.
    private var framesPlayedSinceClear = 0
    /// New frames written since the last rewind, capped at `rewindFrames`; prevents looping on a stalled source.
    private var framesWrittenSinceRewind = 0
    /// Last raw (pre-gain) stereo sample played; held during rewind crossfade when no unread frames remain.
    private var lastRawLeft: Float = 0
    private var lastRawRight: Float = 0
    /// Updated only while holding `lockPtr` (flushed from `pendingTrylockMisses` on next acquired read).
    private var trylockMissCount: UInt64 = 0
    /// Reader-only counter on CoreAudio's render thread; never read from other threads.
    private var pendingTrylockMisses: UInt64 = 0
    private let lockPtr: UnsafeMutablePointer<os_unfair_lock>

    public init(
        capacityFrames: Int = 32768,
        prebufferFrames: Int = 512,
        // 1536/1920 chosen for lowest latency (AUDIT_2026-12-02 P9, AUDIT_2026-12-03 R2)
        maxBufferedFrames: Int = 1920,
        targetClampFrames: Int = 1536
    ) {
        let safeCap = max(capacityFrames, 1)
        self.capacityFrames = safeCap
        self.prebufferFrames = min(max(prebufferFrames, 0), safeCap)
        self.maxBufferedFrames = min(max(maxBufferedFrames, self.prebufferFrames), safeCap)
        self.targetClampFrames = min(max(targetClampFrames, 0), self.maxBufferedFrames)
        self.storage = UnsafeMutablePointer<Float>.allocate(capacity: self.capacityFrames * 2)
        self.storage.initialize(repeating: 0, count: self.capacityFrames * 2)
        self.lockPtr = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        self.lockPtr.initialize(to: os_unfair_lock())
    }

    deinit {
        storage.deinitialize(count: capacityFrames * 2)
        storage.deallocate()
        lockPtr.deinitialize(count: 1)
        lockPtr.deallocate()
    }

    @inline(__always) private func lock() { os_unfair_lock_lock(lockPtr) }
    @inline(__always) private func unlock() { os_unfair_lock_unlock(lockPtr) }

    public var bufferedFrames: Int {
        lock()
        let count = availableFrames
        unlock()
        return count
    }

    public var diagnostics: Diagnostics {
        lock()
        let snapshot = Diagnostics(
            trylockMisses: trylockMissCount,
            underruns: underrunCount,
            driftDrops: driftDropCount,
            rewindCount: rewindCount
        )
        unlock()
        return snapshot
    }

    public func setDelayFrames(_ frames: Int) {
        lock()
        defer { unlock() }
        let maxExtra = max(0, capacityFrames - maxBufferedFrames - 256)
        let clamped = min(max(frames, 0), maxExtra)
        guard clamped != extraDelayFrames else { return }
        let increased = clamped > extraDelayFrames
        extraDelayFrames = clamped
        if increased {
            // Pause output briefly while the ring accumulates the requested delay cleanly.
            isPrimed = false
        } else {
            clampDriftLocked(
                maxBuffered: maxBufferedFrames + extraDelayFrames,
                target: targetClampFrames + extraDelayFrames
            )
        }
    }

    public func clear() {
        lock()
        writeIndex = 0
        readIndex = 0
        availableFrames = 0
        isPrimed = false
        smoothedGain = -1
        underrunCount = 0
        driftDropCount = 0
        rewindCount = 0
        trylockMissCount = 0
        framesPlayedSinceClear = 0
        framesWrittenSinceRewind = 0
        lastRawLeft = 0
        lastRawRight = 0
        unlock()
    }

    /// Drops the oldest frames down to `target` when more than `maxBuffered` are queued, smoothly
    /// crossfading the old read position into the new read position over 32 frames so crystal drift
    /// correction is inaudible. Caller holds the lock.
    private func clampDriftLocked(maxBuffered: Int, target: Int) {
        guard availableFrames > maxBuffered else { return }
        let oldReadIndex = readIndex
        let drop = availableFrames - target
        let newReadIndex = (readIndex + drop) % capacityFrames
        let fadeCount = min(32, min(drop, availableFrames - drop))
        if fadeCount > 0 {
            for i in 0..<fadeCount {
                let oldIdx = ((oldReadIndex + i) % capacityFrames) * 2
                let newIdx = ((newReadIndex + i) % capacityFrames) * 2
                let t = Float(i) / Float(fadeCount)
                let oneMinusT = 1.0 - t
                storage[newIdx] = storage[oldIdx] * oneMinusT + storage[newIdx] * t
                storage[newIdx + 1] = storage[oldIdx + 1] * oneMinusT + storage[newIdx + 1] * t
            }
        }
        readIndex = newReadIndex
        availableFrames -= drop
        driftDropCount &+= 1
    }

    /// Transparent soft-knee peak limiter: bit-exact below `0.92` (-0.7 dBFS), smoothly saturating
    /// peaks above `0.92` toward `±1.0` to prevent harsh digital hard-clipping during gain boosts.
    @inline(__always)
    private static func softLimit(_ sample: Float) -> Float {
        guard sample.isFinite else { return 0 }
        let absVal = abs(sample)
        guard absVal > 0.92 else { return sample }
        let excess = (absVal - 0.92) / 0.08
        let limited = 0.92 + 0.08 * tanh(excess)
        return sample >= 0 ? min(limited, 1.0) : max(-limited, -1.0)
    }

    public func writeInterleavedStereo(from src: UnsafePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }
        // Only the newest `capacityFrames` frames can be kept.
        let skip = max(0, frameCount - capacityFrames)
        let count = frameCount - skip
        let source = src.advanced(by: skip * 2)

        lock()
        defer { unlock() }

        let first = min(count, capacityFrames - writeIndex)
        (storage + writeIndex * 2).update(from: source, count: first * 2)
        if first < count {
            storage.update(from: source.advanced(by: first * 2), count: (count - first) * 2)
        }
        writeIndex = (writeIndex + count) % capacityFrames

        let overflow = max(0, availableFrames + count - capacityFrames)
        if overflow > 0 {
            // Overwrote unread frames: move the read position past them.
            readIndex = (readIndex + overflow) % capacityFrames
        }
        availableFrames = min(availableFrames + count, capacityFrames)
        if framesWrittenSinceRewind < Self.rewindFrames {
            framesWrittenSinceRewind = min(Self.rewindFrames, framesWrittenSinceRewind + count)
        }

        if !isPrimed && availableFrames >= prebufferFrames + extraDelayFrames {
            isPrimed = true
        }
        // Smoothly clamp drift if capture clock runs ahead of CoreAudio
        clampDriftLocked(
            maxBuffered: maxBufferedFrames + extraDelayFrames,
            target: targetClampFrames + extraDelayFrames
        )
    }

    /// Reads `frameCount` stereo frames into separate left/right buffers, applying gain.
    /// Returns the peak amplitude encountered. Never blocks (real-time safe).
    @discardableResult
    public func readNonInterleaved(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frameCount: Int,
        gain: Float
    ) -> Float {
        guard frameCount > 0 else { return 0 }
        var acquired = os_unfair_lock_trylock(lockPtr)
        if !acquired {
            let deadline = DispatchTime.now().uptimeNanoseconds &+ Self.trylockRetryBudgetNanoseconds
            while !acquired && DispatchTime.now().uptimeNanoseconds < deadline {
                acquired = os_unfair_lock_trylock(lockPtr)
            }
        }
        guard acquired else {
            pendingTrylockMisses &+= 1
            left.update(repeating: 0, count: frameCount)
            right.update(repeating: 0, count: frameCount)
            return 0
        }
        defer { unlock() }

        if pendingTrylockMisses > 0 {
            trylockMissCount &+= pendingTrylockMisses
            pendingTrylockMisses = 0
        }

        guard isPrimed else {
            left.update(repeating: 0, count: frameCount)
            right.update(repeating: 0, count: frameCount)
            return 0
        }

        // Slow-clock rewind concealment: replay the last 512 frames with a 32-frame crossfade
        // instead of underrunning and re-priming. Guarded so a stalled source rewinds at most
        // once and stale storage from before `clear()` is never replayed.
        if availableFrames < frameCount,
           capacityFrames >= Self.rewindFrames,
           availableFrames + Self.rewindFrames <= capacityFrames,
           framesPlayedSinceClear >= Self.rewindFrames,
           framesWrittenSinceRewind >= Self.rewindFrames {
            let oldReadIndex = readIndex
            let unread = availableFrames
            let newReadIndex = (readIndex - Self.rewindFrames + capacityFrames) % capacityFrames
            let fadeCount = Self.rewindCrossfadeFrames
            let holdL: Float
            let holdR: Float
            if unread > 0 {
                let lastUnreadIdx = ((oldReadIndex + unread - 1) % capacityFrames) * 2
                holdL = storage[lastUnreadIdx]
                holdR = storage[lastUnreadIdx + 1]
            } else {
                holdL = lastRawLeft
                holdR = lastRawRight
            }
            for i in 0..<fadeCount {
                let fromL: Float
                let fromR: Float
                if i < unread {
                    let oldIdx = ((oldReadIndex + i) % capacityFrames) * 2
                    fromL = storage[oldIdx]
                    fromR = storage[oldIdx + 1]
                } else {
                    fromL = holdL
                    fromR = holdR
                }
                let newIdx = ((newReadIndex + i) % capacityFrames) * 2
                let t = Float(i) / Float(fadeCount)
                let oneMinusT = 1.0 - t
                storage[newIdx] = fromL * oneMinusT + storage[newIdx] * t
                storage[newIdx + 1] = fromR * oneMinusT + storage[newIdx + 1] * t
            }
            readIndex = newReadIndex
            availableFrames += Self.rewindFrames
            framesWrittenSinceRewind = 0
            rewindCount &+= 1
        }

        let toRead = min(frameCount, availableFrames)
        if smoothedGain < 0 {
            smoothedGain = gain
        }
        let rampCoeff: Float = 0.005 // ~4 ms de-zipping ramp at 48 kHz
        let needsRamp = abs(gain - smoothedGain) > 0.0001
        var curGain = smoothedGain
        var peak: Float = 0
        var out = 0
        while out < toRead {
            let run = min(toRead - out, capacityFrames - readIndex)
            var src = storage + readIndex * 2
            if needsRamp {
                for i in out..<(out + run) {
                    curGain += (gain - curGain) * rampCoeff
                    let l = Self.softLimit(src[0] * curGain)
                    let r = Self.softLimit(src[1] * curGain)
                    left[i] = l
                    right[i] = r
                    let absMax = max(abs(l), abs(r))
                    if absMax > peak { peak = absMax }
                    src += 2
                }
            } else {
                curGain = gain
                for i in out..<(out + run) {
                    let l = Self.softLimit(src[0] * curGain)
                    let r = Self.softLimit(src[1] * curGain)
                    left[i] = l
                    right[i] = r
                    let absMax = max(abs(l), abs(r))
                    if absMax > peak { peak = absMax }
                    src += 2
                }
            }
            out += run
            readIndex = (readIndex + run) % capacityFrames
        }
        smoothedGain = abs(gain - curGain) < 0.0001 ? gain : curGain

        if toRead > 0 {
            let lastIdx = ((readIndex - 1 + capacityFrames) % capacityFrames) * 2
            lastRawLeft = storage[lastIdx]
            lastRawRight = storage[lastIdx + 1]
            if framesPlayedSinceClear < Self.rewindFrames {
                framesPlayedSinceClear = min(Self.rewindFrames, framesPlayedSinceClear + toRead)
            }
        }

        if toRead < frameCount {
            // Smoothly fade out the last few read samples to prevent an underrun click
            let fadeTail = min(16, toRead)
            for i in 0..<fadeTail {
                let idx = toRead - fadeTail + i
                let t = Float(fadeTail - 1 - i) / Float(fadeTail)
                left[idx] *= t
                right[idx] *= t
            }
            (left + toRead).update(repeating: 0, count: frameCount - toRead)
            (right + toRead).update(repeating: 0, count: frameCount - toRead)
            lastRawLeft = 0
            lastRawRight = 0
            isPrimed = false
            underrunCount &+= 1
        }

        availableFrames -= toRead
        return min(peak, 1.0)
    }
}

/// Receives UAC / capture audio sample buffers and plays them with low latency through `AVAudioEngine`.
///
/// Synchronization:
/// - `monitorState` (`OSAllocatedUnfairLock`): guards `volume`, `isMuted`, `audioDelayMs`, `peakLevel`
///   (real-time render callback only uses `withLockIfAvailable`).
/// - `fastStartState` (`OSAllocatedUnfairLock`): guards `isRunning`, `activeSampleRate`, `delayDirty`
///   for the `captureOutput` steady-state fast path.
/// - `engineLock` (`NSLock`): guards `audioEngine`, `sourceNode`, `activeSampleRate`,
///   `activeOutputDeviceID`, `activeOutputHardwareSampleRate`, `desiredSampleRate`,
///   `selectedOutputDeviceUID`, `shouldBeRunning`, `isRebuildScheduled`, `isRebuildInProgress`,
///   `needsPostBuildRebuild`, `buildingSampleRate`, `startupRetryCount`, `rebuildBackoffUntil`,
///   `consecutiveFailedBuilds`, `appliedDelayFrames`, `configObserver`, `defaultOutputListenerBlock`,
///   `devicesListenerBlock`, `onOutputConfigurationChanged`.
/// - Capture audio queue (`com.prism.capture.audio`) only: `scratchStereo`, `ablStorage`.
/// - Configured before capture starts / read on `com.prism.capture.audio`: `recordingManager`,
///   `replayBufferManager`, `sourceAudioSession`.
public final class AudioEngine: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let ringBuffer = AudioRingBuffer()
    public var ringBufferDiagnostics: AudioRingBuffer.Diagnostics {
        ringBuffer.diagnostics
    }
    private let engineLock = NSLock()
    private struct MonitorState: Sendable {
        var volume: Float = 1.0
        var isMuted = false
        var audioDelayMs = 0
        var peakLevel: Float = 0.0
    }
    /// Shared with the real-time render thread, which only uses `withLockIfAvailable` (never blocks).
    private let monitorState = OSAllocatedUnfairLock(initialState: MonitorState())
    private struct FastStartState: Sendable {
        var isRunning = false
        var activeSampleRate: Double = 0
        var delayDirty = true
    }
    /// Lightweight fast-path check for `captureOutput` so steady-state audio buffers (~50-100/s)
    /// avoid taking `engineLock`, locking `monitorState`, or messaging `AVAudioEngine.isRunning`.
    private let fastStartState = OSAllocatedUnfairLock(initialState: FastStartState())
    private let engineQueue = DispatchQueue(label: "com.prism.audio.engine", qos: .userInitiated)

    private var audioEngine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var activeSampleRate: Double = 0
    private var activeOutputDeviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
    private var activeOutputHardwareSampleRate: Double = 0
    private var desiredSampleRate: Double = 48000
    private var selectedOutputDeviceUID: String?
    private var shouldBeRunning = false
    private var isRebuildScheduled = false
    private var isRebuildInProgress = false
    private var needsPostBuildRebuild = false
    private var buildingSampleRate: Double = 0
    private var startupRetryCount = 0
    /// After the retries run out, no new build is attempted before this uptime (ns). Without it,
    /// every incoming audio buffer (~50-100/s) would start another doomed AVAudioEngine build.
    private var rebuildBackoffUntil: UInt64 = 0
    private var consecutiveFailedBuilds = 0
    private var appliedDelayFrames = -1
    private var configObserver: NSObjectProtocol?
    private var defaultOutputListenerBlock: AudioObjectPropertyListenerBlock?
    private var devicesListenerBlock: AudioObjectPropertyListenerBlock?


    private var scratchStereo: [Float] = []
    private var ablStorage = [UInt8]()
    public var recordingManager: RecordingManager?
    public var replayBufferManager: ReplayBufferManager?
    public weak var sourceAudioSession: AVCaptureSession?
    public weak var targetVideoSession: AVCaptureSession?
    public var onOutputConfigurationChanged: (@Sendable () -> Void)?

    public override init() {
        super.init()
        installSystemAudioListeners()
    }

    deinit {
        removeSystemAudioListeners()
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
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
            engineLock.lock()
            let sr = activeSampleRate > 0 ? activeSampleRate : desiredSampleRate
            let frames = Int((Double(clamped) / 1000.0 * sr).rounded())
            appliedDelayFrames = frames
            let hasActiveRate = activeSampleRate > 0
            engineLock.unlock()
            ringBuffer.setDelayFrames(frames)
            if !hasActiveRate {
                fastStartState.withLock { $0.delayDirty = true }
            }
        }
    }

    public var peakLevel: Float {
        monitorState.withLock { $0.peakLevel }
    }

    public func setOutputDeviceUID(_ uid: String?) {
        engineLock.lock()
        let changed = (selectedOutputDeviceUID != uid)
        selectedOutputDeviceUID = uid
        if changed && shouldBeRunning {
            ringBuffer.clear()
            startupRetryCount = 0
            resetRebuildBackoffLocked()
            if isRebuildInProgress {
                needsPostBuildRebuild = true
            } else {
                scheduleRebuildLocked(delayMs: 0)
            }
        }
        engineLock.unlock()
    }

    // MARK: - Engine Lifecycle & Route Recovery

    public func startIfNeeded(sampleRate: Double = 48000) {
        let alreadySteady = fastStartState.withLock { state in
            state.isRunning && !state.delayDirty && abs(state.activeSampleRate - sampleRate) < 1.0
        }
        if alreadySteady {
            return
        }

        engineLock.lock()
        shouldBeRunning = true
        desiredSampleRate = sampleRate
        let delayMs = audioDelayMs
        let delayFrames = Int((Double(delayMs) / 1000.0 * sampleRate).rounded())
        if delayFrames != appliedDelayFrames {
            appliedDelayFrames = delayFrames
            ringBuffer.setDelayFrames(delayFrames)
        }

        if let engine = audioEngine, engine.isRunning, abs(activeSampleRate - sampleRate) < 1.0 {
            fastStartState.withLock { state in
                state.isRunning = true
                state.activeSampleRate = activeSampleRate
                state.delayDirty = false
            }
            engineLock.unlock()
            return
        }

        if !isRebuildInProgress, !isRebuildScheduled,
           DispatchTime.now().uptimeNanoseconds < rebuildBackoffUntil {
            engineLock.unlock()
            return
        }

        if isRebuildInProgress {
            if abs(buildingSampleRate - sampleRate) >= 1.0 {
                needsPostBuildRebuild = true
            }
            engineLock.unlock()
            return
        }

        scheduleRebuildLocked(delayMs: 0)
        engineLock.unlock()
    }

    /// Waits 2 s, then 4, 8, ... up to 30 s between build attempts while the output can't start.
    private func enterRebuildBackoffLocked() {
        consecutiveFailedBuilds += 1
        startupRetryCount = 0
        let seconds = min(30.0, 2.0 * pow(2.0, Double(consecutiveFailedBuilds - 1)))
        rebuildBackoffUntil = DispatchTime.now().uptimeNanoseconds + UInt64(seconds * 1_000_000_000)
        PrismLog.audio.warning(
            "Audio engine entering rebuild backoff for \(seconds, format: .fixed(precision: 1))s after \(self.consecutiveFailedBuilds) failed builds"
        )
    }

    /// An output or device change may have fixed whatever stopped the engine starting: try again now.
    private func resetRebuildBackoffLocked() {
        consecutiveFailedBuilds = 0
        rebuildBackoffUntil = 0
    }

    private func scheduleRebuildLocked(delayMs: Int) {
        if isRebuildInProgress {
            needsPostBuildRebuild = true
            return
        }
        guard !isRebuildScheduled else { return }
        isRebuildScheduled = true
        let work: @Sendable () -> Void = { [weak self] in
            self?.rebuildEngineOnQueue()
        }
        if delayMs > 0 {
            engineQueue.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: work)
        } else {
            engineQueue.async(execute: work)
        }
    }

    private func rebuildEngineOnQueue() {
        engineLock.lock()
        guard shouldBeRunning else {
            isRebuildScheduled = false
            needsPostBuildRebuild = false
            engineLock.unlock()
            return
        }
        let sampleRate = desiredSampleRate > 0 ? desiredSampleRate : 48000
        let preferredUID = selectedOutputDeviceUID
        let previousDeviceID = activeOutputDeviceID
        stopLocked(clearRingBuffer: false)
        isRebuildScheduled = false
        isRebuildInProgress = true
        needsPostBuildRebuild = false
        buildingSampleRate = sampleRate
        engineLock.unlock()

        let explicitDeviceID = preferredUID.flatMap(Self.deviceID(forUID:))
        let targetDeviceID = explicitDeviceID ?? Self.defaultOutputDeviceID()
        if previousDeviceID != AudioDeviceID(kAudioObjectUnknown),
           let targetDeviceID,
           previousDeviceID != targetDeviceID {
            ringBuffer.clear()
        }

        let engine = AVAudioEngine()
        if let explicitDeviceID, let audioUnit = engine.outputNode.audioUnit {
            var devID = explicitDeviceID
            AudioUnitSetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &devID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
        }

        let hwFormat = engine.outputNode.outputFormat(forBus: 0)
        if hwFormat.sampleRate <= 0 || hwFormat.channelCount == 0 {
            PrismLog.audio.warning(
                "Audio output format unavailable (rate=\(hwFormat.sampleRate, format: .fixed(precision: 0)) Hz, channels=\(hwFormat.channelCount)); scheduling retry"
            )
            engineLock.lock()
            isRebuildInProgress = false
            if shouldBeRunning && (needsPostBuildRebuild || startupRetryCount < 6) {
                needsPostBuildRebuild = false
                startupRetryCount += 1
                scheduleRebuildLocked(delayMs: 150)
            } else if shouldBeRunning {
                enterRebuildBackoffLocked()
            }
            engineLock.unlock()
            return
        }

        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) else {
            engineLock.lock()
            isRebuildInProgress = false
            engineLock.unlock()
            return
        }

        let ring = self.ringBuffer
        let state = self.monitorState
        // Last gain seen by the render thread, reused on the rare cycle where the state lock is busy.
        nonisolated(unsafe) var lastGain: Float = state.withLock { $0.isMuted ? 0 : $0.volume }
        let node = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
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

            _ = state.withLockIfAvailable { $0.peakLevel = $0.peakLevel * 0.7 + peak * 0.3 }

            return noErr
        }

        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: nil)

        // Request Apple's Mastering-grade sinc resampler and maximum AudioUnit render quality
        // whenever the capture card sample rate differs from the output DAC/speakers.
        if let outputAU = engine.outputNode.audioUnit {
            var maxQuality = UInt32(kRenderQuality_Max)
            AudioUnitSetProperty(
                outputAU,
                kAudioUnitProperty_RenderQuality,
                kAudioUnitScope_Global,
                0,
                &maxQuality,
                UInt32(MemoryLayout<UInt32>.size)
            )
            var masteringSRC = kAudioUnitSampleRateConverterComplexity_Mastering
            AudioUnitSetProperty(
                outputAU,
                kAudioUnitProperty_SampleRateConverterComplexity,
                kAudioUnitScope_Global,
                0,
                &masteringSRC,
                UInt32(MemoryLayout<UInt32>.size)
            )
        }

        do {
            try engine.start()
        } catch {
            PrismLog.audio.error("AVAudioEngine failed to start: \(error.localizedDescription, privacy: .private)")
            engine.stop()
            engineLock.lock()
            isRebuildInProgress = false
            if shouldBeRunning && (needsPostBuildRebuild || startupRetryCount < 4) {
                needsPostBuildRebuild = false
                startupRetryCount += 1
                scheduleRebuildLocked(delayMs: 150)
            } else if shouldBeRunning {
                enterRebuildBackoffLocked()
            }
            engineLock.unlock()
            return
        }

        engineLock.lock()
        isRebuildInProgress = false
        guard shouldBeRunning else {
            needsPostBuildRebuild = false
            engineLock.unlock()
            engine.stop()
            return
        }

        if let oldObserver = configObserver {
            NotificationCenter.default.removeObserver(oldObserver)
            configObserver = nil
        }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self, weak engine] _ in
            guard let self, let engine else { return }
            self.engineQueue.async { [weak self, weak engine] in
                guard let self, let engine else { return }
                self.handleEngineConfigurationChange(from: engine)
            }
        }

        self.audioEngine = engine
        self.sourceNode = node
        self.activeSampleRate = sampleRate
        self.activeOutputDeviceID = targetDeviceID ?? AudioDeviceID(kAudioObjectUnknown)
        self.activeOutputHardwareSampleRate = hwFormat.sampleRate
        self.startupRetryCount = 0
        self.consecutiveFailedBuilds = 0
        self.rebuildBackoffUntil = 0
        let outputName = targetDeviceID.flatMap { Self.stringProperty(selector: kAudioObjectPropertyName, on: $0) } ?? "System Default"
        PrismLog.audio.info(
            "Audio engine started: captureRate=\(sampleRate, format: .fixed(precision: 0)) Hz outputRate=\(hwFormat.sampleRate, format: .fixed(precision: 0)) Hz output=\(outputName, privacy: .private)"
        )

        let delayMs = monitorState.withLock { $0.audioDelayMs }
        let expectedDelayFrames = Int((Double(delayMs) / 1000.0 * sampleRate).rounded())
        if expectedDelayFrames != appliedDelayFrames {
            appliedDelayFrames = expectedDelayFrames
            ringBuffer.setDelayFrames(expectedDelayFrames)
        }

        if needsPostBuildRebuild || selectedOutputDeviceUID != preferredUID || abs(desiredSampleRate - sampleRate) >= 1.0 {
            needsPostBuildRebuild = false
            fastStartState.withLock { state in
                state.isRunning = false
                state.activeSampleRate = 0
                state.delayDirty = true
            }
            scheduleRebuildLocked(delayMs: 50)
        } else {
            fastStartState.withLock { state in
                state.isRunning = true
                state.activeSampleRate = sampleRate
                state.delayDirty = false
            }
        }
        engineLock.unlock()
    }

    private func handleEngineConfigurationChange(from changedEngine: AVAudioEngine) {
        engineLock.lock()
        guard shouldBeRunning, self.audioEngine === changedEngine else {
            engineLock.unlock()
            return
        }

        let engineStopped = !changedEngine.isRunning
        let defaultChanged = (selectedOutputDeviceUID == nil)
            && ((Self.defaultOutputDeviceID() ?? AudioDeviceID(kAudioObjectUnknown)) != activeOutputDeviceID)
        let formatChanged = abs(changedEngine.outputNode.outputFormat(forBus: 0).sampleRate - activeOutputHardwareSampleRate) > 1.0

        if engineStopped || defaultChanged || formatChanged {
            PrismLog.audio.info(
                "Audio engine configuration change (stopped=\(engineStopped), defaultChanged=\(defaultChanged), formatChanged=\(formatChanged)); rebuilding"
            )
            fastStartState.withLock { state in
                state.isRunning = false
                state.activeSampleRate = 0
                state.delayDirty = true
            }
            ringBuffer.clear()
            startupRetryCount = 0
            resetRebuildBackoffLocked()
            scheduleRebuildLocked(delayMs: 100)
        }
        engineLock.unlock()
    }

    private func handleDefaultOutputChanged() {
        let callback = onOutputConfigurationChanged
        callback?()

        engineLock.lock()
        if shouldBeRunning && selectedOutputDeviceUID == nil {
            let newDefault = Self.defaultOutputDeviceID() ?? AudioDeviceID(kAudioObjectUnknown)
            if newDefault != activeOutputDeviceID || audioEngine?.isRunning != true {
                let newName = Self.stringProperty(selector: kAudioObjectPropertyName, on: newDefault) ?? "unknown"
                PrismLog.audio.info("Default audio output route changed to \(newName, privacy: .private); rebuilding")
                ringBuffer.clear()
                startupRetryCount = 0
                resetRebuildBackoffLocked()
                scheduleRebuildLocked(delayMs: 80)
            }
        }
        engineLock.unlock()
    }

    private func handleAudioDevicesChanged() {
        let callback = onOutputConfigurationChanged
        callback?()

        engineLock.lock()
        if shouldBeRunning, let uid = selectedOutputDeviceUID, Self.deviceID(forUID: uid) == nil {
            PrismLog.audio.warning("Selected audio output device disconnected; falling back to system default")
            selectedOutputDeviceUID = nil
            ringBuffer.clear()
            startupRetryCount = 0
            resetRebuildBackoffLocked()
            scheduleRebuildLocked(delayMs: 80)
        }
        engineLock.unlock()
    }

    private func installSystemAudioListeners() {
        var defaultAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let defaultBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleDefaultOutputChanged()
        }
        if AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultAddr,
            engineQueue,
            defaultBlock
        ) == noErr {
            defaultOutputListenerBlock = defaultBlock
        }

        var devicesAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let devicesBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleAudioDevicesChanged()
        }
        if AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &devicesAddr,
            engineQueue,
            devicesBlock
        ) == noErr {
            devicesListenerBlock = devicesBlock
        }
    }

    private func removeSystemAudioListeners() {
        if let block = defaultOutputListenerBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                engineQueue,
                block
            )
            defaultOutputListenerBlock = nil
        }
        if let block = devicesListenerBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDevices,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                engineQueue,
                block
            )
            devicesListenerBlock = nil
        }
    }

    // MARK: - CoreAudio Output Enumeration

    public static func availableOutputDevices() -> [AudioOutputDeviceOption] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &size
        ) == noErr, size > 0 else {
            return []
        }

        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        let status = deviceIDs.withUnsafeMutableBytes { raw in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                0,
                nil,
                &size,
                raw.baseAddress!
            )
        }
        guard status == noErr else { return [] }

        return deviceIDs.compactMap { devID in
            guard outputChannelCount(for: devID) > 0,
                  let uid = stringProperty(selector: kAudioDevicePropertyDeviceUID, on: devID),
                  let name = stringProperty(selector: kAudioObjectPropertyName, on: devID) else {
                return nil
            }
            return AudioOutputDeviceOption(
                id: uid,
                deviceID: devID,
                localizedName: name,
                isBluetooth: isBluetoothDevice(devID)
            )
        }
    }

    public static func defaultOutputDeviceName() -> String {
        guard let devID = defaultOutputDeviceID(),
              let name = stringProperty(selector: kAudioObjectPropertyName, on: devID) else {
            return "System Default"
        }
        return name
    }

    private static func defaultOutputDeviceID() -> AudioDeviceID? {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    private static func deviceID(forUID uid: String) -> AudioDeviceID? {
        availableOutputDevices().first(where: { $0.id == uid })?.deviceID
    }

    private static func outputChannelCount(for deviceID: AudioDeviceID) -> Int {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr, size > 0 else {
            return 0
        }
        let rawBuffer = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawBuffer.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, rawBuffer) == noErr else {
            return 0
        }
        let ablPtr = rawBuffer.assumingMemoryBound(to: AudioBufferList.self)
        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func stringProperty(
        selector: AudioObjectPropertySelector,
        on deviceID: AudioDeviceID
    ) -> String? {
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &cfStr)
        guard status == noErr, let value = cfStr?.takeRetainedValue() else { return nil }
        return value as String
    }

    private static func isBluetoothDevice(_ deviceID: AudioDeviceID) -> Bool {
        var transportType: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transportType)
        guard status == noErr else { return false }
        return transportType == kAudioDeviceTransportTypeBluetooth
            || transportType == kAudioDeviceTransportTypeBluetoothLE
    }

    public func stop() {
        engineLock.lock()
        shouldBeRunning = false
        desiredSampleRate = 0
        isRebuildScheduled = false
        needsPostBuildRebuild = false
        buildingSampleRate = 0
        startupRetryCount = 0
        resetRebuildBackoffLocked()
        stopLocked(clearRingBuffer: true)
        engineLock.unlock()
    }

    public func resetStream() {
        ringBuffer.clear()
        monitorState.withLock { $0.peakLevel = 0 }
    }

    private func stopLocked(clearRingBuffer: Bool) {
        fastStartState.withLock { state in
            state.isRunning = false
            state.activeSampleRate = 0
            state.delayDirty = true
        }
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
        audioEngine?.stop()
        if let node = sourceNode {
            audioEngine?.detach(node)
        }
        audioEngine = nil
        sourceNode = nil
        activeSampleRate = 0
        activeOutputDeviceID = AudioDeviceID(kAudioObjectUnknown)
        activeOutputHardwareSampleRate = 0
        monitorState.withLock { $0.peakLevel = 0 }
        if clearRingBuffer {
            ringBuffer.clear()
        }
    }

    // MARK: - Clock Retiming & Sample Ingestion

    private func retimeSampleBufferToVideoClock(_ sampleBuffer: CMSampleBuffer) -> CMSampleBuffer {
        guard let srcClock = sourceAudioSession?.synchronizationClock,
              let dstClock = targetVideoSession?.synchronizationClock,
              srcClock !== dstClock else {
            return sampleBuffer
        }
        let origPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard origPTS.isValid, origPTS.isNumeric else { return sampleBuffer }
        let convertedPTS = CMSyncConvertTime(origPTS, from: srcClock, to: dstClock)
        guard convertedPTS.isValid, convertedPTS.isNumeric else { return sampleBuffer }
        let offset = CMTimeSubtract(convertedPTS, origPTS)
        if offset == .zero { return sampleBuffer }

        // Shift every timing entry by the same offset and keep its per-sample duration. (A single
        // entry carrying the whole buffer's duration would be applied to each sample, making a
        // 1024-frame buffer 1024x too long.)
        var entryCount: CMItemCount = 0
        guard CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: 0, arrayToFill: nil, entriesNeededOut: &entryCount) == noErr,
              entryCount > 0 else {
            return sampleBuffer
        }
        var timings = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: entryCount)
        guard CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: entryCount, arrayToFill: &timings, entriesNeededOut: &entryCount) == noErr else {
            return sampleBuffer
        }
        for i in timings.indices {
            if timings[i].presentationTimeStamp.isValid {
                timings[i].presentationTimeStamp = CMTimeAdd(timings[i].presentationTimeStamp, offset)
            }
            if timings[i].decodeTimeStamp.isValid {
                timings[i].decodeTimeStamp = CMTimeAdd(timings[i].decodeTimeStamp, offset)
            }
        }
        var retimed: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sampleBuffer,
            sampleTimingEntryCount: entryCount,
            sampleTimingArray: &timings,
            sampleBufferOut: &retimed
        )
        return (status == noErr ? retimed : nil) ?? sampleBuffer
    }

    public func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        let needsRec = recordingManager?.isRecordingActive == true
        let needsReplay = replayBufferManager?.isArmed == true
        if needsRec || needsReplay {
            let syncedBuffer = retimeSampleBufferToVideoClock(sampleBuffer)
            if needsRec {
                recordingManager?.appendAudioSampleBuffer(syncedBuffer)
            }
            if needsReplay {
                replayBufferManager?.appendAudioSampleBuffer(syncedBuffer)
            }
        }

        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return
        }

        let asbd = asbdPtr.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM else { return }

        let validRate = (asbd.mSampleRate.isFinite && asbd.mSampleRate >= 8000 && asbd.mSampleRate <= 384000)
            ? asbd.mSampleRate
            : 48000
        startIfNeeded(sampleRate: validRate)

        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frameCount > 0 else { return }

        var bufferListSizeNeeded = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &bufferListSizeNeeded,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard bufferListSizeNeeded >= MemoryLayout<AudioBufferList>.size else { return }

        if ablStorage.count < bufferListSizeNeeded {
            ablStorage = [UInt8](repeating: 0, count: bufferListSizeNeeded)
        }

        var blockBuffer: CMBlockBuffer?
        let status: OSStatus = ablStorage.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return -1 }
            let ablPtr = base.assumingMemoryBound(to: AudioBufferList.self)
            return CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
                sampleBuffer,
                bufferListSizeNeededOut: nil,
                bufferListOut: ablPtr,
                bufferListSize: bufferListSizeNeeded,
                blockBufferAllocator: kCFAllocatorDefault,
                blockBufferMemoryAllocator: kCFAllocatorDefault,
                flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
                blockBufferOut: &blockBuffer
            )
        }
        guard status == noErr else { return }

        let converted = withExtendedLifetime(blockBuffer) {
            ablStorage.withUnsafeMutableBytes { rawBuf -> Bool in
                guard let base = rawBuf.baseAddress else { return false }
                let abl = UnsafeMutableAudioBufferListPointer(base.assumingMemoryBound(to: AudioBufferList.self))
                return Self.convertPCMToStereoFloat(
                    abl: abl,
                    asbd: asbd,
                    frameCount: frameCount,
                    into: &scratchStereo
                )
            }
        }

        guard converted else { return }

        scratchStereo.withUnsafeBufferPointer { ptr in
            if let base = ptr.baseAddress {
                ringBuffer.writeInterleavedStereo(from: base, frameCount: frameCount)
            }
        }
    }

    // MARK: - PCM Format Conversion

    /// Converts little-endian linear PCM (`Float32`, `Int16`, packed/container `Int24`, or `Int32`)
    /// from an `AudioBufferList` into interleaved stereo `Float` samples in `[-1, 1]`.
    public static func convertPCMToStereoFloat(
        abl: UnsafeMutableAudioBufferListPointer,
        asbd: AudioStreamBasicDescription,
        frameCount: Int,
        into destination: inout [Float]
    ) -> Bool {
        guard frameCount > 0,
              asbd.mFormatID == kAudioFormatLinearPCM,
              (asbd.mFormatFlags & kAudioFormatFlagIsBigEndian) == 0,
              !abl.isEmpty else {
            return false
        }

        let channels = Int(asbd.mChannelsPerFrame)
        guard channels >= 1 else { return false }

        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isSignedInt = (asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let isAlignedHigh = (asbd.mFormatFlags & kAudioFormatFlagIsAlignedHigh) != 0
        let bits = Int(asbd.mBitsPerChannel)

        guard let firstData = abl[0].mData else { return false }

        func ensureDestination() {
            let neededFloats = frameCount * 2
            if destination.count < neededFloats {
                destination = [Float](repeating: 0, count: neededFloats)
            }
        }

        if isNonInterleaved {
            let rightIdx = abl.count >= 2 ? 1 : 0
            guard let rightData = abl[rightIdx].mData else { return false }
            let bytesPerSample = max(bits / 8, 1)
            let (minBytesPerChannel, overflow) = frameCount.multipliedReportingOverflow(by: bytesPerSample)
            guard !overflow,
                  Int(abl[0].mDataByteSize) >= minBytesPerChannel,
                  Int(abl[rightIdx].mDataByteSize) >= minBytesPerChannel else {
                return false
            }

            if isFloat && bits == 32 {
                ensureDestination()
                convertNonInterleaved(firstData, rightData, as: Float.self, frameCount: frameCount, into: &destination) { $0 }
                return true
            } else if isSignedInt && bits == 16 {
                ensureDestination()
                let scale: Float = 1.0 / 32768.0
                convertNonInterleaved(firstData, rightData, as: Int16.self, frameCount: frameCount, into: &destination) {
                    Float($0) * scale
                }
                return true
            } else if isSignedInt && bits == 24 {
                let bytesPerFrame = Int(asbd.mBytesPerFrame)
                if bytesPerFrame == 3 || bytesPerFrame == 0 {
                    ensureDestination()
                    convertNonInterleavedInt24Packed(firstData, rightData, frameCount: frameCount, into: &destination)
                    return true
                } else if bytesPerFrame == 4 {
                    let (minBytes4, ov4) = frameCount.multipliedReportingOverflow(by: 4)
                    guard !ov4,
                          Int(abl[0].mDataByteSize) >= minBytes4,
                          Int(abl[rightIdx].mDataByteSize) >= minBytes4 else {
                        return false
                    }
                    ensureDestination()
                    convertNonInterleaved(firstData, rightData, as: Int32.self, frameCount: frameCount, into: &destination) {
                        decodeContainerInt24($0, alignedHigh: isAlignedHigh)
                    }
                    return true
                }
            } else if isSignedInt && bits == 32 {
                ensureDestination()
                let scale: Float = 1.0 / 2147483648.0
                convertNonInterleaved(firstData, rightData, as: Int32.self, frameCount: frameCount, into: &destination) {
                    Float($0) * scale
                }
                return true
            }
            return false
        }

        let bytesPerSampleContainer = max(bits / 8, 1)
        let (minFrameBytes, chOverflow) = bytesPerSampleContainer.multipliedReportingOverflow(by: channels)
        guard !chOverflow else { return false }
        let bytesPerFrame = max(Int(asbd.mBytesPerFrame), minFrameBytes)
        let (totalNeededBytes, byteOverflow) = frameCount.multipliedReportingOverflow(by: bytesPerFrame)
        guard !byteOverflow, Int(abl[0].mDataByteSize) >= totalNeededBytes else {
            return false
        }

        if isFloat && bits == 32 && bytesPerFrame == channels * 4 {
            ensureDestination()
            convertInterleaved(firstData, as: Float.self, channels: channels, frameCount: frameCount, into: &destination) { $0 }
            return true
        } else if isSignedInt && bits == 16 && bytesPerFrame == channels * 2 {
            ensureDestination()
            let scale: Float = 1.0 / 32768.0
            convertInterleaved(firstData, as: Int16.self, channels: channels, frameCount: frameCount, into: &destination) {
                Float($0) * scale
            }
            return true
        } else if isSignedInt && bits == 24 {
            if bytesPerFrame == channels * 3 {
                ensureDestination()
                convertInterleavedInt24Packed(firstData, channels: channels, frameCount: frameCount, into: &destination)
                return true
            } else if bytesPerFrame == channels * 4 {
                ensureDestination()
                convertInterleaved(firstData, as: Int32.self, channels: channels, frameCount: frameCount, into: &destination) {
                    decodeContainerInt24($0, alignedHigh: isAlignedHigh)
                }
                return true
            }
        } else if isSignedInt && bits == 32 && bytesPerFrame == channels * 4 {
            ensureDestination()
            let scale: Float = 1.0 / 2147483648.0
            convertInterleaved(firstData, as: Int32.self, channels: channels, frameCount: frameCount, into: &destination) {
                Float($0) * scale
            }
            return true
        }
        return false
    }

    @inline(__always)
    private static func decodePackedInt24(_ ptr: UnsafePointer<UInt8>, byteOffset: Int) -> Float {
        let low = Int32(ptr[byteOffset])
        let mid = Int32(ptr[byteOffset + 1]) << 8
        let high = Int32(Int8(bitPattern: ptr[byteOffset + 2])) << 16
        return Float(high | mid | low) * (1.0 / 8388608.0)
    }

    @inline(__always)
    private static func decodeContainerInt24(_ sample: Int32, alignedHigh: Bool) -> Float {
        if alignedHigh {
            return Float(sample) * (1.0 / 2147483648.0)
        }
        // Sign-extend low 24 bits before normalizing
        let extended = (sample << 8) >> 8
        return Float(extended) * (1.0 / 8388608.0)
    }

    @inline(__always)
    private static func convertNonInterleavedInt24Packed(
        _ leftData: UnsafeMutableRawPointer,
        _ rightData: UnsafeMutableRawPointer,
        frameCount: Int,
        into destination: inout [Float]
    ) {
        let lSrc = leftData.assumingMemoryBound(to: UInt8.self)
        let rSrc = rightData.assumingMemoryBound(to: UInt8.self)
        for i in 0..<frameCount {
            let offset = i * 3
            destination[i * 2] = decodePackedInt24(lSrc, byteOffset: offset)
            destination[i * 2 + 1] = decodePackedInt24(rSrc, byteOffset: offset)
        }
    }

    @inline(__always)
    private static func convertInterleavedInt24Packed(
        _ data: UnsafeMutableRawPointer,
        channels: Int,
        frameCount: Int,
        into destination: inout [Float]
    ) {
        let src = data.assumingMemoryBound(to: UInt8.self)
        let frameBytes = channels * 3
        if channels >= 2 {
            for i in 0..<frameCount {
                let base = i * frameBytes
                destination[i * 2] = decodePackedInt24(src, byteOffset: base)
                destination[i * 2 + 1] = decodePackedInt24(src, byteOffset: base + 3)
            }
        } else {
            for i in 0..<frameCount {
                let sample = decodePackedInt24(src, byteOffset: i * 3)
                destination[i * 2] = sample
                destination[i * 2 + 1] = sample
            }
        }
    }

    @inline(__always)
    private static func convertNonInterleaved<Sample>(
        _ leftData: UnsafeMutableRawPointer,
        _ rightData: UnsafeMutableRawPointer,
        as type: Sample.Type,
        frameCount: Int,
        into destination: inout [Float],
        toFloat: (Sample) -> Float
    ) {
        let lSrc = leftData.assumingMemoryBound(to: Sample.self)
        let rSrc = rightData.assumingMemoryBound(to: Sample.self)
        for i in 0..<frameCount {
            destination[i * 2] = toFloat(lSrc[i])
            destination[i * 2 + 1] = toFloat(rSrc[i])
        }
    }

    @inline(__always)
    private static func convertInterleaved<Sample>(
        _ data: UnsafeMutableRawPointer,
        as type: Sample.Type,
        channels: Int,
        frameCount: Int,
        into destination: inout [Float],
        toFloat: (Sample) -> Float
    ) {
        let src = data.assumingMemoryBound(to: Sample.self)
        if channels >= 2 {
            for i in 0..<frameCount {
                destination[i * 2] = toFloat(src[i * channels])
                destination[i * 2 + 1] = toFloat(src[i * channels + 1])
            }
        } else {
            for i in 0..<frameCount {
                let sample = toFloat(src[i])
                destination[i * 2] = sample
                destination[i * 2 + 1] = sample
            }
        }
    }
}

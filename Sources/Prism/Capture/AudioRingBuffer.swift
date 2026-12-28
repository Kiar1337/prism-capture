import Foundation
import PrismAtomics

/// Wait-free single-producer / single-consumer stereo circular buffer with jitter prebuffering
/// and smooth drift clamping.
///
/// The reader runs on CoreAudio's real-time render thread with zero locks, zero spinning, and
/// zero heap allocations. All cross-thread coordination uses C11 acquire/release atomics from
/// `PrismAtomics`; drift-clamp and slow-clock rewind crossfades are computed directly into the
/// caller's output buffers without mutating ring storage.
public final class AudioRingBuffer: @unchecked Sendable {
    public struct Diagnostics: Sendable, Equatable {
        /// Legacy field retained for API compatibility; always 0 since the wait-free atomic ring buffer replaced trylock access.
        public let trylockMisses: UInt64
        public let underruns: UInt64
        public let driftDrops: UInt64
        public let rewindCount: UInt64
        public let overflows: UInt64
        public let targetClampFrames: Int
        public let maxClampFrames: Int
        public let observedDeviceQuantum: Int
        /// Frames in the most recent write (the size of the pieces the capture device delivers).
        public let captureChunkFrames: Int
        public let bufferedFrames: Int
        public let rateScale: Int

        public init(
            trylockMisses: UInt64 = 0,
            underruns: UInt64 = 0,
            driftDrops: UInt64 = 0,
            rewindCount: UInt64 = 0,
            overflows: UInt64 = 0,
            targetClampFrames: Int = AudioRingBuffer.defaultTargetClampFrames,
            maxClampFrames: Int = AudioRingBuffer.defaultMaxBufferedFrames,
            observedDeviceQuantum: Int = 0,
            captureChunkFrames: Int = 0,
            bufferedFrames: Int = 0,
            rateScale: Int = 1
        ) {
            self.trylockMisses = trylockMisses
            self.underruns = underruns
            self.driftDrops = driftDrops
            self.rewindCount = rewindCount
            self.overflows = overflows
            self.targetClampFrames = targetClampFrames
            self.maxClampFrames = maxClampFrames
            self.observedDeviceQuantum = observedDeviceQuantum
            self.captureChunkFrames = captureChunkFrames
            self.bufferedFrames = bufferedFrames
            self.rateScale = rateScale
        }
    }

    public static let defaultMaxBufferedFrames = 1920
    public static let defaultTargetClampFrames = 1536
    public static let defaultClampHeadroomFrames = defaultMaxBufferedFrames - defaultTargetClampFrames

    private struct ActiveLimits {
        let prebuffer: Int
        let maxBuffered: Int
        let targetClamp: Int
    }

    private static let rewindFrames = 512
    private static let rewindCrossfadeFrames = 32
    private static let driftCrossfadeFrames = 32

    private let capacityFrames: Int
    private let prebufferFrames: Int
    private let maxBufferedFrames: Int
    private let targetClampFrames: Int
    /// Power-of-two slot capacity strictly larger than `capacityFrames + 2 * rewindFrames`
    /// so the writer never overwrites unread frames or the consumer's rewind history window.
    private let storageCapacity: Int
    private let storageMask: Int64
    /// Interleaved stereo samples, `storageCapacity * 2` floats.
    private let storage: UnsafeMutablePointer<Float>

    // Single 128-byte cache-line-aligned C11 atomic block (zero locks, zero spinning, zero false sharing).
    private let atomics: UnsafeMutablePointer<PrismRingAtomics>
    private var writeHeadPtr: UnsafeMutablePointer<PrismAtomicInt64> { atomics.pointer(to: \.writeHead)! }
    private var writeReserveHeadPtr: UnsafeMutablePointer<PrismAtomicInt64> { atomics.pointer(to: \.writeReserveHead)! }
    private var activeReadFloorPtr: UnsafeMutablePointer<PrismAtomicInt64> { atomics.pointer(to: \.activeReadFloor)! }
    private var captureAnchorBitsPtr: UnsafeMutablePointer<PrismAtomicUInt64> { atomics.pointer(to: \.captureAnchorBits)! }
    private var soundLatencyBitsPtr: UnsafeMutablePointer<PrismAtomicUInt64> { atomics.pointer(to: \.soundLatencyBits)! }
    private var rateScalePtr: UnsafeMutablePointer<PrismAtomicInt64> { atomics.pointer(to: \.rateScale)! }
    private var lastWriteFramesPtr: UnsafeMutablePointer<PrismAtomicInt64> { atomics.pointer(to: \.lastWriteFrames)! }
    private var readHeadPtr: UnsafeMutablePointer<PrismAtomicInt64> { atomics.pointer(to: \.readHead)! }
    private var trimHeadPtr: UnsafeMutablePointer<PrismAtomicInt64> { atomics.pointer(to: \.trimHead)! }
    private var clearFloorPtr: UnsafeMutablePointer<PrismAtomicInt64> { atomics.pointer(to: \.clearFloor)! }
    private var clearEpochPtr: UnsafeMutablePointer<PrismAtomicUInt64> { atomics.pointer(to: \.clearEpoch)! }
    private var extraDelayPtr: UnsafeMutablePointer<PrismAtomicInt64> { atomics.pointer(to: \.extraDelay)! }
    private var delayIncreaseEpochPtr: UnsafeMutablePointer<PrismAtomicUInt64> { atomics.pointer(to: \.delayIncreaseEpoch)! }
    private var maxObservedQuantumPtr: UnsafeMutablePointer<PrismAtomicInt64> { atomics.pointer(to: \.maxObservedQuantum)! }
    private var underrunTotalPtr: UnsafeMutablePointer<PrismAtomicUInt64> { atomics.pointer(to: \.underrunTotal)! }
    private var driftDropTotalPtr: UnsafeMutablePointer<PrismAtomicUInt64> { atomics.pointer(to: \.driftDropTotal)! }
    private var rewindTotalPtr: UnsafeMutablePointer<PrismAtomicUInt64> { atomics.pointer(to: \.rewindTotal)! }
    private var overflowTotalPtr: UnsafeMutablePointer<PrismAtomicUInt64> { atomics.pointer(to: \.overflowTotal)! }
    private var underrunBasePtr: UnsafeMutablePointer<PrismAtomicUInt64> { atomics.pointer(to: \.underrunBase)! }
    private var driftDropBasePtr: UnsafeMutablePointer<PrismAtomicUInt64> { atomics.pointer(to: \.driftDropBase)! }
    private var rewindBasePtr: UnsafeMutablePointer<PrismAtomicUInt64> { atomics.pointer(to: \.rewindBase)! }
    private var overflowBasePtr: UnsafeMutablePointer<PrismAtomicUInt64> { atomics.pointer(to: \.overflowBase)! }

    // Consumer-only state (accessed exclusively by the CoreAudio real-time reader thread).
    private var consumerClearEpoch: UInt64 = 0
    private var consumerDelayIncreaseEpoch: UInt64 = 0
    private var consumerClearFloor: Int64 = 0
    private var isPrimed = false
    /// De-zipped gain state for click-free volume drags & mute toggles (`< 0` = uninitialized).
    private var smoothedGain: Float = -1
    /// Frames played since the last `clear()`, capped at `rewindFrames`; prevents replaying stale storage.
    private var framesPlayedSinceClear = 0
    /// Producer `writeHead` observed at the most recent rewind; prevents looping on a stalled source.
    private var lastRewindWriteHead: Int64 = 0
    /// Last raw (pre-gain) stereo sample played; held during rewind crossfade when no unread frames remain.
    private var lastRawLeft: Float = 0
    private var lastRawRight: Float = 0

    // Serializes rare control-path calls (`setDelayFrames` / `clear`) — never touched by the RT reader.
    private let controlLock = NSLock()

    private static func nextPowerOfTwo(_ value: Int) -> Int {
        var p = 1
        while p < value {
            p <<= 1
        }
        return p
    }

    public init(
        capacityFrames: Int = 32768,
        prebufferFrames: Int = 512,
        // 1536/1920 (~32–40 ms at 48 kHz) balances minimal latency with USB audio jitter headroom
        maxBufferedFrames: Int = 1920,
        targetClampFrames: Int = 1536
    ) {
        let safeCap = max(capacityFrames, 1)
        self.capacityFrames = safeCap
        self.prebufferFrames = min(max(prebufferFrames, 0), safeCap)
        self.maxBufferedFrames = min(max(maxBufferedFrames, self.prebufferFrames), safeCap)
        self.targetClampFrames = min(max(targetClampFrames, 0), self.maxBufferedFrames)
        let minStorage = max(safeCap * 2, safeCap + Self.rewindFrames * 2 + 4096)
        self.storageCapacity = Self.nextPowerOfTwo(minStorage)
        self.storageMask = Int64(self.storageCapacity - 1)
        self.storage = UnsafeMutablePointer<Float>.allocate(capacity: self.storageCapacity * 2)
        self.storage.initialize(repeating: 0, count: self.storageCapacity * 2)

        self.atomics = prism_ring_atomics_alloc()
        prism_ring_store_max_clamp_release(self.atomics, Int64(self.maxBufferedFrames))
        prism_ring_store_target_clamp_release(self.atomics, Int64(self.targetClampFrames))
    }

    deinit {
        storage.deinitialize(count: storageCapacity * 2)
        storage.deallocate()
        prism_ring_atomics_free(atomics)
    }

    public var observedDeviceQuantum: Int {
        Int(prism_atomic_i64_load_acquire(maxObservedQuantumPtr))
    }

    public var currentTargetClampFrames: Int {
        let v = Int(prism_ring_load_target_clamp_acquire(atomics))
        return (v > 0 ? v : targetClampFrames) * rateScale
    }

    public var currentMaxClampFrames: Int {
        let v = Int(prism_ring_load_max_clamp_acquire(atomics))
        return (v > 0 ? v : maxBufferedFrames) * rateScale
    }

    /// Buffer limits are given in 48 kHz frames; at higher rates they are multiplied by this so they
    /// always hold the same length of sound.
    public var rateScale: Int {
        max(1, Int(prism_atomic_i64_load_acquire(rateScalePtr)))
    }

    public func setRateScale(_ scale: Int) {
        prism_atomic_i64_store_release(rateScalePtr, Int64(min(max(scale, 1), 8)))
    }

    // MARK: - Measured Sound Latency

    /// Producer thread, just before a write: when the first frame of that write was captured.
    func noteCapture(hostSeconds: Double, sampleRate: Double) {
        guard hostSeconds.isFinite, sampleRate > 0 else { return }
        let anchor = hostSeconds - Double(prism_atomic_i64_load_relaxed(writeHeadPtr)) / sampleRate
        prism_atomic_u64_store_release(captureAnchorBitsPtr, anchor.bitPattern)
    }

    /// Real-time reader thread, right after a read: when the output device takes that read's first frame.
    func noteOutput(hostSeconds: Double, frameCount: Int, sampleRate: Double) {
        let bits = prism_atomic_u64_load_acquire(captureAnchorBitsPtr)
        guard isPrimed, bits != 0, sampleRate > 0 else { return }
        let first = prism_atomic_i64_load_relaxed(readHeadPtr) - Int64(frameCount)
        let latency = hostSeconds - (Double(bitPattern: bits) + Double(first) / sampleRate)
        guard latency > 0, latency < 5 else { return }
        prism_atomic_u64_store_release(soundLatencyBitsPtr, latency.bitPattern)
    }

    /// Seconds from the card capturing a sound to the output device receiving it; 0 until known.
    var soundLatencySeconds: Double {
        Double(bitPattern: prism_atomic_u64_load_acquire(soundLatencyBitsPtr))
    }

    /// Targets are in 48 kHz frames (see `rateScale`).
    public func setAdaptiveTargets(targetClamp: Int, maxClamp: Int) {
        controlLock.lock()
        defer { controlLock.unlock() }
        let clampedMax = min(max(maxClamp, prebufferFrames), capacityFrames)
        let clampedTarget = min(max(targetClamp, prebufferFrames), clampedMax)
        let prevTarget = Int(prism_ring_load_target_clamp_acquire(atomics))
        if clampedTarget >= prevTarget {
            prism_ring_store_max_clamp_release(atomics, Int64(clampedMax))
            prism_ring_store_target_clamp_release(atomics, Int64(clampedTarget))
        } else {
            prism_ring_store_target_clamp_release(atomics, Int64(clampedTarget))
            prism_ring_store_max_clamp_release(atomics, Int64(clampedMax))
        }
    }

    public func resetAdaptiveTargets() {
        setAdaptiveTargets(targetClamp: targetClampFrames, maxClamp: maxBufferedFrames)
    }

    @inline(__always)
    private func activeLimits(extraDelay: Int) -> ActiveLimits {
        let scale = rateScale
        let rawMax = Int(prism_ring_load_max_clamp_acquire(atomics))
        let rawTarget = Int(prism_ring_load_target_clamp_acquire(atomics))
        let prebuffer = min(prebufferFrames * scale, capacityFrames)
        let baseMax = min(max((rawMax > 0 ? rawMax : maxBufferedFrames) * scale, prebuffer), capacityFrames)
        let baseTarget = min((rawTarget > 0 ? rawTarget : targetClampFrames) * scale, baseMax)
        let basePrebuffer = min(prebuffer, baseTarget)

        let q = Int(prism_atomic_i64_load_acquire(maxObservedQuantumPtr))
        if q > baseMax {
            let maxHeadroom = max(baseMax, capacityFrames - extraDelay)
            let scaledMax = min(maxHeadroom, max(q * 2, q + 512))
            let scaledTarget = min(scaledMax, max(baseTarget, (q * 3) / 2))
            let scaledPrebuffer = min(scaledTarget, max(basePrebuffer, q))
            return ActiveLimits(prebuffer: scaledPrebuffer, maxBuffered: scaledMax, targetClamp: scaledTarget)
        }
        return ActiveLimits(prebuffer: basePrebuffer, maxBuffered: baseMax, targetClamp: baseTarget)
    }

    public var bufferedFrames: Int {
        let w = prism_atomic_i64_load_acquire(writeHeadPtr)
        let r = prism_atomic_i64_load_acquire(readHeadPtr)
        let trim = prism_atomic_i64_load_acquire(trimHeadPtr)
        return max(0, Int(w - max(r, trim)))
    }

    public var diagnostics: Diagnostics {
        // Load `base` before `total` so concurrent `clear()` never produces `base > total`
        // underflow; saturating subtraction adds a defensive guard.
        let underrunBase = prism_atomic_u64_load_acquire(underrunBasePtr)
        let underrunTotal = prism_atomic_u64_load_acquire(underrunTotalPtr)
        let driftDropBase = prism_atomic_u64_load_acquire(driftDropBasePtr)
        let driftDropTotal = prism_atomic_u64_load_acquire(driftDropTotalPtr)
        let rewindBase = prism_atomic_u64_load_acquire(rewindBasePtr)
        let rewindTotal = prism_atomic_u64_load_acquire(rewindTotalPtr)
        let overflowBase = prism_atomic_u64_load_acquire(overflowBasePtr)
        let overflowTotal = prism_atomic_u64_load_acquire(overflowTotalPtr)
        return Diagnostics(
            trylockMisses: 0,
            underruns: underrunTotal >= underrunBase ? underrunTotal - underrunBase : 0,
            driftDrops: driftDropTotal >= driftDropBase ? driftDropTotal - driftDropBase : 0,
            rewindCount: rewindTotal >= rewindBase ? rewindTotal - rewindBase : 0,
            overflows: overflowTotal >= overflowBase ? overflowTotal - overflowBase : 0,
            targetClampFrames: currentTargetClampFrames,
            maxClampFrames: currentMaxClampFrames,
            observedDeviceQuantum: observedDeviceQuantum,
            captureChunkFrames: Int(prism_atomic_i64_load_acquire(lastWriteFramesPtr)),
            bufferedFrames: bufferedFrames,
            rateScale: rateScale
        )
    }

    public func setDelayFrames(_ frames: Int) {
        controlLock.lock()
        defer { controlLock.unlock() }
        let currentExtra = Int(prism_atomic_i64_load_acquire(extraDelayPtr))
        let limits = activeLimits(extraDelay: currentExtra)
        let maxExtra = max(0, capacityFrames - limits.maxBuffered - 256)
        let clamped = min(max(frames, 0), maxExtra)
        guard clamped != currentExtra else { return }
        let increased = clamped > currentExtra
        prism_atomic_i64_store_release(extraDelayPtr, Int64(clamped))
        if increased {
            _ = prism_atomic_u64_fetch_add_acq_rel(delayIncreaseEpochPtr, 1)
        } else {
            let newLimits = activeLimits(extraDelay: clamped)
            let w = prism_atomic_i64_load_acquire(writeHeadPtr)
            let r = prism_atomic_i64_load_acquire(readHeadPtr)
            let trim = prism_atomic_i64_load_acquire(trimHeadPtr)
            let effectiveRead = max(r, trim)
            let maxAllowed = Int64(newLimits.maxBuffered + clamped)
            if (w - effectiveRead) > maxAllowed {
                let targetTrim = w - Int64(newLimits.targetClamp + clamped)
                let prev = prism_atomic_i64_fetch_max_acq_rel(trimHeadPtr, targetTrim)
                if targetTrim > prev {
                    _ = prism_atomic_u64_fetch_add_acq_rel(driftDropTotalPtr, 1)
                }
            }
        }
    }

    public func clear() {
        controlLock.lock()
        defer { controlLock.unlock() }
        let w = prism_atomic_i64_load_acquire(writeHeadPtr)
        _ = prism_atomic_i64_fetch_max_acq_rel(clearFloorPtr, w)
        _ = prism_atomic_i64_fetch_max_acq_rel(trimHeadPtr, w)
        prism_atomic_i64_store_release(maxObservedQuantumPtr, 0)
        prism_atomic_i64_store_release(lastWriteFramesPtr, 0)
        prism_atomic_u64_store_release(captureAnchorBitsPtr, 0)
        prism_atomic_u64_store_release(soundLatencyBitsPtr, 0)
        prism_atomic_u64_store_release(underrunBasePtr, prism_atomic_u64_load_acquire(underrunTotalPtr))
        prism_atomic_u64_store_release(driftDropBasePtr, prism_atomic_u64_load_acquire(driftDropTotalPtr))
        prism_atomic_u64_store_release(rewindBasePtr, prism_atomic_u64_load_acquire(rewindTotalPtr))
        prism_atomic_u64_store_release(overflowBasePtr, prism_atomic_u64_load_acquire(overflowTotalPtr))
        _ = prism_atomic_u64_fetch_add_acq_rel(clearEpochPtr, 1)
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
        prism_atomic_i64_store_release(lastWriteFramesPtr, Int64(frameCount))
        let w = prism_atomic_i64_load_relaxed(writeHeadPtr)
        let r = prism_atomic_i64_load_acquire(readHeadPtr)
        let trim = prism_atomic_i64_load_acquire(trimHeadPtr)
        let effectiveRead = max(r, trim)
        // Preserve `2 * rewindFrames` behind the reader and respect any active RT read floor (Dekker guard).
        let baseSafeFloor = max(Int64(0), effectiveRead - Int64(Self.rewindFrames * 2))
        let activeFloor = prism_atomic_i64_load_acquire(activeReadFloorPtr)
        let safeFloor = min(baseSafeFloor, activeFloor)
        let used = max(Int64(0), w - safeFloor)
        let freeSpace = max(0, storageCapacity - Int(min(used, Int64(storageCapacity))))
        guard freeSpace > 0 else {
            _ = prism_atomic_u64_fetch_add_acq_rel(overflowTotalPtr, 1)
            return
        }

        let initialSkip = max(0, frameCount - freeSpace)
        var count = frameCount - initialSkip
        guard count > 0 else {
            _ = prism_atomic_u64_fetch_add_acq_rel(overflowTotalPtr, 1)
            return
        }

        // Producer/consumer overlap guard (seq_cst Dekker pair): each side publishes its own
        // active boundary before re-reading the other's, guaranteeing neither can miss the other's update.
        prism_atomic_i64_store_seq_cst(writeReserveHeadPtr, w + Int64(count))
        let activeFloor2 = prism_atomic_i64_load_seq_cst(activeReadFloorPtr)
        if activeFloor2 != Int64.max {
            let maxEnd = activeFloor2 + Int64(storageCapacity)
            if maxEnd <= w {
                count = 0
            } else {
                let allowed = Int(min(Int64(count), maxEnd - w))
                if allowed < count {
                    count = allowed
                }
            }
            if count <= 0 {
                prism_atomic_i64_store_release(writeReserveHeadPtr, w)
                _ = prism_atomic_u64_fetch_add_acq_rel(overflowTotalPtr, 1)
                return
            }
        }
        let skip = frameCount - count
        if skip > 0 {
            _ = prism_atomic_u64_fetch_add_acq_rel(overflowTotalPtr, 1)
        }
        let source = src.advanced(by: skip * 2)

        let startSlot = Int(w & storageMask)
        let first = min(count, storageCapacity - startSlot)
        (storage + startSlot * 2).update(from: source, count: first * 2)
        if first < count {
            storage.update(from: source.advanced(by: first * 2), count: (count - first) * 2)
        }

        let newW = w + Int64(count)
        prism_atomic_i64_store_release(writeHeadPtr, newW)
        prism_atomic_i64_store_release(writeReserveHeadPtr, newW)

        // Smoothly clamp drift by monotonically advancing `trimHead` when capture clock runs ahead.
        let extraDelay = Int(prism_atomic_i64_load_acquire(extraDelayPtr))
        let limits = activeLimits(extraDelay: extraDelay)
        let maxAllowed = Int64(limits.maxBuffered + extraDelay)
        let latestRead = max(prism_atomic_i64_load_acquire(readHeadPtr), prism_atomic_i64_load_acquire(trimHeadPtr))
        if (newW - latestRead) > maxAllowed {
            let targetTrim = newW - Int64(limits.targetClamp + extraDelay)
            let prev = prism_atomic_i64_fetch_max_acq_rel(trimHeadPtr, targetTrim)
            if targetTrim > prev {
                _ = prism_atomic_u64_fetch_add_acq_rel(driftDropTotalPtr, 1)
            }
        }
    }

    @inline(__always)
    private func sampleLeft(_ index: Int64) -> Float {
        storage[Int(index & storageMask) * 2]
    }

    @inline(__always)
    private func sampleRight(_ index: Int64) -> Float {
        storage[Int(index & storageMask) * 2 + 1]
    }

    private struct RewindDecision {
        let didRewind: Bool
        let oldStart: Int64
        let holdLeft: Float
        let holdRight: Float
        let readPos: Int64
        let available: Int
    }

    @inline(__always)
    private func syncControlEpochs(currentWriteHead w: Int64) {
        let currentClearEpoch = prism_atomic_u64_load_acquire(clearEpochPtr)
        if currentClearEpoch != consumerClearEpoch {
            consumerClearEpoch = currentClearEpoch
            consumerClearFloor = prism_atomic_i64_load_acquire(clearFloorPtr)
            isPrimed = false
            smoothedGain = -1
            framesPlayedSinceClear = 0
            lastRewindWriteHead = w
            lastRawLeft = 0
            lastRawRight = 0
        }

        let currentDelayEpoch = prism_atomic_u64_load_acquire(delayIncreaseEpochPtr)
        if currentDelayEpoch != consumerDelayIncreaseEpoch {
            consumerDelayIncreaseEpoch = currentDelayEpoch
            isPrimed = false
        }
    }

    /// Slow-clock rewind concealment: replay the last 512 frames with a 32-frame crossfade
    /// directly into the output buffers instead of underrunning and re-priming.
    @inline(__always)
    private func attemptSlowClockRewind(
        effectiveRead: Int64,
        available: Int,
        frameCount: Int,
        extraDelay: Int,
        writeHead w: Int64,
        writeReservedHead wReserved: Int64
    ) -> RewindDecision {
        // With a sync delay, act as soon as the reserve above that delay is used up; waiting until the
        // buffer is empty would let a slow capture clock eat the whole delay.
        if available < frameCount + extraDelay,
           capacityFrames >= Self.rewindFrames,
           available + Self.rewindFrames <= capacityFrames,
           framesPlayedSinceClear >= Self.rewindFrames,
           (w - lastRewindWriteHead) >= Int64(Self.rewindFrames) {
            let rewindStart = effectiveRead - Int64(Self.rewindFrames)
            if rewindStart >= consumerClearFloor && rewindStart >= 0 && (wReserved - rewindStart) <= Int64(storageCapacity) {
                var holdL = lastRawLeft
                var holdR = lastRawRight
                if available > 0 {
                    let lastIdx = effectiveRead + Int64(available - 1)
                    holdL = sampleLeft(lastIdx)
                    holdR = sampleRight(lastIdx)
                }
                lastRewindWriteHead = w
                _ = prism_atomic_u64_fetch_add_acq_rel(rewindTotalPtr, 1)
                return RewindDecision(
                    didRewind: true,
                    oldStart: effectiveRead,
                    holdLeft: holdL,
                    holdRight: holdR,
                    readPos: rewindStart,
                    available: available + Self.rewindFrames
                )
            }
        }
        return RewindDecision(
            didRewind: false,
            oldStart: effectiveRead,
            holdLeft: lastRawLeft,
            holdRight: lastRawRight,
            readPos: effectiveRead,
            available: available
        )
    }

    @inline(__always)
    private func renderCrossfadePrefix(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        readPos: Int64,
        fadeCount: Int,
        driftFadeCount: Int,
        driftCrossfadeOldStart: Int64,
        rewindFadeCount: Int,
        rewindOldStart: Int64,
        rewindUnread: Int,
        rewindHoldLeft: Float,
        rewindHoldRight: Float,
        targetGain: Float,
        startingGain: Float,
        needsRamp: Bool,
        rampCoeff: Float
    ) -> (peak: Float, curGain: Float) {
        var curGain = startingGain
        var peak: Float = 0
        for i in 0..<fadeCount {
            if needsRamp {
                curGain += (targetGain - curGain) * rampCoeff
            } else {
                curGain = targetGain
            }
            var rawL = sampleLeft(readPos + Int64(i))
            var rawR = sampleRight(readPos + Int64(i))

            if i < driftFadeCount {
                let t = Float(i) / Float(driftFadeCount)
                let oneMinusT = 1.0 - t
                let oldL = sampleLeft(driftCrossfadeOldStart + Int64(i))
                let oldR = sampleRight(driftCrossfadeOldStart + Int64(i))
                rawL = oldL * oneMinusT + rawL * t
                rawR = oldR * oneMinusT + rawR * t
            } else {
                let t = Float(i) / Float(rewindFadeCount)
                let oneMinusT = 1.0 - t
                let fromL: Float
                let fromR: Float
                if i < rewindUnread {
                    fromL = sampleLeft(rewindOldStart + Int64(i))
                    fromR = sampleRight(rewindOldStart + Int64(i))
                } else {
                    fromL = rewindHoldLeft
                    fromR = rewindHoldRight
                }
                rawL = fromL * oneMinusT + rawL * t
                rawR = fromR * oneMinusT + rawR * t
            }

            let l = Self.softLimit(rawL * curGain)
            let rOut = Self.softLimit(rawR * curGain)
            left[i] = l
            right[i] = rOut
            let absMax = max(abs(l), abs(rOut))
            if absMax > peak { peak = absMax }
        }
        return (peak, curGain)
    }

    @inline(__always)
    private func applyUnderrunFadeOut(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        toRead: Int,
        frameCount: Int
    ) {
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
        _ = prism_atomic_u64_fetch_add_acq_rel(underrunTotalPtr, 1)
    }

    /// Reads `frameCount` stereo frames into separate left/right buffers, applying gain.
    /// Returns the peak amplitude encountered. Wait-free (zero locks, zero spinning, zero allocations).
    @discardableResult
    public func readNonInterleaved(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frameCount: Int,
        gain: Float
    ) -> Float {
        guard frameCount > 0 else { return 0 }

        // Producer/consumer overlap guard (seq_cst Dekker pair): publish our active read/rewind
        // floor before sampling the write horizon so the writer never overwrites live slots.
        let r = prism_atomic_i64_load_relaxed(readHeadPtr)
        let guardFloor = max(Int64(0), r - Int64(Self.rewindFrames))
        prism_atomic_i64_store_seq_cst(activeReadFloorPtr, guardFloor)
        defer { prism_atomic_i64_store_release(activeReadFloorPtr, Int64.max) }

        let wReserved = prism_atomic_i64_load_seq_cst(writeReserveHeadPtr)
        let w = prism_atomic_i64_load_acquire(writeHeadPtr)
        syncControlEpochs(currentWriteHead: w)

        if Int64(frameCount) > prism_atomic_i64_load_relaxed(maxObservedQuantumPtr) {
            _ = prism_atomic_i64_fetch_max_acq_rel(maxObservedQuantumPtr, Int64(frameCount))
        }

        let extraDelay = Int(prism_atomic_i64_load_acquire(extraDelayPtr))
        let limits = activeLimits(extraDelay: extraDelay)
        let trim = prism_atomic_i64_load_acquire(trimHeadPtr)
        let effectiveRead = max(r, trim)
        // Defensive guard: if writer somehow lapped `effectiveRead`, skip stale slots cleanly.
        if (wReserved - effectiveRead) > Int64(storageCapacity) {
            prism_atomic_i64_store_release(readHeadPtr, max(effectiveRead, w))
            isPrimed = false
            left.update(repeating: 0, count: frameCount)
            right.update(repeating: 0, count: frameCount)
            return 0
        }
        let available = max(0, Int(w - effectiveRead))

        if !isPrimed {
            guard available >= limits.prebuffer + extraDelay else {
                // Keep readHead synchronized with clear/trim floor while waiting to prime.
                if effectiveRead > r {
                    prism_atomic_i64_store_release(readHeadPtr, effectiveRead)
                }
                left.update(repeating: 0, count: frameCount)
                right.update(repeating: 0, count: frameCount)
                return 0
            }
            isPrimed = true
        }

        var driftCrossfadeOldStart: Int64 = -1
        if trim > r && isPrimed && (wReserved - r) <= Int64(storageCapacity) && r >= consumerClearFloor {
            driftCrossfadeOldStart = r
        }

        let rewind = attemptSlowClockRewind(
            effectiveRead: effectiveRead,
            available: available,
            frameCount: frameCount,
            extraDelay: extraDelay,
            writeHead: w,
            writeReservedHead: wReserved
        )
        let readPos = rewind.readPos

        let toRead = min(frameCount, rewind.available)
        if smoothedGain < 0 {
            smoothedGain = gain
        }
        let rampCoeff: Float = 0.005 // ~4 ms de-zipping ramp at 48 kHz
        let needsRamp = abs(gain - smoothedGain) > 0.0001

        let driftFadeCount = (driftCrossfadeOldStart >= 0 && !rewind.didRewind)
            ? min(Self.driftCrossfadeFrames, toRead)
            : 0
        let rewindFadeCount = rewind.didRewind
            ? min(Self.rewindCrossfadeFrames, toRead)
            : 0
        let fadeCount = max(driftFadeCount, rewindFadeCount)

        // Phase A: crossfade prefix (at most 32 frames on drift clamp or rewind).
        var (peak, curGain) = renderCrossfadePrefix(
            left: left,
            right: right,
            readPos: readPos,
            fadeCount: fadeCount,
            driftFadeCount: driftFadeCount,
            driftCrossfadeOldStart: driftCrossfadeOldStart,
            rewindFadeCount: rewindFadeCount,
            rewindOldStart: rewind.oldStart,
            rewindUnread: available,
            rewindHoldLeft: rewind.holdLeft,
            rewindHoldRight: rewind.holdRight,
            targetGain: gain,
            startingGain: smoothedGain,
            needsRamp: needsRamp,
            rampCoeff: rampCoeff
        )

        // Phase B: steady-state contiguous pointer runs (zero masking or crossfade branches).
        var out = fadeCount
        while out < toRead {
            let slot = Int((readPos + Int64(out)) & storageMask)
            let run = min(toRead - out, storageCapacity - slot)
            var src = storage + slot * 2
            if needsRamp {
                for i in out..<(out + run) {
                    curGain += (gain - curGain) * rampCoeff
                    let l = Self.softLimit(src[0] * curGain)
                    let rOut = Self.softLimit(src[1] * curGain)
                    left[i] = l
                    right[i] = rOut
                    let absMax = max(abs(l), abs(rOut))
                    if absMax > peak { peak = absMax }
                    src += 2
                }
            } else {
                curGain = gain
                for i in out..<(out + run) {
                    let l = Self.softLimit(src[0] * curGain)
                    let rOut = Self.softLimit(src[1] * curGain)
                    left[i] = l
                    right[i] = rOut
                    let absMax = max(abs(l), abs(rOut))
                    if absMax > peak { peak = absMax }
                    src += 2
                }
            }
            out += run
        }
        smoothedGain = abs(gain - curGain) < 0.0001 ? gain : curGain

        let newReadPos = readPos + Int64(toRead)
        if toRead > 0 {
            let lastIdx = newReadPos - 1
            lastRawLeft = sampleLeft(lastIdx)
            lastRawRight = sampleRight(lastIdx)
            if framesPlayedSinceClear < Self.rewindFrames {
                framesPlayedSinceClear = min(Self.rewindFrames, framesPlayedSinceClear + toRead)
            }
        }

        if toRead < frameCount {
            applyUnderrunFadeOut(left: left, right: right, toRead: toRead, frameCount: frameCount)
        }

        prism_atomic_i64_store_release(readHeadPtr, newReadPos)
        return min(peak, 1.0)
    }
}

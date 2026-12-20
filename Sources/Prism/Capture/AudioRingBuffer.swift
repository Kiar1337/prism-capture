import Foundation
import os

/// Low-latency stereo circular buffer with jitter prebuffering and smooth drift clamping.
///
/// The reader runs on CoreAudio's real-time render thread and never blocks indefinitely: it takes
/// the lock via `os_unfair_lock_trylock` with a bounded 100 µs retry budget (< 1% of a 10.7 ms
/// audio quantum) and outputs silence for that cycle if the writer still holds the lock. The lock
/// is an `os_unfair_lock` (priority-donating), and the writer's critical section is a bounded copy.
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
    /// Dynamic active limits: equal to the configured defaults at 44.1/48 kHz, and scaled up
    /// only if CoreAudio requests an output quantum larger than `maxBufferedFrames` (e.g. 192 kHz).
    private var activePrebufferFrames: Int
    private var activeMaxBufferedFrames: Int
    private var activeTargetClampFrames: Int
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
        // 1536/1920 (~32–40 ms at 48 kHz) balances minimal latency with USB audio jitter headroom
        maxBufferedFrames: Int = 1920,
        targetClampFrames: Int = 1536
    ) {
        let safeCap = max(capacityFrames, 1)
        self.capacityFrames = safeCap
        self.prebufferFrames = min(max(prebufferFrames, 0), safeCap)
        self.maxBufferedFrames = min(max(maxBufferedFrames, self.prebufferFrames), safeCap)
        self.targetClampFrames = min(max(targetClampFrames, 0), self.maxBufferedFrames)
        self.activePrebufferFrames = self.prebufferFrames
        self.activeMaxBufferedFrames = self.maxBufferedFrames
        self.activeTargetClampFrames = self.targetClampFrames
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
        let maxExtra = max(0, capacityFrames - activeMaxBufferedFrames - 256)
        let clamped = min(max(frames, 0), maxExtra)
        guard clamped != extraDelayFrames else { return }
        let increased = clamped > extraDelayFrames
        extraDelayFrames = clamped
        if increased {
            // Pause output briefly while the ring accumulates the requested delay cleanly.
            isPrimed = false
        } else {
            clampDriftLocked(
                maxBuffered: activeMaxBufferedFrames + extraDelayFrames,
                target: activeTargetClampFrames + extraDelayFrames
            )
        }
    }

    public func clear() {
        lock()
        writeIndex = 0
        readIndex = 0
        availableFrames = 0
        activePrebufferFrames = prebufferFrames
        activeMaxBufferedFrames = maxBufferedFrames
        activeTargetClampFrames = targetClampFrames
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

        if !isPrimed && availableFrames >= activePrebufferFrames + extraDelayFrames {
            isPrimed = true
        }
        // Smoothly clamp drift if capture clock runs ahead of CoreAudio
        clampDriftLocked(
            maxBuffered: activeMaxBufferedFrames + extraDelayFrames,
            target: activeTargetClampFrames + extraDelayFrames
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

        // Scale ring limits up ONLY when the output hardware requests buffers larger than our
        // 48 kHz low-latency cap (e.g. >1920-frame quanta at 192 kHz), keeping 44.1/48 kHz untouched.
        if frameCount > activeMaxBufferedFrames {
            let maxHeadroom = max(activeMaxBufferedFrames, capacityFrames - extraDelayFrames)
            let scaledMax = min(maxHeadroom, max(frameCount * 2, frameCount + 512))
            let scaledTarget = min(scaledMax, max(targetClampFrames, (frameCount * 3) / 2))
            let scaledPrebuffer = min(scaledTarget, max(prebufferFrames, frameCount))
            activeMaxBufferedFrames = scaledMax
            activeTargetClampFrames = scaledTarget
            activePrebufferFrames = scaledPrebuffer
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

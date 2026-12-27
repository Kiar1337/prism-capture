import CoreAudio
import Foundation
import Testing
@testable import Prism

extension PrismTests {
    @Test("Audio device auto-matching pairs USB-C capture card audio")
    @MainActor
    func audioDeviceMatching() {
        let video = VideoDeviceOption(
            id: "cam-link-video",
            localizedName: "Elgato Cam Link 4K",
            manufacturer: "Elgato",
            isExternal: true,
            usbLink: USBLinkInfo.from(rawSpeed: 3),
            formats: []
        )
        let audioDevices = [
            AudioDeviceOption(id: "builtin-mic", localizedName: "MacBook Pro Microphone", manufacturer: "Apple"),
            AudioDeviceOption(id: "cam-link-audio", localizedName: "Cam Link 4K Audio", manufacturer: "Elgato")
        ]

        let matched = CaptureEngine.matchAudioDevice(for: video, in: audioDevices)
        #expect(matched?.id == "cam-link-audio")
    }

    @Test("AudioRingBuffer clamps drift and reads stereo frames cleanly")
    func audioRingBufferDriftClamping() {
        let ring = AudioRingBuffer(
            capacityFrames: 2048,
            prebufferFrames: 10,
            maxBufferedFrames: 512,
            targetClampFrames: 128
        )
        let inputFrames = 600
        let interleaved = (0..<(inputFrames * 2)).map { Float($0 % 2 == 0 ? 0.5 : -0.5) }

        interleaved.withUnsafeBufferPointer { ptr in
            ring.writeInterleavedStereo(from: ptr.baseAddress!, frameCount: inputFrames)
        }

        // Since 600 > maxBufferedFrames (512), it should clamp down to 128 frames
        #expect(ring.bufferedFrames == 128)
        #expect(ring.diagnostics.bufferedFrames == ring.bufferedFrames)

        var left = [Float](repeating: 0, count: 64)
        var right = [Float](repeating: 0, count: 64)
        let peak = left.withUnsafeMutableBufferPointer { lPtr in
            right.withUnsafeMutableBufferPointer { rPtr in
                ring.readNonInterleaved(
                    left: lPtr.baseAddress!,
                    right: rPtr.baseAddress!,
                    frameCount: 64,
                    gain: 1.0
                )
            }
        }

        #expect(ring.bufferedFrames == 64)
        #expect(abs(peak - 0.5) < 0.001)
        #expect(abs(left[0] - 0.5) < 0.001) // Crossfaded drift clamp preserves continuous amplitude without dipping to silence
        #expect(abs(left[32] - 0.5) < 0.001)
        #expect(abs(right[32] + 0.5) < 0.001)
    }

    @Test("Audio auto-matching excludes USB headsets/microphones and matches card vendor")
    @MainActor
    func audioDeviceMatchingSafety() {
        let genericCapture = VideoDeviceOption(
            id: "vid-1",
            localizedName: "UltraHD Video Grabber",
            manufacturer: "Elgato Systems",
            isExternal: true,
            usbLink: USBLinkInfo(speedTier: .superSpeed, label: "USB 3.0", isBottleneckedFor1080p60: false),
            formats: []
        )

        let usbHeadset = AudioDeviceOption(
            id: "aud-headset",
            localizedName: "USB Gaming Headset Microphone",
            manufacturer: "Logitech"
        )
        let vendorAudio = AudioDeviceOption(
            id: "aud-elgato",
            localizedName: "Digital HDMI Input",
            manufacturer: "Elgato Systems"
        )

        let matched = CaptureEngine.matchAudioDevice(for: genericCapture, in: [usbHeadset, vendorAudio])
        #expect(matched?.id == "aud-elgato")

        // When only a USB headset/mic exists, generic external video fallback must not latch onto it
        let noMatch = CaptureEngine.matchAudioDevice(for: genericCapture, in: [usbHeadset])
        #expect(noMatch == nil)
    }

    @Test("Audio auto-matching prefers the same USB device and never a same-brand microphone")
    @MainActor
    func audioMatchingPrefersSameUSBDevice() {
        let camLink = VideoDeviceOption(
            id: "0x142000000fd9007b",
            localizedName: "Elgato Cam Link 4K",
            manufacturer: "Elgato",
            isExternal: true,
            usbLink: nil,
            formats: []
        )
        let wave = AudioDeviceOption(id: "AppleUSBAudioEngine:Elgato:Wave:3:0x21100000:1", localizedName: "Elgato Wave:3", manufacturer: "Elgato")
        let brandMic = AudioDeviceOption(id: "brand-mic", localizedName: "Elgato Microphone", manufacturer: "Elgato")
        let cardAudio = AudioDeviceOption(id: "AppleUSBAudioEngine:Elgato:Cam Link 4K:0x14200000:2", localizedName: "Cam Link 4K", manufacturer: "Elgato")

        // Same locationID wins even though the microphones are listed first.
        #expect(CaptureEngine.matchAudioDevice(for: camLink, in: [wave, brandMic, cardAudio])?.id == cardAudio.id)
        // With only microphones from the same brand, nothing is matched.
        #expect(CaptureEngine.matchAudioDevice(for: camLink, in: [wave, brandMic]) == nil)

        // macOS leaves out leading zeros in both IDs.
        let lowBus = VideoDeviceOption(
            id: "0x21000000fd9007b", localizedName: "Game Card", manufacturer: "unknown",
            isExternal: true, usbLink: nil, formats: []
        )
        let otherCard = AudioDeviceOption(id: "AppleUSBAudioEngine:Maker:HDMI Capture:1100000:3", localizedName: "HDMI Capture", manufacturer: "Maker")
        let sameCard = AudioDeviceOption(id: "AppleUSBAudioEngine:Maker:Digital Input:2100000:3", localizedName: "Digital Input", manufacturer: "Maker")
        #expect(CaptureEngine.matchAudioDevice(for: lowBus, in: [otherCard, sameCard])?.id == sameCard.id)
    }

    @Test("PCM audio conversion handles packed/container Int24, mono Int16, bounds checks, and big-endian rejection")
    func pcmAudioConversionFormatsAndBounds() {
        var out: [Float] = []

        // 1) Packed 24-bit little-endian interleaved stereo (-0.5 on L = -4194304 = 0xC00000, +0.25 on R = +2097152 = 0x200000)
        var packedBytes: [UInt8] = [
            0x00, 0x00, 0xC0, // L0
            0x00, 0x00, 0x20, // R0
            0x00, 0x00, 0x40, // L1 (+0.5)
            0xFF, 0xFF, 0x7F  // R1 (~+1.0)
        ]
        let packedASBD = AudioStreamBasicDescription(
            mSampleRate: 48000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 6,
            mFramesPerPacket: 1,
            mBytesPerFrame: 6,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 24,
            mReserved: 0
        )
        let okPacked = packedBytes.withUnsafeMutableBytes { raw -> Bool in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            )
            return withUnsafeMutablePointer(to: &list) { ptr in
                AudioEngine.convertPCMToStereoFloat(
                    abl: UnsafeMutableAudioBufferListPointer(ptr),
                    asbd: packedASBD,
                    frameCount: 2,
                    into: &out
                )
            }
        }
        #expect(okPacked)
        #expect(abs(out[0] - (-0.5)) < 0.001)
        #expect(abs(out[1] - 0.25) < 0.001)
        #expect(abs(out[2] - 0.5) < 0.001)
        #expect(out[3] > 0.999 && out[3] <= 1.0)

        // 2) Undersized buffer rejected safely without out-of-bounds read
        let rejectedShort = packedBytes.withUnsafeMutableBytes { raw -> Bool in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: 6, mData: raw.baseAddress)
            )
            return withUnsafeMutablePointer(to: &list) { ptr in
                AudioEngine.convertPCMToStereoFloat(
                    abl: UnsafeMutableAudioBufferListPointer(ptr),
                    asbd: packedASBD,
                    frameCount: 2,
                    into: &out
                )
            }
        }
        #expect(!rejectedShort)

        // 3) 24-bit aligned-low inside 32-bit container (mono -> stereo duplication)
        var int24Container: [Int32] = [-4_194_304, 2_097_152]
        let containerASBD = AudioStreamBasicDescription(
            mSampleRate: 48000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 24,
            mReserved: 0
        )
        let okContainer = int24Container.withUnsafeMutableBytes { raw -> Bool in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            )
            return withUnsafeMutablePointer(to: &list) { ptr in
                AudioEngine.convertPCMToStereoFloat(
                    abl: UnsafeMutableAudioBufferListPointer(ptr),
                    asbd: containerASBD,
                    frameCount: 2,
                    into: &out
                )
            }
        }
        #expect(okContainer)
        #expect(abs(out[0] - (-0.5)) < 0.001 && abs(out[1] - (-0.5)) < 0.001)
        #expect(abs(out[2] - 0.25) < 0.001 && abs(out[3] - 0.25) < 0.001)

        // 4) Big-endian LPCM rejected cleanly
        var bigEndianASBD = packedASBD
        bigEndianASBD.mFormatFlags |= kAudioFormatFlagIsBigEndian
        let okBE = packedBytes.withUnsafeMutableBytes { raw -> Bool in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            )
            return withUnsafeMutablePointer(to: &list) { ptr in
                AudioEngine.convertPCMToStereoFloat(
                    abl: UnsafeMutableAudioBufferListPointer(ptr),
                    asbd: bigEndianASBD,
                    frameCount: 2,
                    into: &out
                )
            }
        }
        #expect(!okBE)
    }

    @Test("AudioRingBuffer honors configurable sync delay frames and persists audioDelayMs")
    func audioSyncDelayOffset() throws {
        let ring = AudioRingBuffer(
            capacityFrames: 8192,
            prebufferFrames: 64,
            maxBufferedFrames: 512,
            targetClampFrames: 128
        )
        ring.setDelayFrames(256) // effective prebuffer = 320 frames

        let chunk = [Float](repeating: 0.4, count: 128 * 2)
        chunk.withUnsafeBufferPointer { ptr in
            ring.writeInterleavedStereo(from: ptr.baseAddress!, frameCount: 128)
        }

        // Only 128 frames written (< 320 effective prebuffer) -> output stays silent while priming
        var left = [Float](repeating: 1, count: 64)
        var right = [Float](repeating: 1, count: 64)
        let silentPeak = left.withUnsafeMutableBufferPointer { lPtr in
            right.withUnsafeMutableBufferPointer { rPtr in
                ring.readNonInterleaved(left: lPtr.baseAddress!, right: rPtr.baseAddress!, frameCount: 64, gain: 1.0)
            }
        }
        #expect(silentPeak == 0)

        // Write 256 more frames (total 384 >= 320) -> now primed and plays smoothly
        chunk.withUnsafeBufferPointer { ptr in
            ring.writeInterleavedStereo(from: ptr.baseAddress!, frameCount: 128)
            ring.writeInterleavedStereo(from: ptr.baseAddress!, frameCount: 128)
        }
        let activePeak = left.withUnsafeMutableBufferPointer { lPtr in
            right.withUnsafeMutableBufferPointer { rPtr in
                ring.readNonInterleaved(left: lPtr.baseAddress!, right: rPtr.baseAddress!, frameCount: 64, gain: 1.0)
            }
        }
        #expect(abs(activePeak - 0.4) < 0.001)

        // Preferences persistence round-trip
        var prefs = AppPreferences()
        prefs.audioDelayMs = 45
        prefs.display.scalingMode = .integer
        let encoded = try JSONEncoder().encode(prefs)
        let decoded = try JSONDecoder().decode(AppPreferences.self, from: encoded)
        #expect(decoded.audioDelayMs == 45)
        #expect(decoded.display.scalingMode == .integer)
    }

    @Test("Stress & edge cases: AudioRingBuffer & PCM converter survive NaN/Inf poisoning, overflow frameCounts, and concurrent stress")
    func stressAudioPoisoningAndConcurrency() async {
        // 1. NaN, +Inf, -Inf, and huge amplitude samples at muted (0.0), unity (1.0), and 200% boost (2.0)
        let ring = AudioRingBuffer(capacityFrames: 4096, prebufferFrames: 64, maxBufferedFrames: 1024, targetClampFrames: 256)
        var poisoned = [Float](repeating: 0, count: 512 * 2)
        for i in 0..<512 {
            switch i % 6 {
            case 0: poisoned[i * 2] = .nan; poisoned[i * 2 + 1] = .signalingNaN
            case 1: poisoned[i * 2] = .infinity; poisoned[i * 2 + 1] = -.infinity
            case 2: poisoned[i * 2] = 1e20; poisoned[i * 2 + 1] = -1e20
            case 3: poisoned[i * 2] = .leastNonzeroMagnitude; poisoned[i * 2 + 1] = -.leastNonzeroMagnitude
            case 4: poisoned[i * 2] = 0.99; poisoned[i * 2 + 1] = -0.99
            default: poisoned[i * 2] = 0.5; poisoned[i * 2 + 1] = -0.5
            }
        }

        for gain: Float in [0.0, 1.0, 2.0] {
            ring.clear()
            poisoned.withUnsafeBufferPointer { ptr in
                ring.writeInterleavedStereo(from: ptr.baseAddress!, frameCount: 512)
            }
            var left = [Float](repeating: .nan, count: 256)
            var right = [Float](repeating: .nan, count: 256)
            let peak = ring.readNonInterleaved(left: &left, right: &right, frameCount: 256, gain: gain)
            #expect(peak.isFinite && peak >= 0 && peak <= 1.0)
            for i in 0..<256 {
                #expect(left[i].isFinite && abs(left[i]) <= 1.0)
                #expect(right[i].isFinite && abs(right[i]) <= 1.0)
            }
        }

        // 2. Degenerate ring buffer config clamps cleanly without crashing
        let tinyRing = AudioRingBuffer(capacityFrames: 0, prebufferFrames: 999, maxBufferedFrames: 999, targetClampFrames: 999)
        var oneFrame: [Float] = [0.5, -0.5]
        tinyRing.writeInterleavedStereo(from: &oneFrame, frameCount: 1)
        var outL: [Float] = [0]
        var outR: [Float] = [0]
        _ = tinyRing.readNonInterleaved(left: &outL, right: &outR, frameCount: 1, gain: 1.0)
        #expect(outL[0].isFinite && outR[0].isFinite)

        // 3. Malformed PCM inputs (overflowing frameCount, zero channels, truncated byte size) must not OOM or crash
        var tinyPCM: [Int16] = [100, -100, 200, -200]
        var dest: [Float] = []
        tinyPCM.withUnsafeMutableBytes { raw in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            )
            let abl = UnsafeMutableAudioBufferListPointer(&list)
            var asbd = AudioStreamBasicDescription(
                mSampleRate: 48000,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 4,
                mFramesPerPacket: 1,
                mBytesPerFrame: 4,
                mChannelsPerFrame: 2,
                mBitsPerChannel: 16,
                mReserved: 0
            )
            // Overflowing / absurd frameCount must fail bounds check BEFORE allocating `dest`
            #expect(!AudioEngine.convertPCMToStereoFloat(abl: abl, asbd: asbd, frameCount: Int.max / 2, into: &dest))
            #expect(dest.isEmpty)
            #expect(!AudioEngine.convertPCMToStereoFloat(abl: abl, asbd: asbd, frameCount: 100_000, into: &dest))
            #expect(dest.isEmpty)
            // Zero channels rejected
            asbd.mChannelsPerFrame = 0
            #expect(!AudioEngine.convertPCMToStereoFloat(abl: abl, asbd: asbd, frameCount: 1, into: &dest))
        }

        // 4. AudioEngine non-finite volume clamping
        let audioEngine = AudioEngine()
        audioEngine.volume = .nan
        #expect(audioEngine.volume == 1.0)
        audioEngine.volume = .infinity
        #expect(audioEngine.volume == 1.0)
        audioEngine.volume = -10.0
        #expect(audioEngine.volume == 0.0)
        audioEngine.volume = 5.0
        #expect(audioEngine.volume == 2.0)

        // 5. Concurrent writer + reader + delay-changer stress test
        let stressRing = AudioRingBuffer()
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                let chunk = [Float](repeating: 0.25, count: 256 * 2)
                for _ in 0..<400 {
                    chunk.withUnsafeBufferPointer { ptr in
                        stressRing.writeInterleavedStereo(from: ptr.baseAddress!, frameCount: 256)
                    }
                }
                return true
            }
            group.addTask {
                var l = [Float](repeating: 0, count: 256)
                var r = [Float](repeating: 0, count: 256)
                for i in 0..<400 {
                    let g: Float = (i % 7 == 0) ? 0.0 : 1.5
                    let p = stressRing.readNonInterleaved(left: &l, right: &r, frameCount: 256, gain: g)
                    if !p.isFinite { return false }
                }
                return true
            }
            group.addTask {
                for i in 0..<100 {
                    stressRing.setDelayFrames((i % 5) * 2400)
                    if i % 25 == 0 { stressRing.clear() }
                }
                return true
            }
            for await ok in group {
                #expect(ok)
            }
        }
        #expect(stressRing.diagnostics.trylockMisses == 0)
    }
}

/// The same as `SimulationActor`, on a second thread so that both can run at once.
@globalActor
actor AudioSimulationActor {
    static let shared = AudioSimulationActor()
    private let queue = DispatchSerialQueue(label: "com.prism.tests.audio-simulations")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
}

@AudioSimulationActor
@Suite("Prism Audio Long-Running Simulation Tests", .timeLimit(.minutes(5)))
struct AudioSimulationTests {
    @Test("AudioRingBuffer defaults to 1536/1920 for lowest latency and conceals slow-clock drift without clicks")
    func audioRingBufferSlowClockRewindConcealment() {
        // Verify R2 defaults: maxBufferedFrames = 1920, targetClampFrames = 1536.
        do {
            let defaultRing = AudioRingBuffer()
            let buf1920 = [Float](repeating: 0.25, count: 1920 * 2)
            buf1920.withUnsafeBufferPointer { ptr in
                defaultRing.writeInterleavedStereo(from: ptr.baseAddress!, frameCount: 1920)
            }
            #expect(defaultRing.bufferedFrames == 1920)
            #expect(defaultRing.diagnostics.driftDrops == 0)

            let oneFrame: [Float] = [0.25, 0.25]
            oneFrame.withUnsafeBufferPointer { ptr in
                defaultRing.writeInterleavedStereo(from: ptr.baseAddress!, frameCount: 1)
            }
            #expect(defaultRing.bufferedFrames == 1536)
            #expect(defaultRing.diagnostics.driftDrops == 1)
        }

        // Deterministic 30-minute simulation at -100 ppm and -300 ppm (1024-frame writes, 512-frame reads).
        // 440 Hz and 2500 Hz at 48 kHz are jointly periodic every lcm(1200, 480) = 2400 frames, so a
        // precomputed table of 2400 + 1024 interleaved frames gives the exact continuous waveform with
        // zero per-frame sin() overhead in debug builds.
        let sampleRate = 48_000.0
        let writeFrames = 1024
        let readFrames = 512
        let periodFrames = 2400
        let omega1 = 2.0 * Double.pi * 440.0 / sampleRate
        let omega2 = 2.0 * Double.pi * 2500.0 / sampleRate
        var toneTable = [Float](repeating: 0, count: (periodFrames + writeFrames) * 2)
        for i in 0..<(periodFrames + writeFrames) {
            let n = Double(i % periodFrames)
            let s = Float(0.5 * sin(omega1 * n) + 0.1 * sin(omega2 * n))
            toneTable[i * 2] = s
            toneTable[i * 2 + 1] = s
        }

        // Run a fast representative window by default (~10 min at -100 ppm / ~5 min at -300 ppm)
        // and the full 30-minute marathon for both rates under PRISM_SOAK=1.
        let isSoak = ProcessInfo.processInfo.environment["PRISM_SOAK"] != nil
        let scenarios: [(ppm: Double, durationSeconds: Double)] = [
            (-100.0, isSoak ? 1800.0 : 600.0),
            (-300.0, isSoak ? 1800.0 : 300.0)
        ]

        for (ppm, durationSeconds) in scenarios {
            let ring = AudioRingBuffer()
            let readerInterval = Double(readFrames) / sampleRate
            let writerInterval = (Double(writeFrames) / sampleRate) / (1.0 + ppm * 1e-6)

            var left = [Float](repeating: 0, count: readFrames)
            var right = [Float](repeating: 0, count: readFrames)
            var tableOffset = 0

            toneTable.withUnsafeBufferPointer { tonePtr in
                let toneBase = tonePtr.baseAddress!
                left.withUnsafeMutableBufferPointer { lPtr in
                    right.withUnsafeMutableBufferPointer { rPtr in
                        let lBase = lPtr.baseAddress!
                        let rBase = rPtr.baseAddress!

                        // Prime the ring with an initial write at t = 0.
                        ring.writeInterleavedStereo(from: toneBase, frameCount: writeFrames)
                        tableOffset = writeFrames % periodFrames

                        var nextWriteTime = writerInterval
                        var nextReadTime = readerInterval
                        var hasPrevSample = false
                        var prevL: Float = 0
                        var maxStep: Float = 0
                        var lastRewindCount: UInt64 = 0

                        while nextReadTime <= durationSeconds {
                            if nextWriteTime <= nextReadTime {
                                ring.writeInterleavedStereo(from: toneBase.advanced(by: tableOffset * 2), frameCount: writeFrames)
                                tableOffset += writeFrames
                                if tableOffset >= periodFrames { tableOffset -= periodFrames }
                                nextWriteTime += writerInterval
                            } else {
                                _ = ring.readNonInterleaved(
                                    left: lBase,
                                    right: rBase,
                                    frameCount: readFrames,
                                    gain: 1.0
                                )
                                // Always check the quantum boundary step, and scan the full quantum on
                                // rewinds (plus the first few quanta) to keep debug test runtime fast.
                                let curRewinds = ring.diagnostics.rewindCount
                                if hasPrevSample {
                                    let boundaryStep = abs(lBase[0] - prevL)
                                    if boundaryStep > maxStep { maxStep = boundaryStep }
                                } else {
                                    hasPrevSample = true
                                }
                                if curRewinds != lastRewindCount {
                                    lastRewindCount = curRewinds
                                    var p = lBase[0]
                                    for i in 1..<readFrames {
                                        let v = lBase[i]
                                        let step = abs(v - p)
                                        if step > maxStep { maxStep = step }
                                        p = v
                                    }
                                }
                                prevL = lBase[readFrames - 1]
                                nextReadTime += readerInterval
                            }
                        }

                        let diag = ring.diagnostics
                        #expect(diag.underruns == 0, "Expected 0 underruns at \(ppm) ppm, got \(diag.underruns)")
                        #expect(diag.rewindCount > 0, "Expected rewinds at \(ppm) ppm")
                        #expect(maxStep <= 0.08, "Expected smooth crossfade step <= 0.08 at \(ppm) ppm, got \(maxStep)")
                    }
                }
            }
        }
    }
}

extension PrismTests {
    @Test("AudioRingBuffer rewinds at most once on stall and never rewinds across clear()")
    func audioRingBufferRewindStallAndClearGuards() {
        let readFrames = 512
        var left = [Float](repeating: 0, count: readFrames)
        var right = [Float](repeating: 0, count: readFrames)

        // 1. Stall guard: stop writing for 3 simulated seconds -> exactly 1 rewind, then silence.
        do {
            let ring = AudioRingBuffer()
            let initial = [Float](repeating: 0.4, count: 1024 * 2)
            initial.withUnsafeBufferPointer { ptr in
                ring.writeInterleavedStereo(from: ptr.baseAddress!, frameCount: 1024)
            }

            // Read 1024 frames (2 reads) so the ring is drained after >= 512 played frames.
            for _ in 0..<2 {
                left.withUnsafeMutableBufferPointer { lPtr in
                    right.withUnsafeMutableBufferPointer { rPtr in
                        _ = ring.readNonInterleaved(left: lPtr.baseAddress!, right: rPtr.baseAddress!, frameCount: readFrames, gain: 1.0)
                    }
                }
            }
            #expect(ring.diagnostics.rewindCount == 0)
            #expect(ring.diagnostics.underruns == 0)

            // Simulate 3 seconds of stalled source (no writes).
            let stallReads = Int(3.0 * 48_000.0 / Double(readFrames))
            var silentReadsAfterUnderrun = 0
            for idx in 0..<stallReads {
                let peak = left.withUnsafeMutableBufferPointer { lPtr in
                    right.withUnsafeMutableBufferPointer { rPtr in
                        ring.readNonInterleaved(left: lPtr.baseAddress!, right: rPtr.baseAddress!, frameCount: readFrames, gain: 1.0)
                    }
                }
                if idx == 0 {
                    // First starved read performs the single allowed rewind.
                    #expect(peak > 0.1)
                } else {
                    // Subsequent reads must be pure silence (never loop).
                    #expect(peak == 0)
                    #expect(left.allSatisfy { $0 == 0 })
                    #expect(right.allSatisfy { $0 == 0 })
                    silentReadsAfterUnderrun += 1
                }
            }
            #expect(silentReadsAfterUnderrun == stallReads - 1)
            #expect(ring.diagnostics.rewindCount == 1)
            #expect(ring.diagnostics.underruns == 1)
        }

        // 2. Clear guard: clear() followed by a starved read before 512 played frames must not rewind.
        do {
            let ring = AudioRingBuffer()
            let stale = [Float](repeating: 0.9, count: 1024 * 2)
            stale.withUnsafeBufferPointer { ptr in
                ring.writeInterleavedStereo(from: ptr.baseAddress!, frameCount: 1024)
            }
            left.withUnsafeMutableBufferPointer { lPtr in
                right.withUnsafeMutableBufferPointer { rPtr in
                    _ = ring.readNonInterleaved(left: lPtr.baseAddress!, right: rPtr.baseAddress!, frameCount: readFrames, gain: 1.0)
                }
            }

            ring.clear()
            #expect(ring.diagnostics.rewindCount == 0)

            // Prime with 512 frames of new audio, play 256 (< 512), then starve on a 512-frame read.
            let fresh = [Float](repeating: 0.2, count: 512 * 2)
            fresh.withUnsafeBufferPointer { ptr in
                ring.writeInterleavedStereo(from: ptr.baseAddress!, frameCount: 512)
            }
            left.withUnsafeMutableBufferPointer { lPtr in
                right.withUnsafeMutableBufferPointer { rPtr in
                    _ = ring.readNonInterleaved(left: lPtr.baseAddress!, right: rPtr.baseAddress!, frameCount: 256, gain: 1.0)
                    _ = ring.readNonInterleaved(left: lPtr.baseAddress!, right: rPtr.baseAddress!, frameCount: 512, gain: 1.0)
                }
            }
            #expect(ring.diagnostics.rewindCount == 0)
            #expect(ring.diagnostics.underruns == 1)
        }
    }

    @Test("T3 regression: late audio buffers after stop() cannot restart AudioEngine until a new session begins accepting input")
    func audioEngineIgnoresLateInputAfterStopUntilReenabled() async {
        let engine = AudioEngine()
        defer { engine.stop() }

        // Before accepting input, startIfNeeded must be ignored.
        #expect(!engine.isAcceptingInput)
        engine.startIfNeeded(sampleRate: 48_000)
        await engine.drainEngineQueue()
        #expect(!engine.isRunningOrScheduled)

        // Session starts accepting input -> engine starts/schedules cleanly.
        engine.beginAcceptingInput()
        #expect(engine.isAcceptingInput)
        engine.startIfNeeded(sampleRate: 48_000)
        #expect(engine.isRunningOrScheduled)
        await engine.drainEngineQueue()

        // Stopping clears accepting input; a late buffer calling startIfNeeded must NOT restart it.
        engine.stop()
        #expect(!engine.isAcceptingInput)
        #expect(!engine.isRunningOrScheduled)

        engine.startIfNeeded(sampleRate: 48_000)
        await engine.drainEngineQueue()
        #expect(!engine.isAcceptingInput)
        #expect(!engine.isRunningOrScheduled)

        // A new session re-enables accepting input -> engine starts again.
        engine.beginAcceptingInput()
        engine.startIfNeeded(sampleRate: 48_000)
        #expect(engine.isRunningOrScheduled)
        engine.stop()
    }

    @Test("T10 regression: unplugged audio output device is remembered and restored on reconnect")
    @MainActor
    func unpluggedOutputDeviceIsPreservedAndRestored() {
        let engine = CaptureEngine()
        let dac = AudioOutputDeviceOption(id: "usb-dac-uid", deviceID: 101, localizedName: "USB DAC", isBluetooth: false)
        let speakers = AudioOutputDeviceOption(id: "builtin-spk", deviceID: 102, localizedName: "MacBook Speakers", isBluetooth: false)

        engine.applyAvailableOutputDevices([speakers, dac], defaultName: "MacBook Speakers")
        engine.selectOutputDevice(id: dac.id)
        #expect(engine.preferredOutputDeviceID == dac.id)
        #expect(engine.selectedOutputDeviceID == dac.id)

        // Unplugging the DAC falls back to System Default without forgetting the user's preference.
        engine.applyAvailableOutputDevices([speakers], defaultName: "MacBook Speakers")
        #expect(engine.preferredOutputDeviceID == dac.id)
        #expect(engine.selectedOutputDeviceID == nil)

        // Plugging the DAC back in automatically restores it.
        engine.applyAvailableOutputDevices([speakers, dac], defaultName: "MacBook Speakers")
        #expect(engine.preferredOutputDeviceID == dac.id)
        #expect(engine.selectedOutputDeviceID == dac.id)
    }

    @Test("AudioRingBuffer scales limits for >1920-frame high-rate output buffers while keeping 1536/1920 at 48 kHz")
    func audioRingBufferScalesForLargeOutputBuffers() {
        let ring = AudioRingBuffer()
        var left = [Float](repeating: 0, count: 2048)
        var right = [Float](repeating: 0, count: 2048)

        // First 2048-frame read while empty triggers scaling above 1920 without crashing.
        _ = ring.readNonInterleaved(left: &left, right: &right, frameCount: 2048, gain: 1.0)

        // Now writing 3072 frames must NOT clamp down to 1536 (which would cause constant underruns on 2048-frame reads).
        let chunk = [Float](repeating: 0.3, count: 3072 * 2)
        chunk.withUnsafeBufferPointer { ptr in
            ring.writeInterleavedStereo(from: ptr.baseAddress!, frameCount: 3072)
        }
        #expect(ring.bufferedFrames == 3072)

        let peak = ring.readNonInterleaved(left: &left, right: &right, frameCount: 2048, gain: 1.0)
        #expect(abs(peak - 0.3) < 0.01)
        #expect(ring.diagnostics.underruns == 0)
    }

    @Test("matchAudioDevice does not fall back to unrelated USB audio devices without capture/HDMI keywords")
    @MainActor
    func matchAudioDeviceRejectsGenericUSBAudioDevices() {
        let genericCard = VideoDeviceOption(
            id: "vid-generic",
            localizedName: "Generic Grabber",
            manufacturer: "Generic",
            isExternal: true,
            usbLink: nil,
            formats: []
        )
        let shureUSB = AudioDeviceOption(id: "shure-mv7", localizedName: "Shure MV7 USB", manufacturer: "Shure")
        #expect(CaptureEngine.matchAudioDevice(for: genericCard, in: [shureUSB]) == nil)
    }

    @Test("Battle: AudioRingBuffer crossfade & rewind wrap cleanly across storageCapacity boundary")
    func audioRingBufferWrapAroundCrossfadeAndRewind() {
        // capacityFrames=1024 -> minStorage = max(2048, 1024 + 1024 + 4096) = 6144 -> storageCapacity = 8192
        let ring = AudioRingBuffer(capacityFrames: 1024, prebufferFrames: 128, maxBufferedFrames: 768, targetClampFrames: 512)
        let chunkFrames = 256
        var writeBuf = [Float](repeating: 0, count: chunkFrames * 2)
        var left = [Float](repeating: 0, count: chunkFrames)
        var right = [Float](repeating: 0, count: chunkFrames)

        // Advance smoothly across the 8192 storageCapacity boundary with a continuous sine wave.
        var phase = 0
        let omega = 2.0 * Double.pi * 440.0 / 48_000.0
        func fillChunk(_ frames: Int, target: inout [Float]) {
            for i in 0..<frames {
                let s = Float(0.4 * sin(omega * Double(phase + i)))
                target[i * 2] = s
                target[i * 2 + 1] = -s
            }
            phase += frames
        }

        // Reach just before slot 8192 (31 * 256 = 7936 frames read/written).
        for _ in 0..<31 {
            fillChunk(chunkFrames, target: &writeBuf)
            writeBuf.withUnsafeBufferPointer { ptr in
                ring.writeInterleavedStereo(from: ptr.baseAddress!, frameCount: chunkFrames)
            }
            _ = ring.readNonInterleaved(left: &left, right: &right, frameCount: chunkFrames, gain: 1.0)
        }

        // Trigger a drift clamp right across the 8192 wrap boundary by writing 900 frames (> maxBuffered 768).
        var burst = [Float](repeating: 0, count: 900 * 2)
        fillChunk(900, target: &burst)
        burst.withUnsafeBufferPointer { ptr in
            ring.writeInterleavedStereo(from: ptr.baseAddress!, frameCount: 900)
        }
        #expect(ring.diagnostics.driftDrops >= 1)

        // Read across the wrap boundary with drift crossfade active.
        let driftPeak = ring.readNonInterleaved(left: &left, right: &right, frameCount: chunkFrames, gain: 1.0)
        #expect(driftPeak.isFinite && driftPeak > 0.05 && driftPeak <= 1.0)
        for i in 0..<chunkFrames {
            #expect(left[i].isFinite && right[i].isFinite)
            #expect(abs(left[i] + right[i]) < 1e-5)
        }

        // Drain to force a slow-clock rewind right across the wrap boundary.
        for _ in 0..<4 {
            let p = ring.readNonInterleaved(left: &left, right: &right, frameCount: chunkFrames, gain: 1.0)
            #expect(p.isFinite && p <= 1.0)
            for i in 0..<chunkFrames {
                #expect(left[i].isFinite && right[i].isFinite)
            }
        }
        #expect(ring.diagnostics.rewindCount >= 1)
    }

    @Test("Battle: AudioRingBuffer sustained write-without-read wraps cleanly without wedging")
    func audioRingBufferSustainedWriteWithoutRead() {
        let ring = AudioRingBuffer(capacityFrames: 4096, prebufferFrames: 256, maxBufferedFrames: 1024, targetClampFrames: 512)
        let chunkFrames = 512
        var buf = [Float](repeating: 0, count: chunkFrames * 2)

        // Write > 3x storageCapacity (16384 * 3 = 49152 frames; write 65536 frames) with zero reads.
        for iter in 0..<128 {
            let val = Float(0.1 + 0.005 * Double(iter % 50))
            for i in 0..<chunkFrames {
                buf[i * 2] = val
                buf[i * 2 + 1] = -val
            }
            buf.withUnsafeBufferPointer { ptr in
                ring.writeInterleavedStereo(from: ptr.baseAddress!, frameCount: chunkFrames)
            }
        }

        // Writer must not wedge; bufferedFrames stays bounded near targetClamp..maxBuffered.
        #expect(ring.bufferedFrames >= 512 && ring.bufferedFrames <= 1024)
        #expect(ring.diagnostics.driftDrops > 0)

        // Consumer primes immediately with finite latest audio.
        var left = [Float](repeating: 0, count: 256)
        var right = [Float](repeating: 0, count: 256)
        let peak = ring.readNonInterleaved(left: &left, right: &right, frameCount: 256, gain: 1.0)
        #expect(peak.isFinite && peak > 0.05 && peak <= 1.0)
        for i in 0..<256 {
            #expect(left[i].isFinite && right[i].isFinite)
        }
    }

    @Test("Battle: AudioRingBuffer high-rate concurrent producer/consumer/delay/clear torture test")
    func audioRingBufferConcurrentTorture() async {
        let ring = AudioRingBuffer(capacityFrames: 8192, prebufferFrames: 128, maxBufferedFrames: 1024, targetClampFrames: 512)
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                var src = [Float](repeating: 0, count: 512 * 2)
                for iter in 0..<1000 {
                    let s = Float(0.35 * sin(Double(iter) * 0.1))
                    for i in 0..<512 {
                        src[i * 2] = s
                        src[i * 2 + 1] = -s
                    }
                    src.withUnsafeBufferPointer { ptr in
                        ring.writeInterleavedStereo(from: ptr.baseAddress!, frameCount: 512)
                    }
                }
                return true
            }
            group.addTask {
                var l = [Float](repeating: 0, count: 256)
                var r = [Float](repeating: 0, count: 256)
                for i in 0..<1500 {
                    let gain: Float = (i % 11 == 0) ? 0.0 : ((i % 3 == 0) ? 1.8 : 1.0)
                    let p = ring.readNonInterleaved(left: &l, right: &r, frameCount: 256, gain: gain)
                    if !p.isFinite || p > 1.0 || p < 0 { return false }
                    for idx in 0..<256 {
                        if !l[idx].isFinite || !r[idx].isFinite { return false }
                    }
                }
                return true
            }
            group.addTask {
                for i in 0..<300 {
                    ring.setDelayFrames((i % 7) * 512)
                    if i % 40 == 0 {
                        ring.clear()
                    }
                }
                return true
            }
            for await ok in group {
                #expect(ok)
            }
        }
        #expect(ring.diagnostics.trylockMisses == 0)
    }

    @Test("Battle: AudioRingBuffer diagnostics never underflow under concurrent clear() and RT traffic")
    func audioRingBufferDiagnosticsNeverUnderflow() async {
        let ring = AudioRingBuffer(capacityFrames: 4096, prebufferFrames: 64, maxBufferedFrames: 1024, targetClampFrames: 512)
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                let buf = [Float](repeating: 0.2, count: 1024 * 2)
                for _ in 0..<800 {
                    buf.withUnsafeBufferPointer { ptr in
                        ring.writeInterleavedStereo(from: ptr.baseAddress!, frameCount: 1024)
                    }
                }
                return true
            }
            group.addTask {
                var l = [Float](repeating: 0, count: 256)
                var r = [Float](repeating: 0, count: 256)
                for _ in 0..<1200 {
                    _ = ring.readNonInterleaved(left: &l, right: &r, frameCount: 256, gain: 1.0)
                }
                return true
            }
            group.addTask {
                for _ in 0..<600 {
                    ring.clear()
                }
                return true
            }
            group.addTask {
                for _ in 0..<2000 {
                    let d = ring.diagnostics
                    if d.underruns > 1_000_000 || d.driftDrops > 1_000_000 || d.rewindCount > 1_000_000 || d.overflows > 1_000_000 {
                        return false
                    }
                }
                return true
            }
            for await ok in group {
                #expect(ok)
            }
        }
    }

    @Test("N1 regression: AudioRingBuffer counts writer overflows when dropping samples and resets on clear()")
    func audioRingBufferCountsOverflows() {
        let ring = AudioRingBuffer(capacityFrames: 1024, prebufferFrames: 128, maxBufferedFrames: 512, targetClampFrames: 256)
        #expect(ring.diagnostics.overflows == 0)

        let normalChunk = [Float](repeating: 0.25, count: 256 * 2)
        normalChunk.withUnsafeBufferPointer { ptr in
            ring.writeInterleavedStereo(from: ptr.baseAddress!, frameCount: 256)
        }
        #expect(ring.diagnostics.overflows == 0)

        // Write larger than storageCapacity (8192 frames) so the writer drops oldest frames.
        let hugeChunk = [Float](repeating: 0.25, count: 10_000 * 2)
        hugeChunk.withUnsafeBufferPointer { ptr in
            ring.writeInterleavedStereo(from: ptr.baseAddress!, frameCount: 10_000)
        }
        #expect(ring.diagnostics.overflows >= 1)

        ring.clear()
        #expect(ring.diagnostics.overflows == 0)
    }

    @Test("N3 regression: CaptureEngine clamps unsupported replayBufferSeconds cleanly")
    @MainActor
    func captureEngineClampsUnsupportedReplayDuration() {
        let engine = CaptureEngine()
        engine.replayBufferSeconds = 15
        #expect(engine.replayBufferSeconds == 15)
        engine.replayBufferSeconds = 99
        #expect(engine.replayBufferSeconds == 30)
        engine.replayBufferSeconds = -5
        #expect(engine.replayBufferSeconds == 30)
    }

    @Test("P4 regression: Adaptive audio preference defaults false and round-trips flat")
    func adaptiveAudioPreferencePersistence() throws {
        #expect(!AppPreferences().adaptiveAudioLatencyEnabled)
        let legacy = try JSONDecoder().decode(AppPreferences.self, from: Data("{}".utf8))
        #expect(!legacy.adaptiveAudioLatencyEnabled)

        var prefs = AppPreferences()
        prefs.adaptiveAudioLatencyEnabled = true
        let data = try JSONEncoder().encode(prefs)
        let decoded = try JSONDecoder().decode(AppPreferences.self, from: data)
        #expect(decoded.adaptiveAudioLatencyEnabled)
    }

    @Test("P4 regression: AudioRingBuffer tracks observedDeviceQuantum and adjusts adaptive targets safely")
    func audioRingBufferQuantumAndAdaptiveTargets() {
        let ring = AudioRingBuffer()
        #expect(ring.diagnostics.targetClampFrames == 1536)
        #expect(ring.diagnostics.maxClampFrames == 1920)
        #expect(ring.diagnostics.observedDeviceQuantum == 0)

        var l = [Float](repeating: 0, count: 512)
        var r = [Float](repeating: 0, count: 512)
        _ = ring.readNonInterleaved(left: &l, right: &r, frameCount: 256, gain: 1.0)
        #expect(ring.observedDeviceQuantum == 256)
        _ = ring.readNonInterleaved(left: &l, right: &r, frameCount: 512, gain: 1.0)
        #expect(ring.observedDeviceQuantum == 512)
        ring.clear()
        #expect(ring.observedDeviceQuantum == 0)

        // Adaptive target clamping & restore
        ring.setAdaptiveTargets(targetClamp: 1024, maxClamp: 1408)
        #expect(ring.currentTargetClampFrames == 1024)
        #expect(ring.currentMaxClampFrames == 1408)

        let burst = [Float](repeating: 0.25, count: 1600 * 2)
        burst.withUnsafeBufferPointer { ptr in
            ring.writeInterleavedStereo(from: ptr.baseAddress!, frameCount: 1600)
        }
        #expect(ring.bufferedFrames <= 1024)

        ring.resetAdaptiveTargets()
        #expect(ring.currentTargetClampFrames == 1536)
        #expect(ring.currentMaxClampFrames == 1920)
    }

    @Test("A capture clock slower than the output never eats the audio sync delay")
    func syncDelaySurvivesSlowCaptureClock() {
        let ring = AudioRingBuffer()
        let delay = 4_800 // 100 ms at 48 kHz
        ring.setDelayFrames(delay)
        let chunk = [Float](repeating: 0.2, count: 256 * 2)
        var left = [Float](repeating: 0, count: 128)
        var right = [Float](repeating: 0, count: 128)
        var written = 0
        var read = 0
        var lowest = Int.max
        // 60 s with the output 0.5% faster than the card. Real clocks differ far less, so what takes
        // a real card many minutes happens within the test.
        while read < 60 * 48_000 {
            while Double(written) < Double(read) / 1.005 + 5_400 {
                chunk.withUnsafeBufferPointer { ring.writeInterleavedStereo(from: $0.baseAddress!, frameCount: 256) }
                written += 256
            }
            _ = ring.readNonInterleaved(left: &left, right: &right, frameCount: 128, gain: 1)
            read += 128
            lowest = min(lowest, ring.bufferedFrames)
        }
        #expect(ring.diagnostics.underruns == 0)
        #expect(ring.diagnostics.rewindCount > 0)
        #expect(lowest >= delay - 256)
    }

    @Test("Small device buffers keep their duration at high sample rates and stay in the device's range")
    func smallDeviceBufferSizes() {
        #expect(AudioEngine.bufferFrames(preferred: 128, sampleRate: 44_100, allowed: 15...4096) == 128)
        #expect(AudioEngine.bufferFrames(preferred: 128, sampleRate: 48_000, allowed: 15...4096) == 128)
        #expect(AudioEngine.bufferFrames(preferred: 128, sampleRate: 96_000, allowed: 15...4096) == 256)
        #expect(AudioEngine.bufferFrames(preferred: 128, sampleRate: 192_000, allowed: 15...4096) == 512)
        #expect(AudioEngine.bufferFrames(preferred: 128, sampleRate: 48_000, allowed: 256...960) == 256)
        #expect(AudioEngine.bufferFrames(preferred: 256, sampleRate: 48_000, allowed: 15...64) == 64)
        #expect(AudioEngine.bufferFrames(preferred: 128, sampleRate: .nan, allowed: 15...4096) == 128)
        #expect(AudioEngine.bufferFrames(preferred: 128, sampleRate: .infinity, allowed: 15...4096) == 128)
        #expect(AudioEngine.deviceID(forInputUID: "no-such-device-\(UUID().uuidString)") == nil)

        let ring = AudioRingBuffer()
        #expect(ring.diagnostics.captureChunkFrames == 0)
        [Float](repeating: 0, count: 512).withUnsafeBufferPointer {
            ring.writeInterleavedStereo(from: $0.baseAddress!, frameCount: 256)
        }
        #expect(ring.diagnostics.captureChunkFrames == 256)
        ring.clear()
        #expect(ring.diagnostics.captureChunkFrames == 0)
    }

    @Test("P4 regression: AdaptiveAudioLatencyController steps down, enforces aggressive floor, and restores default on underrun with 5-min cooldown")
    func adaptiveAudioControllerBehaviorAndCooldown() {
        var controller = AdaptiveAudioLatencyController()
        let q256 = AudioRingBuffer.Diagnostics(observedDeviceQuantum: 256)
        #expect(AdaptiveAudioLatencyController.floorFrames(observedDeviceQuantum: 256) == 512)
        #expect(AdaptiveAudioLatencyController.floorFrames(observedDeviceQuantum: 512) == 1024)
        #expect(AdaptiveAudioLatencyController.floorFrames(observedDeviceQuantum: 128, captureChunkFrames: 256) == 512)
        #expect(AdaptiveAudioLatencyController.floorFrames(observedDeviceQuantum: 128, captureChunkFrames: 512) == 768)
        #expect(AdaptiveAudioLatencyController.floorFrames(observedDeviceQuantum: 512, captureChunkFrames: 128) == 640)
        // Cards that alternate between two close sizes keep one floor
        #expect(AdaptiveAudioLatencyController.floorFrames(observedDeviceQuantum: 128, captureChunkFrames: 470)
            == AdaptiveAudioLatencyController.floorFrames(observedDeviceQuantum: 128, captureChunkFrames: 471))

        // Disabled -> no-op
        #expect(controller.tick(diagnostics: q256, isRunning: true) == nil)

        // Enable & establish baseline
        _ = controller.setEnabled(true, currentDiagnostics: q256)
        for _ in 0..<2 {
            #expect(controller.tick(diagnostics: q256, isRunning: true) == nil)
        }
        // Third clean second on a new route goes straight to the floor: 1536/1920 -> 512/896
        let step1 = controller.tick(diagnostics: q256, isRunning: true)
        #expect(step1 == .updateTargets(.init(targetClampFrames: 512, maxClampFrames: 896)))

        // Rewind resets clean streak without cooldown
        for _ in 0..<20 {
            _ = controller.tick(diagnostics: q256, isRunning: true)
        }
        let withRewind = AudioRingBuffer.Diagnostics(rewindCount: 1, observedDeviceQuantum: 256)
        #expect(controller.tick(diagnostics: withRewind, isRunning: true) == nil)
        #expect(controller.cleanSeconds == 0)
        #expect(controller.cooldownRemainingSeconds == 0)

        // Forced underrun restores 1536/1920 within 1 tick and enters 300s cooldown
        let withUnderrun = AudioRingBuffer.Diagnostics(underruns: 1, rewindCount: 1, observedDeviceQuantum: 256)
        let restored = controller.tick(diagnostics: withUnderrun, isRunning: true)
        #expect(restored == .restoreDefaultDueToUnderrun(.init(targetClampFrames: 1536, maxClampFrames: 1920)))
        #expect(controller.cooldownRemainingSeconds == 300)

        // 300 clean ticks remain at default
        for _ in 0..<300 {
            #expect(controller.tick(diagnostics: withUnderrun, isRunning: true) == nil)
        }
        #expect(controller.cooldownRemainingSeconds == 0)

        // 60 more clean ticks step down again
        for _ in 0..<59 {
            #expect(controller.tick(diagnostics: withUnderrun, isRunning: true) == nil)
        }
        #expect(controller.tick(diagnostics: withUnderrun, isRunning: true) == .updateTargets(.init(targetClampFrames: 1408, maxClampFrames: 1792)))

        // Floor enforcement with quantum 512 -> never drops below 1024
        let q512 = AudioRingBuffer.Diagnostics(underruns: 1, rewindCount: 1, observedDeviceQuantum: 512)
        for _ in 0..<1000 {
            if case .updateTargets(let t) = controller.tick(diagnostics: q512, isRunning: true) {
                #expect(t.targetClampFrames >= 1024)
            }
        }
        #expect(controller.currentTargetFrames == 1024)
        #expect(controller.currentMaxFrames == 1408)

        // More than two rewinds within a minute at a lowered target counts as trouble too
        for rewinds in 2...3 {
            let diag = AudioRingBuffer.Diagnostics(underruns: 1, rewindCount: UInt64(rewinds), observedDeviceQuantum: 512)
            #expect(controller.tick(diagnostics: diag, isRunning: true) == nil)
        }
        let tooMany = AudioRingBuffer.Diagnostics(underruns: 1, rewindCount: 4, observedDeviceQuantum: 512)
        #expect(controller.tick(diagnostics: tooMany, isRunning: true) == .restoreDefaultDueToUnderrun(.init(targetClampFrames: 1536, maxClampFrames: 1920)))
        #expect(controller.cooldownRemainingSeconds == 300)

        // A route change forgets the trouble; a hiccup while it settles only delays the first step
        _ = controller.resetForRouteChange(currentDiagnostics: tooMany)
        let hiccup = AudioRingBuffer.Diagnostics(underruns: 2, rewindCount: 4, observedDeviceQuantum: 128, captureChunkFrames: 256)
        #expect(controller.tick(diagnostics: hiccup, isRunning: true) == nil)
        #expect(controller.cooldownRemainingSeconds == 0)
        for _ in 0..<2 {
            #expect(controller.tick(diagnostics: hiccup, isRunning: true) == nil)
        }
        #expect(controller.tick(diagnostics: hiccup, isRunning: true) == .updateTargets(.init(targetClampFrames: 512, maxClampFrames: 896)))

        // Rewinds from before the target was lowered don't count against the lowered target
        _ = controller.resetForRouteChange(currentDiagnostics: hiccup)
        let early = AudioRingBuffer.Diagnostics(underruns: 2, rewindCount: 6, observedDeviceQuantum: 128, captureChunkFrames: 256)
        for _ in 0..<3 {
            #expect(controller.tick(diagnostics: early, isRunning: true) == nil)
        }
        #expect(controller.tick(diagnostics: early, isRunning: true) == .updateTargets(.init(targetClampFrames: 512, maxClampFrames: 896)))
        let oneLater = AudioRingBuffer.Diagnostics(underruns: 2, rewindCount: 7, observedDeviceQuantum: 128, captureChunkFrames: 256)
        #expect(controller.tick(diagnostics: oneLater, isRunning: true) == nil)
        #expect(controller.currentTargetFrames == 512)

        // Disabling restores default immediately
        let offTargets = controller.setEnabled(false, currentDiagnostics: q512)
        #expect(offTargets == .init(targetClampFrames: 1536, maxClampFrames: 1920))
    }
}

extension AudioSimulationTests {
    @Test("P4 regression: Adaptive audio drift simulations (-100/-300/0 ppm) stay click-free >= floor and recover on underrun")
    func adaptiveAudioDriftSimulations() {
        func runSim(ppm: Double, seconds: Double, quantum: Int, writeFrames: Int = 480, lateMs: [Double] = [0], sampleRate: Double = 48_000) -> (ring: AudioRingBuffer, controller: AdaptiveAudioLatencyController, maxStep: Float) {
            let scale = AudioEngine.rateScale(sampleRate)
            let ring = AudioRingBuffer(capacityFrames: 65_536)
            ring.setRateScale(scale)
            var controller = AdaptiveAudioLatencyController()
            _ = controller.setEnabled(true, currentDiagnostics: ring.diagnostics)
            let readRate = sampleRate * (1.0 + ppm / 1_000_000.0)
            var writeBuf = [Float](repeating: 0, count: writeFrames * 2)
            var left = [Float](repeating: 0, count: quantum)
            var right = [Float](repeating: 0, count: quantum)
            var writeIdx = 0
            var writeTime = 0.0
            var readTime = 0.0
            var nextTick = 1.0
            var prevL: Float = 0
            var hasOutput = false
            var maxStep: Float = 0
            var writes = 0
            let floor = AdaptiveAudioLatencyController.floorFrames(
                observedDeviceQuantum: quantum / scale, captureChunkFrames: writeFrames / scale
            )

            while min(writeTime, readTime) < seconds {
                if writeTime + lateMs[writes % lateMs.count] / 1000 <= readTime {
                    writes += 1
                    for i in 0..<writeFrames {
                        let t = Double(writeIdx + i) / sampleRate
                        let s = Float(0.35 * sin(2.0 * .pi * 440.0 * t))
                        writeBuf[i * 2] = s
                        writeBuf[i * 2 + 1] = s
                    }
                    writeIdx += writeFrames
                    writeBuf.withUnsafeBufferPointer { ptr in
                        ring.writeInterleavedStereo(from: ptr.baseAddress!, frameCount: writeFrames)
                    }
                    writeTime += Double(writeFrames) / sampleRate
                } else {
                    _ = ring.readNonInterleaved(left: &left, right: &right, frameCount: quantum, gain: 1.0)
                    for i in 0..<quantum {
                        let cur = left[i]
                        if hasOutput {
                            maxStep = max(maxStep, abs(cur - prevL))
                        } else if abs(cur) > 0.001 {
                            hasOutput = true
                        }
                        prevL = cur
                    }
                    readTime += Double(quantum) / readRate
                }
                let now = max(writeTime, readTime)
                if now >= nextTick {
                    nextTick += 1.0
                    if let action = controller.tick(diagnostics: ring.diagnostics, isRunning: true) {
                        switch action {
                        case .updateTargets(let t), .restoreDefaultDueToUnderrun(let t):
                            #expect(t.targetClampFrames >= floor)
                            ring.setAdaptiveTargets(targetClamp: t.targetClampFrames, maxClamp: t.maxClampFrames)
                        }
                    }
                }
            }
            return (ring, controller, maxStep)
        }

        let sim0 = runSim(ppm: 0, seconds: 260, quantum: 512)
        #expect(sim0.ring.diagnostics.underruns == 0)
        #expect(sim0.maxStep <= 0.12)
        #expect(sim0.ring.currentTargetClampFrames >= 1024)
        #expect(sim0.ring.currentTargetClampFrames < 1536)

        let sim100 = runSim(ppm: -100, seconds: 190, quantum: 512)
        #expect(sim100.ring.diagnostics.underruns == 0)
        #expect(sim100.maxStep <= 0.12)
        #expect(sim100.ring.currentTargetClampFrames >= 1024)

        let sim300 = runSim(ppm: -300, seconds: 120, quantum: 256)
        #expect(sim300.ring.diagnostics.underruns == 0)
        #expect(sim300.maxStep <= 0.12)
        #expect(sim300.ring.currentTargetClampFrames >= 768)

        // The sizes Prism now asks for, with pieces arriving up to 4 ms late (the ShadowCast 2: 2.8 ms).
        let small = runSim(ppm: 0, seconds: 90, quantum: 128, writeFrames: 256, lateMs: [0, 1.8, 0.4, 4, 0, 2.9])
        #expect(small.ring.diagnostics.underruns == 0)
        #expect(small.ring.diagnostics.rewindCount == 0)
        #expect(small.maxStep <= 0.12)
        #expect(small.ring.currentTargetClampFrames == 512)
        #expect(small.ring.bufferedFrames <= 896)

        // A card clock slower than the output drains the reserve: ordinary rewinds must not undo the low target.
        let slowCard = runSim(ppm: 200, seconds: 150, quantum: 128, writeFrames: 256, lateMs: [0, 1.8, 0.4, 2.9])
        #expect(slowCard.ring.diagnostics.underruns == 0)
        #expect(slowCard.ring.diagnostics.rewindCount >= 1)
        #expect(slowCard.maxStep <= 0.12)
        #expect(slowCard.ring.currentTargetClampFrames == 512)

        // Higher rates keep the same length of sound in reserve, so equally late pieces don't break up.
        for (rate, scale) in [(96_000.0, 2), (192_000.0, 4)] {
            let high = runSim(
                ppm: 0, seconds: 30, quantum: 128 * scale, writeFrames: 256 * scale,
                lateMs: [0, 1.8, 0.4, 4, 0, 2.9], sampleRate: rate
            )
            #expect(high.ring.diagnostics.underruns == 0)
            #expect(high.ring.diagnostics.rewindCount == 0)
            #expect(high.maxStep <= 0.12)
            #expect(high.ring.currentTargetClampFrames == 512 * scale)
            #expect(high.ring.bufferedFrames <= 896 * scale)
        }
    }

    @Test("Buffer limits hold the same length of sound at every rate, and a 250 ms sync delay fits at 192 kHz")
    func highSampleRateLimits() {
        for (rate, scale) in [(44_100.0, 1), (48_000.0, 1), (88_200.0, 2), (96_000.0, 2), (176_400.0, 4), (192_000.0, 4), (384_000.0, 8), (Double.infinity, 1)] {
            #expect(AudioEngine.rateScale(rate) == scale)
        }

        let ring = AudioEngine().ringBuffer
        #expect(ring.currentTargetClampFrames == 1536)
        ring.setRateScale(4)
        #expect(ring.currentTargetClampFrames == 6144)
        #expect(ring.currentMaxClampFrames == 7680)

        let delay = 48_000 // 250 ms at 192 kHz
        ring.setDelayFrames(delay)
        [Float](repeating: 0.1, count: 1024 * 2).withUnsafeBufferPointer { chunk in
            for _ in 0..<80 {
                ring.writeInterleavedStereo(from: chunk.baseAddress!, frameCount: 1024)
            }
        }
        #expect(ring.bufferedFrames >= delay + 6144 - 1024)
        #expect(ring.bufferedFrames <= delay + 7680)
    }

    @Test("Sound latency runs from the capture time to the output time and is unknown again after a clear")
    func measuredSoundLatency() {
        let ring = AudioRingBuffer()
        var left = [Float](repeating: 0, count: 256)
        var right = [Float](repeating: 0, count: 256)
        ring.noteOutput(hostSeconds: 100, frameCount: 256, sampleRate: 48_000)
        #expect(ring.soundLatencySeconds == 0)

        ring.noteCapture(hostSeconds: 100, sampleRate: 48_000)
        [Float](repeating: 0.1, count: 1024 * 2).withUnsafeBufferPointer {
            ring.writeInterleavedStereo(from: $0.baseAddress!, frameCount: 1024)
        }
        for block in 0..<2 {
            _ = ring.readNonInterleaved(left: &left, right: &right, frameCount: 256, gain: 1)
            ring.noteOutput(hostSeconds: 100.025 + Double(block * 256) / 48_000, frameCount: 256, sampleRate: 48_000)
            #expect(abs(ring.soundLatencySeconds - 0.025) < 0.000_1)
        }

        ring.clear()
        #expect(ring.soundLatencySeconds == 0)
    }

    @Test("Debug HUD lists only the counters that happened")
    func hudCounters() {
        #expect(HUDCounter.skippedFrames(LatencySnapshot()).isEmpty)
        #expect(HUDCounter.soundProblems(.init()).isEmpty)

        var stats = LatencySnapshot()
        stats.renderSkippedFrames = 3
        #expect(HUDCounter.skippedFrames(stats).map(\.title) == ["Render Skips"])

        let sound = HUDCounter.soundProblems(.init(underruns: 2, driftDrops: 7))
        #expect(sound.map(\.title) == ["Underruns", "Drift Trims"])
        #expect(sound.map(\.value) == ["2", "7"])
    }

    @Test("HUD numbers turn red only after 5 seconds of a really bad state and recover by themselves")
    func hudAlertsNeedLastingProblems() {
        var good = LatencySnapshot()
        good.targetFPS = 60
        good.fps = 60
        good.deliveryLatencyMs = 18
        good.screenLatencyMs = 41 // normal with VSync on
        var bad = good
        bad.fps = 40
        bad.frameIntervalMs = 25
        bad.maxIntervalMs = 50 // frames get lost on the way
        bad.screenLatencyMs = 90

        var alerts = HUDAlerts()
        func run(_ s: LatencySnapshot, checks: Int, dropped: Int = 5, recordingDropped: Int = 0) {
            var s = s
            s.droppedFrames = dropped
            for _ in 0..<checks {
                alerts.check(stats: s, soundDelayMs: 21, soundBreaks: 0, recordingDropped: recordingDropped)
            }
        }
        run(good, checks: 40)
        #expect(alerts.red.isEmpty)
        run(bad, checks: 9) // 4.5 s
        #expect(alerts.red.isEmpty)
        run(bad, checks: 1)
        #expect(alerts.red == [.frameRate, .picture])
        run(good, checks: 5)
        #expect(alerts.red.isEmpty)

        // One burst of drops stays normal; drops that keep coming turn red.
        run(good, checks: 20, dropped: 9)
        #expect(alerts.red.isEmpty)
        for total in 10..<30 {
            run(good, checks: 1, dropped: total)
        }
        #expect(alerts.red == [.dropped])

        // Back at zero it is normal at once, and recording drops never color the main number.
        run(good, checks: 1, dropped: 0)
        #expect(alerts.red.isEmpty)
        for total in 1..<20 {
            run(good, checks: 1, dropped: 0, recordingDropped: total)
        }
        #expect(alerts.red == [.recordingDropped])

        // A healthy 60 fps source in a 120 fps format is not a problem; no frames at all is one.
        var half = LatencySnapshot()
        half.targetFPS = 120
        half.fps = 60
        half.frameIntervalMs = 16.7
        half.maxIntervalMs = 17.5
        run(half, checks: 40, dropped: 0)
        #expect(alerts.red.isEmpty)
        half.fps = 0
        half.frameIntervalMs = 0
        run(half, checks: 10, dropped: 0)
        #expect(alerts.red == [.frameRate])
        run(good, checks: 10, dropped: 0)

        // One lost frame now and then (every 2.5 s) isn't really bad.
        for check in 0..<120 {
            run(good, checks: 1, dropped: 1 + check / 5)
        }
        #expect(alerts.red.isEmpty)

        var sound = HUDAlerts()
        for total in 0..<20 {
            sound.check(stats: good, soundDelayMs: 21, soundBreaks: UInt64(total), recordingDropped: 0)
        }
        #expect(sound.red == [.sound])
    }
}

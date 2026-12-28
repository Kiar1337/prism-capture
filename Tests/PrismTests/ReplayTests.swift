import AVFoundation
import CoreAudio
import CoreMedia
import CoreVideo
import Foundation
import QuartzCore
import Testing
@testable import Prism

extension PrismVideoEncoderTests {
    @Test("ReplayBufferManager selects recent segments, deduplicates URLs, and saves valid MP4 replays")
    func replayBufferSegmentSelectionAndExport() async throws {
        // Pure segment selection
        #expect(ReplayBufferManager.selectRecentSegments(durations: [5, 5, 5, 5, 5, 5, 5], targetDurationSeconds: 15) == 4..<7)
        #expect(ReplayBufferManager.selectRecentSegments(durations: [5, 5, 2], targetDurationSeconds: 15) == 0..<3)
        #expect(ReplayBufferManager.selectRecentSegments(durations: [], targetDurationSeconds: 30) == 0..<0)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrismReplayTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let firstURL = ReplayBufferManager.makeReplayURL(in: tempDir, now: now)
        try Data().write(to: firstURL)
        let secondURL = ReplayBufferManager.makeReplayURL(in: tempDir, now: now)
        #expect(secondURL.lastPathComponent.contains("(2).mp4"))

        // End-to-end hardware-encoded rolling buffer + passthrough export
        let manager = ReplayBufferManager(segmentDurationSeconds: 1.0)
        var config = RecordingConfig()
        config.codec = .h264
        config.includeAudio = false
        config.includeEffectsInRecordings = false
        manager.start(width: 320, height: 180, hasAudio: false, durationSeconds: 15, config: config)

        // Feed ~36 frames @ 30fps (1.2s) to cross one segment boundary and leave frames in the next
        for i in 0..<36 {
            var pb: CVPixelBuffer?
            let attrs: [String: Any] = [
                kCVPixelBufferWidthKey as String: 320,
                kCVPixelBufferHeightKey as String: 180,
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
            CVPixelBufferCreate(kCFAllocatorDefault, 320, 180, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
            guard let pixelBuffer = pb else { continue }
            var formatDesc: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &formatDesc)
            guard let desc = formatDesc else { continue }
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: 30),
                presentationTimeStamp: CMTime(value: CMTimeValue(i), timescale: 30),
                decodeTimeStamp: .invalid
            )
            var sb: CMSampleBuffer?
            CMSampleBufferCreateReadyWithImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pixelBuffer,
                formatDescription: desc,
                sampleTiming: &timing,
                sampleBufferOut: &sb
            )
            if i == 30 {
                #expect(await waitUntil { manager.hasSpareSegment })
            }
            if let sb {
                manager.appendVideoSampleBuffer(sb)
            }
            await manager.drainWriterQueue()
        }

        let exportDir = tempDir.appendingPathComponent("Exports", isDirectory: true)
        let savedURL: URL = try await withCheckedThrowingContinuation { cont in
            manager.saveReplay(to: exportDir) { result in
                cont.resume(with: result)
            }
        }
        #expect(FileManager.default.fileExists(atPath: savedURL.path))
        let asset = AVURLAsset(url: savedURL)
        let duration = try await asset.load(.duration)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        #expect(!tracks.isEmpty)
        #expect(CMTimeGetSeconds(duration) > 0.2)

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            manager.stop { cont.resume() }
        }
        #expect(manager.isArmed == false)
    }

    @Test("Instant Replay audio is one continuous track with no glitch at segment joins")
    func replayAudioHasNoTicksAtSegmentJoins() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrismReplayAudioTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1 s segments, so 3.2 s of input crosses three segment joins.
        let manager = ReplayBufferManager(segmentDurationSeconds: 1.0)
        var config = RecordingConfig()
        config.codec = .h264
        config.includeAudio = true
        config.includeEffectsInRecordings = false
        manager.start(width: 320, height: 180, hasAudio: true, durationSeconds: 15, config: config)

        let sampleRate = 48_000.0
        let framesPerBuffer = 1024
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0
        )
        var audioFormat: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil,
                                       magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                       formatDescriptionOut: &audioFormat)
        let toneFormat = try #require(audioFormat)

        // A steady 440 Hz tone: any join glitch shows up as a sample-to-sample jump.
        func toneBuffer(startFrame: Int) -> CMSampleBuffer? {
            var samples = [Float](repeating: 0, count: framesPerBuffer * 2)
            for i in 0..<framesPerBuffer {
                let value = Float(0.5 * sin(2 * Double.pi * 440 * Double(startFrame + i) / sampleRate))
                samples[2 * i] = value
                samples[2 * i + 1] = value
            }
            let byteCount = samples.count * MemoryLayout<Float>.size
            var block: CMBlockBuffer?
            CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteCount,
                                               blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                               dataLength: byteCount, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
            guard let block else { return nil }
            samples.withUnsafeBytes { raw in
                _ = CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: byteCount)
            }
            var buffer: CMSampleBuffer?
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: toneFormat,
                sampleCount: framesPerBuffer,
                presentationTimeStamp: CMTime(value: CMTimeValue(startFrame), timescale: 48_000),
                packetDescriptions: nil, sampleBufferOut: &buffer
            )
            return buffer
        }

        var audioFrame = 0
        for i in 0..<96 { // 3.2 s at 30 fps
            let frameTime = CMTime(value: CMTimeValue(i), timescale: 30)
            while CMTime(value: CMTimeValue(audioFrame), timescale: 48_000) <= frameTime {
                if let tone = toneBuffer(startFrame: audioFrame) {
                    manager.appendAudioSampleBuffer(tone)
                }
                audioFrame += framesPerBuffer
            }
            var pb: CVPixelBuffer?
            let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
            CVPixelBufferCreate(kCFAllocatorDefault, 320, 180, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
            guard let pixelBuffer = pb else { continue }
            var formatDesc: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &formatDesc)
            guard let desc = formatDesc else { continue }
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30), presentationTimeStamp: frameTime, decodeTimeStamp: .invalid)
            var sb: CMSampleBuffer?
            CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer,
                                                     formatDescription: desc, sampleTiming: &timing, sampleBufferOut: &sb)
            if i > 0 && i % 30 == 0 {
                #expect(await waitUntil { manager.hasSpareSegment })
            }
            if let sb {
                manager.appendVideoSampleBuffer(sb)
            }
            await manager.drainWriterQueue()
        }

        let exportDir = tempDir.appendingPathComponent("Exports", isDirectory: true)
        let savedURL: URL = try await withCheckedThrowingContinuation { cont in
            manager.saveReplay(to: exportDir) { result in
                cont.resume(with: result)
            }
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            manager.stop { cont.resume() }
        }

        #expect(manager.lastSaveAudioIssue == nil, "audio was dropped: \(manager.lastSaveAudioIssue ?? "")")
        let asset = AVURLAsset(url: savedURL)
        let videoTrack = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let audioTrack = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        let videoSeconds = CMTimeGetSeconds(try await videoTrack.load(.timeRange).duration)
        let audioSeconds = CMTimeGetSeconds(try await audioTrack.load(.timeRange).duration)
        #expect(videoSeconds > 2.5)
        #expect(abs(audioSeconds - videoSeconds) < 0.1)

        // Decode the saved audio and look for jumps a smooth tone can't make.
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false
        ])
        reader.add(output)
        #expect(reader.startReading())
        var left: [Float] = []
        var channels = 2
        while let buffer = output.copyNextSampleBuffer() {
            if let desc = CMSampleBufferGetFormatDescription(buffer),
               let decoded = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee {
                channels = max(1, Int(decoded.mChannelsPerFrame))
            }
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            var length = 0
            var pointer: UnsafeMutablePointer<CChar>?
            guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &pointer) == kCMBlockBufferNoErr,
                  let pointer else { continue }
            let floats = UnsafeRawPointer(pointer).assumingMemoryBound(to: Float.self)
            for frame in 0..<(length / (4 * channels)) {
                left.append(floats[frame * channels])
            }
        }
        #expect(left.count > Int(sampleRate * 2.5))

        // A clean 0.5-amplitude 440 Hz tone changes by at most ~0.03 per sample. Skip the clip's
        // first and last 50 ms, where the encoder ramps in and out.
        let edge = Int(sampleRate * 0.05)
        var maxJump: Float = 0
        if left.count > 2 * edge + 1 {
            for i in (edge + 1)..<(left.count - edge) {
                maxJump = max(maxJump, abs(left[i] - left[i - 1]))
            }
        }
        #expect(maxJump < 0.1, "largest sample-to-sample jump \(maxJump) suggests a glitch at a segment join")
    }

    @Test("Stress & edge cases: ReplayBufferManager survives rapid start/stop/save storms without deadlocking or leaking stale segments")
    func stressReplayBufferStartStopSaveStorm() async throws {
        let replay = ReplayBufferManager(segmentDurationSeconds: 1.0)
        let outDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-replay-storm-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outDir) }

        var cfg = RecordingConfig()
        cfg.includeAudio = false

        // Trigger save while disarmed -> immediate clean failure
        let disarmedFailed: Bool = await withCheckedContinuation { cont in
            replay.saveReplay(to: outDir) { result in
                if case .failure = result { cont.resume(returning: true) } else { cont.resume(returning: false) }
            }
        }
        #expect(disarmedFailed)
        #expect(!replay.hasActiveExport)

        // Rapid start -> save -> immediate stop -> restart storm: every save completion must fire and whenIdle must resolve
        for round in 0..<3 {
            replay.start(width: 64, height: 64, hasAudio: false, durationSeconds: 15, config: cfg)
            let saveDone: Bool = await withCheckedContinuation { cont in
                replay.saveReplay(to: outDir) { _ in
                    cont.resume(returning: true)
                }
                if round < 2 {
                    replay.stop()
                }
            }
            #expect(saveDone)
        }
        replay.stop()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            replay.whenIdle { cont.resume() }
        }
        #expect(!replay.hasActiveExport)
    }
}

extension PrismTests {
    @Test("Replay stale directory sweep removes dead old sessions and preserves live or recent ones")
    func replayStaleDirectorySweep() throws {
        let fm = FileManager.default
        let tmpRoot = fm.temporaryDirectory.appendingPathComponent("PrismSweepTest-\(UUID().uuidString)", isDirectory: true)
        let replayRoot = tmpRoot.appendingPathComponent("PrismReplay", isDirectory: true)
        defer { try? fm.removeItem(at: tmpRoot) }

        let deadOldDir = replayRoot.appendingPathComponent("dead-old", isDirectory: true)
        let aliveOldDir = replayRoot.appendingPathComponent("alive-old", isDirectory: true)
        let recentDir = replayRoot.appendingPathComponent("recent", isDirectory: true)
        let oldExportDir = tmpRoot.appendingPathComponent("PrismReplayExport-old", isDirectory: true)

        for dir in [deadOldDir, aliveOldDir, recentDir, oldExportDir] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        // Write our own PID to aliveOldDir so liveness check keeps it even when aged.
        try "\(ProcessInfo.processInfo.processIdentifier)".write(
            to: aliveOldDir.appendingPathComponent("owner.pid"),
            atomically: true,
            encoding: .utf8
        )
        let twoHoursAgo = Date().addingTimeInterval(-7200)
        for dir in [deadOldDir, aliveOldDir, oldExportDir] {
            try fm.setAttributes([.modificationDate: twoHoursAgo], ofItemAtPath: dir.path)
            if let children = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                for child in children {
                    try fm.setAttributes([.modificationDate: twoHoursAgo], ofItemAtPath: child.path)
                }
            }
        }

        ReplayBufferManager.sweepStaleReplayDirectories(
            excluding: nil,
            maxAgeSeconds: 3600,
            baseDirectory: tmpRoot
        )

        #expect(!fm.fileExists(atPath: deadOldDir.path))
        #expect(!fm.fileExists(atPath: oldExportDir.path))
        #expect(fm.fileExists(atPath: aliveOldDir.path))
        #expect(fm.fileExists(atPath: recentDir.path))
    }

    @Test("Critical memory pressure suspends Instant Replay for session and auto-resumes after stable normal pressure")
    @MainActor
    func criticalMemoryPressureSuspendsAndResumesInstantReplay() async {
        let engine = CaptureEngine()
        engine.replayBufferEnabled = false
        engine.handleMemoryPressureEvent(.critical)
        #expect(!engine.isReplaySuspendedForMemoryPressure)
        #expect(engine.notices.isEmpty)

        // Critical pressure suspends replay without overwriting the saved preference.
        engine.replayBufferEnabled = true
        engine.handleMemoryPressureEvent(.critical)
        #expect(engine.replayBufferEnabled)
        #expect(engine.isReplaySuspendedForMemoryPressure)
        #expect(engine.notices.contains { $0.source == .replay && $0.severity == .warning && $0.message.localizedCaseInsensitiveContains("memory pressure") })

        // Pressing Save Instant Replay while paused posts an explanatory notice instead of doing nothing silently.
        engine.clearNotices(for: .replay)
        engine.saveInstantReplay()
        #expect(engine.notices.contains { $0.source == .replay && $0.severity == .warning && $0.message.localizedCaseInsensitiveContains("paused") })

        // A warning event during the normal recovery window cancels auto-resume.
        engine.handleMemoryPressureEvent(.normal, recoveryDelay: .milliseconds(80))
        engine.handleMemoryPressureEvent(.warning)
        try? await Task.sleep(for: .milliseconds(120))
        #expect(engine.isReplaySuspendedForMemoryPressure)

        // Sustained normal pressure resumes Instant Replay and posts an info notice.
        engine.handleMemoryPressureEvent(.normal, recoveryDelay: .milliseconds(40))
        #expect(await waitUntil {
            await MainActor.run { !engine.isReplaySuspendedForMemoryPressure }
        })
        #expect(engine.replayBufferEnabled)
        #expect(engine.notices.contains { $0.source == .replay && $0.severity == .info && $0.message.localizedCaseInsensitiveContains("resumed") })
    }

    @Test("S4 regression: replay restart requested during an active save is deferred until save completion")
    @MainActor
    func replayRestartDuringActiveSaveIsDeferredUntilCompletion() async {
        let engine = CaptureEngine()
        // Arm the preference while stopped so replayBufferManager stays idle until the deferred restart runs.
        engine.replayBufferEnabled = true
        engine.isRunning = true
        engine.isReplayBufferActive = true
        engine.isSavingReplay = true

        // Simulate an HDR signal switch triggering a forced replay restart while saveReplay is in flight.
        engine.isHDRSignalDetected = true
        engine.syncReplayBufferState(forceRestart: true)
        #expect(engine.pendingReplayRestartAfterSave == true)
        #expect(!engine.replayBufferManager.isArmed, "Must not tear down/restart replay buffer while save is in flight")

        // Once the in-flight save completes, the deferred restart executes automatically.
        let dummyURL = FileManager.default.temporaryDirectory.appendingPathComponent("prism-s4-test.mp4")
        engine.finishInstantReplaySave(.success(dummyURL))
        #expect(!engine.isSavingReplay)
        #expect(!engine.pendingReplayRestartAfterSave)
        #expect(engine.replayBufferManager.isArmed, "Deferred replay restart must run once the save finishes")

        // Clean up background replay session.
        engine.replayBufferEnabled = false
        engine.isRunning = false
        #expect(!engine.replayBufferManager.isArmed)
    }

    @Test("T11 regression: stopSession, turning Replay off, and memory pressure defer teardown while a Replay save is in flight")
    @MainActor
    func replaySaveSurvivesStopDisarmAndDefersTeardown() {
        let engine = CaptureEngine()
        engine.isRunning = true
        engine.replayBufferEnabled = true
        engine.isReplayBufferActive = true
        engine.isSavingReplay = true

        // Turning Replay off during an active save must NOT call stop() immediately — it defers until save finishes.
        engine.replayBufferEnabled = false
        #expect(engine.pendingReplayStopAfterSave == true)
        #expect(!engine.isReplayBufferActive)

        // Going Home during an active save also preserves the deferred stop.
        engine.stopSession()
        #expect(engine.pendingReplayStopAfterSave == true)

        // Finishing the save clears the deferred flag cleanly.
        let dummyURL = FileManager.default.temporaryDirectory.appendingPathComponent("prism-t11-test.mp4")
        engine.finishInstantReplaySave(.success(dummyURL))
        #expect(!engine.isSavingReplay)
        #expect(!engine.pendingReplayStopAfterSave)
    }

    @Test("T5 & T12 regression: stopping an empty recording posts an error notice, and switching source cancels pending HDR split")
    @MainActor
    func emptyStopPostsErrorAndDeviceSwitchCancelsHDRSplit() async {
        let engine = CaptureEngine()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-t5-t12-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        engine.isRunning = true
        engine.recordingConfig.customDirectory = tempDir
        engine.recordingConfig.includeAudio = false
        engine.startRecording()
        await engine.recordingManager.drainWriteQueue()

        // Stopping before any frame arrives returns nil -> T5 requires an error notice.
        engine.stopRecording()
        #expect(await waitUntil {
            await MainActor.run { !engine.isFinalizingRecording }
        })
        #expect(engine.notices.contains { $0.source == .recording && $0.severity == .error })

        // T12: switching away (going Home / selecting nil) during a pending HDR split cancels the split restart.
        engine.isSplittingRecordingForHDR = true
        engine.cancelPendingHDRSplitRestart = false
        engine.selectVideoDevice(id: nil)
        #expect(engine.cancelPendingHDRSplitRestart == true)
    }
}

extension PrismVideoEncoderTests {
    @Test("ReplayBufferManager renders processed GPU frames when includeEffectsInRecordings is enabled")
    func replayBufferProcessedFramesEndToEnd() async throws {
        let renderer = try #require(MetalRenderer())
        var effects = EffectSettings()
        effects.monochromeEnabled = true
        renderer.setEffectSettings(effects)

        let manager = ReplayBufferManager(segmentDurationSeconds: 1.0)
        var config = RecordingConfig()
        config.codec = .h264
        config.includeAudio = false
        config.includeEffectsInRecordings = true
        manager.start(width: 160, height: 120, hasAudio: false, durationSeconds: 15, config: config)
        #expect(manager.usesProcessedVideoFrames)
        #expect(await waitUntil { manager.hasPreparedSegment })

        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        // Feed 36 frames @ 30fps (1.2s) across a 1.0s segment boundary
        for i in 0..<36 {
            var pb: CVPixelBuffer?
            #expect(CVPixelBufferCreate(
                kCFAllocatorDefault, 160, 120, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb
            ) == kCVReturnSuccess)
            let pixelBuffer = try #require(pb)
            var fmtDesc: CMVideoFormatDescription?
            #expect(CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &fmtDesc
            ) == noErr)
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: 30),
                presentationTimeStamp: CMTime(value: CMTimeValue(i), timescale: 30),
                decodeTimeStamp: .invalid
            )
            var sb: CMSampleBuffer?
            #expect(CMSampleBufferCreateReadyWithImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pixelBuffer,
                formatDescription: try #require(fmtDesc),
                sampleTiming: &timing,
                sampleBufferOut: &sb
            ) == noErr)
            if i == 30 {
                #expect(await waitUntil { manager.hasSpareSegment })
            }
            if i == 0 { try Self.buildPipelines(for: try #require(sb), renderer: renderer) }
            manager.appendProcessedVideoFrame(sampleBuffer: try #require(sb), renderer: renderer)
            #expect(await waitUntil { manager.hasNoPendingFrames })
            await manager.drainWriterQueue()
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-replay-processed-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let savedURL: URL = try await withCheckedThrowingContinuation { cont in
            manager.saveReplay(to: tempDir) { result in
                cont.resume(with: result)
            }
        }
        #expect(FileManager.default.fileExists(atPath: savedURL.path))

        let asset = AVURLAsset(url: savedURL)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let duration = try await asset.load(.duration)
        #expect(videoTracks.count == 1)
        #expect(CMTimeGetSeconds(duration) >= 0.8)

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            manager.stop { cont.resume() }
        }
    }
}

extension PrismTests {
    @Test("ReplayBufferManager audio encoder ignores stray mismatched-format PCM buffers instead of failing with -12737")
    func replayBufferAudioEncoderFiltersMismatchedPCMFormat() async throws {
        func makePCM(asbd: AudioStreamBasicDescription, sampleCount: Int, byteCount: Int, pts: CMTime) throws -> CMSampleBuffer {
            var mutableASBD = asbd
            var fmt: CMAudioFormatDescription?
            #expect(CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &mutableASBD,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: 0,
                magicCookie: nil,
                extensions: nil,
                formatDescriptionOut: &fmt
            ) == noErr)
            var block: CMBlockBuffer?
            #expect(CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: byteCount,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: byteCount,
                flags: 0,
                blockBufferOut: &block
            ) == kCMBlockBufferNoErr)
            var sb: CMSampleBuffer?
            #expect(CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault,
                dataBuffer: try #require(block),
                formatDescription: try #require(fmt),
                sampleCount: sampleCount,
                presentationTimeStamp: pts,
                packetDescriptions: nil,
                sampleBufferOut: &sb
            ) == noErr)
            return try #require(sb)
        }

        let interleaved = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0
        )
        let planar = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2,
            mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0
        )

        var buffers: [CMSampleBuffer] = [
            try makePCM(asbd: planar, sampleCount: 1024, byteCount: 1024 * 4, pts: CMTime(value: 0, timescale: 48_000))
        ]
        for i in 1..<8 {
            buffers.append(
                try makePCM(
                    asbd: interleaved,
                    sampleCount: 1024,
                    byteCount: 1024 * 4,
                    pts: CMTime(value: CMTimeValue(i * 1024), timescale: 48_000)
                )
            )
        }

        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-audio-filter-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: outURL) }

        let issue = await ReplayBufferManager.encodeAudioTrack(
            buffers,
            start: .zero,
            end: CMTime(value: 8 * 1024, timescale: 48_000),
            to: outURL
        )
        #expect(issue == nil)
        #expect(FileManager.default.fileExists(atPath: outURL.path))
    }
}

extension PrismVideoEncoderTests {
    @Test(
        "ReplayBufferManager drains in-flight GPU frames across joins without writer-mismatch drops and tracks drop counts",
        .tags(.realtime)
    )
    func replayProcessedDrainsAcrossJoinsAndTracksDrops() async throws {
        let renderer = try #require(MetalRenderer())
        var effects = EffectSettings()
        effects.crtPhosphorEnabled = true
        renderer.setEffectSettings(effects)

        let width = 320
        let height = 180
        let poolCount = 8
        var pool: [CVPixelBuffer] = []
        let attrs: [String: Any] = [
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        for _ in 0..<poolCount {
            var pb: CVPixelBuffer?
            #expect(CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb) == kCVReturnSuccess)
            if let pb { pool.append(pb) }
        }
        #expect(pool.count == poolCount)

        func makeSample(index: Int, ptsValue: CMTimeValue) -> CMSampleBuffer? {
            let pb = pool[index % poolCount]
            var formatDesc: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescriptionOut: &formatDesc)
            guard let desc = formatDesc else { return nil }
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: 60),
                presentationTimeStamp: CMTime(value: ptsValue, timescale: 60),
                decodeTimeStamp: .invalid
            )
            var sb: CMSampleBuffer?
            CMSampleBufferCreateReadyWithImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pb,
                formatDescription: desc,
                sampleTiming: &timing,
                sampleBufferOut: &sb
            )
            return sb
        }

        let manager = ReplayBufferManager(segmentDurationSeconds: 1.0)
        var config = RecordingConfig()
        config.codec = .hevc
        config.includeAudio = false
        config.includeEffectsInRecordings = true
        manager.start(width: width, height: height, hasAudio: false, durationSeconds: 15, config: config)

        #expect(await waitUntil { manager.hasPreparedSegment })

        // Feed ~2.2 s @ 60 fps (132 frames) across 2 segment joins.
        // Clamp inter-frame wall spacing to >= 15 ms so macOS Task.sleep timer overshoot never
        // bursts 3 frames in <1 ms and artificially trips maxPendingProcessedFrames = 2.
        let totalFrames = 132
        let frameIntervalNs: UInt64 = 16_666_667
        let startClock = ContinuousClock.now
        var lastSent: ContinuousClock.Instant?
        for i in 0..<totalFrames {
            let nominal = startClock + .nanoseconds(Int64(UInt64(i) * frameIntervalNs))
            let target = lastSent.map { max(nominal, $0 + .milliseconds(15)) } ?? nominal
            let now = ContinuousClock.now
            if target > now {
                try await Task.sleep(for: target - now)
            }
            lastSent = ContinuousClock.now
            if let sb = makeSample(index: i, ptsValue: CMTimeValue(i)) {
                manager.appendProcessedVideoFrame(sampleBuffer: sb, renderer: renderer)
            }
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrismReplayDrainTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let savedURL: URL = try await withCheckedThrowingContinuation { cont in
            manager.saveReplay(to: tempDir) { result in
                cont.resume(with: result)
            }
        }

        let isCI = ProcessInfo.processInfo.environment["CI"] != nil
        let drops = manager.dropCounts
        #expect(drops.writerMismatch == 0, "unexpected writerMismatch drops; drops=\(drops)")
        #expect(drops.nonMonotonicPTS == 0, "unexpected nonMonotonicPTS drops; drops=\(drops)")
        #expect(drops.gpuFailed == 0, "unexpected gpuFailed drops; drops=\(drops)")
        #expect(drops.sparePreparing == 0, "unexpected sparePreparing drops; drops=\(drops)")
        #expect(drops.sinkNotReady == 0, "unexpected sinkNotReady drops; drops=\(drops)")
        if isCI {
            #expect(drops.encoderBackpressure <= 4, "excessive encoderBackpressure drops on CI; drops=\(drops)")
        } else {
            #expect(drops.encoderBackpressure == 0, "unexpected encoderBackpressure drops; drops=\(drops)")
            #expect(drops.backlogCap <= 4, "excessive backlogCap drops (possible throughput regression); drops=\(drops)")
        }

        let asset = AVURLAsset(url: savedURL)
        let vTrack = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: vTrack, outputSettings: nil)
        reader.add(output)
        #expect(reader.startReading())

        var ptsList: [Double] = []
        while let sb = output.copyNextSampleBuffer() {
            let t = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb))
            if t.isFinite { ptsList.append(t) }
        }
        let minExpectedFrames = isCI
            ? 120 - drops.backlogCap - drops.encoderBackpressure
            : 120 - drops.backlogCap
        #expect(ptsList.count >= minExpectedFrames, "expected >= \(minExpectedFrames) frames, got \(ptsList.count); drops=\(drops)")
        if isCI {
            for idx in 1..<ptsList.count {
                let dt = ptsList[idx] - ptsList[idx - 1]
                #expect(
                    dt < 0.060,
                    "gap \(String(format: "%.1f", dt * 1000))ms at frame \(idx) (t=\(String(format: "%.3f", ptsList[idx - 1]))s); drops=\(drops)"
                )
            }
        } else {
            let gaps = Self.accountedMissingFrames(in: ptsList, fps: 60.0)
            #expect(
                gaps.missingFrames <= drops.backlogCap,
                "unaccounted frame gaps: missing=\(gaps.missingFrames) frames (maxGap=\(String(format: "%.1f", gaps.maxGapMs))ms at t=\(String(format: "%.3f", gaps.worstTime))s) exceeds backlogCap=\(drops.backlogCap); drops=\(drops)"
            )
        }

        // Verify nonMonotonicPTS telemetry increments on duplicate PTS and resets on start().
        if let dup = makeSample(index: 0, ptsValue: 0) {
            manager.appendProcessedVideoFrame(sampleBuffer: dup, renderer: renderer)
            manager.appendProcessedVideoFrame(sampleBuffer: dup, renderer: renderer)
        }
        await manager.drainWriterQueue()
        #expect(await waitUntil { manager.dropCounts.nonMonotonicPTS >= 1 })

        manager.start(width: width, height: height, hasAudio: false, durationSeconds: 15, config: config)
        #expect(manager.dropCounts == ReplayBufferManager.DropCounts())

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            manager.stop { cont.resume() }
        }
    }

    @Test(
        "ReplayBufferManager saveReplay immediately after a segment join waits for earlier finishing segments",
        .tags(.realtime)
    )
    func replaySaveImmediatelyAfterJoinIncludesAllSegments() async throws {
        let isCI = ProcessInfo.processInfo.environment["CI"] != nil
        let renderer = try #require(MetalRenderer())
        renderer.setEffectSettings(EffectSettings())

        let width = 320
        let height = 180
        let poolCount = 8
        var pool: [CVPixelBuffer] = []
        let attrs: [String: Any] = [
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        for _ in 0..<poolCount {
            var pb: CVPixelBuffer?
            #expect(CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb) == kCVReturnSuccess)
            if let pb { pool.append(pb) }
        }
        #expect(pool.count == poolCount)

        func makeSample(index: Int, ptsValue: CMTimeValue) -> CMSampleBuffer? {
            let pb = pool[index % poolCount]
            var formatDesc: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescriptionOut: &formatDesc)
            guard let desc = formatDesc else { return nil }
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: 60),
                presentationTimeStamp: CMTime(value: ptsValue, timescale: 60),
                decodeTimeStamp: .invalid
            )
            var sb: CMSampleBuffer?
            CMSampleBufferCreateReadyWithImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pb,
                formatDescription: desc,
                sampleTiming: &timing,
                sampleBufferOut: &sb
            )
            return sb
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrismReplayJoinSave-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let manager = ReplayBufferManager(segmentDurationSeconds: 1.0)
        var config = RecordingConfig()
        config.codec = .hevc
        config.includeAudio = false
        config.includeEffectsInRecordings = true

        // 5 iterations with a forced 0.5 s delay on regular-join segment finishes (longer than the
        // 0.15 s audio settle + save-segment finish, shorter than the 1.0 s barrier timeout).
        // Feed 68 frames @ 60 fps (1.133 s) so segment 1 (1.0 s) is still finishing when saveReplay
        // runs and segment 2 (~0.13 s) finishes immediately.
        let isSoak = ProcessInfo.processInfo.environment["PRISM_SOAK"] != nil
        manager.testFinishDelaySeconds = 0.30
        let iterations = isSoak ? 5 : 2
        let framesPerIteration = 68
        let frameIntervalNs: UInt64 = 16_666_667

        try Self.buildPipelines(for: try #require(makeSample(index: 0, ptsValue: 0)), renderer: renderer)
        for _ in 0..<iterations {
            manager.start(width: width, height: height, hasAudio: false, durationSeconds: 15, config: config)
            #expect(await waitUntil { manager.hasPreparedSegment })

            let startClock = ContinuousClock.now
            var lastSent: ContinuousClock.Instant?
            for i in 0..<framesPerIteration {
                let nominal = startClock + .nanoseconds(Int64(UInt64(i) * frameIntervalNs))
                let target = lastSent.map { max(nominal, $0 + .milliseconds(15)) } ?? nominal
                let now = ContinuousClock.now
                if target > now {
                    try await Task.sleep(for: target - now)
                }
                lastSent = ContinuousClock.now
                if let sb = makeSample(index: i, ptsValue: CMTimeValue(i)) {
                    manager.appendProcessedVideoFrame(sampleBuffer: sb, renderer: renderer)
                }
            }

            let savedURL: URL = try await withCheckedThrowingContinuation { cont in
                manager.saveReplay(to: tempDir) { result in
                    cont.resume(with: result)
                }
            }

            let asset = AVURLAsset(url: savedURL)
            let duration = CMTimeGetSeconds(try await asset.load(.duration))
            #expect(duration >= 0.95)

            let vTrack = try #require(try await asset.loadTracks(withMediaType: .video).first)
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: vTrack, outputSettings: nil)
            reader.add(output)
            #expect(reader.startReading())

            var ptsList: [Double] = []
            while let sb = output.copyNextSampleBuffer() {
                let t = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb))
                if t.isFinite { ptsList.append(t) }
            }
            let drops = manager.dropCounts
            #expect(drops.writerMismatch == 0, "unexpected writerMismatch drops; drops=\(drops)")
            #expect(drops.nonMonotonicPTS == 0, "unexpected nonMonotonicPTS drops; drops=\(drops)")
            #expect(drops.gpuFailed == 0, "unexpected gpuFailed drops; drops=\(drops)")
            #expect(drops.sparePreparing == 0, "unexpected sparePreparing drops; drops=\(drops)")
            #expect(drops.sinkNotReady == 0, "unexpected sinkNotReady drops; drops=\(drops)")
            if isCI {
                #expect(drops.encoderBackpressure <= 4, "excessive encoderBackpressure drops on CI; drops=\(drops)")
            } else {
                #expect(drops.encoderBackpressure == 0, "unexpected encoderBackpressure drops; drops=\(drops)")
                #expect(drops.backlogCap <= 4, "excessive backlogCap drops (possible throughput regression); drops=\(drops)")
            }
            let minExpectedFrames = isCI
                ? 60 - drops.backlogCap - drops.encoderBackpressure
                : 60 - drops.backlogCap
            #expect(ptsList.count >= minExpectedFrames, "expected >= \(minExpectedFrames) frames, got \(ptsList.count); drops=\(drops)")
            if !isCI {
                let gaps = Self.accountedMissingFrames(in: ptsList, fps: 60.0)
                #expect(
                    gaps.missingFrames <= drops.backlogCap,
                    "unaccounted frame gaps: missing=\(gaps.missingFrames) frames (maxGap=\(String(format: "%.1f", gaps.maxGapMs))ms at t=\(String(format: "%.3f", gaps.worstTime))s) exceeds backlogCap=\(drops.backlogCap); drops=\(drops)"
                )
            }

            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                manager.stop { cont.resume() }
            }
        }

        // Timeout case: delay > 1.0 s save barrier timeout. Save must still complete without
        // hanging, exporting the segment already on disk, and whenIdle must resolve cleanly.
        manager.testFinishDelaySeconds = 1.4
        manager.start(width: width, height: height, hasAudio: false, durationSeconds: 15, config: config)
        #expect(await waitUntil { manager.hasPreparedSegment })

        let timeoutFrames = 75 // 1.25 s: segment 1 (1.0 s, delayed 1.4 s) + segment 2 (0.25 s, immediate)
        let timeoutClock = ContinuousClock.now
        for i in 0..<timeoutFrames {
            let target = timeoutClock + .nanoseconds(Int64(UInt64(i) * frameIntervalNs))
            let now = ContinuousClock.now
            if target > now {
                try await Task.sleep(for: target - now)
            }
            if let sb = makeSample(index: i, ptsValue: CMTimeValue(i)) {
                manager.appendProcessedVideoFrame(sampleBuffer: sb, renderer: renderer)
            }
        }

        let timedOutURL: URL = try await withCheckedThrowingContinuation { cont in
            manager.saveReplay(to: tempDir) { result in
                cont.resume(with: result)
            }
        }
        #expect(FileManager.default.fileExists(atPath: timedOutURL.path))
        let timedOutDuration = CMTimeGetSeconds(try await AVURLAsset(url: timedOutURL).load(.duration))
        #expect(timedOutDuration >= 0.10)

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            manager.stop { cont.resume() }
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            manager.whenIdle { cont.resume() }
        }
    }

    private static func accountedMissingFrames(
        in ptsList: [Double],
        fps: Double
    ) -> (missingFrames: Int, maxGapMs: Double, worstTime: Double) {
        var missingFrames = 0
        var maxGapMs = 0.0
        var worstTime = 0.0
        for idx in 1..<ptsList.count {
            let dt = ptsList[idx] - ptsList[idx - 1]
            let missing = max(0, Int((dt * fps).rounded()) - 1)
            missingFrames += missing
            let gapMs = dt * 1000.0
            if gapMs > maxGapMs {
                maxGapMs = gapMs
                worstTime = ptsList[idx - 1]
            }
        }
        return (missingFrames, maxGapMs, worstTime)
    }

    @Test("Y1 & Y2 regression: Instant Replay audio stays within 1 ms across leading buffers, trims, late starts, mid-clip gaps, skipped formats, and matches recording elst/sgpd atoms")
    func replayAudioSyncAndMP4PrimingAtoms() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrismReplaySyncTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let width = 320
        let height = 180
        let fps = 30
        let sampleRate = 48_000.0
        let framesPerAudioBuffer = 1024

        var stereoASBD = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var stereoDesc: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: nil, asbd: &stereoASBD, layoutSize: 0, layout: nil,
            magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &stereoDesc
        )
        let audioFormat = try #require(stereoDesc)

        var monoInt16ASBD = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var monoDesc: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: nil, asbd: &monoInt16ASBD, layoutSize: 0, layout: nil,
            magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &monoDesc
        )
        let mismatchedFormat = try #require(monoDesc)

        // Pre-allocate reusable black/flash pixel buffers so the sync scenarios don't allocate ~1,800 IOSurfaces.
        let pbAttrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
        func makeReusableBGRA(flash: Bool) throws -> (CVPixelBuffer, CMVideoFormatDescription) {
            var pb: CVPixelBuffer?
            #expect(CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, pbAttrs as CFDictionary, &pb) == kCVReturnSuccess)
            let pixelBuffer = try #require(pb)
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
                memset(base, flash ? 0xFF : 0x00, CVPixelBufferGetBytesPerRow(pixelBuffer) * height)
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
            var formatDesc: CMVideoFormatDescription?
            #expect(CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &formatDesc
            ) == noErr)
            return (pixelBuffer, try #require(formatDesc))
        }
        let (blackPB, blackDesc) = try makeReusableBGRA(flash: false)
        let (flashPB, flashDesc) = try makeReusableBGRA(flash: true)

        func makeVideoFrame(index: Int, flash: Bool) -> CMSampleBuffer? {
            let pixelBuffer = flash ? flashPB : blackPB
            let desc = flash ? flashDesc : blackDesc
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: CMTimeScale(fps)),
                presentationTimeStamp: CMTime(value: CMTimeValue(index), timescale: CMTimeScale(fps)),
                decodeTimeStamp: .invalid
            )
            var sb: CMSampleBuffer?
            CMSampleBufferCreateReadyWithImageBuffer(
                allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer,
                formatDescription: desc, sampleTiming: &timing, sampleBufferOut: &sb
            )
            return sb
        }

        func appendVideoReliably(_ sampleBuffer: CMSampleBuffer, to manager: ReplayBufferManager) async {
            let boxed = UncheckedSendableBox(sampleBuffer)
            let dropsBefore = manager.dropCounts.encoderBackpressure
            manager.appendVideoSampleBuffer(boxed.value)
            await manager.drainWriterQueue()
            if manager.dropCounts.encoderBackpressure == dropsBefore {
                return
            }
            _ = await waitUntil(timeout: .seconds(2), pollInterval: .milliseconds(2)) {
                let before = manager.dropCounts.encoderBackpressure
                manager.appendVideoSampleBuffer(boxed.value)
                await manager.drainWriterQueue()
                return manager.dropCounts.encoderBackpressure == before
            }
        }

        func makeClickAudioBuffer(startSample: Int, clickSample: Int) -> CMSampleBuffer? {
            var samples = [Float](repeating: 0, count: framesPerAudioBuffer * 2)
            for i in 0..<framesPerAudioBuffer {
                let globalSample = startSample + i
                if globalSample >= clickSample && globalSample < clickSample + 240 {
                    // Sharp step onset at exact `clickSample` followed by high-energy 2 kHz burst.
                    let offset = globalSample - clickSample
                    let val: Float = (offset == 0) ? 0.9 : Float(0.85 * cos(2.0 * Double.pi * 2000.0 * Double(offset) / sampleRate))
                    samples[2 * i] = val
                    samples[2 * i + 1] = val
                }
            }
            let byteCount = samples.count * MemoryLayout<Float>.size
            var block: CMBlockBuffer?
            CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteCount,
                blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                dataLength: byteCount, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
            )
            guard let block else { return nil }
            samples.withUnsafeBytes { raw in
                _ = CMBlockBufferReplaceDataBytes(
                    with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: byteCount
                )
            }
            var buffer: CMSampleBuffer?
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: audioFormat,
                sampleCount: framesPerAudioBuffer,
                presentationTimeStamp: CMTime(value: CMTimeValue(startSample), timescale: 48_000),
                packetDescriptions: nil, sampleBufferOut: &buffer
            )
            return buffer
        }

        func makeMismatchedMonoBuffer(startSample: Int) -> CMSampleBuffer? {
            let byteCount = framesPerAudioBuffer * MemoryLayout<Int16>.size
            var block: CMBlockBuffer?
            CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteCount,
                blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                dataLength: byteCount, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
            )
            guard let block else { return nil }
            _ = CMBlockBufferFillDataBytes(with: 0, blockBuffer: block, offsetIntoDestination: 0, dataLength: byteCount)
            var buffer: CMSampleBuffer?
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: mismatchedFormat,
                sampleCount: framesPerAudioBuffer,
                presentationTimeStamp: CMTime(value: CMTimeValue(startSample), timescale: 48_000),
                packetDescriptions: nil, sampleBufferOut: &buffer
            )
            return buffer
        }

        func measureAudioMinusVideoMs(url: URL) async throws -> Double {
            let asset = AVURLAsset(url: url)
            let videoTrack = try #require(try await asset.loadTracks(withMediaType: .video).first)
            let audioTrack = try #require(try await asset.loadTracks(withMediaType: .audio).first)

            // 1. Find exact flash frame PTS
            let vReader = try AVAssetReader(asset: asset)
            let vOut = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ])
            vReader.add(vOut)
            #expect(vReader.startReading())
            var flashTime: Double?
            while let sample = vOut.copyNextSampleBuffer() {
                if let pb = CMSampleBufferGetImageBuffer(sample) {
                    CVPixelBufferLockBaseAddress(pb, .readOnly)
                    let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self)
                    let bpr = CVPixelBufferGetBytesPerRow(pb)
                    let px = base.map { Int($0[(height / 2) * bpr + (width / 2) * 4 + 1]) } ?? 0
                    CVPixelBufferUnlockBaseAddress(pb, .readOnly)
                    if px > 180 {
                        flashTime = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
                        break
                    }
                }
            }
            let tFlash = try #require(flashTime, "flash frame not found in \(url.lastPathComponent)")

            // 2. Find exact audio click onset PTS
            let aReader = try AVAssetReader(asset: asset)
            let aOut = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsNonInterleaved: false,
                AVLinearPCMIsBigEndianKey: false
            ])
            aReader.add(aOut)
            #expect(aReader.startReading())
            var clickTime: Double?
            while let sample = aOut.copyNextSampleBuffer() {
                let bufPTS = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
                guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
                var length = 0
                var pointer: UnsafeMutablePointer<CChar>?
                guard CMBlockBufferGetDataPointer(
                    block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &pointer
                ) == kCMBlockBufferNoErr, let pointer else { continue }
                let floats = UnsafeRawPointer(pointer).assumingMemoryBound(to: Float.self)
                let frameCount = length / (MemoryLayout<Float>.size * 2)
                for f in 0..<frameCount {
                    if abs(floats[f * 2]) > 0.25 {
                        clickTime = bufPTS + Double(f) / sampleRate
                        break
                    }
                }
                if clickTime != nil { break }
            }
            let tClick = try #require(clickTime, "audio click not found in \(url.lastPathComponent)")
            return (tClick - tFlash) * 1000.0
        }

        func runSyncScenario(
            name: String,
            totalSeconds: Double,
            targetDurationSeconds: Int,
            segmentDurationSeconds: Double,
            eventSeconds: Double,
            audioStartSeconds: Double,
            missingGap: Range<Double>? = nil,
            mismatchedGap: Range<Double>? = nil
        ) async throws -> URL {
            let manager = ReplayBufferManager(segmentDurationSeconds: segmentDurationSeconds)
            var config = RecordingConfig()
            config.codec = .h264
            config.includeAudio = true
            config.includeEffectsInRecordings = false
            manager.start(width: width, height: height, hasAudio: true, durationSeconds: targetDurationSeconds, config: config)

            let totalFrames = Int((totalSeconds * Double(fps)).rounded())
            let eventFrame = Int((eventSeconds * Double(fps)).rounded())
            let exactEventTime = Double(eventFrame) / Double(fps)
            let clickSample = Int((exactEventTime * sampleRate).rounded())
            var audioSample = Int((audioStartSeconds * sampleRate).rounded())
            let segFrames = Int((segmentDurationSeconds * Double(fps)).rounded())

            for i in 0..<totalFrames {
                let frameTime = Double(i) / Double(fps)
                while Double(audioSample) / sampleRate <= frameTime {
                    let tAud = Double(audioSample) / sampleRate
                    if let gap = missingGap, gap.contains(tAud) {
                        // Drop audio buffers inside gap
                    } else if let badGap = mismatchedGap, badGap.contains(tAud) {
                        if let bad = makeMismatchedMonoBuffer(startSample: audioSample) {
                            manager.appendAudioSampleBuffer(bad)
                        }
                    } else if let buf = makeClickAudioBuffer(startSample: audioSample, clickSample: clickSample) {
                        manager.appendAudioSampleBuffer(buf)
                    }
                    audioSample += framesPerAudioBuffer
                }
                if i > 0 && segFrames > 0 && i % segFrames == 0 {
                    #expect(await waitUntil { manager.hasSpareSegment })
                }
                if let sb = makeVideoFrame(index: i, flash: i == eventFrame) {
                    await appendVideoReliably(sb, to: manager)
                }
            }

            let outDir = tempDir.appendingPathComponent(name, isDirectory: true)
            let savedURL: URL = try await withCheckedThrowingContinuation { cont in
                manager.saveReplay(to: outDir) { cont.resume(with: $0) }
            }
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                manager.stop { cont.resume() }
            }
            #expect(manager.lastSaveAudioIssue == nil, "\(name): audio issue \(manager.lastSaveAudioIssue ?? "")")
            return savedURL
        }

        // Row 1: 5.2 s clip with audio starting -10 ms before t = 0 (straddling clip start)
        let row1URL = try await runSyncScenario(
            name: "row1-5s2", totalSeconds: 5.2, targetDurationSeconds: 15,
            segmentDurationSeconds: 2.0, eventSeconds: 2.5, audioStartSeconds: -0.010
        )
        let row1Offset = try await measureAudioMinusVideoMs(url: row1URL)
        #expect(abs(row1Offset) <= 1.0, "Row 1 (5.2 s clip) offset \(row1Offset) ms exceeds 1 ms")

        // Row 2: 18.3 s capture trimmed to 15 s (leading buffer + mid-keyframe trim)
        let row2URL = try await runSyncScenario(
            name: "row2-18s3-trim15", totalSeconds: 18.3, targetDurationSeconds: 15,
            segmentDurationSeconds: 5.0, eventSeconds: 10.0, audioStartSeconds: -0.010
        )
        let row2Offset = try await measureAudioMinusVideoMs(url: row2URL)
        #expect(abs(row2Offset) <= 1.0, "Row 2 (18.3 s trimmed to 15 s) offset \(row2Offset) ms exceeds 1 ms")

        // Row 3: Audio starts 0.2 s late in 5.2 s clip
        let row3URL = try await runSyncScenario(
            name: "row3-late-0s2", totalSeconds: 5.2, targetDurationSeconds: 15,
            segmentDurationSeconds: 2.0, eventSeconds: 2.5, audioStartSeconds: 0.200
        )
        let row3Offset = try await measureAudioMinusVideoMs(url: row3URL)
        #expect(abs(row3Offset) <= 1.0, "Row 3 (audio 0.2 s late) offset \(row3Offset) ms exceeds 1 ms")

        // Row 4: Audio starts 3.6 s in during 18.3 s capture trimmed to 15 s
        let row4URL = try await runSyncScenario(
            name: "row4-late-3s6-trim15", totalSeconds: 18.3, targetDurationSeconds: 15,
            segmentDurationSeconds: 5.0, eventSeconds: 10.0, audioStartSeconds: 3.600
        )
        let row4Offset = try await measureAudioMinusVideoMs(url: row4URL)
        #expect(abs(row4Offset) <= 1.0, "Row 4 (audio 3.6 s late, trimmed) offset \(row4Offset) ms exceeds 1 ms")

        // Row 5a: 0.4 s of audio missing mid-clip -> click AFTER the gap stays in sync within 1 ms
        let row5aURL = try await runSyncScenario(
            name: "row5a-mid-gap", totalSeconds: 5.2, targetDurationSeconds: 15,
            segmentDurationSeconds: 2.0, eventSeconds: 3.0, audioStartSeconds: -0.010,
            missingGap: 1.5..<1.9
        )
        let row5aOffset = try await measureAudioMinusVideoMs(url: row5aURL)
        #expect(abs(row5aOffset) <= 1.0, "Row 5a (0.4 s missing mid-clip) offset \(row5aOffset) ms exceeds 1 ms")

        // Row 5b: 0.4 s of mismatched-format buffers skipped mid-clip -> click AFTER stays in sync within 1 ms
        let row5bURL = try await runSyncScenario(
            name: "row5b-mismatched-gap", totalSeconds: 5.2, targetDurationSeconds: 15,
            segmentDurationSeconds: 2.0, eventSeconds: 3.0, audioStartSeconds: -0.010,
            mismatchedGap: 1.5..<1.9
        )
        let row5bOffset = try await measureAudioMinusVideoMs(url: row5bURL)
        #expect(abs(row5bOffset) <= 1.0, "Row 5b (0.4 s skipped mismatched format) offset \(row5bOffset) ms exceeds 1 ms")

        // Video-only clip (no audio) exports cleanly via AVAssetWriter passthrough
        let videoOnlyMgr = ReplayBufferManager(segmentDurationSeconds: 1.0)
        var voConfig = RecordingConfig()
        voConfig.codec = .h264
        voConfig.includeAudio = false
        voConfig.includeEffectsInRecordings = false
        videoOnlyMgr.start(width: width, height: height, hasAudio: false, durationSeconds: 15, config: voConfig)
        for i in 0..<66 {
            if i > 0 && i % 30 == 0 {
                #expect(await waitUntil { videoOnlyMgr.hasSpareSegment })
            }
            if let sb = makeVideoFrame(index: i, flash: i == 30) {
                videoOnlyMgr.appendVideoSampleBuffer(sb)
            }
            await videoOnlyMgr.drainWriterQueue()
        }
        let voDir = tempDir.appendingPathComponent("video-only", isDirectory: true)
        let voURL: URL = try await withCheckedThrowingContinuation { cont in
            videoOnlyMgr.saveReplay(to: voDir) { cont.resume(with: $0) }
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            videoOnlyMgr.stop { cont.resume() }
        }
        let voAsset = AVURLAsset(url: voURL)
        #expect(try await voAsset.loadTracks(withMediaType: .video).count == 1)
        #expect(try await voAsset.loadTracks(withMediaType: .audio).isEmpty)

        // Compare ISO BMFF MP4 audio priming atoms (`elst` media_time == 2112 & `sgpd` roll)
        // between our saved replay and a normal RecordingManager recording.
        let recDir = tempDir.appendingPathComponent("reference-rec", isDirectory: true)
        try FileManager.default.createDirectory(at: recDir, withIntermediateDirectories: true)
        let recorder = RecordingManager()
        var recConfig = RecordingConfig()
        recConfig.codec = .h264
        recConfig.includeAudio = true
        recConfig.includeEffectsInRecordings = false
        recConfig.customDirectory = recDir
        let recStarted = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
            recorder.startRecording(width: width, height: height, hasAudio: true, config: recConfig) { result in
                cont.resume(with: result)
            }
        }
        var recAud = 0
        for i in 0..<45 {
            let t = Double(i) / Double(fps)
            while Double(recAud) / sampleRate <= t {
                if let buf = makeClickAudioBuffer(startSample: recAud, clickSample: 24_000) {
                    recorder.appendAudioSampleBuffer(buf)
                }
                recAud += framesPerAudioBuffer
            }
            if let sb = makeVideoFrame(index: i, flash: i == 15) {
                recorder.appendVideoSampleBuffer(sb)
            }
        }
        let recURL = try #require(await withCheckedContinuation { (cont: CheckedContinuation<URL?, Never>) in
            recorder.stopRecording { url in
                cont.resume(returning: url)
            }
        })
        #expect(recURL == recStarted)

        let replayAtoms = try Self.inspectMP4AudioSyncAtoms(url: row1URL)
        let recordingAtoms = try Self.inspectMP4AudioSyncAtoms(url: recURL)
        #expect(recordingAtoms.elstMediaTime == 2112, "Reference recording elst media_time was \(String(describing: recordingAtoms.elstMediaTime))")
        #expect(replayAtoms.elstMediaTime == recordingAtoms.elstMediaTime, "Replay elst media_time \(String(describing: replayAtoms.elstMediaTime)) != recording \(String(describing: recordingAtoms.elstMediaTime))")
        #expect(recordingAtoms.hasRollSGPD, "Reference recording missing sgpd roll group")
        #expect(replayAtoms.hasRollSGPD, "Replay missing sgpd roll group")

        // HDR10 passthrough check: verify AVAssetWriter video passthrough preserves BT.2020 + PQ tags.
        let hdrMgr = ReplayBufferManager(segmentDurationSeconds: 1.0)
        var hdrConfig = RecordingConfig()
        hdrConfig.codec = .hevc
        hdrConfig.includeAudio = true
        hdrConfig.includeEffectsInRecordings = false
        hdrMgr.start(
            width: width,
            height: height,
            hasAudio: true,
            durationSeconds: 15,
            config: hdrConfig,
            hdrSignalDetected: true,
            detectedHDRMode: .hdr10PQ
        )
        var hdrPBOut: CVPixelBuffer?
        CVPixelBufferCreate(
            kCFAllocatorDefault, width, height,
            kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, pbAttrs as CFDictionary, &hdrPBOut
        )
        let hdrPB = try #require(hdrPBOut)
        CVBufferSetAttachment(hdrPB, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
        CVBufferSetAttachment(hdrPB, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
        CVBufferSetAttachment(hdrPB, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
        var hdrDescOut: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: hdrPB, formatDescriptionOut: &hdrDescOut)
        let hdrDesc = try #require(hdrDescOut)
        var hdrAudio = 0
        for i in 0..<45 {
            let t = Double(i) / Double(fps)
            while Double(hdrAudio) / sampleRate <= t {
                if let buf = makeClickAudioBuffer(startSample: hdrAudio, clickSample: 24_000) {
                    hdrMgr.appendAudioSampleBuffer(buf)
                }
                hdrAudio += framesPerAudioBuffer
            }
            if i > 0 && i % 30 == 0 {
                #expect(await waitUntil { hdrMgr.hasSpareSegment })
            }
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: CMTimeScale(fps)),
                presentationTimeStamp: CMTime(value: CMTimeValue(i), timescale: CMTimeScale(fps)),
                decodeTimeStamp: .invalid
            )
            var sb: CMSampleBuffer?
            CMSampleBufferCreateReadyWithImageBuffer(
                allocator: kCFAllocatorDefault, imageBuffer: hdrPB,
                formatDescription: hdrDesc, sampleTiming: &timing, sampleBufferOut: &sb
            )
            if let sb {
                await appendVideoReliably(sb, to: hdrMgr)
            }
        }
        let hdrDir = tempDir.appendingPathComponent("hdr10-replay", isDirectory: true)
        let hdrURL: URL = try await withCheckedThrowingContinuation { cont in
            hdrMgr.saveReplay(to: hdrDir) { cont.resume(with: $0) }
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            hdrMgr.stop { cont.resume() }
        }
        let hdrAsset = AVURLAsset(url: hdrURL)
        let hdrVideoTrack = try #require(try await hdrAsset.loadTracks(withMediaType: .video).first)
        let hdrDescs = try await hdrVideoTrack.load(.formatDescriptions)
        let hdrFmt = try #require(hdrDescs.first)
        let hdrExts = CMFormatDescriptionGetExtensions(hdrFmt) as? [String: Any]
        #expect(hdrExts?[kCVImageBufferColorPrimariesKey as String] as? String == (kCVImageBufferColorPrimaries_ITU_R_2020 as String))
        #expect(hdrExts?[kCVImageBufferTransferFunctionKey as String] as? String == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String))
    }

    @Test("Z1 regression: steady tone with audio timestamps wobbling up to 3 ms saves with zero audible ticks")
    func replayAudioWobblingTimestampsProducesNoTicks() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrismReplayWobbleTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let manager = ReplayBufferManager(segmentDurationSeconds: 1.0)
        var config = RecordingConfig()
        config.codec = .h264
        config.includeAudio = true
        config.includeEffectsInRecordings = false
        manager.start(width: 320, height: 180, hasAudio: true, durationSeconds: 15, config: config)

        let sampleRate = 48_000.0
        let framesPerBuffer = 1024
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0
        )
        var audioFormat: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil,
            magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &audioFormat
        )
        let toneFormat = try #require(audioFormat)

        // Deterministic timestamp wobble up to ±3 ms (+144 samples = +3.0 ms step on a 48 kHz clock).
        let wobblePatternSamples = [0, 72, -72, 144, 0, -48, 120, -72]
        var bufferIndex = 0
        func wobbledToneBuffer(startFrame: Int) -> CMSampleBuffer? {
            let wobble = wobblePatternSamples[bufferIndex % wobblePatternSamples.count]
            bufferIndex += 1
            var samples = [Float](repeating: 0, count: framesPerBuffer * 2)
            for i in 0..<framesPerBuffer {
                let value = Float(0.5 * sin(2 * Double.pi * 440 * Double(startFrame + i) / sampleRate))
                samples[2 * i] = value
                samples[2 * i + 1] = value
            }
            let byteCount = samples.count * MemoryLayout<Float>.size
            var block: CMBlockBuffer?
            CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteCount,
                blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                dataLength: byteCount, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
            )
            guard let block else { return nil }
            samples.withUnsafeBytes { raw in
                _ = CMBlockBufferReplaceDataBytes(
                    with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: byteCount
                )
            }
            var buffer: CMSampleBuffer?
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: toneFormat,
                sampleCount: framesPerBuffer,
                presentationTimeStamp: CMTime(value: CMTimeValue(startFrame + wobble), timescale: 48_000),
                packetDescriptions: nil, sampleBufferOut: &buffer
            )
            return buffer
        }

        var wobblePBOut: CVPixelBuffer?
        let wobbleAttrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
        CVPixelBufferCreate(kCFAllocatorDefault, 320, 180, kCVPixelFormatType_32BGRA, wobbleAttrs as CFDictionary, &wobblePBOut)
        let wobblePB = try #require(wobblePBOut)
        var wobbleDescOut: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: wobblePB, formatDescriptionOut: &wobbleDescOut
        )
        let wobbleDesc = try #require(wobbleDescOut)
        var audioFrame = 0
        for i in 0..<120 { // 4.0 s at 30 fps
            let frameTime = CMTime(value: CMTimeValue(i), timescale: 30)
            while CMTime(value: CMTimeValue(audioFrame), timescale: 48_000) <= frameTime {
                if let tone = wobbledToneBuffer(startFrame: audioFrame) {
                    manager.appendAudioSampleBuffer(tone)
                }
                audioFrame += framesPerBuffer
            }
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: 30),
                presentationTimeStamp: frameTime,
                decodeTimeStamp: .invalid
            )
            var sb: CMSampleBuffer?
            CMSampleBufferCreateReadyWithImageBuffer(
                allocator: kCFAllocatorDefault, imageBuffer: wobblePB,
                formatDescription: wobbleDesc, sampleTiming: &timing, sampleBufferOut: &sb
            )
            if i > 0 && i % 30 == 0 {
                #expect(await waitUntil { manager.hasSpareSegment })
            }
            if let sb {
                let boxed = UncheckedSendableBox(sb)
                let dropsBefore = manager.dropCounts.encoderBackpressure
                manager.appendVideoSampleBuffer(boxed.value)
                await manager.drainWriterQueue()
                if manager.dropCounts.encoderBackpressure != dropsBefore {
                    _ = await waitUntil(timeout: .seconds(2), pollInterval: .milliseconds(2)) {
                        let before = manager.dropCounts.encoderBackpressure
                        manager.appendVideoSampleBuffer(boxed.value)
                        await manager.drainWriterQueue()
                        return manager.dropCounts.encoderBackpressure == before
                    }
                }
            }
        }

        let exportDir = tempDir.appendingPathComponent("Exports", isDirectory: true)
        let savedURL: URL = try await withCheckedThrowingContinuation { cont in
            manager.saveReplay(to: exportDir) { cont.resume(with: $0) }
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            manager.stop { cont.resume() }
        }
        #expect(manager.lastSaveAudioIssue == nil, "audio dropped: \(manager.lastSaveAudioIssue ?? "")")

        let asset = AVURLAsset(url: savedURL)
        let audioTrack = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false
        ])
        reader.add(output)
        #expect(reader.startReading())

        var left: [Float] = []
        var channels = 2
        while let buffer = output.copyNextSampleBuffer() {
            if let desc = CMSampleBufferGetFormatDescription(buffer),
               let decoded = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee {
                channels = max(1, Int(decoded.mChannelsPerFrame))
            }
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            var length = 0
            var pointer: UnsafeMutablePointer<CChar>?
            guard CMBlockBufferGetDataPointer(
                block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &pointer
            ) == kCMBlockBufferNoErr, let pointer else { continue }
            let floats = UnsafeRawPointer(pointer).assumingMemoryBound(to: Float.self)
            for frame in 0..<(length / (4 * channels)) {
                left.append(floats[frame * channels])
            }
        }
        #expect(left.count > Int(sampleRate * 3.0))

        let edge = Int(sampleRate * 0.05)
        var maxJump: Float = 0
        if left.count > 2 * edge + 1 {
            for i in (edge + 1)..<(left.count - edge) {
                maxJump = max(maxJump, abs(left[i] - left[i - 1]))
            }
        }
        #expect(maxJump < 0.1, "largest sample-to-sample jump \(maxJump) indicates silence tick injected during 3 ms wobble")
    }

    /// Parses ISO BMFF MP4 boxes to extract the audio (`soun`) track's first non-empty `elst`
    /// `media_time` and whether its `stbl` contains a `sgpd` box with grouping type `roll`.
    private static func inspectMP4AudioSyncAtoms(url: URL) throws -> (elstMediaTime: Int64?, hasRollSGPD: Bool) {
        let data = try Data(contentsOf: url)
        let bytes = [UInt8](data)

        func readU32(_ offset: Int) -> UInt32 {
            (UInt32(bytes[offset]) << 24)
                | (UInt32(bytes[offset + 1]) << 16)
                | (UInt32(bytes[offset + 2]) << 8)
                | UInt32(bytes[offset + 3])
        }
        func readU64(_ offset: Int) -> UInt64 {
            (UInt64(readU32(offset)) << 32) | UInt64(readU32(offset + 4))
        }
        func boxType(_ offset: Int) -> String {
            String(bytes: bytes[offset..<(offset + 4)], encoding: .ascii) ?? ""
        }
        func children(in range: Range<Int>) -> [(type: String, payload: Range<Int>)] {
            var result: [(String, Range<Int>)] = []
            var pos = range.lowerBound
            while pos + 8 <= range.upperBound {
                var size = Int(readU32(pos))
                let type = boxType(pos + 4)
                var header = 8
                if size == 1 {
                    guard pos + 16 <= range.upperBound else { break }
                    size = Int(readU64(pos + 8))
                    header = 16
                } else if size == 0 {
                    size = range.upperBound - pos
                }
                guard size >= header, pos + size <= range.upperBound else { break }
                result.append((type, (pos + header)..<(pos + size)))
                pos += size
            }
            return result
        }

        for top in children(in: 0..<bytes.count) where top.type == "moov" {
            for trak in children(in: top.payload) where trak.type == "trak" {
                let trakKids = children(in: trak.payload)
                guard let mdia = trakKids.first(where: { $0.type == "mdia" }) else { continue }
                let mdiaKids = children(in: mdia.payload)
                guard let hdlr = mdiaKids.first(where: { $0.type == "hdlr" }),
                      hdlr.payload.count >= 12,
                      boxType(hdlr.payload.lowerBound + 8) == "soun" else {
                    continue
                }

                var elstMediaTime: Int64?
                if let edts = trakKids.first(where: { $0.type == "edts" }),
                   let elst = children(in: edts.payload).first(where: { $0.type == "elst" }),
                   elst.payload.count >= 8 {
                    let version = bytes[elst.payload.lowerBound]
                    let entryCount = Int(readU32(elst.payload.lowerBound + 4))
                    var pos = elst.payload.lowerBound + 8
                    for _ in 0..<entryCount {
                        let mediaTime: Int64
                        if version == 1 {
                            guard pos + 20 <= elst.payload.upperBound else { break }
                            mediaTime = Int64(bitPattern: readU64(pos + 8))
                            pos += 20
                        } else {
                            guard pos + 12 <= elst.payload.upperBound else { break }
                            mediaTime = Int64(Int32(bitPattern: readU32(pos + 4)))
                            pos += 12
                        }
                        if mediaTime >= 0 {
                            elstMediaTime = mediaTime
                            break
                        }
                    }
                }

                var hasRollSGPD = false
                if let minf = mdiaKids.first(where: { $0.type == "minf" }),
                   let stbl = children(in: minf.payload).first(where: { $0.type == "stbl" }) {
                    for box in children(in: stbl.payload) where box.type == "sgpd" {
                        if box.payload.count >= 8, boxType(box.payload.lowerBound + 4) == "roll" {
                            hasRollSGPD = true
                            break
                        }
                    }
                }
                return (elstMediaTime, hasRollSGPD)
            }
        }
        return (nil, false)
    }
}

// MARK: - Source switching (R15) and Display P3 replay (R16)

extension PrismTests {
    /// A solid red BGRA (or unfilled/zeroed YUV) sample, optionally tagged with colour primaries.
    static func makeSwitchSample(
        width: Int,
        height: Int,
        index: Int64,
        format: OSType = kCVPixelFormatType_32BGRA,
        primaries: CFString? = nil,
        fill: UInt32 = 0xFFFF_0000
    ) throws -> CMSampleBuffer {
        var created: CVPixelBuffer?
        let attributes = [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, format, attributes, &created)
        let buffer = try #require(created)
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt32.self)
        for word in 0..<(CVPixelBufferGetBytesPerRow(buffer) * height / 4) { base[word] = fill }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        if let primaries {
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, primaries, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        }
        var description: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer, formatDescriptionOut: &description)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 60),
                                        presentationTimeStamp: CMTime(value: index, timescale: 60), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer,
                                                 formatDescription: try #require(description), sampleTiming: &timing, sampleBufferOut: &sample)
        return try #require(sample)
    }

    @Test("R15 regression: late frames from the old source leave nothing behind after a switch")
    func lateFramesDoNotSurviveSourceSwitch() async throws {
        let renderer = try #require(MetalRenderer(useDefaultArchive: false))
        let layer = CAMetalLayer()
        layer.drawableSize = CGSize(width: 64, height: 64)
        renderer.attach(metalLayer: layer)
        let tracker = LatencyTracker()
        let delegate = VideoSampleDelegate(session: AVCaptureSession(), renderer: renderer, latencyTracker: tracker,
                                           recordingManager: RecordingManager())
        let output = AVCaptureVideoDataOutput()
        let connection = AVCaptureConnection(inputPorts: [], output: output)
        let captureQueue = DispatchQueue(label: "prism.test.capture")
        output.setSampleBufferDelegate(delegate, queue: captureQueue)

        VideoSampleDelegate.detach(from: output)
        #expect(output.sampleBufferDelegate == nil, "No frame may arrive while the session is reconfigured")

        // A callback that already started when delivery stopped, still running when it resumes.
        let late = UncheckedSendableBox(try Self.makeSwitchSample(width: 960, height: 720, index: 1,
                                                                  primaries: kCVImageBufferColorPrimaries_P3_D65))
        let boxedOutput = UncheckedSendableBox(output)
        let boxedConnection = UncheckedSendableBox(connection)
        captureQueue.async {
            Thread.sleep(forTimeInterval: 0.05)
            delegate.captureOutput(boxedOutput.value, didOutput: late.value, from: boxedConnection.value)
        }
        delegate.attachForNewSource(to: output, queue: captureQueue)
        #expect(output.sampleBufferDelegate === delegate)
        #expect(tracker.activeDimensions() == nil, "The old source's size must not reach Instant Replay")

        // The new source's blank first frame must still be filtered.
        let blank = try Self.makeSwitchSample(width: 1280, height: 720, index: 2, format: kCVPixelFormatType_422YpCbCr8_yuvs, fill: 0)
        delegate.captureOutput(output, didOutput: blank, from: connection)
        #expect(tracker.activeDimensions() == nil, "The blank-frame filter must still be armed")

        // An untagged source with the old size and pixel format must not inherit Display P3.
        for index in 3..<8 {
            delegate.captureOutput(output, didOutput: try Self.makeSwitchSample(width: 960, height: 720, index: Int64(index)), from: connection)
            await delegate.drainRenderQueue()
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(tracker.activeDimensions()?.width == 960)
        #expect(!renderer.isDisplayP3SignalDetected, "The old source's colours must not stick")
    }

    @Test("R15: rapid source switches under constant frames never hang or lose the delegate")
    func rapidSourceSwitchesNeverHang() async throws {
        let renderer = try #require(MetalRenderer(useDefaultArchive: false))
        let delegate = VideoSampleDelegate(session: AVCaptureSession(), renderer: renderer, latencyTracker: LatencyTracker(),
                                           recordingManager: RecordingManager())
        let output = UncheckedSendableBox(AVCaptureVideoDataOutput())
        let connection = UncheckedSendableBox(AVCaptureConnection(inputPorts: [], output: output.value))
        let captureQueue = DispatchQueue(label: "prism.test.capture")
        let sessionQueue = DispatchQueue(label: "prism.test.session")
        let sample = UncheckedSendableBox(try Self.makeSwitchSample(width: 320, height: 180, index: 1))
        for _ in 0..<500 {
            captureQueue.async { delegate.captureOutput(output.value, didOutput: sample.value, from: connection.value) }
        }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            for _ in 0..<200 {
                sessionQueue.async {
                    VideoSampleDelegate.detach(from: output.value)
                    delegate.attachForNewSource(to: output.value, queue: captureQueue)
                }
            }
            sessionQueue.async { done.resume() }
        }
        #expect(output.value.sampleBufferDelegate === delegate)
    }
}

extension PrismVideoEncoderTests {
    @Test("R16 regression: processed Instant Replay restarts as Display P3 once Auto detects a P3 source", .tags(.realtime))
    @MainActor
    func processedReplayFollowsDetectedDisplayP3() async throws {
        let engine = CaptureEngine()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("prism-r16-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let layer = CAMetalLayer()
        layer.drawableSize = CGSize(width: 64, height: 64)
        engine.renderer?.attach(metalLayer: layer)
        var config = RecordingConfig()
        config.includeEffectsInRecordings = true
        config.codec = .hevc
        config.customDirectory = directory
        engine.recordingConfig = config
        let output = AVCaptureVideoDataOutput()
        let connection = AVCaptureConnection(inputPorts: [], output: output)

        // The buffer starts before the first frame, as it does after a source switch.
        engine.isRunning = true
        engine.replayBufferEnabled = true
        var index: Int64 = 0
        func feed(_ count: Int, until done: () -> Bool = { false }) async throws {
            for _ in 0..<count where !done() {
                let sample = try PrismTests.makeSwitchSample(width: 640, height: 360, index: index, primaries: kCVImageBufferColorPrimaries_P3_D65)
                index += 1
                engine.videoDelegate.captureOutput(output, didOutput: sample, from: connection)
                try await Task.sleep(for: .milliseconds(16))
            }
        }
        try await feed(600) { engine.isDisplayP3SignalDetected }
        #expect(engine.isDisplayP3SignalDetected)
        // Let the restarted buffer prepare its encoder before counting on its frames.
        try await feed(30)
        try await feed(600) { engine.replayBufferManager.hasPreparedSegment }
        try await feed(60)
        engine.saveInstantReplay()
        for _ in 0..<1000 where engine.lastSavedMediaURL == nil { try await Task.sleep(for: .milliseconds(20)) }
        let url = try #require(engine.lastSavedMediaURL)
        let track = try #require(try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first)
        let description = try #require(try await track.load(.formatDescriptions).first)
        let primaries = CMFormatDescriptionGetExtension(description, extensionKey: kCMFormatDescriptionExtension_ColorPrimaries) as? String
        #expect(primaries == kCMFormatDescriptionColorPrimaries_P3_D65 as String)
        engine.replayBufferEnabled = false
        engine.isRunning = false
    }
}

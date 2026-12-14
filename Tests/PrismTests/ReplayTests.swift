import AppKit
import AVFoundation
import CoreAudio
import CoreMedia
import CoreVideo
import Testing
import UniformTypeIdentifiers
@testable import Prism

extension PrismTests {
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
            if let sb {
                manager.appendVideoSampleBuffer(sb)
            }
            try await Task.sleep(for: .milliseconds(12))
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
            if let sb {
                manager.appendVideoSampleBuffer(sb)
            }
            try await Task.sleep(for: .milliseconds(12))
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

    @Test("Battle: ReplayBufferManager survives rapid start/stop/save storms without deadlocking or leaking stale segments")
    func battleReplayBufferStartStopSaveStorm() async throws {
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
        try? await Task.sleep(for: .milliseconds(100))
        #expect(!engine.isReplaySuspendedForMemoryPressure)
        #expect(engine.replayBufferEnabled)
        #expect(engine.notices.contains { $0.source == .replay && $0.severity == .info && $0.message.localizedCaseInsensitiveContains("resumed") })
    }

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
            manager.appendProcessedVideoFrame(sampleBuffer: try #require(sb), renderer: renderer)
            try? await Task.sleep(for: .milliseconds(10))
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

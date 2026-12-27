import AppKit
import Foundation
import Testing
@testable import Prism

@Suite("Security Hardening Tests")
struct SecurityHardeningTests {
    @Test("CubeLUTParser rejects symlinks to oversized files and aborts early on excess entries")
    func cubeLUTHardening() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("prism-lut-sec-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        // Create a sparse oversized file (> 128 MB logical size) and a symlink pointing to it.
        let bigFile = tempDir.appendingPathComponent("big.cube")
        fm.createFile(atPath: bigFile.path, contents: nil)
        let handle = try FileHandle(forWritingTo: bigFile)
        try handle.truncate(atOffset: UInt64(CubeLUTParser.maxFileSizeBytes + 1))
        try handle.close()

        let symlinkURL = tempDir.appendingPathComponent("link.cube")
        try fm.createSymbolicLink(at: symlinkURL, withDestinationURL: bigFile)

        #expect(throws: CubeLUTError.self) {
            _ = try CubeLUTParser.parse(url: symlinkURL)
        }

        // Excess trailing entries beyond LUT_3D_SIZE^3 abort early with incompleteData.
        let excessString = """
        LUT_3D_SIZE 2
        0 0 0
        0 0 1
        0 1 0
        0 1 1
        1 0 0
        1 0 1
        1 1 0
        1 1 1
        0.5 0.5 0.5
        """
        #expect(throws: CubeLUTError.self) {
            _ = try CubeLUTParser.parse(string: excessString)
        }

        // Pre-header triplets before LUT_3D_SIZE must fail immediately with invalidSize.
        let preHeaderTriplets = """
        0 0 0
        0 0 1
        LUT_3D_SIZE 2
        """
        do {
            _ = try CubeLUTParser.parse(string: preHeaderTriplets)
            Issue.record("Expected CubeLUTError.invalidSize for pre-header triplets")
        } catch CubeLUTError.invalidSize {
            // Expected
        }

        // Duplicate LUT_3D_SIZE declarations must be rejected.
        let duplicateSize = """
        LUT_3D_SIZE 2
        LUT_3D_SIZE 2
        0 0 0
        0 0 1
        0 1 0
        0 1 1
        1 0 0
        1 0 1
        1 1 0
        1 1 1
        """
        do {
            _ = try CubeLUTParser.parse(string: duplicateSize)
            Issue.record("Expected CubeLUTError.invalidSize for duplicate LUT_3D_SIZE")
        } catch CubeLUTError.invalidSize {
            // Expected
        }
    }

    @Test("MetalRenderer rejects custom .metal shaders symlinked to files over 4 MB")
    func customMetalSymlinkSizeLimit() throws {
        guard let renderer = MetalRenderer() else { return }
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("prism-metal-sec-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let bigShader = tempDir.appendingPathComponent("big.metal")
        fm.createFile(atPath: bigShader.path, contents: nil)
        let handle = try FileHandle(forWritingTo: bigShader)
        try handle.truncate(atOffset: UInt64(4 * 1024 * 1024 + 1))
        try handle.close()

        let symlinkURL = tempDir.appendingPathComponent("link.metal")
        try fm.createSymbolicLink(at: symlinkURL, withDestinationURL: bigShader)

        var didThrow = false
        do {
            try renderer.loadCustomMetalShader(url: symlinkURL)
        } catch {
            didThrow = true
        }
        #expect(didThrow)
    }

    @Test("ReplayBufferManager creates its session directory with 0700 owner-only permissions")
    func replaySessionDirPermissions() throws {
        let manager = ReplayBufferManager()
        manager.start(
            width: 1280,
            height: 720,
            hasAudio: false,
            durationSeconds: 15,
            config: RecordingConfig()
        )
        defer { manager.stop() }

        let sessionDir = manager.writerState.sync { $0.sessionDir }
        guard let dir = sessionDir else {
            Issue.record("Expected ReplayBufferManager to create a session directory")
            return
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: dir.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o700)
    }

    @MainActor
    @Test("CaptureProfileStore moves oversized profiles.json aside instead of loading it into memory")
    func oversizedProfileFileSafelyMovedAside() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("prism-profile-sec-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let profilesURL = tempDir.appendingPathComponent("profiles.json")
        fm.createFile(atPath: profilesURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: profilesURL)
        try handle.truncate(atOffset: UInt64(CaptureProfileStore.maxProfileFileSizeBytes + 1))
        try handle.close()

        let store = CaptureProfileStore(storageURL: profilesURL)
        #expect(store.profiles.isEmpty)

        // Original oversized file should have been moved aside to profiles.unreadable-*.json
        let items = try fm.contentsOfDirectory(atPath: tempDir.path)
        #expect(items.contains { $0.hasPrefix("profiles.unreadable-") && $0.hasSuffix(".json") })
        #expect(!fm.fileExists(atPath: profilesURL.path))
    }

    @Test("P9 regression: DiagnosticsScrubber redacts paths, usernames, emails, and secrets; report masks device names and never auto-copies")
    func diagnosticsScrubberAndReportBehavior() {
        let fakeUser = "alexsmith"
        let macPath = "/" + "Users" + "/" + fakeUser + "/Movies/Prism/clip.mp4"
        let winPath = "C:\\" + "Users" + "\\" + fakeUser + "\\clip.mp4"
        let fakeEmail = ["alex", "example.com"].joined(separator: "@")
        let fakeGHToken = "ghp_" + String(repeating: "a1", count: 13)
        let fakeAPIKey = "sk-proj-" + String(repeating: "b2", count: 13)
        let dirty = """
        Path: \(macPath)
        Win: \(winPath)
        User: \(fakeUser) opened file
        Email: \(fakeEmail)
        Token: \(fakeGHToken)
        Key: \(fakeAPIKey)
        """
        let clean = DiagnosticsScrubber.scrub(dirty, username: fakeUser)
        #expect(!clean.contains(fakeUser))
        #expect(!clean.contains(fakeEmail))
        #expect(!clean.contains(fakeGHToken))
        #expect(!clean.contains(fakeAPIKey))
        #expect(clean.contains("[REDACTED_EMAIL]"))
        #expect(clean.contains("[REDACTED_TOKEN]"))

        let snapshot = DiagnosticsReportBuilder.Snapshot(
            appVersion: "0.6.3",
            buildNumber: "19",
            osVersion: "macOS 27.3",
            macModel: "MacBookPro18,1",
            gpuName: "Apple M1 Pro",
            metalFXSupported: true,
            sourceDisplayName: "Alex's Personal Cam Link",
            sourceConnectionKind: .usbCapture,
            sourceUniqueID: "0x142000000fd9007b",
            formatSummary: "1920x1080 @ 60 fps",
            fourCC: "yuvs",
            targetFPS: 60,
            actualFPS: 59.9,
            usbTier: "USB 3.0 • 5 Gbps",
            hdrState: "SDR",
            displayP3Detected: false,
            deliveryLatencyMs: 6.2,
            gpuRenderMs: 0.9,
            droppedFrames: 0,
            mailboxSuperseded: 1,
            vsyncSkips: 0,
            renderSkips: 0,
            renderPathLabel: "Direct RGB",
            metalFXActive: false,
            audioDiagnostics: AudioRingBuffer.Diagnostics(trylockMisses: 0, underruns: 0, driftDrops: 1, rewindCount: 0, overflows: 0),
            replayDrops: ReplayBufferManager.DropCounts(),
            isRecording: false,
            recordingCodec: "HEVC",
            recordingBitrateMbps: 20,
            recordingIncludesEffects: true,
            recordingIncludesAudio: true,
            replayEnabled: true,
            replayDurationSeconds: 30,
            replaySuspendedForMemory: false,
            nonDefaultSettings: ["scalingFilter=MetalFX"],
            isFullScreen: true,
            vsyncEnabled: false,
            displayDelayLines: ["- Raised by about a refresh: never"]
        )

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        let maskedReport = DiagnosticsReportBuilder.render(snapshot: snapshot, recentLogs: [], includeDeviceNames: false)
        #expect(!maskedReport.contains("Alex's Personal Cam Link"))
        #expect(maskedReport.contains("USB Capture (VID:0x0FD9 PID:0x007B)"))
        #expect(maskedReport.contains("## App & System"))
        #expect(maskedReport.contains("## Active Source & Signal"))
        #expect(maskedReport.contains("## Telemetry & Audio"))
        #expect(maskedReport.contains("## Recording & Replay"))
        #expect(maskedReport.contains("## Screen Delay with VSync\n- Raised by about a refresh: never"))
        #expect(maskedReport.contains("## Non-Default Settings"))
        #expect(maskedReport.contains("## Recent Logs (Last 15 min)"))
        #expect(pb.string(forType: .string) == nil)

        #expect(maskedReport.contains("- Preview: Full screen, VSync off"))
        let namedReport = DiagnosticsReportBuilder.render(snapshot: snapshot, recentLogs: [], includeDeviceNames: true)
        #expect(namedReport.contains("Alex's Personal Cam Link"))

        #expect(DiagnosticsReportBuilder.copyToPasteboard(maskedReport, pasteboard: pb))
        #expect(pb.string(forType: .string) == maskedReport)
    }

    @Test("R7 regression: DiagnosticsScrubber redacts full-name tokens, word-bounded short usernames, spaced/encoded paths, volumes, and temp folders")
    func diagnosticsScrubberRedactsFullNameTokensWordBoundariesAndPaths() {
        let userRoot = "/" + "Users" + "/"
        let spacedHome = userRoot + "Jane Doe"
        let encodedHome = userRoot + "Jane%20Doe"
        let winSpacedHome = "C:\\" + "Users" + "\\" + "Jane Doe"
        let volPath = "/" + "Volumes" + "/MyExternalSSD/Captures/clip.mp4"
        let varFolderPath = "/" + "private" + "/" + "var" + "/" + "folders/ab/cdef123456/T/tmp.mov"
        let fakeEmail = ["jane.doe", "example.org"].joined(separator: "@")
        let fakeToken = "ghp_" + String(repeating: "c3", count: 14)

        let raw = """
        Spaced: \(spacedHome)/Movies/Prism/a.mp4
        Encoded: file://\(encodedHome)/Desktop/test.cube
        Windows: \(winSpacedHome)\\Videos\\b.mov
        Volume: \(volPath)
        Temp: \(varFolderPath)
        FullName: Jane Doe-Rivera logged in; Rivera saw Doe.
        Email: \(fakeEmail)
        Token: \(fakeToken)
        """
        let cleaned = DiagnosticsScrubber.scrub(
            raw,
            username: "jdoe",
            fullName: "Jane Doe-Rivera",
            homeDirectory: spacedHome
        )
        #expect(!cleaned.contains("Jane Doe"))
        #expect(!cleaned.contains("Jane%20Doe"))
        #expect(!cleaned.contains("Rivera"))
        #expect(!cleaned.contains("MyExternalSSD"))
        #expect(!cleaned.contains("cdef123456"))
        #expect(!cleaned.contains(fakeEmail))
        #expect(!cleaned.contains(fakeToken))
        #expect(cleaned.contains("/Volumes/[VOLUME]"))
        #expect(cleaned.contains("/var/folders/[REDACTED]"))

        // Short 3-4 char usernames must be word-bounded so technical words stay intact.
        for (shortUser, preserved) in [("mark", "benchmark"), ("max", "maximum"), ("sam", "sample")] {
            let text = "user \(shortUser) ran \(preserved) (\(shortUser): ok)"
            let out = DiagnosticsScrubber.scrub(text, username: shortUser, fullName: "", homeDirectory: userRoot + shortUser)
            #expect(out.contains(preserved), "Scrubber corrupted '\(preserved)' for username '\(shortUser)': \(out)")
            #expect(!out.contains(" \(shortUser) "), "Scrubber failed to redact standalone '\(shortUser)': \(out)")
            #expect(out.contains("[USER]"))
        }

        // Planted recentLogs in DiagnosticsReportBuilder.render are scrubbed automatically.
        let snapshot = DiagnosticsReportBuilder.Snapshot(
            appVersion: "0.6.3",
            buildNumber: "19",
            osVersion: "macOS 27.3",
            macModel: "MacBookPro18,1",
            gpuName: "Apple M1 Pro",
            metalFXSupported: true,
            sourceDisplayName: "Test Card",
            sourceConnectionKind: .usbCapture,
            sourceUniqueID: "0x142000000fd9007b",
            formatSummary: "1920x1080 @ 60 fps",
            fourCC: "yuvs",
            targetFPS: 60,
            actualFPS: 60,
            usbTier: "USB 3.0",
            hdrState: "SDR",
            displayP3Detected: false,
            deliveryLatencyMs: 6.0,
            gpuRenderMs: 1.0,
            droppedFrames: 0,
            mailboxSuperseded: 0,
            vsyncSkips: 0,
            renderSkips: 0,
            renderPathLabel: "Direct RGB",
            metalFXActive: false,
            audioDiagnostics: AudioRingBuffer.Diagnostics(bufferedFrames: 512),
            replayDrops: ReplayBufferManager.DropCounts(),
            isRecording: false,
            recordingCodec: "HEVC",
            recordingBitrateMbps: 20,
            recordingIncludesEffects: false,
            recordingIncludesAudio: true,
            replayEnabled: false,
            replayDurationSeconds: 30,
            replaySuspendedForMemory: false,
            nonDefaultSettings: []
        )
        let plantedLogs = ["Opened \(volPath) with \(fakeEmail) and \(fakeToken)"]
        let rendered = DiagnosticsReportBuilder.render(snapshot: snapshot, recentLogs: plantedLogs, includeDeviceNames: false)
        #expect(!rendered.contains("MyExternalSSD"))
        #expect(!rendered.contains(fakeEmail))
        #expect(!rendered.contains(fakeToken))
        #expect(rendered.contains("Buffered 512f"))
    }
}

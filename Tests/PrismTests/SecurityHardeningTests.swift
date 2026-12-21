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
}

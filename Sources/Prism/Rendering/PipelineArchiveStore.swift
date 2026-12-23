import CryptoKit
import Foundation
import Metal
import os

/// Persistent `MTLBinaryArchive` cache storing compiled Metal render pipelines across launches.
///
/// Keyed by `(buildVersion, deviceName, registryID, osVersion)` so app updates, GPU swaps, or OS
/// upgrades automatically start a fresh cache and prune stale `pipelines-*.metallib` files.
/// Serialization is debounced on a background `.utility` serial queue with atomic temp-file swap.
public final class PipelineArchiveStore: Sendable {
    public static let maxArchiveBytes: Int64 = 64 * 1024 * 1024
    private static let debounceSeconds: TimeInterval = 5.0

    public let archiveURL: URL
    public let archiveKey: String
    private let cacheDirectory: URL
    private let deviceBox: UncheckedSendableBox<MTLDevice>
    private let queue = DispatchQueue(label: "com.prism.metal.pipeline-archive", qos: .utility)

    private struct MutableState {
        var archive: UncheckedSendableBox<MTLBinaryArchive>?
        var isDirty = false
        var pendingFlush: UncheckedSendableBox<DispatchWorkItem>?
    }

    private let state = OSAllocatedUnfairLock(initialState: MutableState())

    public static func defaultCacheDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return appSupport
            .appendingPathComponent("Prism Capture", isDirectory: true)
            .appendingPathComponent("ShaderCache", isDirectory: true)
    }

    public static func computeArchiveKey(
        buildVersion: String,
        deviceName: String,
        registryID: UInt64,
        osVersion: String
    ) -> String {
        let raw = "\(buildVersion)|\(deviceName)|\(registryID)|\(osVersion)"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// True when running under `swift test`, Swift Testing (`swiftpm-testing-helper`), or XCTest.
    public static var isRunningUnderTests: Bool {
        let info = ProcessInfo.processInfo
        let env = info.environment
        if env["XCTestConfigurationFilePath"] != nil
            || env["XCTestBundlePath"] != nil
            || env["SWIFT_TESTING_ENABLED"] != nil {
            return true
        }
        let processName = info.processName.lowercased()
        if processName.contains("xctest")
            || processName.contains("swiftpm-testing-helper")
            || processName.hasSuffix("packagetests") {
            return true
        }
        if Bundle.main.bundlePath.hasSuffix(".xctest")
            || NSClassFromString("XCTestCase") != nil {
            return true
        }
        return false
    }

    public init?(
        device: MTLDevice,
        directory: URL? = nil,
        buildVersion: String? = nil,
        osVersion: String? = nil
    ) {
        let cacheDir: URL
        if let directory {
            cacheDir = directory
        } else if Self.isRunningUnderTests {
            cacheDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("prism-test-shadercache-\(UUID().uuidString)", isDirectory: true)
        } else {
            cacheDir = Self.defaultCacheDirectory()
        }
        let build = buildVersion
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
            ?? "dev"
        let osStr = osVersion ?? ProcessInfo.processInfo.operatingSystemVersionString
        let key = Self.computeArchiveKey(
            buildVersion: build,
            deviceName: device.name,
            registryID: device.registryID,
            osVersion: osStr
        )
        let targetURL = cacheDir.appendingPathComponent("pipelines-\(key).metallib")

        self.cacheDirectory = cacheDir
        self.archiveKey = key
        self.archiveURL = targetURL
        self.deviceBox = UncheckedSendableBox(device)

        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        Self.pruneStaleArchives(in: cacheDir, keeping: targetURL.lastPathComponent)

        let loaded = Self.loadOrCreateArchive(device: device, at: targetURL)
        guard let loaded else { return nil }
        let loadedBox = UncheckedSendableBox(loaded)
        self.state.withLock { $0.archive = loadedBox }
    }

    public var archive: MTLBinaryArchive? {
        state.withLock { $0.archive }?.value
    }

    private static func pruneStaleArchives(in directory: URL, keeping filename: String) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return
        }
        for entry in entries {
            let name = entry.lastPathComponent
            if name.hasPrefix("pipelines-") && name.hasSuffix(".metallib") && name != filename {
                try? fm.removeItem(at: entry)
            }
        }
    }

    private static func loadOrCreateArchive(device: MTLDevice, at url: URL) -> MTLBinaryArchive? {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            if size > 0 && size <= maxArchiveBytes {
                let desc = MTLBinaryArchiveDescriptor()
                desc.url = url
                if let loaded = try? device.makeBinaryArchive(descriptor: desc) {
                    return loaded
                }
            }
            // Corrupt, zero-byte, or oversized cache file — remove and start fresh.
            try? fm.removeItem(at: url)
        }
        return try? device.makeBinaryArchive(descriptor: MTLBinaryArchiveDescriptor())
    }

    /// Compiles a pipeline using the binary archive fast path first (`.failOnBinaryArchiveMiss`).
    /// On a miss, compiles normally and schedules background insertion + debounced serialization.
    func makeRenderPipelineState(
        device: MTLDevice,
        descriptor: MTLRenderPipelineDescriptor
    ) throws -> MTLRenderPipelineState {
        if let activeArchive = archive {
            let hitDesc = (descriptor.copy() as? MTLRenderPipelineDescriptor) ?? descriptor
            hitDesc.binaryArchives = [activeArchive]
            if let cached = try? device.makeRenderPipelineState(
                descriptor: hitDesc,
                options: .failOnBinaryArchiveMiss,
                reflection: nil
            ) {
                return cached
            }
        }

        let built = try device.makeRenderPipelineState(descriptor: descriptor)
        if let copyDesc = descriptor.copy() as? MTLRenderPipelineDescriptor {
            recordRenderPipeline(descriptor: copyDesc)
        }
        return built
    }

    public func recordRenderPipeline(descriptor: MTLRenderPipelineDescriptor) {
        let boxedDesc = UncheckedSendableBox(descriptor)
        queue.async { [weak self] in
            guard let self, let activeArchive = self.archive else { return }
            do {
                try activeArchive.addRenderPipelineFunctions(descriptor: boxedDesc.value)
                self.scheduleDebouncedSave()
            } catch {
                // Non-fatal: some driver specializations or custom shaders may decline archiving.
            }
        }
    }

    private func scheduleDebouncedSave() {
        let work = DispatchWorkItem { [weak self] in
            self?.serializeLocked()
        }
        let workBox = UncheckedSendableBox(work)
        let prev = state.withLock { st -> UncheckedSendableBox<DispatchWorkItem>? in
            st.isDirty = true
            let old = st.pendingFlush
            st.pendingFlush = workBox
            return old
        }
        prev?.value.cancel()
        queue.asyncAfter(deadline: .now() + Self.debounceSeconds, execute: work)
    }

    /// Flushes any pending archive additions synchronously to disk (used on app quit and in tests).
    public func flushSync(timeout: TimeInterval = 2.0) {
        let prev = state.withLock { st -> UncheckedSendableBox<DispatchWorkItem>? in
            let old = st.pendingFlush
            st.pendingFlush = nil
            return old
        }
        prev?.value.cancel()

        let done = DispatchSemaphore(value: 0)
        queue.async { [weak self] in
            self?.serializeLocked()
            done.signal()
        }
        _ = done.wait(timeout: .now() + timeout)
    }

    private func serializeLocked() {
        dispatchPrecondition(condition: .onQueue(queue))
        let (archiveBox, shouldSave) = state.withLock { st -> (UncheckedSendableBox<MTLBinaryArchive>?, Bool) in
            guard st.isDirty else { return (nil, false) }
            st.isDirty = false
            st.pendingFlush = nil
            return (st.archive, true)
        }
        guard shouldSave, let activeArchive = archiveBox?.value else { return }

        let fm = FileManager.default
        try? fm.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        let tempURL = cacheDirectory.appendingPathComponent(".tmp-\(UUID().uuidString).metallib")
        defer { try? fm.removeItem(at: tempURL) }

        do {
            try activeArchive.serialize(to: tempURL)
            let size = Int64((try? tempURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            if size > Self.maxArchiveBytes {
                try? fm.removeItem(at: archiveURL)
                if let fresh = try? deviceBox.value.makeBinaryArchive(descriptor: MTLBinaryArchiveDescriptor()) {
                    let freshBox = UncheckedSendableBox(fresh)
                    state.withLock { $0.archive = freshBox }
                }
                return
            }
            if fm.fileExists(atPath: archiveURL.path) {
                _ = try fm.replaceItemAt(archiveURL, withItemAt: tempURL)
            } else {
                try fm.moveItem(at: tempURL, to: archiveURL)
            }
        } catch {
            PrismLog.render.warning("Pipeline archive save skipped: \(error.localizedDescription, privacy: .private)")
        }
    }
}

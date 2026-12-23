import Foundation
import Observation

/// Complete capture, audio, display, and GPU effect preset persisted across launches.
public struct SavedCaptureProfile: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var name: String
    public var deviceID: String
    public var deviceName: String
    public var formatID: String?
    /// Prism picked the format, so it picks again when the preset is applied and Auto Comp stays active.
    /// Presets saved before this existed count as a chosen format.
    public var isFormatAutomatic: Bool
    public var formatSummary: String
    public var audioDeviceID: String?
    public var audioOutputDeviceID: String?
    public var volume: Float
    public var isMuted: Bool
    public var audioDelayMs: Int
    /// Display options, stored at the top level of the preset's JSON object (same keys as before).
    public var display: DisplaySettings
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        deviceID: String,
        deviceName: String,
        formatID: String?,
        isFormatAutomatic: Bool = false,
        formatSummary: String,
        audioDeviceID: String?,
        audioOutputDeviceID: String? = nil,
        volume: Float,
        isMuted: Bool = false,
        audioDelayMs: Int = 0,
        display: DisplaySettings,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.formatID = formatID
        self.isFormatAutomatic = isFormatAutomatic
        self.formatSummary = formatSummary
        self.audioDeviceID = audioDeviceID
        self.audioOutputDeviceID = audioOutputDeviceID
        self.volume = volume
        self.isMuted = isMuted
        self.audioDelayMs = audioDelayMs
        self.display = display
        self.createdAt = createdAt
    }

    /// Convenience for building a preset field by field (tests, fixtures).
    public init(
        id: UUID = UUID(),
        name: String,
        deviceID: String,
        deviceName: String,
        formatID: String?,
        formatSummary: String,
        audioDeviceID: String?,
        audioOutputDeviceID: String? = nil,
        volume: Float,
        isMuted: Bool = false,
        audioDelayMs: Int = 0,
        scalingMode: ScalingMode,
        aspectRatioOverride: AspectRatioOverride,
        overscanX: Float = 0,
        overscanY: Float = 0,
        deinterlaceMode: DeinterlaceMode,
        scalingFilter: ScalingFilter,
        sharpness: Float = 0,
        colorRangeOverride: ColorRangeOverride,
        colorSpaceMode: ColorSpaceMode = .auto,
        compositeFilter: CompositeFilterMode = .off,
        effectSettings: EffectSettings = EffectSettings(),
        vsyncEnabled: Bool,
        createdAt: Date = Date()
    ) {
        self.init(
            id: id, name: name, deviceID: deviceID, deviceName: deviceName,
            formatID: formatID, formatSummary: formatSummary,
            audioDeviceID: audioDeviceID, audioOutputDeviceID: audioOutputDeviceID,
            volume: volume, isMuted: isMuted, audioDelayMs: audioDelayMs,
            display: DisplaySettings(
                scalingMode: scalingMode, aspectRatioOverride: aspectRatioOverride,
                overscanX: overscanX, overscanY: overscanY,
                deinterlaceMode: deinterlaceMode, scalingFilter: scalingFilter,
                sharpness: sharpness,
                colorRangeOverride: colorRangeOverride, colorSpaceMode: colorSpaceMode,
                compositeFilter: compositeFilter, effects: effectSettings, vsyncEnabled: vsyncEnabled
            ),
            createdAt: createdAt
        )
    }

    enum CodingKeys: String, CodingKey {
        case id, name, deviceID, deviceName, formatID, isFormatAutomatic, formatSummary
        case audioDeviceID, audioOutputDeviceID, volume, isMuted, audioDelayMs, createdAt
    }

    public init(from decoder: Decoder) throws {
        // Only the identity fields are required; every setting falls back to its default on its own,
        // so one unknown value (e.g. a newer app's enum case) can't make the whole preset unreadable.
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        deviceID = try container.decode(String.self, forKey: .deviceID)
        deviceName = try container.decode(String.self, forKey: .deviceName)
        formatID = (try? container.decodeIfPresent(String.self, forKey: .formatID))
        isFormatAutomatic = (try? container.decodeIfPresent(Bool.self, forKey: .isFormatAutomatic)) ?? false
        formatSummary = (try? container.decodeIfPresent(String.self, forKey: .formatSummary)) ?? "Default"
        audioDeviceID = (try? container.decodeIfPresent(String.self, forKey: .audioDeviceID))
        audioOutputDeviceID = (try? container.decodeIfPresent(String.self, forKey: .audioOutputDeviceID))
        volume = DisplaySettings.finiteClamped(try? container.decodeIfPresent(Float.self, forKey: .volume), in: 0...2, default: 1.0)
        isMuted = (try? container.decodeIfPresent(Bool.self, forKey: .isMuted)) ?? false
        let decodedDelay = (try? container.decodeIfPresent(Int.self, forKey: .audioDelayMs)) ?? 0
        audioDelayMs = min(max(decodedDelay, 0), 250)
        display = (try? DisplaySettings(from: decoder)) ?? DisplaySettings()
        createdAt = (try? container.decodeIfPresent(Date.self, forKey: .createdAt)) ?? Date(timeIntervalSince1970: 0)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(deviceID, forKey: .deviceID)
        try container.encode(deviceName, forKey: .deviceName)
        try container.encodeIfPresent(formatID, forKey: .formatID)
        try container.encode(isFormatAutomatic, forKey: .isFormatAutomatic)
        try container.encode(formatSummary, forKey: .formatSummary)
        try container.encodeIfPresent(audioDeviceID, forKey: .audioDeviceID)
        try container.encodeIfPresent(audioOutputDeviceID, forKey: .audioOutputDeviceID)
        try container.encode(volume, forKey: .volume)
        try container.encode(isMuted, forKey: .isMuted)
        try container.encode(audioDelayMs, forKey: .audioDelayMs)
        try container.encode(createdAt, forKey: .createdAt)
        try display.encode(to: encoder) // same JSON object, flat keys
    }

    public var settingsTags: [String] {
        var tags: [String] = [display.scalingMode.rawValue]
        if display.aspectRatioOverride != .auto {
            tags.append(display.aspectRatioOverride.rawValue)
        }
        if display.overscanX > 0.0005 || display.overscanY > 0.0005 {
            tags.append(String(format: "Overscan %.1f×%.1f%%", display.overscanX * 100, display.overscanY * 100))
        }
        tags.append(display.scalingFilter.label)
        if display.sharpness > 0.005 {
            tags.append(String(format: "Sharp %.0f%%", display.sharpness * 100))
        }
        if display.colorRangeOverride != .auto {
            tags.append(display.colorRangeOverride.label)
        }
        if display.colorSpaceMode != .auto {
            tags.append(display.colorSpaceMode.label)
        }
        if display.compositeFilter != .off {
            tags.append("Composite: \(display.compositeFilter.label)")
        }
        if display.deinterlaceMode != .off {
            tags.append(display.deinterlaceMode.label)
        }
        let activeEffects = display.effects.activeKinds
        if !activeEffects.isEmpty {
            tags.append(contentsOf: activeEffects.prefix(2).map(\.label))
            if activeEffects.count > 2 {
                tags.append("+\(activeEffects.count - 2) effects")
            }
        }
        if isMuted {
            tags.append("Muted")
        }
        if audioDelayMs > 0 {
            tags.append("+\(audioDelayMs)ms Audio")
        }
        if display.vsyncEnabled {
            tags.append("VSync")
        }
        return tags
    }

    public func matchesSearch(_ rawQuery: String) -> Bool {
        let tokens = rawQuery
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
        guard !tokens.isEmpty else { return true }
        let haystack = ([name, deviceName, formatSummary] + settingsTags).joined(separator: " ")
        return tokens.allSatisfy { token in
            haystack.localizedCaseInsensitiveContains(token)
        }
    }
}

/// Persists saved capture presets atomically to JSON in Application Support (with transparent
/// one-time migration from legacy `UserDefaults`) and matches hardware devices across USB port moves.
@Observable
@MainActor
public final class CaptureProfileStore {
    public static let currentSchemaVersion = 1
    private static let storageKey = "prism.savedCaptureProfiles"
    private let defaults: UserDefaults?
    private let storageURL: URL?
    /// Set when the presets file exists but couldn't be read/moved aside, or was written by a newer
    /// schema version; saving then never overwrites or downgrades it.
    private var storageWriteBlocked = false
    private var blockedByNewerSchemaVersion: Int?
    @ObservationIgnored public var onPersistenceError: ((String) -> Void)?
    @ObservationIgnored private var hasReportedWriteBlocked = false

    public private(set) var profiles: [SavedCaptureProfile] = []
    /// Stored entries this version can't read (corrupt, or written by a newer version). They are kept
    /// as-is and written back on every save so they are never silently lost.
    private var unreadableEntries: [Any] = []

    /// Default production initializer: persists atomically to `~/Library/Application Support/Prism Capture/profiles.json`,
    /// transparently migrating any legacy presets from `UserDefaults.standard` on first run.
    public convenience init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        let fileURL = appSupport
            .appendingPathComponent("Prism Capture", isDirectory: true)
            .appendingPathComponent("profiles.json")
        self.init(storageURL: fileURL, legacyDefaults: .standard)
    }

    /// File-backed initializer (atomic JSON writes with optional one-time migration from `legacyDefaults`).
    public init(storageURL: URL, legacyDefaults: UserDefaults? = nil) {
        self.storageURL = storageURL
        self.defaults = legacyDefaults
        load()
    }

    /// `UserDefaults`-only initializer (kept for isolated unit tests and legacy callers).
    public init(defaults: UserDefaults) {
        self.storageURL = nil
        self.defaults = defaults
        load()
    }

    public func save(_ profile: SavedCaptureProfile) {
        if let idx = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[idx] = profile
        } else {
            profiles.insert(profile, at: 0)
        }
        persist()
    }

    public func delete(id: UUID) {
        profiles.removeAll { $0.id == id }
        persist()
    }

    public func rename(id: UUID, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let idx = profiles.firstIndex(where: { $0.id == id }) else {
            return
        }
        profiles[idx].name = trimmed
        persist()
    }

    /// Resolves a connected device for a saved preset, falling back to `localizedName`
    /// if a USB capture card was moved to a different Mac port (changing its locationID-based `uniqueID`).
    ///
    /// When several connected cards share that name (identical models), it prefers the same USB
    /// vendor/product, then the card on the USB port nearest the saved one (longest shared
    /// locationID prefix, i.e. the same hub or port branch).
    public static func matchingDevice(
        for profile: SavedCaptureProfile,
        in devices: [VideoDeviceOption]
    ) -> VideoDeviceOption? {
        if let exact = devices.first(where: { $0.id == profile.deviceID }) {
            return exact
        }
        let sameName = devices.filter { $0.localizedName == profile.deviceName }
        guard sameName.count > 1,
              let saved = USBLinkInspector.parseAVCaptureUniqueID(profile.deviceID) else {
            return sameName.first
        }

        let parsed = sameName.compactMap { device -> (device: VideoDeviceOption, id: USBLinkInspector.ParsedUniqueID)? in
            USBLinkInspector.parseAVCaptureUniqueID(device.id).map { (device, $0) }
        }
        let sameModel = parsed.filter { $0.id.vendorID == saved.vendorID && $0.id.productID == saved.productID }
        let pool = sameModel.isEmpty ? parsed : sameModel
        let best = pool.max { lhs, rhs in
            sharedLocationNibbles(lhs.id.locationID, saved.locationID)
                < sharedLocationNibbles(rhs.id.locationID, saved.locationID)
        }
        return best?.device ?? sameName.first
    }

    /// Number of leading hex digits two USB locationIDs share (bus, then one digit per hub port).
    static func sharedLocationNibbles(_ a: UInt32, _ b: UInt32) -> Int {
        var count = 0
        for shift in stride(from: 28, through: 0, by: -4) {
            guard (a >> UInt32(shift)) & 0xF == (b >> UInt32(shift)) & 0xF else { break }
            count += 1
        }
        return count
    }

    public static func matchingFormatID(
        for profile: SavedCaptureProfile,
        on device: VideoDeviceOption
    ) -> String? {
        if let formatID = profile.formatID,
           let exact = device.formats.first(where: { $0.id == formatID }) {
            return exact.id
        }
        return device.formats.first(where: { $0.displayName == profile.formatSummary })?.id
    }

    public func filteredProfiles(
        connectedDeviceIDs: Set<String>,
        searchText: String = "",
        connectedOnly: Bool = false
    ) -> [SavedCaptureProfile] {
        filteredProfiles(searchText: searchText, connectedOnly: connectedOnly) { profile in
            connectedDeviceIDs.contains(profile.deviceID)
        }
    }

    public func filteredProfiles(
        connectedDevices: [VideoDeviceOption],
        searchText: String = "",
        connectedOnly: Bool = false
    ) -> [SavedCaptureProfile] {
        filteredProfiles(searchText: searchText, connectedOnly: connectedOnly) { profile in
            Self.matchingDevice(for: profile, in: connectedDevices) != nil
        }
    }

    private func filteredProfiles(
        searchText: String,
        connectedOnly: Bool,
        isOnline: (SavedCaptureProfile) -> Bool
    ) -> [SavedCaptureProfile] {
        profiles
            .filter { profile in
                (!connectedOnly || isOnline(profile)) && profile.matchesSearch(searchText)
            }
            .sorted { lhs, rhs in
                let lhsOnline = isOnline(lhs)
                let rhsOnline = isOnline(rhs)
                if lhsOnline != rhsOnline {
                    return lhsOnline
                }
                return lhs.createdAt > rhs.createdAt
            }
    }

    public static let maxProfileFileSizeBytes: Int = 16 * 1024 * 1024

    private func load() {
        profiles = []
        unreadableEntries = []

        if let storageURL {
            if FileManager.default.fileExists(atPath: storageURL.path) {
                let resolvedURL = storageURL.resolvingSymlinksInPath()
                let values = try? resolvedURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                let isValidFile = (values?.isRegularFile == true)
                    && (values?.fileSize.map { $0 <= Self.maxProfileFileSizeBytes } ?? true)
                guard isValidFile, let data = try? Data(contentsOf: resolvedURL) else {
                    // Couldn't read it: move it aside so a fresh file can be written, or, if even
                    // that fails, refuse to overwrite it.
                    let backupURL = storageURL.deletingLastPathComponent()
                        .appendingPathComponent("profiles.unreadable-\(Int(Date().timeIntervalSince1970)).json")
                    if (try? FileManager.default.moveItem(at: storageURL, to: backupURL)) == nil {
                        storageWriteBlocked = true
                        PrismLog.persistence.error(
                            "Profiles file unreadable and backup move failed; blocking writes for \(storageURL.path, privacy: .private)"
                        )
                    } else {
                        PrismLog.persistence.warning(
                            "Unreadable profiles file moved aside to \(backupURL.path, privacy: .private)"
                        )
                    }
                    return
                }
                decodePayload(data, backupHandler: { raw in
                    let backupURL = storageURL.deletingLastPathComponent()
                        .appendingPathComponent("profiles.unreadable-\(Int(Date().timeIntervalSince1970)).json")
                    try? raw.write(to: backupURL, options: .atomic)
                })
                return
            }

            // First launch after upgrade: migrate any legacy UserDefaults presets into the atomic JSON file.
            if let legacyData = defaults?.data(forKey: Self.storageKey) {
                decodePayload(legacyData, backupHandler: { raw in
                    let backupKey = "\(Self.storageKey).unreadable-\(Int(Date().timeIntervalSince1970))"
                    defaults?.set(raw, forKey: backupKey)
                })
                if !profiles.isEmpty || !unreadableEntries.isEmpty {
                    persist()
                }
            }
            return
        }

        guard let defaults, let data = defaults.data(forKey: Self.storageKey) else { return }
        decodePayload(data, backupHandler: { raw in
            let backupKey = "\(Self.storageKey).unreadable-\(Int(Date().timeIntervalSince1970))"
            defaults.set(raw, forKey: backupKey)
        })
    }

    private func decodePayload(_ data: Data, backupHandler: (Data) -> Void) {
        let jsonObject = try? JSONSerialization.jsonObject(with: data)
        let entries: [Any]
        if let array = jsonObject as? [Any] {
            entries = array
        } else if let dict = jsonObject as? [String: Any],
                  let array = dict["profiles"] as? [Any] {
            if let version = dict["schemaVersion"] as? Int, version > Self.currentSchemaVersion {
                storageWriteBlocked = true
                blockedByNewerSchemaVersion = version
                PrismLog.persistence.warning(
                    "Capture profiles file uses newer schemaVersion \(version) (supported: \(Self.currentSchemaVersion)); loading read-only to avoid downgrading"
                )
            }
            entries = array
        } else {
            // Not valid JSON or unexpected root type: back up the raw bytes before starting empty.
            PrismLog.persistence.warning("Capture profiles JSON invalid or unexpected root; backing up raw payload and starting empty")
            backupHandler(data)
            return
        }

        let decoder = JSONDecoder()
        for entry in entries {
            if let entryData = try? JSONSerialization.data(withJSONObject: entry),
               let profile = try? decoder.decode(SavedCaptureProfile.self, from: entryData) {
                profiles.append(profile)
            } else {
                unreadableEntries.append(entry)
            }
        }
        if !unreadableEntries.isEmpty {
            PrismLog.persistence.warning("Preserved \(self.unreadableEntries.count) unreadable capture profile entries during decode")
        }
    }

    private func persist() {
        guard let encoded = try? JSONEncoder().encode(profiles) else {
            onPersistenceError?("Capture presets could not be encoded for saving.")
            return
        }

        if let storageURL {
            if storageWriteBlocked {
                if !hasReportedWriteBlocked {
                    hasReportedWriteBlocked = true
                    if let newerVersion = blockedByNewerSchemaVersion {
                        onPersistenceError?("Capture presets were saved by a newer version of Prism Capture (schema v\(newerVersion)); changes will not overwrite them.")
                    } else {
                        onPersistenceError?("Presets file could not be read or backed up safely; changes will not overwrite it right now.")
                    }
                }
                return
            }
            guard let readable = (try? JSONSerialization.jsonObject(with: encoded)) as? [Any] else {
                onPersistenceError?("Capture presets could not be serialized for saving.")
                return
            }
            let envelope: [String: Any] = [
                "schemaVersion": Self.currentSchemaVersion,
                "profiles": readable + unreadableEntries
            ]
            guard let fileData = try? JSONSerialization.data(withJSONObject: envelope, options: [.prettyPrinted, .sortedKeys]) else {
                onPersistenceError?("Capture presets could not be serialized for saving.")
                return
            }
            let dir = storageURL.deletingLastPathComponent()
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try fileData.write(to: storageURL, options: .atomic)
            } catch {
                PrismLog.persistence.error(
                    "Failed to write capture profiles: error=\(error.localizedDescription, privacy: .private) path=\(storageURL.path, privacy: .private)"
                )
                onPersistenceError?("Could not save capture presets: \(error.localizedDescription)")
            }
            return
        }

        guard let defaults else { return }
        if unreadableEntries.isEmpty {
            defaults.set(encoded, forKey: Self.storageKey)
            return
        }
        guard let readable = (try? JSONSerialization.jsonObject(with: encoded)) as? [Any],
              let merged = try? JSONSerialization.data(withJSONObject: readable + unreadableEntries) else {
            return
        }
        defaults.set(merged, forKey: Self.storageKey)
    }
}

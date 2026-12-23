import Foundation

public struct HiddenVideoSource: Equatable, Codable, Identifiable, Sendable {
    public var id: String
    public var name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// Serializable global preferences persisted across launches.
///
/// The display options live in `display` (see `DisplaySettings`) but are stored at the top level
/// of the same JSON object, exactly as before, so existing saved preferences load unchanged.
public struct AppPreferences: Equatable, Codable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int = AppPreferences.currentSchemaVersion
    public var showHUD: Bool = true
    public var showDebugHUD: Bool = false
    public var alwaysOnTop: Bool = false
    public var startInFullScreen: Bool = false
    public var preventDisplaySleep: Bool = true
    public var autoBandwidthAdaptation: Bool = true
    public var adaptiveAudioLatencyEnabled: Bool = false
    public var volume: Float = 1.0
    public var isMuted: Bool = false
    public var audioDelayMs: Int = 0
    public var selectedOutputDeviceID: String?
    public var display = DisplaySettings()
    public var recordingConfig: RecordingConfig = RecordingConfig()
    public var replayBufferEnabled: Bool = false
    public var replayBufferSeconds: Int = 30
    public var hiddenVideoSources: [HiddenVideoSource] = []

    public init() {}

    enum CodingKeys: String, CodingKey {
        case schemaVersion
        case showHUD
        case showDebugHUD
        case alwaysOnTop
        case startInFullScreen
        case preventDisplaySleep
        case autoBandwidthAdaptation
        case adaptiveAudioLatencyEnabled
        case volume
        case isMuted
        case audioDelayMs
        case selectedOutputDeviceID
        case recordingConfig
        case replayBufferEnabled
        case replayBufferSeconds
        case hiddenVideoSources
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = (try? container.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? 1
        showHUD = (try? container.decodeIfPresent(Bool.self, forKey: .showHUD)) ?? true
        showDebugHUD = (try? container.decodeIfPresent(Bool.self, forKey: .showDebugHUD)) ?? false
        alwaysOnTop = (try? container.decodeIfPresent(Bool.self, forKey: .alwaysOnTop)) ?? false
        startInFullScreen = (try? container.decodeIfPresent(Bool.self, forKey: .startInFullScreen)) ?? false
        preventDisplaySleep = (try? container.decodeIfPresent(Bool.self, forKey: .preventDisplaySleep)) ?? true
        autoBandwidthAdaptation = (try? container.decodeIfPresent(Bool.self, forKey: .autoBandwidthAdaptation)) ?? true
        adaptiveAudioLatencyEnabled = (try? container.decodeIfPresent(Bool.self, forKey: .adaptiveAudioLatencyEnabled)) ?? false
        volume = DisplaySettings.finiteClamped(try? container.decodeIfPresent(Float.self, forKey: .volume), in: 0...2, default: 1.0)
        isMuted = (try? container.decodeIfPresent(Bool.self, forKey: .isMuted)) ?? false
        let decodedDelay = (try? container.decodeIfPresent(Int.self, forKey: .audioDelayMs)) ?? 0
        audioDelayMs = min(max(decodedDelay, 0), 250)
        selectedOutputDeviceID = (try? container.decodeIfPresent(String.self, forKey: .selectedOutputDeviceID))
        display = (try? DisplaySettings(from: decoder)) ?? DisplaySettings()
        recordingConfig = (try? container.decodeIfPresent(RecordingConfig.self, forKey: .recordingConfig)) ?? RecordingConfig()
        replayBufferEnabled = (try? container.decodeIfPresent(Bool.self, forKey: .replayBufferEnabled)) ?? false
        let decodedReplaySecs = (try? container.decodeIfPresent(Int.self, forKey: .replayBufferSeconds)) ?? 30
        replayBufferSeconds = ReplayBufferManager.supportedDurations.contains(decodedReplaySecs) ? decodedReplaySecs : 30
        hiddenVideoSources = (try? container.decodeIfPresent([HiddenVideoSource].self, forKey: .hiddenVideoSources)) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.currentSchemaVersion, forKey: .schemaVersion)
        try container.encode(showHUD, forKey: .showHUD)
        try container.encode(showDebugHUD, forKey: .showDebugHUD)
        try container.encode(alwaysOnTop, forKey: .alwaysOnTop)
        try container.encode(startInFullScreen, forKey: .startInFullScreen)
        try container.encode(preventDisplaySleep, forKey: .preventDisplaySleep)
        try container.encode(autoBandwidthAdaptation, forKey: .autoBandwidthAdaptation)
        try container.encode(adaptiveAudioLatencyEnabled, forKey: .adaptiveAudioLatencyEnabled)
        try container.encode(volume, forKey: .volume)
        try container.encode(isMuted, forKey: .isMuted)
        try container.encode(audioDelayMs, forKey: .audioDelayMs)
        try container.encodeIfPresent(selectedOutputDeviceID, forKey: .selectedOutputDeviceID)
        try container.encode(recordingConfig, forKey: .recordingConfig)
        try container.encode(replayBufferEnabled, forKey: .replayBufferEnabled)
        try container.encode(replayBufferSeconds, forKey: .replayBufferSeconds)
        try container.encode(hiddenVideoSources, forKey: .hiddenVideoSources)
        try display.encode(to: encoder) // same JSON object, flat keys
    }
}

/// Loads and stores `AppPreferences` JSON in `UserDefaults`.
public enum AppPreferencesStore {
    public static let storageKey = "prism.appPreferences"

    public static func load(from defaults: UserDefaults = .standard) -> AppPreferences {
        guard let data = defaults.data(forKey: storageKey) else {
            return AppPreferences()
        }
        guard let decoded = try? JSONDecoder().decode(AppPreferences.self, from: data) else {
            // Fields decode individually, so this only happens for data that isn't a JSON object.
            // Keep a copy before the next save replaces it.
            PrismLog.persistence.warning("AppPreferences JSON unreadable; backing up raw data and falling back to defaults")
            defaults.set(data, forKey: "\(storageKey).unreadable-\(Int(Date().timeIntervalSince1970))")
            return AppPreferences()
        }
        return decoded
    }

    @discardableResult
    public static func save(_ preferences: AppPreferences, to defaults: UserDefaults = .standard) -> Bool {
        guard let data = try? JSONEncoder().encode(preferences) else {
            PrismLog.persistence.error("Failed to encode AppPreferences for saving")
            return false
        }
        defaults.set(data, forKey: storageKey)
        return true
    }
}

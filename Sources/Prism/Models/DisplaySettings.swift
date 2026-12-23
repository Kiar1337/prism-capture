import Foundation
import Observation

/// Everything that controls how the live picture is drawn: scaling, aspect and crop, signal
/// interpretation (range, colour space, deinterlacing), GPU effects, and VSync.
///
/// This one value is what the UI edits, what preferences and presets store, and what the renderer
/// receives (`MetalRenderer.apply(_:edrHeadroom:)`), so adding a display option means changing
/// this type and the control that edits it, nothing else.
///
/// It encodes to the same flat JSON keys the app has always used (`scalingMode`, `effectSettings`, ...),
/// so it can share a JSON object with the fields around it and older saved data reads unchanged.
public struct DisplaySettings: Equatable, Codable, Sendable {
    public var scalingMode: ScalingMode = .fit
    public var aspectRatioOverride: AspectRatioOverride = .auto
    public var overscanX: Float = 0
    public var overscanY: Float = 0
    public var deinterlaceMode: DeinterlaceMode = .off
    public var scalingFilter: ScalingFilter = .bicubic
    public var sharpness: Float = 0
    public var colorRangeOverride: ColorRangeOverride = .auto
    public var colorSpaceMode: ColorSpaceMode = .auto
    public var compositeFilter: CompositeFilterMode = .off
    public var effects: EffectSettings = EffectSettings()
    public var vsyncEnabled: Bool = false
    public var useMetalDisplayLink: Bool = false

    public var isMetalDisplayLinkActive: Bool {
        vsyncEnabled && useMetalDisplayLink
    }

    public init(
        scalingMode: ScalingMode = .fit,
        aspectRatioOverride: AspectRatioOverride = .auto,
        overscanX: Float = 0,
        overscanY: Float = 0,
        deinterlaceMode: DeinterlaceMode = .off,
        scalingFilter: ScalingFilter = .bicubic,
        sharpness: Float = 0,
        colorRangeOverride: ColorRangeOverride = .auto,
        colorSpaceMode: ColorSpaceMode = .auto,
        compositeFilter: CompositeFilterMode = .off,
        effects: EffectSettings = EffectSettings(),
        vsyncEnabled: Bool = false,
        useMetalDisplayLink: Bool = false
    ) {
        self.scalingMode = scalingMode
        self.aspectRatioOverride = aspectRatioOverride
        self.overscanX = overscanX
        self.overscanY = overscanY
        self.deinterlaceMode = deinterlaceMode
        self.scalingFilter = scalingFilter
        self.sharpness = sharpness
        self.colorRangeOverride = colorRangeOverride
        self.colorSpaceMode = colorSpaceMode
        self.compositeFilter = compositeFilter
        self.effects = effects
        self.vsyncEnabled = vsyncEnabled
        self.useMetalDisplayLink = useMetalDisplayLink
    }

    enum CodingKeys: String, CodingKey {
        case scalingMode
        case aspectRatioOverride
        case overscanX
        case overscanY
        case deinterlaceMode
        case scalingFilter
        case sharpness
        case colorRangeOverride
        case colorSpaceMode
        case compositeFilter
        case effects = "effectSettings"
        case vsyncEnabled
        case useMetalDisplayLink
    }

    /// Validates a decoded `Float`, falling back to `fallback` for missing or non-finite values
    /// and clamping finite values into `range`.
    public static func finiteClamped(_ value: Float?, in range: ClosedRange<Float>, default fallback: Float) -> Float {
        guard let value, value.isFinite else { return fallback }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    /// Each field falls back to its default on its own, so one unknown value (for example an enum
    /// case written by a newer version) never discards the rest.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = DisplaySettings()
        scalingMode = (try? c.decodeIfPresent(ScalingMode.self, forKey: .scalingMode)) ?? defaults.scalingMode
        aspectRatioOverride = (try? c.decodeIfPresent(AspectRatioOverride.self, forKey: .aspectRatioOverride)) ?? defaults.aspectRatioOverride
        overscanX = Self.finiteClamped(try? c.decodeIfPresent(Float.self, forKey: .overscanX), in: 0...0.15, default: defaults.overscanX)
        overscanY = Self.finiteClamped(try? c.decodeIfPresent(Float.self, forKey: .overscanY), in: 0...0.15, default: defaults.overscanY)
        deinterlaceMode = (try? c.decodeIfPresent(DeinterlaceMode.self, forKey: .deinterlaceMode)) ?? defaults.deinterlaceMode
        scalingFilter = (try? c.decodeIfPresent(ScalingFilter.self, forKey: .scalingFilter)) ?? defaults.scalingFilter
        sharpness = Self.finiteClamped(try? c.decodeIfPresent(Float.self, forKey: .sharpness), in: 0...1, default: defaults.sharpness)
        colorRangeOverride = (try? c.decodeIfPresent(ColorRangeOverride.self, forKey: .colorRangeOverride)) ?? defaults.colorRangeOverride
        colorSpaceMode = (try? c.decodeIfPresent(ColorSpaceMode.self, forKey: .colorSpaceMode)) ?? defaults.colorSpaceMode
        compositeFilter = (try? c.decodeIfPresent(CompositeFilterMode.self, forKey: .compositeFilter)) ?? defaults.compositeFilter
        effects = (try? c.decodeIfPresent(EffectSettings.self, forKey: .effects)) ?? defaults.effects
        vsyncEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .vsyncEnabled)) ?? defaults.vsyncEnabled
        useMetalDisplayLink = (try? c.decodeIfPresent(Bool.self, forKey: .useMetalDisplayLink)) ?? defaults.useMetalDisplayLink
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(scalingMode, forKey: .scalingMode)
        try c.encode(aspectRatioOverride, forKey: .aspectRatioOverride)
        try c.encode(overscanX, forKey: .overscanX)
        try c.encode(overscanY, forKey: .overscanY)
        try c.encode(deinterlaceMode, forKey: .deinterlaceMode)
        try c.encode(scalingFilter, forKey: .scalingFilter)
        try c.encode(sharpness, forKey: .sharpness)
        try c.encode(colorRangeOverride, forKey: .colorRangeOverride)
        try c.encode(colorSpaceMode, forKey: .colorSpaceMode)
        try c.encode(compositeFilter, forKey: .compositeFilter)
        try c.encode(effects, forKey: .effects)
        try c.encode(vsyncEnabled, forKey: .vsyncEnabled)
        try c.encode(useMetalDisplayLink, forKey: .useMetalDisplayLink)
    }

    /// Scaling modes in the order the View menu's "Cycle Scaling Mode" steps through them.
    public mutating func cycleScalingMode() {
        switch scalingMode {
        case .fit: scalingMode = .fill
        case .fill: scalingMode = .integer
        case .integer: scalingMode = .fit
        }
    }
}

/// App-level UI settings shared by the main window, the menu bar and the Settings window.
/// Owned by `PrismApp` (not by a view), loaded from and saved to `AppPreferencesStore`.
@MainActor
@Observable
public final class SettingsModel {
    public var display: DisplaySettings
    public var showHUD: Bool
    public var showDebugHUD: Bool
    public var alwaysOnTop: Bool
    public var hiddenVideoSources: [HiddenVideoSource]
    public var showDiagnosticsSheet = false

    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored public var onPersistenceError: ((String) -> Void)?
    @ObservationIgnored private var hasReportedSaveFailure = false

    public init(preferences: AppPreferences) {
        display = preferences.display
        showHUD = preferences.showHUD
        showDebugHUD = preferences.showDebugHUD
        alwaysOnTop = preferences.alwaysOnTop
        hiddenVideoSources = preferences.hiddenVideoSources
    }

    public var hiddenVideoSourceIDs: Set<String> {
        Set(hiddenVideoSources.map(\.id))
    }

    public func isVideoSourceHidden(_ id: String) -> Bool {
        hiddenVideoSources.contains { $0.id == id }
    }

    public func setVideoSourceHidden(_ hidden: Bool, id: String, name: String) {
        if hidden {
            if let idx = hiddenVideoSources.firstIndex(where: { $0.id == id }) {
                if hiddenVideoSources[idx].name != name {
                    hiddenVideoSources[idx].name = name
                }
            } else {
                hiddenVideoSources.append(HiddenVideoSource(id: id, name: name))
            }
        } else {
            hiddenVideoSources.removeAll { $0.id == id }
        }
    }

    public func visibleVideoDevices(from allDevices: [VideoDeviceOption]) -> [VideoDeviceOption] {
        let hiddenIDs = hiddenVideoSourceIDs
        guard !hiddenIDs.isEmpty else { return allDevices }
        return allDevices.filter { !hiddenIDs.contains($0.id) }
    }

    public func refreshHiddenSourceNames(from connectedDevices: [VideoDeviceOption]) {
        guard !hiddenVideoSources.isEmpty else { return }
        let byID = Dictionary(uniqueKeysWithValues: connectedDevices.map { ($0.id, $0.localizedName) })
        for idx in hiddenVideoSources.indices {
            let id = hiddenVideoSources[idx].id
            if let latestName = byID[id], hiddenVideoSources[idx].name != latestName {
                hiddenVideoSources[idx].name = latestName
            }
        }
    }

    /// The full preference set: these settings plus the ones the capture engine owns.
    public func preferences(with engine: CaptureEngine) -> AppPreferences {
        var prefs = AppPreferences()
        prefs.display = display
        prefs.showHUD = showHUD
        prefs.showDebugHUD = showDebugHUD
        prefs.alwaysOnTop = alwaysOnTop
        prefs.preventDisplaySleep = engine.preventDisplaySleep
        prefs.autoBandwidthAdaptation = engine.autoBandwidthAdaptation
        prefs.adaptiveAudioLatencyEnabled = engine.adaptiveAudioLatencyEnabled
        prefs.volume = engine.volume
        prefs.isMuted = engine.isMuted
        prefs.audioDelayMs = engine.audioDelayMs
        prefs.selectedOutputDeviceID = engine.preferredOutputDeviceID
        prefs.recordingConfig = engine.recordingConfig
        prefs.replayBufferEnabled = engine.replayBufferEnabled
        prefs.replayBufferSeconds = engine.replayBufferSeconds
        prefs.hiddenVideoSources = hiddenVideoSources
        return prefs
    }

    /// Saves after a short pause so dragging a slider doesn't write on every tick.
    public func scheduleSave(_ preferences: AppPreferences) {
        saveTask?.cancel()
        saveTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }
            if !AppPreferencesStore.save(preferences), !hasReportedSaveFailure {
                hasReportedSaveFailure = true
                onPersistenceError?("Preferences could not be saved.")
            }
        }
    }

    /// Saves immediately (window close, quit).
    public func saveNow(_ preferences: AppPreferences) {
        saveTask?.cancel()
        if !AppPreferencesStore.save(preferences), !hasReportedSaveFailure {
            hasReportedSaveFailure = true
            onPersistenceError?("Preferences could not be saved.")
        }
    }
}

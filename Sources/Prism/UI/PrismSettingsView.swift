import AppKit
import SwiftUI

private enum SettingsReplayDuration: Int, CaseIterable, Identifiable, Hashable {
    case sec15 = 15
    case sec30 = 30
    case sec60 = 60

    var id: Int { rawValue }
    var label: String { "\(rawValue)s" }
}

struct PrismSettingsView: View {
    @Bindable var engine: CaptureEngine
    @Bindable var settings: SettingsModel
    @Binding var appearanceMode: AppearanceMode

    private var currentPreferences: AppPreferences {
        settings.preferences(with: engine)
    }

    var body: some View {
        settingsTabs
            .frame(width: 500)
            .onChange(of: currentPreferences) { _, updated in
                settings.scheduleSave(updated)
            }
            .onAppear {
                Task { @MainActor in
                    await engine.refreshPermissions(requestIfNotDetermined: false)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                Task { @MainActor in
                    await engine.refreshPermissions(requestIfNotDetermined: false)
                }
            }
            .onDisappear {
                settings.saveNow(currentPreferences)
            }
    }

    @ViewBuilder
    private var settingsTabs: some View {
        if #available(macOS 15.0, *) {
            TabView {
                Tab("General", systemImage: "gearshape") {
                    generalTab
                }
                Tab("Recording", systemImage: "record.circle") {
                    recordingTab
                }
            }
        } else {
            TabView {
                generalTab
                    .tabItem {
                        Label("General", systemImage: "gearshape")
                    }

                recordingTab
                    .tabItem {
                        Label("Recording", systemImage: "record.circle")
                    }
            }
        }
    }

    // MARK: - General Tab

    private var generalTab: some View {
        Form {
            Section("Appearance") {
                LabeledContent("Theme") {
                    AnimatedSegmentedControl(
                        options: AppearanceMode.allCases,
                        selection: $appearanceMode,
                        useCapsule: false,
                        label: { $0.rawValue }
                    )
                    .frame(width: 216)
                }
            }

            Section("Viewing & Performance") {
                settingsToggle(
                    "Keep Display Awake",
                    subtitle: "Prevents dimming or sleep while capturing · ⌥⌘K",
                    isOn: $engine.preventDisplaySleep
                )

                settingsToggle(
                    "Automatic Latency Compensator",
                    subtitle: "Steps down bandwidth if a USB bottleneck causes stutter or drops",
                    isOn: $engine.autoBandwidthAdaptation
                )

                settingsToggle(
                    "Show Telemetry HUD",
                    subtitle: "Displays live FPS, bandwidth, latency, and USB link info · ⌘I",
                    isOn: $settings.showHUD
                )

                settingsToggle(
                    "Show Debug Telemetry",
                    subtitle: "Adds frame intervals, 3-second latency spikes, GPU path, and skip counters to the HUD",
                    isOn: $settings.showDebugHUD
                )
                .disabled(!settings.showHUD)

                settingsToggle(
                    "Float Window on Top",
                    subtitle: "Keeps the capture window above other apps · ⌘T",
                    isOn: $settings.alwaysOnTop
                )
            }

            Section("Permissions") {
                permissionRow(
                    icon: "video.fill",
                    title: "Camera",
                    subtitle: "Required for USB-C capture card video",
                    state: engine.permissionState,
                    settingsURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera"
                )

                permissionRow(
                    icon: "mic.fill",
                    title: "Microphone",
                    subtitle: "Required for USB-C capture card audio",
                    state: engine.audioPermissionState,
                    settingsURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
                )
            }
        }
        .formStyle(.grouped)
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Recording Tab

    private var recordingTab: some View {
        Form {
            Section("Screenshots (⌘S)") {
                LabeledContent("Format") {
                    AnimatedSegmentedControl(
                        options: ScreenshotFormat.allCases,
                        selection: $engine.recordingConfig.screenshotFormat,
                        useCapsule: false,
                        label: { $0.label }
                    )
                    .frame(width: 216)
                }

                settingsToggle(
                    "Apply Filters & Color",
                    subtitle: "Includes active shaders, LUTs, color adjustments, and aspect override in stills",
                    isOn: $engine.recordingConfig.includeEffectsInScreenshots
                )
            }

            Section("Video Recording (⌘⇧R)") {
                LabeledContent("Codec") {
                    AnimatedSegmentedControl(
                        options: RecordingCodec.allCases,
                        selection: $engine.recordingConfig.codec,
                        useCapsule: false,
                        label: { $0.rawValue }
                    )
                    .frame(width: 246)
                }
                .disabled(engine.isRecording)

                if engine.recordingConfig.codec.supportsBitrateControl {
                    Picker("Target Bitrate", selection: $engine.recordingConfig.bitrate) {
                        ForEach(RecordingBitrate.allCases) { bitrate in
                            Text(bitrate == .custom ? "Custom…" : "\(bitrate.shortLabel) Mbps")
                                .tag(bitrate)
                        }
                    }
                    .disabled(engine.isRecording)

                    if engine.recordingConfig.bitrate == .custom {
                        LabeledContent("Custom Bitrate") {
                            HStack(spacing: 10) {
                                Slider(
                                    value: Binding(
                                        get: { Double(engine.recordingConfig.customBitrateMbps) },
                                        set: { engine.recordingConfig.customBitrateMbps = Int($0.rounded()) }
                                    ),
                                    in: Double(RecordingConfig.minBitrateMbps)...Double(RecordingConfig.maxBitrateMbps)
                                )
                                Text("\(engine.recordingConfig.customBitrateMbps) Mbps")
                                    .font(.callout.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .frame(width: 68, alignment: .trailing)
                            }
                            .frame(maxWidth: 230)
                        }
                        .disabled(engine.isRecording)
                    }
                }

                if engine.recordingConfig.codec == .h264
                    && (engine.isHDRSignalDetected || engine.recordingConfig.colorSpaceMode.isHDR) {
                    Text("H.264 encodes at 8-bit. Choose HEVC or ProRes 422 to preserve 10-bit HDR.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                settingsToggle(
                    "Apply Filters & Color",
                    subtitle: "Burns active CRT/LCD shaders, LUTs, color adjustments, and aspect override into recordings and Instant Replay",
                    isOn: $engine.recordingConfig.includeEffectsInRecordings
                )
                .disabled(engine.isRecording)

                settingsToggle(
                    "Include Audio",
                    subtitle: "Records active capture audio alongside video",
                    isOn: $engine.recordingConfig.includeAudio
                )
                .disabled(engine.isRecording)
            }

            Section("Instant Replay (⌘⇧L)") {
                settingsToggle(
                    "Instant Replay Buffer",
                    subtitle: "Rolls hardware-encoded segments in the background with zero preview latency impact",
                    isOn: $engine.replayBufferEnabled
                )

                if engine.replayBufferEnabled {
                    LabeledContent("Replay Length") {
                        AnimatedSegmentedControl(
                            options: SettingsReplayDuration.allCases,
                            selection: Binding(
                                get: { SettingsReplayDuration(rawValue: engine.replayBufferSeconds) ?? .sec30 },
                                set: { engine.replayBufferSeconds = $0.rawValue }
                            ),
                            useCapsule: false,
                            label: { $0.label }
                        )
                        .frame(width: 216)
                    }
                }
            }

            Section("Save Location") {
                LabeledContent {
                    HStack(spacing: 6) {
                        if engine.recordingConfig.customDirectory != nil {
                            Button("Reset") {
                                engine.recordingConfig.customDirectory = nil
                            }
                            .adaptiveGlassButton()
                            .controlSize(.small)
                            .help("Restore default ~/Movies/Prism Capture folder")
                        }

                        Button("Choose…") {
                            RecordingDirectoryActions.choose(
                                initialDirectory: engine.recordingConfig.effectiveDirectory
                            ) { url in
                                engine.recordingConfig.customDirectory = url
                            }
                        }
                        .adaptiveGlassButton()
                        .controlSize(.small)

                        Button("Open") {
                            RecordingDirectoryActions.openInFinder(engine.recordingConfig.effectiveDirectory)
                        }
                        .adaptiveGlassButton()
                        .controlSize(.small)
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "folder.fill")
                            .foregroundStyle(Color.accentColor)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(engine.recordingConfig.effectiveDirectory.lastPathComponent)
                                .font(.body)
                                .lineLimit(1)
                            Text(abbreviatedPath(engine.recordingConfig.effectiveDirectory))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .help(engine.recordingConfig.effectiveDirectory.path)
                }
            }
        }
        .formStyle(.grouped)
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Helpers

    private func settingsToggle(
        _ title: String,
        subtitle: String,
        isOn: Binding<Bool>
    ) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func permissionRow(
        icon: String,
        title: String,
        subtitle: String,
        state: CaptureEngine.PermissionState,
        settingsURL: String
    ) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(.secondary)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            HStack(alignment: .center, spacing: 10) {
                permissionStatusBadge(for: state)

                Button("System Settings…") {
                    if let url = URL(string: settingsURL) {
                        NSWorkspace.shared.open(url)
                    }
                }
                .adaptiveGlassButton()
                .controlSize(.small)
                .help("Enable or disable \(title) access in macOS System Settings")
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func permissionStatusBadge(for state: CaptureEngine.PermissionState) -> some View {
        switch state {
        case .authorized:
            HStack(spacing: 4) {
                Image(systemName: "checkmark.circle.fill")
                Text("Allowed")
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.green)
        case .denied:
            HStack(spacing: 4) {
                Image(systemName: "xmark.circle.fill")
                Text("Denied")
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.orange)
        case .unknown:
            HStack(spacing: 4) {
                Image(systemName: "questionmark.circle")
                Text("Pending")
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
        }
    }

    private func abbreviatedPath(_ url: URL) -> String {
        (url.path as NSString).abbreviatingWithTildeInPath
    }
}

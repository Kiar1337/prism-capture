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
    @Binding var accentColor: AccentColorPreference

    @Environment(\.prismAccent) private var prismAccent
    @AppStorage("prism.animatedHomeBackdrop") private var animatedHomeBackdrop: Bool = true
    @State private var draftCustomBitrate: Int?
    @State private var sourceSearchText = ""

    private var currentPreferences: AppPreferences {
        settings.preferences(with: engine)
    }

    var body: some View {
        settingsTabs
            .frame(minWidth: 520, idealWidth: 520, maxWidth: 520)
            .frame(minHeight: 420, idealHeight: 660, maxHeight: 920)
            .background(SettingsWindowVerticalResizeAccessor(fixedWidth: 520, minHeight: 420, idealHeight: 660, maxHeight: 920))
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
                Tab("Sources", systemImage: "video") {
                    sourcesTab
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

                sourcesTab
                    .tabItem {
                        Label("Sources", systemImage: "video")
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

                LabeledContent("Accent Color") {
                    HStack(spacing: 8) {
                        ForEach(AccentColorPreference.allCases) { option in
                            let isSelected = (accentColor == option)
                            Button {
                                accentColor = option
                            } label: {
                                ZStack {
                                    Circle()
                                        .fill(option.resolvedColor)
                                        .frame(width: 18, height: 18)
                                        .overlay(
                                            Circle()
                                                .strokeBorder(.primary.opacity(0.22), lineWidth: 0.75)
                                        )
                                    if isSelected {
                                        Circle()
                                            .strokeBorder(.primary, lineWidth: 1.75)
                                            .frame(width: 24, height: 24)
                                    }
                                    if option == .system {
                                        Image(systemName: "apple.logo")
                                            .font(.system(size: 8.5, weight: .bold))
                                            .foregroundStyle(.white.opacity(0.92))
                                            .shadow(color: .black.opacity(0.45), radius: 1)
                                    }
                                }
                                .frame(width: 26, height: 26)
                                .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(option.label)
                            .help(option == .system ? "System (match macOS System Settings accent color)" : "\(option.label) accent override")
                        }
                    }
                }

                settingsToggle(
                    "Animated Home Backdrop",
                    subtitle: "Uses a subtle animated backdrop on the Home screen; turn off for a static gradient",
                    isOn: $animatedHomeBackdrop
                )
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
                            let displayedBitrate = draftCustomBitrate ?? engine.recordingConfig.customBitrateMbps
                            HStack(spacing: 10) {
                                Slider(
                                    value: Binding(
                                        get: { Double(displayedBitrate) },
                                        set: { draftCustomBitrate = Int($0.rounded()) }
                                    ),
                                    in: Double(RecordingConfig.minBitrateMbps)...Double(RecordingConfig.maxBitrateMbps),
                                    onEditingChanged: { editing in
                                        if !editing {
                                            if let committed = draftCustomBitrate,
                                               committed != engine.recordingConfig.customBitrateMbps {
                                                engine.recordingConfig.customBitrateMbps = committed
                                            }
                                            draftCustomBitrate = nil
                                        }
                                    }
                                )
                                .transaction { $0.animation = nil }
                                Text("\(displayedBitrate) Mbps")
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
                    Text("HDR active: recordings automatically upgrade from H.264 to 10-bit HEVC Main10 (.mp4).")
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

                settingsToggle(
                    "Auto-Split on SDR → HDR",
                    subtitle: "Stops the active SDR recording and immediately starts a new 10-bit HDR clip when the source switches to HDR",
                    isOn: $engine.recordingConfig.autoSplitRecordingOnHDRSwitch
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
                            .foregroundStyle(prismAccent)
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
    }

    // MARK: - Sources Tab

    private var sourcesTab: some View {
        let query = sourceSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let connectedIDs = Set(engine.videoDevices.map(\.id))
        let disconnectedHidden = settings.hiddenVideoSources.filter { !connectedIDs.contains($0.id) }
        let filteredConnected = query.isEmpty
            ? engine.videoDevices
            : engine.videoDevices.filter {
                $0.localizedName.localizedCaseInsensitiveContains(query)
                    || $0.connectionSubtitle.localizedCaseInsensitiveContains(query)
            }
        let filteredDisconnected = query.isEmpty
            ? disconnectedHidden
            : disconnectedHidden.filter { $0.name.localizedCaseInsensitiveContains(query) }
        let totalCount = engine.videoDevices.count + disconnectedHidden.count
        let hiddenCount = settings.hiddenVideoSources.count

        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("Search video sources…", text: $sourceSearchText)
                        .textFieldStyle(.plain)
                        .font(.callout)
                    if !sourceSearchText.isEmpty {
                        Button {
                            sourceSearchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear search")
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(.primary.opacity(0.12), lineWidth: 0.75)
                )

                Button {
                    engine.refreshDevices(autoSelectIfNeeded: false)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.callout)
                }
                .adaptiveGlassButton()
                .controlSize(.small)
                .accessibilityLabel("Refresh video sources")
                .help("Refresh connected video sources")

                if hiddenCount > 0 {
                    Button("Show All") {
                        settings.hiddenVideoSources.removeAll()
                    }
                    .adaptiveGlassButton()
                    .controlSize(.small)
                    .help("Show all hidden video sources")
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)
            .padding(.bottom, 10)

            Divider()

            Form {
                if totalCount == 0 {
                    Section {
                        Text("No video sources detected.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                } else if filteredConnected.isEmpty && filteredDisconnected.isEmpty {
                    Section {
                        HStack {
                            Text("No video sources match \"\(query)\".")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Clear Search") {
                                sourceSearchText = ""
                            }
                            .adaptiveGlassButton()
                            .controlSize(.small)
                        }
                    }
                } else {
                    if !filteredConnected.isEmpty {
                        Section {
                            ForEach(filteredConnected) { device in
                                Toggle(isOn: Binding(
                                    get: { !settings.isVideoSourceHidden(device.id) },
                                    set: { show in
                                        settings.setVideoSourceHidden(!show, id: device.id, name: device.localizedName)
                                    }
                                )) {
                                    HStack(spacing: 8) {
                                        Image(systemName: device.connectionKind.symbolName)
                                            .foregroundStyle(.secondary)
                                            .frame(width: 18)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(device.localizedName)
                                                .lineLimit(1)
                                            Text(device.connectionSubtitle)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                }
                            }
                        } header: {
                            Text("Connected (\(filteredConnected.count))")
                        } footer: {
                            Text("Hidden sources are omitted from the Home launcher and control bar. Saved presets and active capture sessions are unaffected.")
                        }
                    }

                    if !filteredDisconnected.isEmpty {
                        Section("Disconnected · Hidden (\(filteredDisconnected.count))") {
                            ForEach(filteredDisconnected) { hidden in
                                Toggle(isOn: Binding(
                                    get: { false },
                                    set: { show in
                                        if show {
                                            settings.setVideoSourceHidden(false, id: hidden.id, name: hidden.name)
                                        }
                                    }
                                )) {
                                    HStack(spacing: 8) {
                                        Image(systemName: "video.slash")
                                            .foregroundStyle(.secondary)
                                            .frame(width: 18)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(hidden.name)
                                                .lineLimit(1)
                                            Text("Disconnected · Hidden")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
        }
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

/// Configures the macOS Settings window to allow vertical resizing (top & bottom edges only)
/// while keeping the column width fixed at `fixedWidth` so grouped `Form` scrolling works
/// seamlessly when shortened and hides its scrollbar when fully expanded.
private struct SettingsWindowVerticalResizeAccessor: NSViewRepresentable {
    let fixedWidth: CGFloat
    let minHeight: CGFloat
    let idealHeight: CGFloat
    let maxHeight: CGFloat

    func makeNSView(context: Context) -> ResizeConfigNSView {
        let view = ResizeConfigNSView()
        view.fixedWidth = fixedWidth
        view.minHeight = minHeight
        view.idealHeight = idealHeight
        view.maxHeight = maxHeight
        return view
    }

    func updateNSView(_ nsView: ResizeConfigNSView, context: Context) {
        nsView.fixedWidth = fixedWidth
        nsView.minHeight = minHeight
        nsView.idealHeight = idealHeight
        nsView.maxHeight = maxHeight
        nsView.applyWindowConstraints(snapHeightIfNeeded: false)
    }

    final class ResizeConfigNSView: NSView {
        var fixedWidth: CGFloat = 520
        var minHeight: CGFloat = 420
        var idealHeight: CGFloat = 660
        var maxHeight: CGFloat = 920
        private var hasAppliedInitialSize = false

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if let newWindow {
                applyWindowConstraints(to: newWindow, snapHeightIfNeeded: true)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            applyWindowConstraints(to: window, snapHeightIfNeeded: true)
        }

        func applyWindowConstraints(snapHeightIfNeeded: Bool) {
            guard let window else { return }
            applyWindowConstraints(to: window, snapHeightIfNeeded: snapHeightIfNeeded)
        }

        private func applyWindowConstraints(to window: NSWindow, snapHeightIfNeeded: Bool) {
            if !window.styleMask.contains(.resizable) {
                window.styleMask.insert(.resizable)
            }
            let screenCap = (window.screen ?? NSScreen.main).map { max(minHeight, $0.visibleFrame.height - 90) } ?? maxHeight
            let effectiveMaxHeight = min(maxHeight, screenCap)
            window.contentMinSize = NSSize(width: fixedWidth, height: minHeight)
            window.contentMaxSize = NSSize(width: fixedWidth, height: effectiveMaxHeight)

            let currentContent = window.contentRect(forFrameRect: window.frame).size
            let targetHeight: CGFloat
            if snapHeightIfNeeded && !hasAppliedInitialSize {
                hasAppliedInitialSize = true
                targetHeight = min(max(idealHeight, minHeight), effectiveMaxHeight)
            } else {
                targetHeight = min(max(currentContent.height, minHeight), effectiveMaxHeight)
            }

            if abs(currentContent.width - fixedWidth) > 0.5
                || abs(currentContent.height - targetHeight) > 0.5 {
                let oldFrame = window.frame
                let newSize = window.frameRect(
                    forContentRect: NSRect(x: 0, y: 0, width: fixedWidth, height: targetHeight)
                ).size
                // Keep the top-left corner anchored while snapping width/height before display.
                let newOrigin = NSPoint(
                    x: oldFrame.origin.x,
                    y: oldFrame.maxY - newSize.height
                )
                window.setFrame(NSRect(origin: newOrigin, size: newSize), display: false)
            }
        }
    }
}

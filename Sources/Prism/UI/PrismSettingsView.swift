import AppKit
import SwiftUI

enum SettingsReplayDuration: Int, CaseIterable, Identifiable, Hashable {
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

    @Environment(\.prismAccent) var prismAccent
    @AppStorage("prism.animatedHomeBackdrop") private var animatedHomeBackdrop: Bool = true
    @State var draftCustomBitrate: Int?
    @State var sourceSearchText = ""
    @State var showLatencyMeasurement = false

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
            .sheet(isPresented: $showLatencyMeasurement) {
                LatencyMeasurementSheet(engine: engine, settings: settings)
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
                Tab("Advanced", systemImage: "slider.horizontal.3") {
                    advancedTab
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

                advancedTab
                    .tabItem {
                        Label("Advanced", systemImage: "slider.horizontal.3")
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
                    subtitle: "Shows frame rate, picture and sound delay, and dropped frames · ⌘I",
                    isOn: $settings.showHUD
                )

                settingsToggle(
                    "Show Debug Telemetry",
                    subtitle: "Adds 3-second peaks, skipped frames, sound buffer, and signal details to the HUD",
                    isOn: $settings.showDebugHUD
                )
                .disabled(!settings.showHUD)

                settingsToggle(
                    "Float Window on Top",
                    subtitle: "Keeps the capture window above other apps · ⌘T",
                    isOn: $settings.alwaysOnTop
                )

                settingsToggle(
                    "Start Captures in Full Screen",
                    subtitle: "Fills the display when a capture starts · Esc returns to a window",
                    isOn: $settings.startInFullScreen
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

    // MARK: - Helpers

    func settingsToggle(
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

    func abbreviatedPath(_ url: URL) -> String {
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

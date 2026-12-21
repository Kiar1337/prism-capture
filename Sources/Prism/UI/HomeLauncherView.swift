import AppKit
import SwiftUI

enum HomeLauncherTab: String, CaseIterable, Identifiable {
    case sources = "Sources"
    case configurations = "Configurations"

    var id: String { rawValue }

    func label(profileCount: Int) -> String {
        switch self {
        case .sources:
            return "Sources"
        case .configurations:
            return profileCount > 0 ? "Presets (\(profileCount))" : "Presets"
        }
    }
}

struct IdentifiableFilterOption: Identifiable, Hashable {
    let readyOnly: Bool
    var id: Bool { readyOnly }
    var label: String { readyOnly ? "Ready" : "All" }
}

private struct LauncherPreviewColumnHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 {
            value = next
        }
    }
}

struct HomeLauncherView: View {
    let devices: [VideoDeviceOption]
    let allConnectedDevices: [VideoDeviceOption]
    let totalConnectedDeviceCount: Int
    let permissionState: CaptureEngine.PermissionState
    let audioPermissionState: CaptureEngine.PermissionState
    let autoBandwidthAdaptation: Bool
    let profiles: [SavedCaptureProfile]
    let filteredProfiles: [SavedCaptureProfile]
    let previewController: LauncherPreviewController

    @Binding var selectedLauncherDeviceID: String?
    @Binding var pendingFormatID: String?
    @Binding var pendingFormatGoal: FormatFilterGoal
    @Binding var profileSearchText: String
    @Binding var showConnectedPresetsOnly: Bool

    let onRefreshDevices: () -> Void
    let onPreviewStarted: () -> Void
    let onLaunchCapture: (_ deviceID: String, _ formatID: String?) -> Void
    let onApplyProfile: (SavedCaptureProfile) -> Void
    let onRenameProfile: (UUID, String) -> Void
    let onDeleteProfile: (UUID) -> Void

    @Environment(\.colorScheme) var colorScheme
    @Environment(\.prismAccent) var prismAccent
    @Environment(\.openSettings) var openSettings
    @State var homeTab: HomeLauncherTab = .sources
    @State var showLauncherFormatPopover = false
    @State var renamingProfileID: UUID?
    @State var renameProfileText = ""
    @State var previewColumnHeight: CGFloat = 0

    var allSourcesHidden: Bool {
        devices.isEmpty && totalConnectedDeviceCount > 0
    }

    var selectedDevice: VideoDeviceOption? {
        devices.first(where: { $0.id == selectedLauncherDeviceID })
            ?? VideoDeviceOption.preferredDefault(from: devices)
    }

    func bestFormat(for device: VideoDeviceOption) -> VideoFormatOption? {
        CaptureEngine.pickLowestLatencyFormat(
            from: device.formats,
            usbLink: device.usbLink,
            respectLinkBudget: autoBandwidthAdaptation
        ) ?? device.formats.first
    }

    var selectedBestFormat: VideoFormatOption? {
        guard let device = selectedDevice else { return nil }
        return bestFormat(for: device)
    }

    var selectedEffectiveFormat: VideoFormatOption? {
        guard let device = selectedDevice else { return nil }
        if let chosenID = pendingFormatID,
           let chosen = device.formats.first(where: { $0.id == chosenID }) {
            return chosen
        }
        return selectedBestFormat
    }

    private var previewTargetDeviceID: String? {
        guard permissionState == .authorized else { return nil }
        return selectedDevice?.id
    }

    var body: some View {
        GeometryReader { geo in
            let useSideBySide = geo.size.width >= 900 && geo.size.height >= 500
            let containerWidth = useSideBySide ? min(geo.size.width - 56, 1040) : min(geo.size.width - 40, 560)

            Group {
                if useSideBySide {
                    AdaptiveGlassContainer(spacing: 4) {
                        VStack(alignment: .leading, spacing: 16) {
                            headerBar

                            if audioPermissionState == .denied {
                                microphonePermissionBanner
                            }

                            HStack(alignment: .top, spacing: 18) {
                                leftColumn(isSideBySide: true)
                                    .frame(
                                        width: min(max(containerWidth * 0.39, 348), 400),
                                        height: previewColumnHeight > 0 ? previewColumnHeight : nil,
                                        alignment: .top
                                    )

                                livePreviewPanel(isCompactStacked: false)
                                    .frame(maxWidth: .infinity)
                                    .background(
                                        GeometryReader { proxy in
                                            Color.clear.preference(
                                                key: LauncherPreviewColumnHeightKey.self,
                                                value: proxy.size.height
                                            )
                                        }
                                    )
                            }
                            .onPreferenceChange(LauncherPreviewColumnHeightKey.self) { height in
                                if height > 0, abs(height - previewColumnHeight) > 0.5 {
                                    previewColumnHeight = height
                                }
                            }
                        }
                        .frame(width: containerWidth, alignment: .topLeading)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                    .padding(.top, 28)
                    .padding(.bottom, 20)
                } else {
                    ScrollView(.vertical, showsIndicators: true) {
                        AdaptiveGlassContainer(spacing: 4) {
                            VStack(alignment: .leading, spacing: 14) {
                                headerBar

                                if audioPermissionState == .denied {
                                    microphonePermissionBanner
                                }

                                livePreviewPanel(isCompactStacked: true)
                                leftColumn(isSideBySide: false)
                            }
                            .frame(width: containerWidth, alignment: .topLeading)
                        }
                        .frame(maxWidth: .infinity, minHeight: max(geo.size.height - 40, 0), alignment: .center)
                        .padding(.vertical, 20)
                    }
                }
            }
        }
        .background(
            HomeWindowOcclusionObserver { occluded in
                previewController.setWindowOccluded(occluded)
            }
        )
        .onAppear {
            #if PRISM_DEMO
            if DemoModeConfig.active?.scene.initialHomeTabIsPresets == true {
                homeTab = .configurations
            }
            #endif
            previewController.setTargetDevice(previewTargetDeviceID, authorized: permissionState == .authorized)
        }
        .onChange(of: previewTargetDeviceID) { _, newID in
            previewController.setTargetDevice(newID, authorized: permissionState == .authorized)
        }
        .onChange(of: permissionState) { _, newState in
            previewController.setTargetDevice(previewTargetDeviceID, authorized: newState == .authorized)
        }
        .onDisappear {
            previewController.stop()
        }
    }

    private func leftColumn(isSideBySide: Bool) -> some View {
        Group {
            if homeTab == .sources {
                sourcesPanel(fillHeight: isSideBySide)
            } else {
                configurationsPanel(fillHeight: isSideBySide)
            }
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                prismWordmark
                Text(homeTab == .sources ? "Choose a video source" : "Saved configurations")
                    .font(.subheadline)
                    .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
            }

            Spacer()

            HStack(spacing: 10) {
                AnimatedSegmentedControl(
                    options: HomeLauncherTab.allCases,
                    selection: $homeTab,
                    useCapsule: true,
                    useGlassTrack: true,
                    label: { $0.label(profileCount: profiles.count) }
                )
                .frame(width: 204)
                .help("Switch between video sources and saved capture configurations")

                Button {
                    openSettings()
                } label: {
                    Image(systemName: "gearshape")
                        .font(.callout)
                        .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(
                    ContrastedCapsulePillStyle(
                        isActive: false,
                        horizontalPadding: 6,
                        verticalPadding: 5,
                        usesGlassEffect: true
                    )
                )
                .accessibilityLabel("Settings")
                .help("Settings (⌘,)")
            }
        }
        .padding(.horizontal, 4)
    }

    /// Clean frosted-glass wordmark without colored glow or chromatic blur fringes.
    private var prismWordmark: some View {
        let isDark = (colorScheme == .dark)
        return Text("Prism Capture")
            .font(.system(size: 28, weight: .bold, design: .default))
            .foregroundStyle(
                LinearGradient(
                    colors: isDark
                        ? [Color.white.opacity(0.96), Color.white.opacity(0.76)]
                        : [Color.primary.opacity(0.92), Color.primary.opacity(0.68)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .accessibilityLabel("Prism Capture")
    }

    private var microphonePermissionBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "mic.slash.fill")
                .font(.title3)
                .foregroundStyle(.orange)

            VStack(alignment: .leading, spacing: 2) {
                Text("Microphone Access Disabled")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.primary)
                Text("Video works, but capture card audio requires Microphone access in System Settings.")
                    .font(.caption)
                    .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
            }

            Spacer(minLength: 8)

            Button {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                    NSWorkspace.shared.open(url)
                }
            } label: {
                Text("Open Settings")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
            }
            .buttonStyle(ContrastedCapsulePillStyle(horizontalPadding: 12, verticalPadding: 6))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .modifier(LiquidGlassCardModifier(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(.orange.opacity(0.35), lineWidth: 1)
        )
    }
}

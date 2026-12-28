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

/// Sizes of the Home screen. The list and the preview are side by side at every window size, so the
/// buttons are always in view, and the picture shrinks before anything gets cut off.
struct HomeLayout: Equatable {
    static let padding: CGFloat = 10
    static let barHeight: CGFloat = 28
    static let bannerHeight: CGFloat = 48
    /// Room for the title bar, and the same below to stay centered.
    static let edge: CGFloat = 34

    let isSmall: Bool
    let gap: CGFloat
    let headerHeight: CGFloat
    let spacing: CGFloat
    let listWidth: CGFloat
    let pictureSize: CGSize

    var width: CGFloat { listWidth + gap + pictureSize.width + Self.padding * 2 }
    var cardHeight: CGFloat { pictureSize.height + Self.barHeight + Self.padding * 3 }

    init(window: CGSize, hasBanner: Bool = false) {
        isSmall = window.width < 900 || window.height < 500
        gap = isSmall ? 12 : 18
        headerHeight = isSmall ? 28 : 36
        spacing = isSmall ? 12 : 18
        let maxWidth = isSmall ? window.width - 40 : min(window.width - 56, max(1040, window.width * 0.66))
        listWidth = min(max((maxWidth * 0.385).rounded(), 272), 400)
        let widest = maxWidth - listWidth - gap - Self.padding * 2
        let around = Self.edge * 2 + headerHeight + spacing + Self.barHeight + Self.padding * 3
            + (hasBanner ? Self.bannerHeight + spacing : 0)
        let tallest = max(window.height - around, 90)
        let pictureWidth = max(min(widest, tallest * 16 / 9), 160).rounded(.down)
        pictureSize = CGSize(width: pictureWidth, height: (pictureWidth * 9 / 16).rounded())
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
    @FocusState var isSourceListFocused: Bool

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
            let layout = HomeLayout(window: geo.size, hasBanner: audioPermissionState == .denied)
            AdaptiveGlassContainer(spacing: 4) {
                VStack(spacing: layout.spacing) {
                    headerBar(layout)
                    if audioPermissionState == .denied {
                        microphonePermissionBanner
                    }
                    if homeTab == .sources && devices.isEmpty {
                        noSourcesCard(layout)
                    } else {
                        HStack(spacing: layout.gap) {
                            Group {
                                if homeTab == .sources {
                                    sourcesPanel(layout)
                                } else {
                                    configurationsPanel(layout)
                                }
                            }
                            .frame(width: layout.listWidth, height: layout.cardHeight, alignment: .top)
                            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                            .modifier(ContentCardModifier())

                            previewPanel(layout)
                        }
                    }
                }
                .frame(width: layout.width)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .ignoresSafeArea()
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

    // MARK: - Header

    private func headerBar(_ layout: HomeLayout) -> some View {
        HStack(spacing: 10) {
            Text("Prism Capture")
                .font(layout.isSmall ? .title2.bold() : .system(size: 28, weight: .bold))
                .accessibilityAddTraits(.isHeader)

            Spacer()

            Picker("Show", selection: $homeTab) {
                ForEach(HomeLauncherTab.allCases) { tab in
                    Text(tab.label(profileCount: profiles.count)).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.large)
            .fixedSize()
            .help("Switch between video sources and your saved presets")

            Button {
                openSettings()
            } label: {
                Image(systemName: "gearshape")
            }
            .adaptiveGlassButton()
            .buttonBorderShape(.circle)
            .controlSize(.large)
            .accessibilityLabel("Settings")
            .help("Settings (⌘,)")
        }
        .frame(height: layout.headerHeight)
    }

    private var microphonePermissionBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "mic.slash.fill")
                .font(.title3)
                .foregroundStyle(.orange)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text("Microphone Access Is Off")
                    .font(.body.weight(.semibold))
                Text("Prism needs it to play your capture card's sound.")
                    .font(.subheadline)
                    .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
            }
            .lineLimit(1)

            Spacer(minLength: 8)

            Button("Open Settings…") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                    NSWorkspace.shared.open(url)
                }
            }
            .adaptiveGlassButton()
            .buttonBorderShape(.capsule)
            .controlSize(.large)
        }
        .padding(.horizontal, HomeLayout.padding)
        .frame(height: HomeLayout.bannerHeight)
        .modifier(ContentCardModifier())
    }

    /// The one message when there is nothing to choose, in place of both cards.
    private func noSourcesCard(_ layout: HomeLayout) -> some View {
        VStack(spacing: 6) {
            Image(systemName: allSourcesHidden ? "eye.slash" : "cable.connector")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                .padding(.bottom, 6)
                .accessibilityHidden(true)
            Text(allSourcesHidden ? "All Video Sources Are Hidden" : "Connect a Capture Card")
                .font(.title2.weight(.semibold))
            Text(allSourcesHidden
                 ? "Show them again in Settings > Sources."
                 : "Plug in a USB-C capture card or camera.\nIt appears here on its own.")
                .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                .multilineTextAlignment(.center)
            HStack(spacing: 10) {
                if allSourcesHidden {
                    Button("Open Settings…") { openSettings() }
                        .adaptiveGlassButton()
                        .buttonBorderShape(.capsule)
                        .controlSize(.large)
                }
                refreshButton
            }
            .padding(.top, 10)
        }
        .frame(width: layout.width, height: layout.cardHeight)
        .modifier(ContentCardModifier())
    }

    var refreshButton: some View {
        Button(action: onRefreshDevices) {
            Label("Refresh", systemImage: "arrow.clockwise")
        }
        .adaptiveGlassButton()
        .buttonBorderShape(.capsule)
        .controlSize(.large)
        .help("Look for capture devices again (⌘R)")
    }
}

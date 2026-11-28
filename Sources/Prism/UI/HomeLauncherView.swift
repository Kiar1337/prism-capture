import AppKit
import SwiftUI

private enum HomeLauncherTab: String, CaseIterable, Identifiable {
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

private struct IdentifiableFilterOption: Identifiable, Hashable {
    let readyOnly: Bool
    var id: Bool { readyOnly }
    var label: String { readyOnly ? "Ready" : "All" }
}

struct HomeLauncherView: View {
    let devices: [VideoDeviceOption]
    let audioPermissionState: CaptureEngine.PermissionState
    let autoBandwidthAdaptation: Bool
    let profiles: [SavedCaptureProfile]
    let filteredProfiles: [SavedCaptureProfile]

    @Binding var selectedLauncherDeviceID: String?
    @Binding var pendingFormatID: String?
    @Binding var pendingFormatGoal: FormatFilterGoal
    @Binding var profileSearchText: String
    @Binding var showConnectedPresetsOnly: Bool

    let onRefreshDevices: () -> Void
    let onLaunchCapture: (_ deviceID: String, _ formatID: String?) -> Void
    let onApplyProfile: (SavedCaptureProfile) -> Void
    let onRenameProfile: (UUID, String) -> Void
    let onDeleteProfile: (UUID) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openSettings) private var openSettings
    @State private var homeTab: HomeLauncherTab = .sources
    @State private var showLauncherFormatPopover = false
    @State private var renamingProfileID: UUID?
    @State private var renameProfileText = ""

    private var selectedDevice: VideoDeviceOption? {
        devices.first(where: { $0.id == selectedLauncherDeviceID }) ?? devices.first
    }

    private func bestFormat(for device: VideoDeviceOption) -> VideoFormatOption? {
        CaptureEngine.pickLowestLatencyFormat(
            from: device.formats,
            usbLink: device.usbLink,
            respectLinkBudget: autoBandwidthAdaptation
        ) ?? device.formats.first
    }

    private var selectedBestFormat: VideoFormatOption? {
        guard let device = selectedDevice else { return nil }
        return bestFormat(for: device)
    }

    private var selectedEffectiveFormat: VideoFormatOption? {
        guard let device = selectedDevice else { return nil }
        if let chosenID = pendingFormatID,
           let chosen = device.formats.first(where: { $0.id == chosenID }) {
            return chosen
        }
        return selectedBestFormat
    }

    var body: some View {
        AdaptiveGlassContainer(spacing: 4) {
            VStack(alignment: .leading, spacing: 14) {
                headerBar

                if audioPermissionState == .denied {
                    microphonePermissionBanner
                }

                if homeTab == .sources {
                    sourcesPanel
                } else {
                    configurationsPanel
                }

                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: 520, maxHeight: 500, alignment: .top)
        .padding(.horizontal, 28)
        .padding(.vertical, 24)
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(alignment: .bottom, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Prism Capture")
                    .font(.subheadline)
                    .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                Text(homeTab == .sources ? "Choose a video source" : "Saved configurations")
                    .font(.title.bold())
                    .foregroundStyle(.primary)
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

    // MARK: - Video Sources Panel

    private var sourcesPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(spacing: 0) {
                if devices.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "video.badge.plus")
                            .font(.system(size: 30))
                            .foregroundStyle(.secondary)
                        Text("Connect a USB-C Capture Card")
                            .font(.headline)
                            .foregroundStyle(.primary)
                        Text("Plug in any UVC capture device or camera to begin.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 44)
                    .padding(.horizontal, 20)
                } else {
                    AdaptiveScrollContainer(
                        maxHeight: 280,
                        topFade: 10,
                        bottomFade: 12,
                        overflowTopPadding: 4,
                        overflowBottomPadding: 6
                    ) {
                        VStack(spacing: 4) {
                            ForEach(devices) { device in
                                let isSelected = (device.id == selectedDevice?.id)
                                let isBottlenecked = device.usbLink?.isBottleneckedFor1080p60 == true
                                let best = bestFormat(for: device)
                                let subtitle = best.map {
                                    "\(device.connectionSubtitle) · \($0.resolutionLabel) · \($0.fpsLabel) fps"
                                } ?? device.connectionSubtitle

                                Button {
                                    withAnimation(.easeInOut(duration: 0.14)) {
                                        if selectedLauncherDeviceID != device.id {
                                            selectedLauncherDeviceID = device.id
                                            pendingFormatID = nil
                                            pendingFormatGoal = .all
                                        }
                                    }
                                } label: {
                                    HStack(spacing: 14) {
                                        Image(systemName: device.connectionKind.symbolName)
                                            .font(.title3)
                                            .foregroundStyle(
                                                isSelected
                                                    ? Color.accentColor
                                                    : DesignSurfaceTokens.secondaryText(for: colorScheme)
                                            )
                                            .frame(width: 24)

                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(device.localizedName)
                                                .font(.body.weight(.semibold))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)

                                            Text(subtitle)
                                                .font(.caption.monospacedDigit())
                                                .foregroundStyle(
                                                    isBottlenecked
                                                        ? Color.orange
                                                        : DesignSurfaceTokens.secondaryText(for: colorScheme)
                                                )
                                                .lineLimit(1)
                                        }

                                        Spacer(minLength: 8)

                                        if isSelected {
                                            Image(systemName: "checkmark")
                                                .font(.callout.weight(.semibold))
                                                .foregroundStyle(Color.accentColor)
                                        }
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 10)
                                    .modifier(
                                        ListRowHighlightModifier(
                                            cornerRadius: 12,
                                            isSelected: isSelected,
                                            selectedBorderOpacity: 0.42
                                        )
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(10)
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .modifier(LiquidGlassCardModifier(cornerRadius: 18))

            // Format Summary Bar + Popover Picker
            if let device = selectedDevice, !device.formats.isEmpty, let activeFmt = selectedEffectiveFormat {
                let bestFmt = selectedBestFormat
                let isManualFormat = pendingFormatID != nil && pendingFormatID != bestFmt?.id
                let isAutoThrottled = !isManualFormat
                    && autoBandwidthAdaptation
                    && device.usbLink?.isBottleneckedFor1080p60 == true
                let bottleneckNote: String? = isAutoThrottled
                    ? "\(device.usbLink?.label ?? "USB 2.0") detected — selected \(activeFmt.displayName) (~\(activeFmt.bandwidthLabel)) to prevent drops"
                    : nil
                let pillTitle = isManualFormat
                    ? "\(activeFmt.codecOrPixelLabel) · \(activeFmt.resolutionLabel) · \(activeFmt.fpsLabel) fps"
                    : "Best available · \(activeFmt.resolutionLabel) · \(activeFmt.fpsLabel) fps"

                HStack(spacing: 12) {
                    Text("Format")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.primary)

                    Spacer()

                    Button {
                        showLauncherFormatPopover.toggle()
                    } label: {
                        HStack(spacing: 6) {
                            if isAutoThrottled {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            }
                            Text(pillTitle)
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                        }
                    }
                    .buttonStyle(
                        ContrastedCapsulePillStyle(
                            isActive: showLauncherFormatPopover,
                            horizontalPadding: 14,
                            verticalPadding: 6
                        )
                    )
                    .help(bottleneckNote ?? "Choose capture resolution, frame rate, and pixel format before launching")
                    .popover(isPresented: $showLauncherFormatPopover, arrowEdge: .bottom) {
                        FormatPopoverContent(
                            formats: device.formats,
                            selectedFormatID: activeFmt.id,
                            selectedGoal: $pendingFormatGoal,
                            maxScrollHeight: 250,
                            bottleneckStatusMessage: bottleneckNote
                        ) { chosenID in
                            pendingFormatID = (chosenID == bestFmt?.id) ? nil : chosenID
                        }
                        .frame(width: 320)
                        .padding(16)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 11)
                .modifier(LiquidGlassCardModifier(cornerRadius: 16))
            }

            // Bottom Action Bar (Refresh + Launch Capture)
            HStack(spacing: 12) {
                Button(action: onRefreshDevices) {
                    Label("Refresh", systemImage: "arrow.clockwise")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.primary)
                }
                .buttonStyle(ContrastedCapsulePillStyle(horizontalPadding: 14, verticalPadding: 8))
                .help("Refresh capture devices (⌘R)")

                Spacer()

                Button {
                    guard let device = selectedDevice else { return }
                    onLaunchCapture(device.id, pendingFormatID)
                } label: {
                    Text("Launch Capture")
                        .font(.callout.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 4)
                }
                .adaptiveGlassButton(prominent: true)
                .buttonBorderShape(.capsule)
                .keyboardShortcut(.defaultAction)
                .disabled(selectedDevice == nil)
                .help(selectedDevice.map { "Start capture for \($0.localizedName)" } ?? "Select a capture source")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .modifier(LiquidGlassCardModifier(cornerRadius: 99))
        }
    }

    // MARK: - Saved Configurations Panel

    private var configurationsPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            if profiles.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "bookmark")
                        .font(.system(size: 30))
                        .foregroundStyle(.secondary)
                    Text("No Saved Configurations")
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Text("Launch a capture source, tune Display & Audio settings, then click Save Configuration in the Display menu.")
                        .font(.callout)
                        .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 340)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 52)
                .padding(.horizontal, 20)
            } else {
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("Search presets…", text: $profileSearchText)
                            .textFieldStyle(.plain)
                            .font(.callout)
                        if !profileSearchText.isEmpty {
                            Button {
                                profileSearchText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Clear search")
                        }
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .modifier(SelectableCardSurfaceModifier(cornerRadius: 8))

                    AnimatedSegmentedControl(
                        options: [false, true].map { IdentifiableFilterOption(readyOnly: $0) },
                        selection: Binding(
                            get: { IdentifiableFilterOption(readyOnly: showConnectedPresetsOnly) },
                            set: { showConnectedPresetsOnly = $0.readyOnly }
                        ),
                        useCapsule: true,
                        label: { $0.label }
                    )
                    .frame(width: 118)
                    .help("Show all saved presets or filter to presets whose capture device is currently connected")
                }

                if filteredProfiles.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 26))
                            .foregroundStyle(.secondary)
                        Text("No Matching Presets")
                            .font(.headline)
                            .foregroundStyle(.primary)
                        Button("Clear Filter") {
                            profileSearchText = ""
                            showConnectedPresetsOnly = false
                        }
                        .adaptiveGlassButton()
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 40)
                } else {
                    AdaptiveScrollContainer(
                        maxHeight: 300,
                        topFade: 10,
                        bottomFade: 14,
                        overflowTopPadding: 8,
                        overflowBottomPadding: 10
                    ) {
                        VStack(spacing: 6) {
                            ForEach(filteredProfiles) { profile in
                                savedProfileRow(
                                    profile: profile,
                                    isConnected: CaptureProfileStore.matchingDevice(for: profile, in: devices) != nil
                                )
                            }
                        }
                    }
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .modifier(LiquidGlassCardModifier(cornerRadius: 18))
    }

    private func savedProfileRow(profile: SavedCaptureProfile, isConnected: Bool) -> some View {
        HStack(spacing: 10) {
            if renamingProfileID == profile.id {
                HStack(spacing: 8) {
                    TextField("Configuration name", text: $renameProfileText)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { commitRename(id: profile.id) }

                    Button("Save") { commitRename(id: profile.id) }
                        .adaptiveGlassButton(prominent: true)
                        .disabled(renameProfileText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    Button {
                        renamingProfileID = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Cancel rename")
                }
                .padding(.vertical, 4)
            } else {
                Button {
                    onApplyProfile(profile)
                } label: {
                    HStack(spacing: 12) {
                        Circle()
                            .fill(isConnected ? Color.green : Color.secondary.opacity(0.45))
                            .frame(width: 8, height: 8)

                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(profile.name)
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(isConnected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                                    .lineLimit(1)

                                if !isConnected {
                                    Text("Offline")
                                        .font(.caption2.bold())
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(.primary.opacity(0.08), in: Capsule())
                                }
                            }

                            Text("\(profile.deviceName) • \(profile.formatSummary)")
                                .font(.caption)
                                .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                                .lineLimit(1)

                            let visibleTags = Array(profile.settingsTags.prefix(3))
                            let overflowCount = max(0, profile.settingsTags.count - visibleTags.count)
                            HStack(spacing: 5) {
                                ForEach(visibleTags, id: \.self) { tag in
                                    Text(tag)
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(isConnected ? Color.accentColor : Color.secondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.accentColor.opacity(isConnected ? 0.16 : 0.06), in: Capsule())
                                }
                                if overflowCount > 0 {
                                    Text("+\(overflowCount)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(.primary.opacity(0.08), in: Capsule())
                                }
                            }
                        }

                        Spacer()

                        if isConnected {
                            Image(systemName: "play.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!isConnected)

                Menu {
                    if isConnected {
                        Button {
                            onApplyProfile(profile)
                        } label: {
                            Label("Launch", systemImage: "play.fill")
                        }
                    }
                    Button {
                        renameProfileText = profile.name
                        renamingProfileID = profile.id
                    } label: {
                        Label("Rename…", systemImage: "pencil")
                    }
                    Divider()
                    Button(role: .destructive) {
                        onDeleteProfile(profile.id)
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(4)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Rename or delete configuration")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .modifier(SelectableCardSurfaceModifier(cornerRadius: 12, isEnabled: isConnected))
        .contextMenu {
            if isConnected {
                Button("Launch Configuration") { onApplyProfile(profile) }
            }
            Button("Rename…") {
                renameProfileText = profile.name
                renamingProfileID = profile.id
            }
            Divider()
            Button("Delete", role: .destructive) { onDeleteProfile(profile.id) }
        }
    }

    private func commitRename(id: UUID) {
        onRenameProfile(id, renameProfileText)
        renamingProfileID = nil
    }
}

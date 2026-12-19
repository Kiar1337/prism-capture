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

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.prismAccent) private var prismAccent
    @Environment(\.openSettings) private var openSettings
    @State private var homeTab: HomeLauncherTab = .sources
    @State private var showLauncherFormatPopover = false
    @State private var renamingProfileID: UUID?
    @State private var renameProfileText = ""
    @State private var previewColumnHeight: CGFloat = 0

    private var allSourcesHidden: Bool {
        devices.isEmpty && totalConnectedDeviceCount > 0
    }

    private var selectedDevice: VideoDeviceOption? {
        devices.first(where: { $0.id == selectedLauncherDeviceID })
            ?? VideoDeviceOption.preferredDefault(from: devices)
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
                    .padding(.vertical, 20)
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
        HStack(alignment: .bottom, spacing: 12) {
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

    /// Luminous glass-refraction wordmark: crisp high-contrast primary letterforms with
    /// subtle chromatic cyan/magenta optical dispersion and specular glass sheen.
    private var prismWordmark: some View {
        let isDark = (colorScheme == .dark)
        let titleFont = Font.system(size: 28, weight: .bold, design: .default)
        return ZStack(alignment: .leading) {
            // Subtle optical dispersion fringes (cyan left-up, magenta right-down)
            Text("Prism Capture")
                .font(titleFont)
                .foregroundStyle(PrismTheme.cyan.opacity(isDark ? 0.36 : 0.28))
                .offset(x: -0.85, y: -0.45)
                .blur(radius: 1.0)

            Text("Prism Capture")
                .font(titleFont)
                .foregroundStyle(PrismTheme.magenta.opacity(isDark ? 0.30 : 0.24))
                .offset(x: 0.85, y: 0.45)
                .blur(radius: 1.0)

            // Crisp readable glass-sheen foreground
            Text("Prism Capture")
                .font(titleFont)
                .foregroundStyle(
                    LinearGradient(
                        colors: isDark
                            ? [
                                Color.white,
                                Color(red: 0.90, green: 0.96, blue: 1.0),
                                Color(red: 0.84, green: 0.89, blue: 1.0)
                            ]
                            : [
                                Color(red: 0.08, green: 0.11, blue: 0.18),
                                Color(red: 0.14, green: 0.22, blue: 0.38),
                                Color(red: 0.20, green: 0.16, blue: 0.36)
                            ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .shadow(color: PrismTheme.cyan.opacity(isDark ? 0.22 : 0.12), radius: 8, x: -2, y: 0)
                .shadow(color: PrismTheme.magenta.opacity(isDark ? 0.18 : 0.10), radius: 8, x: 2, y: 1)
        }
        .accessibilityLabel("Prism Capture")
    }

    // MARK: - Live Device Preview Panel

    private func livePreviewPanel(isCompactStacked: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ZStack {
                Color.black

                if previewController.isPreviewRequested, let _ = selectedDevice {
                    LauncherVideoPreviewLayerView(session: previewController.session)
                        .opacity(previewController.state == .live ? 1 : 0.01)
                        .animation(.easeInOut(duration: 0.2), value: previewController.state)
                }

                previewStateOverlay
            }
            .frame(maxWidth: .infinity)
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .frame(maxWidth: .infinity, maxHeight: isCompactStacked ? 260 : nil, alignment: .center)
            .background(Color.black)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        previewController.state == .live
                            ? AnyShapeStyle(PrismTheme.spectrumBorder(for: colorScheme, opacity: 0.52))
                            : AnyShapeStyle(DesignSurfaceTokens.sectionBorder(for: colorScheme)),
                        lineWidth: 1
                    )
            )
            .overlay(alignment: .topLeading) {
                previewStatusBadge
                    .padding(10)
            }
            .overlay(alignment: .topTrailing) {
                if selectedDevice != nil {
                    Button {
                        if previewController.isPreviewRequested {
                            previewController.stopUserPreview()
                        } else {
                            onPreviewStarted()
                            previewController.startUserPreview(debounceMs: 0)
                        }
                    } label: {
                        Image(systemName: previewController.isPreviewRequested ? "eye.fill" : "eye.slash")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white.opacity(previewController.isPreviewRequested ? 0.92 : 0.65))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(.black.opacity(0.55), in: Capsule())
                            .overlay(Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 0.75))
                    }
                    .buttonStyle(.plain)
                    .help(previewController.isPreviewRequested ? "Stop live device preview" : "Start live muted preview")
                    .padding(10)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .onTapGesture(count: 2) {
                guard let device = selectedDevice else { return }
                onLaunchCapture(device.id, pendingFormatID)
            }
            .onTapGesture(count: 1) {
                guard selectedDevice != nil, !previewController.isPreviewRequested else { return }
                onPreviewStarted()
                // Debounce slightly past typical double-click interval so the first click of a
                // double-click never starts the camera before `onLaunchCapture` cancels it.
                let delayMs = min(max(Int((NSEvent.doubleClickInterval * 1000).rounded()), 220), 350)
                previewController.startUserPreview(debounceMs: delayMs)
            }

            // Selected Device Metadata Strip
            HStack(spacing: 10) {
                if let device = selectedDevice {
                    Image(systemName: device.connectionKind.symbolName)
                        .font(.callout)
                        .foregroundStyle(prismAccent)
                        .frame(width: 20)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(device.localizedName)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        let specParts: [String] = {
                            var parts = [device.connectionSubtitle]
                            if let fmt = selectedEffectiveFormat {
                                parts.append("\(fmt.resolutionLabel) · \(fmt.fpsLabel) fps")
                                parts.append(fmt.codecOrPixelLabel)
                            }
                            return parts
                        }()
                        Text(specParts.joined(separator: "  •  "))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                            .lineLimit(1)
                    }

                    Spacer(minLength: 8)

                    Text("Double-click to launch")
                        .font(.caption2)
                        .foregroundStyle(DesignSurfaceTokens.subtleText(for: colorScheme))
                        .lineLimit(1)
                } else {
                    Image(systemName: "sparkles.tv")
                        .font(.callout)
                        .foregroundStyle(PrismTheme.cyan)
                    Text("Select a capture card to preview its live signal before launching")
                        .font(.caption)
                        .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                        .lineLimit(1)
                    Spacer()
                }
            }
            .padding(.horizontal, 4)
        }
        .padding(14)
        .modifier(LiquidGlassCardModifier(cornerRadius: 18))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(PrismTheme.spectrumBorder(for: colorScheme, opacity: 0.34), lineWidth: 1)
        )
    }

    @ViewBuilder
    private var previewStateOverlay: some View {
        if allSourcesHidden {
            VStack(spacing: 10) {
                Image(systemName: "eye.slash")
                    .font(.system(size: 28, weight: .light))
                    .foregroundStyle(.white.opacity(0.75))
                Text("All Video Sources Hidden")
                    .font(.headline)
                    .foregroundStyle(.white.opacity(0.92))
                Text("Every connected video source is hidden in Settings.")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.62))
                Button("Open Settings…") {
                    openSettings()
                }
                .buttonStyle(ContrastedCapsulePillStyle(horizontalPadding: 14, verticalPadding: 6))
                .environment(\.colorScheme, .dark)
                .padding(.top, 2)
            }
            .padding(20)
        } else if selectedDevice == nil {
            VStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .antialiased(true)
                    .frame(width: 44, height: 44)
                    .opacity(0.88)
                Text("No Video Source")
                    .font(.headline)
                    .foregroundStyle(.white.opacity(0.9))
                Text("Connect a USB-C capture card or camera to preview it here.")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.6))
            }
            .padding(20)
        } else if !previewController.isPreviewRequested {
            VStack(spacing: 8) {
                Image(systemName: "play.circle")
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(.white.opacity(0.82))
                Text("Click to Preview")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.92))
                Text("Single-click for a live muted feed, or double-click to launch capture.")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.58))
                    .multilineTextAlignment(.center)
            }
            .padding(20)
        } else {
            switch previewController.state {
            case .live:
                EmptyView()
            case .connecting, .idle:
                VStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(PrismTheme.cyan)
                    if let name = selectedDevice?.localizedName {
                        Text("Opening \(name)…")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white.opacity(0.75))
                            .lineLimit(1)
                    }
                }
                .padding(16)
            case .unavailable(let reason):
                VStack(spacing: 8) {
                    Image(systemName: "video.slash")
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(.white.opacity(0.55))
                    Text(reason)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.white.opacity(0.82))
                    Text("You can still click Launch Capture to open this source.")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.52))
                }
                .padding(20)
            }
        }
    }

    private var previewStatusBadge: some View {
        let (dotColor, label): (Color, String) = {
            if allSourcesHidden { return (.secondary, "ALL HIDDEN") }
            guard selectedDevice != nil else { return (.secondary, "STANDBY") }
            guard previewController.isPreviewRequested else { return (.secondary, "PREVIEW OFF") }
            switch previewController.state {
            case .live:
                return (PrismTheme.cyan, "LIVE PREVIEW · MUTED")
            case .connecting, .idle:
                return (prismAccent, "CONNECTING")
            case .unavailable:
                return (.orange, "NO SIGNAL")
            }
        }()

        return HStack(spacing: 6) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
            Text(label)
                .font(.system(size: 10, weight: .bold))
                .tracking(0.5)
                .foregroundStyle(.white.opacity(0.92))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(.black.opacity(0.58), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 0.75))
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

    private func sourcesPanel(fillHeight: Bool) -> some View {
        let listMaxHeight: CGFloat = if fillHeight, previewColumnHeight > 220 {
            max(160, previewColumnHeight - 134)
        } else {
            280
        }
        return VStack(alignment: .leading, spacing: 12) {
            VStack(spacing: 0) {
                if allSourcesHidden {
                    VStack(spacing: 10) {
                        Image(systemName: "eye.slash")
                            .font(.system(size: 28))
                            .foregroundStyle(.secondary)
                        Text("All Video Sources Hidden")
                            .font(.headline)
                            .foregroundStyle(.primary)
                        Text("Every connected video source is hidden. Show sources in Settings > General.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("Open Settings…") {
                            openSettings()
                        }
                        .buttonStyle(ContrastedCapsulePillStyle(horizontalPadding: 14, verticalPadding: 6))
                        .padding(.top, 4)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 40)
                    .padding(.horizontal, 20)
                } else if devices.isEmpty {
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
                        maxHeight: listMaxHeight,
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
                                                    ? prismAccent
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
                                                .foregroundStyle(prismAccent)
                                        }
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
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
            .frame(maxWidth: .infinity, maxHeight: fillHeight ? .infinity : nil, alignment: .top)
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
                    : "Auto · \(activeFmt.resolutionLabel) · \(activeFmt.fpsLabel) fps"

                HStack(spacing: 10) {
                    Text("Format")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.primary)

                    Spacer(minLength: 6)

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
                                .truncationMode(.middle)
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

    private func configurationsPanel(fillHeight: Bool) -> some View {
        let presetsMaxHeight: CGFloat = if fillHeight, previewColumnHeight > 180 {
            max(160, previewColumnHeight - 92)
        } else {
            300
        }
        return VStack(alignment: .leading, spacing: 14) {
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
                        maxHeight: presetsMaxHeight,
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
        .frame(maxWidth: .infinity, maxHeight: fillHeight ? .infinity : nil, alignment: .topLeading)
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

                            let maxVisibleTags = 2
                            let visibleTags = Array(profile.settingsTags.prefix(maxVisibleTags))
                            let overflowCount = max(0, profile.settingsTags.count - visibleTags.count)
                            HStack(spacing: 5) {
                                ForEach(visibleTags, id: \.self) { tag in
                                    Text(tag)
                                        .font(.caption2.weight(.medium))
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .foregroundStyle(isConnected ? prismAccent : Color.secondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(prismAccent.opacity(isConnected ? 0.16 : 0.06), in: Capsule())
                                }
                                if overflowCount > 0 {
                                    Text("+\(overflowCount)")
                                        .font(.caption2)
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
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
                                .foregroundStyle(prismAccent)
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

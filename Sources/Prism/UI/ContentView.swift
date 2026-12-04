import AppKit
import SwiftUI

struct ContentView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var engine: CaptureEngine
    /// Display options, HUD and float-on-top; owned by `PrismApp` and shared with the menus.
    @Bindable var settings: SettingsModel
    @State private var controlsVisible = true
    @State private var isPopoverOpen = false
    @State private var isMenuOpen = false
    @State private var hideControlsTask: Task<Void, Never>?
    @State private var hideCursorTask: Task<Void, Never>?
    @State private var savedToastURL: URL?
    @State private var toastMessage: String?
    @State private var toastTask: Task<Void, Never>?
    @State private var selectedLauncherDeviceID: String?
    @State private var pendingFormatID: String?
    @State private var pendingFormatGoal: FormatFilterGoal = .all
    @State private var profileSearchText = ""
    @State private var showConnectedPresetsOnly = false
    @State private var profileStore = CaptureProfileStore()

    var body: some View {
        let filteredProfiles = profileStore.filteredProfiles(
            connectedDevices: engine.videoDevices,
            searchText: profileSearchText,
            connectedOnly: showConnectedPresetsOnly
        )

        ZStack {
            Group {
                if engine.selectedVideoDeviceID == nil {
                    splashBackground
                } else {
                    Color.black
                }
            }
            .ignoresSafeArea()

            if engine.permissionState == .unknown {
                permissionCheckingView
            } else if engine.permissionState == .denied {
                permissionDeniedView
            } else if engine.selectedVideoDeviceID == nil {
                HomeLauncherView(
                    devices: engine.videoDevices,
                    audioPermissionState: engine.audioPermissionState,
                    autoBandwidthAdaptation: engine.autoBandwidthAdaptation,
                    profiles: profileStore.profiles,
                    filteredProfiles: filteredProfiles,
                    selectedLauncherDeviceID: $selectedLauncherDeviceID,
                    pendingFormatID: $pendingFormatID,
                    pendingFormatGoal: $pendingFormatGoal,
                    profileSearchText: $profileSearchText,
                    showConnectedPresetsOnly: $showConnectedPresetsOnly,
                    onRefreshDevices: {
                        engine.refreshDevices(autoSelectIfNeeded: false)
                    },
                    onLaunchCapture: { deviceID, formatID in
                        engine.selectVideoDevice(id: deviceID, formatID: formatID)
                    },
                    onApplyProfile: { profile in
                        applyProfile(profile)
                    },
                    onRenameProfile: { id, newName in
                        profileStore.rename(id: id, to: newName)
                    },
                    onDeleteProfile: { id in
                        profileStore.delete(id: id)
                    }
                )
            } else {
                MetalVideoView(
                    renderer: engine.renderer,
                    display: settings.display,
                    hdrSignalDetected: engine.isHDRSignalDetected,
                    displayP3SignalDetected: engine.isDisplayP3SignalDetected
                )
                .ignoresSafeArea()
            }

            // Structured subsystem notice banner (preserves notices across subsystems)
            if let notice = engine.activeNotice, engine.permissionState != .denied {
                let extraCount = max(0, engine.notices.count - 1)
                let iconName: String = switch notice.severity {
                case .error: "exclamationmark.triangle.fill"
                case .warning: "exclamationmark.circle.fill"
                case .info: "info.circle.fill"
                }
                let iconColor: Color = switch notice.severity {
                case .error: .yellow
                case .warning: .white
                case .info: .white
                }
                let bgColor: Color = switch notice.severity {
                case .error: .red.opacity(0.88)
                case .warning: .orange.opacity(0.88)
                case .info: .blue.opacity(0.85)
                }
                VStack {
                    HStack(spacing: 8) {
                        Image(systemName: iconName)
                            .foregroundStyle(iconColor)
                        Text(notice.message)
                            .font(.callout)
                            .foregroundStyle(.white)
                            .lineLimit(2)
                        if extraCount > 0 {
                            Text("+\(extraCount)")
                                .font(.caption2.weight(.bold).monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.black.opacity(0.28), in: Capsule())
                        }
                        if notice.isDismissible {
                            Button {
                                engine.dismissNotice(id: notice.id)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.white.opacity(0.8))
                            }
                            .buttonStyle(.plain)
                            .help("Dismiss notice")
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(bgColor, in: RoundedRectangle(cornerRadius: 10))
                    .shadow(color: .black.opacity(0.25), radius: 8, y: 4)
                    .padding(.top, 38)
                    .padding(.horizontal, 20)
                    Spacer()
                }
            }

            // Latency Telemetry HUD
            if settings.showHUD && engine.isRunning {
                VStack {
                    HStack {
                        LatencyHUDView(
                            engine: engine,
                            selectedFormat: selectedFormat,
                            selectedUSBLink: selectedUSBLink,
                            colorSpaceMode: settings.display.colorSpaceMode,
                            scalingFilter: settings.display.scalingFilter,
                            vsyncEnabled: settings.display.vsyncEnabled,
                            showDebugInfo: settings.showDebugHUD
                        )
                        Spacer()
                    }
                    Spacer()
                }
                .padding(.top, shouldShowChrome ? 32 : 12)
                .padding(.leading, 14)
                .ignoresSafeArea()
                .animation(.easeInOut(duration: 0.2), value: shouldShowChrome)
                .allowsHitTesting(false)
            }

            // Frozen Frame Indicator
            if engine.isRunning && engine.isVideoFrozen {
                VStack {
                    Button {
                        engine.toggleVideoFreeze()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "pause.circle.fill")
                                .foregroundStyle(.orange)
                            Text("Frame Frozen • Press ⌘P to Resume")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.primary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .modifier(LiquidGlassHUDModifier())
                    }
                    .buttonStyle(.plain)
                    .help("Resume live video capture (⌘P)")
                    .padding(.top, 12)
                    Spacer()
                }
                .ignoresSafeArea()
                .environment(\.colorScheme, .dark)
            }

            // Floating Control Bar
            if engine.selectedVideoDeviceID != nil {
                VStack {
                    Spacer()
                    ControlBarView(
                        engine: engine,
                        display: $settings.display,
                        showHUD: $settings.showHUD,
                        alwaysOnTop: $settings.alwaysOnTop,
                        isPopoverOpen: $isPopoverOpen,
                        onSaveProfile: { name in
                            saveCurrentProfile(named: name)
                        }
                    )
                    .padding(.horizontal, 14)
                    .padding(.bottom, 22)
                    .opacity(shouldShowChrome ? 1 : 0)
                    .animation(.easeInOut(duration: 0.2), value: shouldShowChrome)
                }
            }

            // Saved Media / Clipboard Toast
            if savedToastURL != nil || toastMessage != nil {
                VStack {
                    HStack {
                        Spacer()
                        if let savedURL = savedToastURL {
                            Button {
                                NSWorkspace.shared.activateFileViewerSelecting([savedURL])
                                savedToastURL = nil
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(.green)
                                    Text("Saved \(savedURL.lastPathComponent)")
                                        .font(.caption.weight(.medium))
                                    Text("Show")
                                        .font(.caption.bold())
                                        .foregroundStyle(Color.accentColor)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .modifier(LiquidGlassHUDModifier())
                            }
                            .buttonStyle(.plain)
                            .help("Reveal saved capture in Finder")
                        } else if let message = toastMessage {
                            HStack(spacing: 8) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                                Text(message)
                                    .font(.caption.weight(.medium))
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .modifier(LiquidGlassHUDModifier())
                        }
                    }
                    Spacer()
                }
                .padding(.top, 12)
                .padding(.trailing, 14)
                .ignoresSafeArea()
                .environment(\.colorScheme, engine.selectedVideoDeviceID != nil ? .dark : colorScheme)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .background(
            WindowChromeAccessor(
                alwaysOnTop: settings.alwaysOnTop,
                showTrafficLights: shouldShowChrome,
                isCapturing: engine.selectedVideoDeviceID != nil,
                onWindowClose: {
                    engine.selectVideoDevice(id: nil)
                }
            )
        )
        .onKeyPress(.escape) {
            guard engine.selectedVideoDeviceID != nil,
                  !isPopoverOpen,
                  !isMenuOpen,
                  let window = NSApp.keyWindow,
                  window.styleMask.contains(.fullScreen) else {
                return .ignored
            }
            window.toggleFullScreen(nil)
            return .handled
        }
        .onChange(of: shouldShowChrome) { _, show in
            hideCursorTask?.cancel()
            if show || engine.selectedVideoDeviceID == nil {
                NSCursor.setHiddenUntilMouseMoves(false)
            } else if engine.isRunning {
                // Hide cursor just as the 0.2s chrome fade-out finishes
                hideCursorTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(210))
                    guard !Task.isCancelled,
                          !shouldShowChrome,
                          engine.isRunning,
                          engine.selectedVideoDeviceID != nil else { return }
                    NSCursor.setHiddenUntilMouseMoves(true)
                }
            }
        }
        .onChange(of: engine.lastSavedMediaURL) { _, newURL in
            guard let newURL else { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                toastMessage = nil
                savedToastURL = newURL
            }
            toastTask?.cancel()
            toastTask = Task {
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: 0.2)) {
                    savedToastURL = nil
                }
            }
        }
        .onChange(of: engine.clipboardCopyCount) { _, _ in
            withAnimation(.easeInOut(duration: 0.2)) {
                savedToastURL = nil
                toastMessage = "Copied Frame to Clipboard"
            }
            toastTask?.cancel()
            toastTask = Task {
                try? await Task.sleep(for: .seconds(2.2))
                guard !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: 0.2)) {
                    toastMessage = nil
                }
            }
        }
        .onChange(of: isPopoverOpen) { _, open in
            if open {
                hideControlsTask?.cancel()
            } else {
                scheduleHideControls()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in
            isMenuOpen = true
            controlsVisible = true
            hideControlsTask?.cancel()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in
            isMenuOpen = false
            scheduleHideControls()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            settings.saveNow(currentPreferences)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard engine.permissionState != .authorized || engine.audioPermissionState != .authorized else {
                return
            }
            Task { @MainActor in
                await engine.refreshPermissions(requestIfNotDetermined: false)
            }
        }
        .onContinuousHover { phase in
            switch phase {
            case .active:
                revealControlsTemporarily()
            case .ended:
                scheduleHideControls()
            }
        }
        .onChange(of: engine.selectedVideoDeviceID) { _, newID in
            if newID == nil {
                isPopoverOpen = false
                hideControlsTask?.cancel()
                hideCursorTask?.cancel()
                controlsVisible = true
                NSCursor.setHiddenUntilMouseMoves(false)
            } else {
                revealControlsTemporarily()
            }
        }
        .onChange(of: engine.videoDevices) { _, devices in
            reconcileLauncherSelection(with: devices)
        }
        .onChange(of: settings.display.colorSpaceMode) { _, newMode in
            engine.recordingConfig.colorSpaceMode = newMode
        }
        .onChange(of: currentPreferences) { _, updated in
            settings.scheduleSave(updated)
        }
        .onChange(of: settings.showHUD) { _, _ in
            engine.collectAudioDiagnostics = settings.showHUD && settings.showDebugHUD
        }
        .onChange(of: settings.showDebugHUD) { _, _ in
            engine.collectAudioDiagnostics = settings.showHUD && settings.showDebugHUD
        }
        .task {
            let engineRef = engine
            profileStore.onPersistenceError = { [weak engineRef] message in
                engineRef?.postNotice(message, source: .system, severity: .warning)
            }
            engine.collectAudioDiagnostics = settings.showHUD && settings.showDebugHUD
            engine.recordingConfig.colorSpaceMode = settings.display.colorSpaceMode
            reloadCustomEffectAssets()
            await engine.start()
            reconcileLauncherSelection(with: engine.videoDevices)
        }
        .onDisappear {
            hideControlsTask?.cancel()
            hideCursorTask?.cancel()
            NSCursor.setHiddenUntilMouseMoves(false)
            settings.saveNow(currentPreferences)
        }
    }

    private var currentPreferences: AppPreferences {
        settings.preferences(with: engine)
    }

    /// Loads the saved custom LUT and shader off the main thread (reading a large `.cube` and compiling
    /// a `.metal` file can take long enough to freeze the UI), resolving security-scoped bookmarks when
    /// available so moved files or App Sandbox continue working cleanly.
    private func reloadCustomEffectAssets() {
        let renderer = engine.renderer
        let lutPath = settings.display.effects.customCubeLUTPath
        let lutBookmark = settings.display.effects.customCubeLUTBookmark
        let shaderPath = settings.display.effects.customMetalShaderPath
        let shaderBookmark = settings.display.effects.customMetalShaderBookmark
        if lutPath == nil && lutBookmark == nil { renderer?.clearCubeLUT() }
        if shaderPath == nil && shaderBookmark == nil { renderer?.clearCustomMetalShader() }
        guard lutPath != nil || lutBookmark != nil || shaderPath != nil || shaderBookmark != nil else { return }

        struct LoadOutcome: Sendable {
            var lutError: String?
            var lutResolvedPath: String?
            var lutRefreshedBookmark: Data?
            var shaderError: String?
            var shaderResolvedPath: String?
            var shaderRefreshedBookmark: Data?
        }

        Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) { () -> LoadOutcome in
                var out = LoadOutcome()
                if lutPath != nil || lutBookmark != nil {
                    do {
                        if let resolved = try SecurityBookmark.withAccessedURL(
                            bookmark: lutBookmark,
                            fallbackPath: lutPath,
                            body: { url in try renderer?.loadCubeLUT(url: url) }
                        ) {
                            out.lutResolvedPath = resolved.resolvedPath
                            out.lutRefreshedBookmark = resolved.refreshedBookmark
                        }
                    } catch {
                        out.lutError = error.localizedDescription
                    }
                }
                if shaderPath != nil || shaderBookmark != nil {
                    do {
                        if let resolved = try SecurityBookmark.withAccessedURL(
                            bookmark: shaderBookmark,
                            fallbackPath: shaderPath,
                            body: { url in try renderer?.loadCustomMetalShader(url: url) }
                        ) {
                            out.shaderResolvedPath = resolved.resolvedPath
                            out.shaderRefreshedBookmark = resolved.refreshedBookmark
                        }
                    } catch {
                        out.shaderError = error.localizedDescription
                    }
                }
                return out
            }.value

            // The user may have picked other files while this was loading; reload whatever is current.
            guard settings.display.effects.customCubeLUTPath == lutPath,
                  settings.display.effects.customMetalShaderPath == shaderPath else {
                reloadCustomEffectAssets()
                return
            }

            var problems: [String] = []
            if let lutError = result.lutError {
                let displayName = ((lutPath ?? "custom.cube") as NSString).lastPathComponent
                settings.display.effects.customCubeEnabled = false
                settings.display.effects.customCubeLUTPath = nil
                settings.display.effects.customCubeLUTBookmark = nil
                problems.append("LUT \"\(displayName)\" (\(lutError))")
            } else {
                if let movedPath = result.lutResolvedPath, movedPath != settings.display.effects.customCubeLUTPath {
                    settings.display.effects.customCubeLUTPath = movedPath
                }
                if let refreshed = result.lutRefreshedBookmark {
                    settings.display.effects.customCubeLUTBookmark = refreshed
                }
            }
            if let shaderError = result.shaderError {
                let displayName = ((shaderPath ?? "custom.metal") as NSString).lastPathComponent
                settings.display.effects.customMetalEnabled = false
                settings.display.effects.customMetalShaderPath = nil
                settings.display.effects.customMetalShaderBookmark = nil
                problems.append("shader \"\(displayName)\" (\(shaderError))")
            } else {
                if let movedPath = result.shaderResolvedPath, movedPath != settings.display.effects.customMetalShaderPath {
                    settings.display.effects.customMetalShaderPath = movedPath
                }
                if let refreshed = result.shaderRefreshedBookmark {
                    settings.display.effects.customMetalShaderBookmark = refreshed
                }
            }
            // Loading switches an asset on inside the renderer; re-apply the effect toggles the user has.
            renderer?.setEffectSettings(settings.display.effects)
            if !problems.isEmpty {
                engine.reportError("Couldn't load custom \(problems.joined(separator: " or ")). It has been turned off.", source: .effects)
            }
        }
    }

    private var shouldShowChrome: Bool {
        controlsVisible || isPopoverOpen || isMenuOpen || !engine.isRunning
    }

    private var selectedVideoDevice: VideoDeviceOption? {
        engine.videoDevices.first(where: { $0.id == engine.selectedVideoDeviceID })
    }

    private var selectedUSBLink: USBLinkInfo? {
        selectedVideoDevice?.usbLink
    }

    private var selectedFormat: VideoFormatOption? {
        selectedVideoDevice?.formats.first(where: { $0.id == engine.selectedFormatID })
    }

    private var splashBackground: some View {
        let base = colorScheme == .dark
            ? Color(red: 0.055, green: 0.06, blue: 0.08)
            : Color(red: 0.92, green: 0.94, blue: 0.97)
        return ZStack {
            base
            RadialGradient(
                colors: [
                    Color.accentColor.opacity(colorScheme == .dark ? 0.16 : 0.14),
                    Color.clear
                ],
                center: .topLeading,
                startRadius: 20,
                endRadius: 680
            )
            RadialGradient(
                colors: [
                    Color.indigo.opacity(colorScheme == .dark ? 0.14 : 0.10),
                    Color.clear
                ],
                center: .bottomTrailing,
                startRadius: 30,
                endRadius: 620
            )
        }
    }

    private func reconcileLauncherSelection(with devices: [VideoDeviceOption]) {
        guard !devices.isEmpty else {
            selectedLauncherDeviceID = nil
            pendingFormatID = nil
            return
        }
        if let existingID = selectedLauncherDeviceID,
           let matched = devices.first(where: { $0.id == existingID }) {
            if let fmtID = pendingFormatID, !matched.formats.contains(where: { $0.id == fmtID }) {
                pendingFormatID = nil
            }
            return
        }
        selectedLauncherDeviceID = devices.first?.id
        pendingFormatID = nil
        pendingFormatGoal = .all
    }

    // MARK: - Profile Persistence Actions

    private func saveCurrentProfile(named name: String) {
        guard let deviceID = engine.selectedVideoDeviceID,
              let device = engine.videoDevices.first(where: { $0.id == deviceID }) else {
            return
        }
        let format = device.formats.first(where: { $0.id == engine.selectedFormatID })
            ?? CaptureEngine.pickLowestLatencyFormat(
                from: device.formats,
                usbLink: device.usbLink,
                respectLinkBudget: engine.autoBandwidthAdaptation
            )
        let profile = SavedCaptureProfile(
            name: name,
            deviceID: device.id,
            deviceName: device.localizedName,
            formatID: format?.id,
            formatSummary: format?.displayName ?? "Default",
            audioDeviceID: engine.selectedAudioDeviceID,
            audioOutputDeviceID: engine.selectedOutputDeviceID,
            volume: engine.volume,
            isMuted: engine.isMuted,
            audioDelayMs: engine.audioDelayMs,
            display: settings.display
        )
        profileStore.save(profile)
    }

    private func applyProfile(_ profile: SavedCaptureProfile) {
        settings.display = profile.display
        engine.volume = profile.volume
        engine.isMuted = profile.isMuted
        engine.audioDelayMs = profile.audioDelayMs
        engine.selectOutputDevice(id: profile.audioOutputDeviceID)
        reloadCustomEffectAssets()
        let matchedDevice = CaptureProfileStore.matchingDevice(for: profile, in: engine.videoDevices)
        let targetDeviceID = matchedDevice?.id ?? profile.deviceID
        let targetFormatID = matchedDevice.flatMap {
            CaptureProfileStore.matchingFormatID(for: profile, on: $0)
        } ?? profile.formatID

        engine.selectVideoDevice(
            id: targetDeviceID,
            formatID: targetFormatID,
            overrideAudio: true,
            audioDeviceID: profile.audioDeviceID
        )
    }

    private var permissionCheckingView: some View {
        VStack(spacing: 12) {
            ProgressView()
                .controlSize(.regular)
            Text("Checking Permissions…")
                .font(.headline)
                .foregroundStyle(.primary)
            Text("Approve Camera and Microphone access when prompted so Prism can detect your capture card.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 24)
        .modifier(LiquidGlassCardModifier(cornerRadius: 20))
    }

    private var permissionDeniedView: some View {
        AdaptiveGlassContainer(spacing: 4) {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Prism Capture")
                        .font(.subheadline)
                        .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                    Text("Permissions required")
                        .font(.title.bold())
                        .foregroundStyle(.primary)
                }
                .padding(.horizontal, 4)

                VStack(alignment: .leading, spacing: 12) {
                    Text("macOS treats USB-C capture cards as Camera (video) and Microphone (audio) devices. Enable access in System Settings, then relaunch Prism Capture.")
                        .font(.callout)
                        .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)

                    VStack(spacing: 6) {
                        permissionStatusRow(
                            icon: "video.fill",
                            title: "Camera",
                            subtitle: "Required for capture card video",
                            state: engine.permissionState,
                            settingsURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera"
                        )
                        permissionStatusRow(
                            icon: "mic.fill",
                            title: "Microphone",
                            subtitle: "Required for capture card audio",
                            state: engine.audioPermissionState,
                            settingsURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
                        )
                    }
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
                .modifier(LiquidGlassCardModifier(cornerRadius: 18))

                // Bottom Action Bar (matches HomeLauncherView pill bar)
                HStack(spacing: 12) {
                    Text("Restart required after granting access.")
                        .font(.caption)
                        .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                        .padding(.leading, 8)

                    Spacer()

                    Button {
                        Self.relaunchApp()
                    } label: {
                        Text("Relaunch Prism")
                            .font(.callout.weight(.semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 4)
                    }
                    .adaptiveGlassButton(prominent: true)
                    .buttonBorderShape(.capsule)
                    .keyboardShortcut(.defaultAction)
                    .help("Relaunch Prism Capture so macOS applies newly granted permissions")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .modifier(LiquidGlassCardModifier(cornerRadius: 99))
            }
        }
        .frame(maxWidth: 520)
        .padding(.horizontal, 28)
        .padding(.vertical, 24)
    }

    private func permissionStatusRow(
        icon: String,
        title: String,
        subtitle: String,
        state: CaptureEngine.PermissionState,
        settingsURL: String
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.body)
                .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
            }

            Spacer(minLength: 8)

            switch state {
            case .authorized:
                Label("Allowed", systemImage: "checkmark.circle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.green)
            case .denied:
                HStack(spacing: 8) {
                    Label("Denied", systemImage: "xmark.circle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                    Button {
                        if let url = URL(string: settingsURL) {
                            NSWorkspace.shared.open(url)
                        }
                    } label: {
                        Text("Settings")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary)
                    }
                    .buttonStyle(ContrastedCapsulePillStyle(horizontalPadding: 10, verticalPadding: 4))
                }
            case .unknown:
                Label("Pending", systemImage: "questionmark.circle")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            DesignSurfaceTokens.recessedFill(for: colorScheme),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
    }

    @MainActor
    static func relaunchApp() {
        let bundleURL = Bundle.main.bundleURL
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: bundleURL, configuration: config) { _, _ in
            Task { @MainActor in
                NSApp.terminate(nil)
            }
        }
    }

    private func revealControlsTemporarily() {
        controlsVisible = true
        scheduleHideControls()
    }

    private func scheduleHideControls() {
        hideControlsTask?.cancel()
        hideControlsTask = Task {
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            if engine.isRunning && !isPopoverOpen && !isMenuOpen {
                controlsVisible = false
            }
        }
    }
}

// MARK: - Isolated Telemetry HUD (Prevents 10 Hz Re-Renders of ContentView)

private struct LatencyHUDView: View {
    let engine: CaptureEngine
    let selectedFormat: VideoFormatOption?
    let selectedUSBLink: USBLinkInfo?
    let colorSpaceMode: ColorSpaceMode
    let scalingFilter: ScalingFilter
    let vsyncEnabled: Bool
    let showDebugInfo: Bool

    var body: some View {
        let s = engine.stats
        let fpsText = s.targetFPS > 0
            ? String(format: "%.1f / %.0f FPS", s.fps, s.targetFPS)
            : String(format: "%.1f FPS", s.fps)
        let isThrottled = s.targetFPS > 0 && s.fps > 0 && s.fps < (s.targetFPS * 0.85)
        let captureElevated = s.deliveryLatencyMs > 22.0
        let gpuElevated = s.renderTimeMs > 12.0

        VStack(alignment: .leading, spacing: 5) {
            // Row 1: Stream rate, format, bandwidth, USB link, color mode
            HStack(spacing: 8) {
                Text(fpsText)
                    .font(.system(.caption, design: .monospaced).bold())
                    .foregroundStyle(isThrottled ? .yellow : .green)
                separatorDot
                Text("\(s.activeResolution) \(s.activePixelFormat)")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.primary)
                if let fmt = selectedFormat {
                    separatorDot
                    Text("~\(fmt.bandwidthLabel)")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.88))
                }
                if let link = selectedUSBLink {
                    separatorDot
                    Text(link.label)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(link.isBottleneckedFor1080p60 ? Color.orange : Color.accentColor)
                }
                if colorSpaceMode.isHDR || (colorSpaceMode == .auto && engine.isHDRSignalDetected) {
                    hudBadge("HDR", tint: .yellow)
                } else if colorSpaceMode != .auto {
                    Text(colorSpaceMode.label)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(Color.accentColor)
                }
            }

            // Row 2: Clear performance metrics + active feature badges
            HStack(spacing: 10) {
                metricLabel(
                    title: "GPU",
                    value: String(format: "%.2f ms", s.renderTimeMs),
                    valueColor: gpuElevated ? .orange : .white.opacity(0.92)
                )
                .help("Metal GPU render time from submission to completion")

                metricLabel(
                    title: "Capture",
                    value: String(format: "%.1f ms", s.deliveryLatencyMs),
                    valueColor: captureElevated ? .orange : .white.opacity(0.92)
                )
                .help("Smoothed USB/AVFoundation capture ingest latency (frame arrival minus PTS)")

                metricLabel(
                    title: "Drops",
                    value: "\(s.droppedFrames)",
                    valueColor: s.droppedFrames > 0 ? .orange : .white.opacity(0.88)
                )
                .help("Frames dropped by AVFoundation before reaching Prism")

                if engine.isRecording {
                    metricLabel(
                        title: "Rec Drops",
                        value: "\(engine.recordingDroppedFrames)",
                        valueColor: engine.recordingDroppedFrames > 0 ? .orange : .white.opacity(0.88)
                    )
                    .help("Frames left out of the recording because the encoder or disk fell behind")
                }

                if vsyncEnabled {
                    hudPill(icon: "display.2", label: "VSync", tint: Color.accentColor)
                }
                if scalingFilter == .metalFX {
                    hudPill(icon: "sparkles", label: "MetalFX", tint: .cyan)
                }
                if engine.isReplayBufferActive {
                    hudPill(icon: "arrow.counterclockwise.circle.fill", label: "Replay \(engine.replayBufferSeconds)s", tint: .mint)
                }
                if engine.autoBandwidthAdaptation {
                    hudPill(
                        icon: "bolt.badge.clock.fill",
                        label: "Auto Comp",
                        tint: engine.bottleneckStatusMessage != nil ? .orange : Color.accentColor
                    )
                }
            }
            .font(.system(.caption2, design: .monospaced))

            // Optional Debug Telemetry Section (enabled in Settings -> General or View menu)
            if showDebugInfo {
                Rectangle()
                    .fill(.white.opacity(0.14))
                    .frame(height: 1)
                    .padding(.vertical, 1)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 10) {
                        metricLabel(
                            title: "Frame Δ",
                            value: String(format: "%.1f ms (max %.1f)", s.frameIntervalMs, s.maxIntervalMs),
                            valueColor: s.maxIntervalMs > 24.0 ? .orange : .white.opacity(0.86)
                        )
                        metricLabel(
                            title: "Capture Now",
                            value: String(format: "%.1f ms (3s peak %.1f)", s.instantDeliveryLatencyMs, s.peakDeliveryLatencyMs),
                            valueColor: s.peakDeliveryLatencyMs > 22.0 ? .orange : .white.opacity(0.86)
                        )
                        metricLabel(
                            title: "GPU 3s Peak",
                            value: String(format: "%.2f ms", s.peakRenderTimeMs),
                            valueColor: s.peakRenderTimeMs > 12.0 ? .orange : .white.opacity(0.86)
                        )
                    }

                    HStack(spacing: 10) {
                        metricLabel(title: "Path", value: s.renderPathLabel, valueColor: .cyan)
                        metricLabel(
                            title: "Mailbox Skips",
                            value: "\(s.mailboxSupersededFrames)",
                            valueColor: s.mailboxSupersededFrames > 0 ? .yellow : .white.opacity(0.82)
                        )
                        metricLabel(
                            title: "VSync Skips",
                            value: "\(s.vsyncSkippedFrames)",
                            valueColor: s.vsyncSkippedFrames > 0 ? .yellow : .white.opacity(0.82)
                        )
                        metricLabel(
                            title: "Frames",
                            value: "\(s.totalFrames)",
                            valueColor: .white.opacity(0.75)
                        )
                    }

                    let audioDiag = engine.audioDiagnostics
                    HStack(spacing: 10) {
                        metricLabel(
                            title: "Audio Miss",
                            value: "\(audioDiag.trylockMisses)",
                            valueColor: audioDiag.trylockMisses > 0 ? .orange : .white.opacity(0.82)
                        )
                        metricLabel(
                            title: "Underrun",
                            value: "\(audioDiag.underruns)",
                            valueColor: audioDiag.underruns > 0 ? .orange : .white.opacity(0.82)
                        )
                        metricLabel(
                            title: "Drift Drop",
                            value: "\(audioDiag.driftDrops)",
                            valueColor: .white.opacity(0.82)
                        )
                        metricLabel(
                            title: "Rewind",
                            value: "\(audioDiag.rewindCount)",
                            valueColor: .white.opacity(0.82)
                        )
                    }
                }
                .font(.system(.caption2, design: .monospaced))
            }

            if let notice = engine.bottleneckStatusMessage {
                Text(notice)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .fixedSize(horizontal: true, vertical: false)
        .modifier(LiquidGlassHUDModifier())
        .environment(\.colorScheme, .dark)
    }

    private var separatorDot: some View {
        Text("•")
            .foregroundStyle(.white.opacity(0.5))
    }

    private func metricLabel(title: String, value: String, valueColor: Color) -> some View {
        HStack(spacing: 4) {
            Text(title)
                .foregroundStyle(.white.opacity(0.58))
            Text(value)
                .foregroundStyle(valueColor)
        }
    }

    private func hudBadge(_ label: String, tint: Color) -> some View {
        Text(label)
            .font(.system(.caption2, design: .monospaced).bold())
            .foregroundStyle(tint)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(tint.opacity(0.18), in: Capsule())
    }

    private func hudPill(icon: String, label: String, tint: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
            Text(label)
                .lineLimit(1)
        }
        .fixedSize(horizontal: true, vertical: false)
        .font(.system(.caption2, design: .monospaced).bold())
        .foregroundStyle(tint)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(tint.opacity(0.18), in: Capsule())
    }
}

// MARK: - Window Chrome Helper

private struct WindowChromeAccessor: NSViewRepresentable {
    let alwaysOnTop: Bool
    let showTrafficLights: Bool
    let isCapturing: Bool
    let onWindowClose: @MainActor @Sendable () -> Void

    final class Coordinator {
        var lastAlwaysOnTop: Bool?
        var lastShowTrafficLights: Bool?
        var lastIsCapturing: Bool?
        var closeObserver: NSObjectProtocol?
        var observedWindowID: ObjectIdentifier?

        deinit {
            if let closeObserver {
                NotificationCenter.default.removeObserver(closeObserver)
            }
        }

        @MainActor
        func observeClose(of window: NSWindow, handler: @escaping @MainActor @Sendable () -> Void) {
            let id = ObjectIdentifier(window)
            guard observedWindowID != id else { return }
            if let closeObserver {
                NotificationCenter.default.removeObserver(closeObserver)
            }
            observedWindowID = id
            closeObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: window,
                queue: .main
            ) { _ in
                Task { @MainActor in
                    handler()
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let coord = context.coordinator
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            coord.observeClose(of: window, handler: onWindowClose)
            window.level = alwaysOnTop ? .floating : .normal
            window.backgroundColor = isCapturing ? .black : .windowBackgroundColor
            window.isMovableByWindowBackground = true
            coord.lastAlwaysOnTop = alwaysOnTop
            coord.lastShowTrafficLights = showTrafficLights
            coord.lastIsCapturing = isCapturing
            updateTrafficLights(for: window, visible: showTrafficLights, animated: false)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        let coord = context.coordinator
        let levelChanged = coord.lastAlwaysOnTop != alwaysOnTop
        let lightsChanged = coord.lastShowTrafficLights != showTrafficLights
        let captureChanged = coord.lastIsCapturing != isCapturing
        guard coord.observedWindowID == nil || levelChanged || lightsChanged || captureChanged else { return }

        DispatchQueue.main.async {
            guard let window = nsView.window else { return }
            coord.observeClose(of: window, handler: onWindowClose)
            if levelChanged {
                window.level = alwaysOnTop ? .floating : .normal
                coord.lastAlwaysOnTop = alwaysOnTop
            }
            if captureChanged {
                window.backgroundColor = isCapturing ? .black : .windowBackgroundColor
                coord.lastIsCapturing = isCapturing
            }
            if lightsChanged {
                coord.lastShowTrafficLights = showTrafficLights
                updateTrafficLights(for: window, visible: showTrafficLights, animated: true)
            }
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        if let closeObserver = coordinator.closeObserver {
            NotificationCenter.default.removeObserver(closeObserver)
            coordinator.closeObserver = nil
        }
    }

    private func updateTrafficLights(for window: NSWindow, visible: Bool, animated: Bool) {
        let buttons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        let targetAlpha: CGFloat = visible ? 1.0 : 0.0

        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.2
                for type in buttons {
                    if let btn = window.standardWindowButton(type) {
                        btn.isHidden = false
                        btn.animator().alphaValue = targetAlpha
                    }
                }
            }
        } else {
            for type in buttons {
                if let btn = window.standardWindowButton(type) {
                    btn.isHidden = false
                    btn.alphaValue = targetAlpha
                }
            }
        }
    }
}

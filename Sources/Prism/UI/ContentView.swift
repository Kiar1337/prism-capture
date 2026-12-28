import AppKit
import SwiftUI

struct ContentView: View {
    @Environment(\.colorScheme) var colorScheme
    @Environment(\.prismAccent) private var prismAccent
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
    @State private var hudSize = CGSize.zero
    @State private var contentWidth: CGFloat = 0
    @State private var badgeWidth: CGFloat = 0
    /// True for a moment after muting; the control bar shows it the rest of the time.
    @State private var wasJustMuted = false
    @State private var mutedBadgeTask: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var selectedLauncherDeviceID: String?
    @State private var pendingFormatID: String?
    @State private var pendingFormatGoal: FormatFilterGoal = .all
    @State private var profileSearchText = ""
    @State private var showConnectedPresetsOnly = false
    @State private var isLaunchingFromHome = false
    @State private var launcherPreview = LauncherPreviewController()
    @State var profileStore = CaptureProfileStore()

    var body: some View {
        #if PRISM_DEMO
        let demo = DemoModeConfig.active
        let effectiveProfiles = demo != nil ? DemoModeConfig.mockProfiles() : profileStore.profiles
        let filteredProfiles = demo != nil
            ? effectiveProfiles
            : profileStore.filteredProfiles(
                connectedDevices: engine.videoDevices,
                searchText: profileSearchText,
                connectedOnly: showConnectedPresetsOnly
            )
        #else
        let effectiveProfiles = profileStore.profiles
        let filteredProfiles = profileStore.filteredProfiles(
            connectedDevices: engine.videoDevices,
            searchText: profileSearchText,
            connectedOnly: showConnectedPresetsOnly
        )
        #endif
        let visibleVideoDevices = settings.visibleVideoDevices(from: engine.videoDevices)

        mainLayers(
            visibleVideoDevices: visibleVideoDevices,
            effectiveProfiles: effectiveProfiles,
            filteredProfiles: filteredProfiles
        )
        .modifier(windowAndChromeModifier)
        .onChange(of: engine.lastSavedMediaURL) { _, newURL in
            guard let newURL else { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                toastMessage = nil
                savedToastURL = newURL
            }
        }
        .onChange(of: engine.clipboardCopyCount) { _, _ in
            withAnimation(.easeInOut(duration: 0.2)) {
                savedToastURL = nil
                toastMessage = "Copied Frame to Clipboard"
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            launcherPreview.stop()
            #if PRISM_DEMO
            if DemoModeConfig.active == nil {
                settings.saveNow(currentPreferences)
            }
            #else
            settings.saveNow(currentPreferences)
            #endif
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard engine.permissionState != .authorized || engine.audioPermissionState != .authorized else {
                return
            }
            Task { @MainActor in
                await engine.refreshPermissions(requestIfNotDetermined: false)
            }
        }
        .onChange(of: engine.selectedVideoDeviceID) { _, newID in
            settings.showsOriginal = false
            if newID == nil {
                isPopoverOpen = false
                hideControlsTask?.cancel()
                hideCursorTask?.cancel()
                mutedBadgeTask?.cancel()
                wasJustMuted = false
                controlsVisible = true
                NSCursor.setHiddenUntilMouseMoves(false)
            } else {
                revealControlsTemporarily()
            }
        }
        .onChange(of: engine.videoDevices) { _, devices in
            settings.refreshHiddenSourceNames(from: devices)
            reconcileLauncherSelection(with: settings.visibleVideoDevices(from: devices))
        }
        .onChange(of: settings.hiddenVideoSources) { _, _ in
            reconcileLauncherSelection(with: settings.visibleVideoDevices(from: engine.videoDevices))
        }
        .onChange(of: settings.showsOriginal) { _, isOn in
            engine.renderer?.setShowsOriginal(isOn)
        }
        .onChange(of: settings.display.effects) { old, new in
            // Changing an effect without seeing it would be confusing.
            if settings.showsOriginal, new.changesPicture(from: old) { settings.showsOriginal = false }
        }
        .onChange(of: engine.isMuted) { _, isMuted in
            mutedBadgeTask?.cancel()
            wasJustMuted = isMuted
            guard isMuted else { return }
            mutedBadgeTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: 0.2)) { wasJustMuted = false }
            }
        }
        .onChange(of: settings.display.colorSpaceMode) { _, newMode in
            engine.recordingConfig.colorSpaceMode = newMode
        }
        .onChange(of: settings.display.aspectRatioOverride) { _, _ in
            engine.notifyDisplayGeometryChanged()
        }
        .onChange(of: settings.display.effects.transformFlags) { _, _ in
            engine.notifyDisplayGeometryChanged()
        }
        .sheet(isPresented: Bindable(settings).showDiagnosticsSheet) {
            DiagnosticsSheetView(engine: engine, settings: settings)
        }
        .onChange(of: currentPreferences) { _, updated in
            #if PRISM_DEMO
            if DemoModeConfig.active == nil {
                settings.scheduleSave(updated)
            }
            #else
            settings.scheduleSave(updated)
            #endif
        }
        .onChange(of: settings.showHUD) { _, _ in
            engine.collectAudioDiagnostics = settings.showHUD
        }
        .task {
            await performStartup()
        }
        .onDisappear {
            launcherPreview.stop()
            hideControlsTask?.cancel()
            hideCursorTask?.cancel()
            mutedBadgeTask?.cancel()
            NSCursor.setHiddenUntilMouseMoves(false)
            #if PRISM_DEMO
            if DemoModeConfig.active == nil {
                settings.saveNow(currentPreferences)
            }
            #else
            settings.saveNow(currentPreferences)
            #endif
        }
    }

    private func mainLayers(
        visibleVideoDevices: [VideoDeviceOption],
        effectiveProfiles: [SavedCaptureProfile],
        filteredProfiles: [SavedCaptureProfile]
    ) -> some View {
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
                    devices: visibleVideoDevices,
                    allConnectedDevices: engine.videoDevices,
                    totalConnectedDeviceCount: engine.videoDevices.count,
                    permissionState: engine.permissionState,
                    audioPermissionState: engine.audioPermissionState,
                    autoBandwidthAdaptation: engine.autoBandwidthAdaptation,
                    profiles: effectiveProfiles,
                    filteredProfiles: filteredProfiles,
                    previewController: launcherPreview,
                    selectedLauncherDeviceID: $selectedLauncherDeviceID,
                    pendingFormatID: $pendingFormatID,
                    pendingFormatGoal: $pendingFormatGoal,
                    profileSearchText: $profileSearchText,
                    showConnectedPresetsOnly: $showConnectedPresetsOnly,
                    onRefreshDevices: {
                        engine.refreshDevices(autoSelectIfNeeded: false)
                    },
                    onPreviewStarted: {
                        engine.cancelPendingDeviceReconnect(updateNotice: true)
                    },
                    onLaunchCapture: { deviceID, formatID in
                        guard !isLaunchingFromHome else { return }
                        isLaunchingFromHome = true
                        launcherPreview.stop {
                            isLaunchingFromHome = false
                            #if PRISM_DEMO
                            if DemoModeConfig.active != nil {
                                engine.startDemoMode(scene: .liveOverview)
                                return
                            }
                            #endif
                            engine.selectVideoDevice(id: deviceID, formatID: formatID)
                        }
                    },
                    onApplyProfile: { profile in
                        guard !isLaunchingFromHome else { return }
                        isLaunchingFromHome = true
                        launcherPreview.stop {
                            isLaunchingFromHome = false
                            applyProfile(profile)
                        }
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
                if !engine.isRunning, let message = engine.captureFailureMessage {
                    CaptureFailureView(message: message)
                }
                #if PRISM_DEMO
                if DemoModeConfig.active != nil && engine.demoVideoFadeOpacity < 1.0 {
                    Color.black
                        .opacity(1.0 - engine.demoVideoFadeOpacity)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }
                #endif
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
                            showDebugInfo: settings.showDebugHUD,
                            onOpenDiagnostics: { settings.showDiagnosticsSheet = true }
                        )
                        .onGeometryChange(for: CGSize.self) { $0.size } action: { hudSize = $0 }
                        Spacer()
                    }
                    Spacer()
                }
                .padding(.top, shouldShowChrome ? 32 : 12)
                .padding(.leading, 14)
                .ignoresSafeArea()
                .animation(.easeInOut(duration: 0.2), value: shouldShowChrome)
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
                                .accessibilityHidden(true)
                            Text("Frame Frozen • Press ⌘P to Resume")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.primary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .modifier(LiquidGlassHUDModifier())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Resume live video capture")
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
                        visibleDevices: visibleVideoDevices,
                        display: $settings.display,
                        showHUD: $settings.showHUD,
                        alwaysOnTop: $settings.alwaysOnTop,
                        showsOriginal: $settings.showsOriginal,
                        isPopoverOpen: $isPopoverOpen,
                        onSaveProfile: { name in
                            saveCurrentProfile(named: name)
                        }
                    )
                    .padding(.horizontal, 14)
                    .padding(.bottom, 22)
                    .opacity(shouldShowChrome ? 1 : 0)
                    .allowsHitTesting(shouldShowChrome)
                    .accessibilityHidden(!shouldShowChrome)
                    .animation(.easeInOut(duration: 0.2), value: shouldShowChrome)
                }
            }

            ZStack {
                if isStatusBadgeVisible {
                    StatusBadge(
                        engine: engine,
                        isRecording: engine.isRecording,
                        isMuted: showsMutedInBadge,
                        showsOriginal: settings.showsOriginal
                    )
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { badgeWidth = $0 }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .padding(.top, statusBadgeTop)
                    .padding(.trailing, 14)
                    .ignoresSafeArea()
                    .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: isStatusBadgeVisible)

            notifications
        }
    }

    private var windowAndChromeModifier: WindowAndChromeModifier {
        WindowAndChromeModifier(
            alwaysOnTop: settings.alwaysOnTop,
            shouldShowChrome: shouldShowChrome,
            isCapturing: engine.selectedVideoDeviceID != nil,
            startInFullScreen: settings.startInFullScreen,
            isReconnect: engine.didResumeAfterReconnect,
            isPopoverOpen: isPopoverOpen,
            isMenuOpen: isMenuOpen,
            onWindowClose: {
                launcherPreview.stop()
                engine.selectVideoDevice(id: nil)
            },
            onCursorVisibilityChange: { show in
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
            },
            onPopoverOpenChange: { open in
                if open {
                    hideControlsTask?.cancel()
                } else {
                    scheduleHideControls()
                }
            },
            onMenuTrackingChange: { tracking in
                isMenuOpen = tracking
                if tracking {
                    controlsVisible = true
                    hideControlsTask?.cancel()
                } else {
                    scheduleHideControls()
                }
            },
            onRevealControls: revealControlsTemporarily,
            onScheduleHideControls: scheduleHideControls
        )
    }

    private func performStartup() async {
        #if PRISM_DEMO
        if let demo = DemoModeConfig.active {
            controlsVisible = true
            engine.startDemoMode(scene: demo.scene)
            reconcileLauncherSelection(with: engine.videoDevices)
            return
        }
        #endif
        let engineRef = engine
        profileStore.onPersistenceError = { [weak engineRef] message in
            engineRef?.postNotice(message, source: .system, severity: .warning)
        }
        engine.collectAudioDiagnostics = settings.showHUD
        engine.recordingConfig.colorSpaceMode = settings.display.colorSpaceMode
        reloadCustomEffectAssets()
        await engine.start()
        settings.refreshHiddenSourceNames(from: engine.videoDevices)
        reconcileLauncherSelection(with: settings.visibleVideoDevices(from: engine.videoDevices))
    }

    // MARK: - Notifications

    /// Everything Prism tells the user appears in this one corner, in the same style as the HUD.
    private var notifications: some View {
        VStack(alignment: .trailing, spacing: 8) {
            if let notice = engine.activeNotice, engine.permissionState != .denied {
                NoticeCard(
                    icon: notice.severity.icon,
                    tint: notice.severity.tint(accent: prismAccent),
                    message: notice.message,
                    action: notice.revealURL.map { url in
                        NoticeCard.Action(title: "Show", help: "Reveal saved file in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                            engine.dismissNotice(id: notice.id)
                        }
                    },
                    moreCount: engine.notices.count - 1,
                    onDismiss: notice.isDismissible ? { engine.dismissNotice(id: notice.id) } : nil,
                    onIgnored: notice.isDismissible ? { engine.hideIgnoredNotice(id: notice.id) } : nil
                )
                .id(notice.id)
                .transition(noticeTransition)
            }
            if let savedToastURL {
                NoticeCard(
                    icon: "checkmark.circle.fill",
                    tint: .green,
                    message: "Saved \(savedToastURL.lastPathComponent)",
                    action: NoticeCard.Action(title: "Show", help: "Reveal saved capture in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([savedToastURL])
                        self.savedToastURL = nil
                    },
                    onDismiss: { self.savedToastURL = nil },
                    onIgnored: { self.savedToastURL = nil }
                )
                .id(savedToastURL)
                .transition(noticeTransition)
            } else if let toastMessage {
                NoticeCard(
                    icon: "checkmark.circle.fill",
                    tint: .green,
                    message: toastMessage,
                    onDismiss: { self.toastMessage = nil },
                    onIgnored: { self.toastMessage = nil }
                )
                .id(engine.clipboardCopyCount)
                .transition(noticeTransition)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .padding(.top, noticeTopPadding)
        .padding(.trailing, 14)
        .ignoresSafeArea()
        .environment(\.colorScheme, engine.selectedVideoDeviceID != nil ? .dark : colorScheme)
        .animation(.easeInOut(duration: 0.25), value: engine.activeNotice)
        .animation(.easeInOut(duration: 0.25), value: savedToastURL)
        .animation(.easeInOut(duration: 0.25), value: toastMessage)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { contentWidth = $0 }
    }

    private var noticeTransition: AnyTransition {
        reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity)
    }

    // MARK: - Status Badge

    private var showsMutedInBadge: Bool {
        engine.isMuted && (wasJustMuted || engine.isRecording)
    }

    private var isStatusBadgeVisible: Bool {
        !shouldShowChrome && (engine.isRecording || showsMutedInBadge || settings.showsOriginal)
    }

    /// Beside the HUD, or below it if the window is too narrow for both.
    private var statusBadgeTop: CGFloat {
        let isHUDInTheWay = settings.showHUD && contentWidth < hudSize.width + badgeWidth + 42
        return isHUDInTheWay ? 12 + hudSize.height + 10 : 12
    }

    /// In a narrow window notifications go below the HUD instead of over it.
    private var noticeTopPadding: CGFloat {
        let hudTop: CGFloat = shouldShowChrome ? 32 : 12
        let isHUDInTheWay = settings.showHUD && engine.isRunning
            && contentWidth < hudSize.width + NoticeCard.maxWidth + 42
        if isStatusBadgeVisible {
            let belowBadge = statusBadgeTop + StatusBadge.height + 8
            return isHUDInTheWay ? max(belowBadge, hudTop + hudSize.height + 10) : belowBadge
        }
        if isHUDInTheWay { return hudTop + hudSize.height + 10 }
        let isFrozenButtonInTheWay = engine.isRunning && engine.isVideoFrozen && contentWidth < 1000
        return isFrozenButtonInTheWay ? 52 : 12
    }

    private var currentPreferences: AppPreferences {
        settings.preferences(with: engine)
    }

    /// Loads the saved custom LUT and shader off the main thread (reading a large `.cube` and compiling
    /// a `.metal` file can take long enough to freeze the UI), resolving security-scoped bookmarks when
    /// available so moved files or App Sandbox continue working cleanly.
    func reloadCustomEffectAssets() {
        let renderer = engine.renderer
        let lutPath = settings.display.effects.customCubeLUTPath
        let lutBookmark = settings.display.effects.customCubeLUTBookmark
        let shaderPath = settings.display.effects.customMetalShaderPath
        let shaderBookmark = settings.display.effects.customMetalShaderBookmark
        if lutPath == nil && lutBookmark == nil { renderer?.clearCubeLUT() }
        if shaderPath == nil && shaderBookmark == nil { renderer?.clearCustomMetalShader() }
        guard lutPath != nil || lutBookmark != nil || shaderPath != nil || shaderBookmark != nil else { return }

        Task { @MainActor in
            let result = await CustomEffectLoader.reloadSaved(
                lutPath: lutPath,
                lutBookmark: lutBookmark,
                shaderPath: shaderPath,
                shaderBookmark: shaderBookmark,
                renderer: renderer
            )

            // The user may have picked other files while this was loading; do not install stale assets.
            guard settings.display.effects.customCubeLUTPath == lutPath,
                  settings.display.effects.customCubeLUTBookmark == lutBookmark,
                  settings.display.effects.customMetalShaderPath == shaderPath,
                  settings.display.effects.customMetalShaderBookmark == shaderBookmark else {
                reloadCustomEffectAssets()
                return
            }

            if let preparedLUT = result.preparedLUT {
                renderer?.installCubeLUT(preparedLUT)
            }
            if let preparedShader = result.preparedShader {
                renderer?.installCustomMetalShader(preparedShader)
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
        selectedLauncherDeviceID = VideoDeviceOption.preferredDefault(from: devices)?.id
        pendingFormatID = nil
        pendingFormatGoal = .all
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

private struct WindowAndChromeModifier: ViewModifier {
    let alwaysOnTop: Bool
    let shouldShowChrome: Bool
    let isCapturing: Bool
    let startInFullScreen: Bool
    let isReconnect: Bool
    let isPopoverOpen: Bool
    let isMenuOpen: Bool
    let onWindowClose: @MainActor @Sendable () -> Void
    let onCursorVisibilityChange: (Bool) -> Void
    let onPopoverOpenChange: (Bool) -> Void
    let onMenuTrackingChange: (Bool) -> Void
    let onRevealControls: () -> Void
    let onScheduleHideControls: () -> Void

    func body(content: Content) -> some View {
        content
            .background(
                WindowChromeAccessor(
                    alwaysOnTop: alwaysOnTop,
                    showTrafficLights: shouldShowChrome,
                    isCapturing: isCapturing,
                    startInFullScreen: startInFullScreen,
                    isReconnect: isReconnect,
                    onWindowClose: onWindowClose
                )
            )
            .onKeyPress(.escape) {
                guard isCapturing,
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
                onCursorVisibilityChange(show)
            }
            .onChange(of: isPopoverOpen) { _, open in
                onPopoverOpenChange(open)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in
                onMenuTrackingChange(true)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in
                onMenuTrackingChange(false)
            }
            .onContinuousHover { phase in
                switch phase {
                case .active:
                    onRevealControls()
                case .ended:
                    onScheduleHideControls()
                }
            }
    }
}

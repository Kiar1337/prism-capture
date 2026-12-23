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
    @State private var toastTask: Task<Void, Never>?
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
                    displayP3SignalDetected: engine.isDisplayP3SignalDetected,
                    frameSource: engine.previewDisplayLinkSource
                )
                .ignoresSafeArea()
                #if PRISM_DEMO
                if DemoModeConfig.active != nil && engine.demoVideoFadeOpacity < 1.0 {
                    Color.black
                        .opacity(1.0 - engine.demoVideoFadeOpacity)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }
                #endif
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
                case .error: .red
                case .warning: .orange
                case .info: .white
                }
                let bannerTint: Color = switch notice.severity {
                case .error: .red
                case .warning: .orange
                case .info: .blue
                }
                VStack {
                    HStack(spacing: 8) {
                        Image(systemName: iconName)
                            .foregroundStyle(iconColor)
                            .symbolRenderingMode(.hierarchical)
                        Text(notice.message)
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                        if let revealURL = notice.revealURL {
                            Button("Show") {
                                NSWorkspace.shared.activateFileViewerSelecting([revealURL])
                                engine.dismissNotice(id: notice.id)
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3)
                            .background(.white.opacity(0.22), in: Capsule())
                            .buttonStyle(.plain)
                            .help("Reveal saved file in Finder")
                        }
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
                            .accessibilityLabel("Dismiss notice")
                            .help("Dismiss notice")
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .modifier(LiquidGlassNoticeBannerModifier(tint: bannerTint))
                    .environment(\.colorScheme, .dark)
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
                            showDebugInfo: settings.showDebugHUD,
                            onOpenDiagnostics: { settings.showDiagnosticsSheet = true }
                        )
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
                        visibleDevices: visibleVideoDevices,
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
                    .allowsHitTesting(shouldShowChrome)
                    .accessibilityHidden(!shouldShowChrome)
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
                                        .foregroundStyle(prismAccent)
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
                    launcherPreview.stop()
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
            settings.refreshHiddenSourceNames(from: devices)
            reconcileLauncherSelection(with: settings.visibleVideoDevices(from: devices))
        }
        .onChange(of: settings.hiddenVideoSources) { _, _ in
            reconcileLauncherSelection(with: settings.visibleVideoDevices(from: engine.videoDevices))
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
            engine.collectAudioDiagnostics = settings.showHUD && (settings.showDebugHUD || engine.adaptiveAudioLatencyEnabled)
        }
        .onChange(of: settings.showDebugHUD) { _, _ in
            engine.collectAudioDiagnostics = settings.showHUD && (settings.showDebugHUD || engine.adaptiveAudioLatencyEnabled)
        }
        .onChange(of: engine.adaptiveAudioLatencyEnabled) { _, _ in
            engine.collectAudioDiagnostics = settings.showHUD && (settings.showDebugHUD || engine.adaptiveAudioLatencyEnabled)
        }
        .task {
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
            engine.collectAudioDiagnostics = settings.showHUD && (settings.showDebugHUD || engine.adaptiveAudioLatencyEnabled)
            engine.recordingConfig.colorSpaceMode = settings.display.colorSpaceMode
            reloadCustomEffectAssets()
            await engine.start()
            settings.refreshHiddenSourceNames(from: engine.videoDevices)
            reconcileLauncherSelection(with: settings.visibleVideoDevices(from: engine.videoDevices))
        }
        .onDisappear {
            launcherPreview.stop()
            hideControlsTask?.cancel()
            hideCursorTask?.cancel()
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

        struct LoadOutcome: Sendable {
            var preparedLUT: MetalRenderer.PreparedCubeLUT?
            var lutError: String?
            var lutResolvedPath: String?
            var lutRefreshedBookmark: Data?
            var preparedShader: MetalRenderer.PreparedCustomMetalShader?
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
                            body: { url in try renderer?.prepareCubeLUT(url: url) }
                        ) {
                            out.preparedLUT = resolved.value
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
                            body: { url in try renderer?.prepareCustomMetalShader(url: url) }
                        ) {
                            out.preparedShader = resolved.value
                            out.shaderResolvedPath = resolved.resolvedPath
                            out.shaderRefreshedBookmark = resolved.refreshedBookmark
                        }
                    } catch {
                        out.shaderError = error.localizedDescription
                    }
                }
                return out
            }.value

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

import AppKit
import SwiftUI

@MainActor
final class PrismAppDelegate: NSObject, NSApplicationDelegate {
    weak var captureEngine: CaptureEngine?
    weak var settingsModel: SettingsModel?
    private var userHasActivatedApp = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        if NSApp.isActive {
            userHasActivatedApp = true
        }
        DispatchQueue.main.async {
            NSHelpManager.shared.registerBooks(in: .main)
            Self.pruneRedundantMenus()
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        userHasActivatedApp = true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let req = QuitRequestPolicy.currentQuitRequest() {
            PrismLog.lifecycle.notice(
                "Quit AppleEvent from pid \(req.senderPID ?? -1, privacy: .public) path \(req.senderPath ?? "unknown", privacy: .private) quitReason=\(req.hasQuitReason, privacy: .public)"
            )
            if QuitRequestPolicy.shouldDecline(
                eventClass: req.eventClass,
                eventID: req.eventID,
                senderExecutablePath: req.senderPath,
                senderIsAppleLinkd: req.senderIsAppleLinkd,
                hasQuitReason: req.hasQuitReason,
                userHasActivatedApp: userHasActivatedApp
            ) {
                PrismLog.lifecycle.notice("Declined Quit AppleEvent from linkd idle-lease cleanup")
                return .terminateCancel
            }
        }
        guard let engine = captureEngine else {
            return .terminateNow
        }
        if let settings = settingsModel {
            settings.saveNow(settings.preferences(with: engine))
        }
        guard engine.hasPendingMediaFinalization else {
            engine.stopSession()
            return .terminateNow
        }
        engine.prepareForTermination {
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    @MainActor
    private static func pruneRedundantMenus() {
        guard let mainMenu = NSApp.mainMenu,
              let appMenuItem = mainMenu.items.first else {
            return
        }
        let helpMenuItem = mainMenu.items.first { item in
            if let existingHelp = NSApp.helpMenu, item.submenu === existingHelp {
                return true
            }
            return item.submenu?.items.contains {
                $0.title == "Prism Capture Help" || $0.keyEquivalent == "?"
            } ?? false
        }
        if let helpSubmenu = helpMenuItem?.submenu, NSApp.helpMenu !== helpSubmenu {
            // Explicitly register the Help submenu so macOS attaches the Spotlight Help search bar.
            NSApp.helpMenu = helpSubmenu
        }

        // Remove only SwiftUI's unused default File menu without matching localized English menu
        // titles, so non-English macOS locales keep Edit, View, Window, and Help intact.
        let editActions: Set<String> = ["copy:", "paste:", "cut:", "selectAll:", "undo:"]
        let fileActions: Set<String> = ["performClose:", "newWindowForTab:", "saveDocument:", "print:"]
        let appDefinedMenus: Set<String> = ["Capture", "View"]

        for item in mainMenu.items {
            guard item !== appMenuItem,
                  item !== helpMenuItem,
                  item.submenu !== NSApp.windowsMenu,
                  !appDefinedMenus.contains(item.title),
                  let submenu = item.submenu else {
                continue
            }
            let actions = Set(submenu.items.compactMap { $0.action.map(NSStringFromSelector) })
            let isEditMenu = !actions.isDisjoint(with: editActions)
            let isFileMenu = !actions.isDisjoint(with: fileActions) || submenu.items.isEmpty
            if isFileMenu && !isEditMenu {
                mainMenu.removeItem(item)
            }
        }
    }
}

@main
struct PrismApp: App {
    @NSApplicationDelegateAdaptor(PrismAppDelegate.self) private var appDelegate
    @AppStorage("prism.appearanceMode") private var appearanceMode: AppearanceMode = .auto
    @AppStorage("prism.accentColor") private var accentColor: AccentColorPreference = .system
    @State private var engine: CaptureEngine
    /// Display options, HUD and float-on-top, shared by the window, the menus and Settings.
    @State private var settings: SettingsModel

    init() {
        UserDefaults.standard.set(220, forKey: "NSInitialToolTipDelay")
        let prefs = AppPreferencesStore.load()
        let captureEngine = CaptureEngine()
        captureEngine.preventDisplaySleep = prefs.preventDisplaySleep
        captureEngine.autoBandwidthAdaptation = prefs.autoBandwidthAdaptation
        captureEngine.volume = prefs.volume
        captureEngine.isMuted = prefs.isMuted
        captureEngine.audioDelayMs = prefs.audioDelayMs
        captureEngine.selectOutputDevice(id: prefs.selectedOutputDeviceID)
        captureEngine.recordingConfig = prefs.recordingConfig
        captureEngine.replayBufferEnabled = prefs.replayBufferEnabled
        captureEngine.replayBufferSeconds = prefs.replayBufferSeconds
        let settingsModel = SettingsModel(preferences: prefs)
        settingsModel.onPersistenceError = { [weak captureEngine] message in
            captureEngine?.postNotice(message, source: .system, severity: .warning)
        }
        _engine = State(initialValue: captureEngine)
        _settings = State(initialValue: settingsModel)
    }

    var body: some Scene {
        Window("Prism Capture", id: "main") {
            ContentView(engine: engine, settings: settings)
            .environment(\.prismAccent, accentColor.resolvedColor)
            .modifier(OptionalTintModifier(color: accentColor.tintOverride))
            .frame(minWidth: 640, minHeight: 360)
            .onAppear {
                appDelegate.captureEngine = engine
                appDelegate.settingsModel = settings
                applyAppAppearance(appearanceMode)
            }
            .onChange(of: appearanceMode) { _, newValue in
                applyAppAppearance(newValue)
            }
        }
        .defaultSize(width: 1280, height: 720)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("Capture") {
                Button("Take \(engine.recordingConfig.screenshotFormat.label) Screenshot") {
                    engine.takeScreenshot()
                }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(!engine.isRunning)

                Button("Copy Frame to Clipboard") {
                    engine.copyScreenshotToClipboard()
                }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(!engine.isRunning)

                Button(engine.isRecording ? "Stop Recording" : (engine.isSplittingRecordingForHDR ? "Cancel HDR Split" : "Start Recording")) {
                    engine.toggleRecording()
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled((!engine.isRunning && !engine.isRecording && !engine.isSplittingRecordingForHDR) || (engine.isFinalizingRecording && !engine.isSplittingRecordingForHDR))

                Button(engine.isReplaySuspendedForMemoryPressure
                       ? "Save Instant Replay (Paused)"
                       : "Save Instant Replay (\(engine.replayBufferSeconds)s)") {
                    engine.saveInstantReplay()
                }
                .keyboardShortcut("l", modifiers: [.command, .shift])
                .disabled(!engine.isRunning || (!engine.isReplayBufferActive && !engine.isReplaySuspendedForMemoryPressure) || engine.isSavingReplay)

                Toggle("Instant Replay Buffer", isOn: $engine.replayBufferEnabled)

                Button(engine.isVideoFrozen ? "Resume Frame" : "Freeze Frame") {
                    engine.toggleVideoFreeze()
                }
                .keyboardShortcut("p", modifiers: .command)
                .disabled(!engine.isRunning)

                Divider()

                Button(engine.isMuted ? "Unmute Audio" : "Mute Audio") {
                    engine.isMuted.toggle()
                }
                .keyboardShortcut("m", modifiers: [.command, .shift])

                Button("Refresh Capture Devices") {
                    engine.refreshDevices(autoSelectIfNeeded: false)
                }
                .keyboardShortcut("r", modifiers: .command)

                Button("Return to Home Screen") {
                    engine.selectVideoDevice(id: nil)
                }
                .keyboardShortcut("e", modifiers: [.command, .option])
                .disabled(engine.selectedVideoDeviceID == nil)
            }

            CommandMenu("View") {
                Button(settings.showHUD ? "Hide Telemetry HUD" : "Show Telemetry HUD") {
                    settings.showHUD.toggle()
                }
                .keyboardShortcut("i", modifiers: .command)

                Toggle("Show Debug Telemetry", isOn: Bindable(settings).showDebugHUD)
                    .disabled(!settings.showHUD)

                Toggle("Float on Top", isOn: Bindable(settings).alwaysOnTop)
                    .keyboardShortcut("t", modifiers: .command)

                Button("Cycle Scaling Mode (\(settings.display.scalingMode.rawValue))") {
                    settings.display.cycleScalingMode()
                }
                .keyboardShortcut("f", modifiers: [.command, .option])
                .disabled(engine.selectedVideoDeviceID == nil)

                Toggle("Keep Display Awake", isOn: $engine.preventDisplaySleep)
                    .keyboardShortcut("k", modifiers: [.command, .option])
            }

            CommandGroup(replacing: .help) {
                Button("Prism Capture Help") {
                    openHelpGuide()
                }
                .keyboardShortcut("?", modifiers: .command)
            }
        }

        Settings {
            PrismSettingsView(
                engine: engine,
                settings: settings,
                appearanceMode: $appearanceMode,
                accentColor: $accentColor
            )
            .environment(\.prismAccent, accentColor.resolvedColor)
            .modifier(OptionalTintModifier(color: accentColor.tintOverride))
            .onAppear {
                appDelegate.captureEngine = engine
                appDelegate.settingsModel = settings
            }
            .onChange(of: appearanceMode) { _, newValue in
                applyAppAppearance(newValue)
            }
        }
        .windowResizability(.contentMinSize)
    }

    @MainActor
    private func openHelpGuide() {
        // Use Apple's native Help Book viewer when running from the bundled .app
        if Bundle.main.object(forInfoDictionaryKey: "CFBundleHelpBookName") != nil {
            NSHelpManager.shared.registerBooks(in: .main)
            NSApp.showHelp(nil)
            return
        }

        // Development fallback when launched unbundled via `swift run`
        var candidates: [URL?] = [
            Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "Help")
        ]
        #if DEBUG
        candidates.append(
            URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Resources/Help/index.html")
        )
        #endif
        for case let url? in candidates where FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.open(url)
            return
        }
    }

    @MainActor
    private func applyAppAppearance(_ mode: AppearanceMode) {
        let targetAppearance: NSAppearance?
        switch mode {
        case .auto:
            targetAppearance = nil
        case .dark:
            targetAppearance = NSAppearance(named: .darkAqua)
        case .light:
            targetAppearance = NSAppearance(named: .aqua)
        }
        NSApp.appearance = targetAppearance
        for window in NSApp.windows {
            window.appearance = targetAppearance
        }
    }
}

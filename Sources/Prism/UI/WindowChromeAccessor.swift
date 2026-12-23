import AppKit
import SwiftUI

struct WindowChromeAccessor: NSViewRepresentable {
    let alwaysOnTop: Bool
    let showTrafficLights: Bool
    let isCapturing: Bool
    let startInFullScreen: Bool
    let isReconnect: Bool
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

    /// Only a capture the user starts opens in full screen: switching sources, or a card that comes
    /// back after a brief disconnect, keeps the window the way the user left it.
    static func shouldEnterFullScreen(
        enabled: Bool,
        wasCapturing: Bool,
        isCapturing: Bool,
        isReconnect: Bool,
        isFullScreen: Bool
    ) -> Bool {
        enabled && !wasCapturing && isCapturing && !isReconnect && !isFullScreen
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
                let enterFullScreen = Self.shouldEnterFullScreen(
                    enabled: startInFullScreen,
                    wasCapturing: coord.lastIsCapturing == true,
                    isCapturing: isCapturing,
                    isReconnect: isReconnect,
                    isFullScreen: window.styleMask.contains(.fullScreen)
                )
                coord.lastIsCapturing = isCapturing
                if enterFullScreen {
                    window.toggleFullScreen(nil)
                }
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

import AppKit
import AVFoundation
import SwiftUI

/// Lightweight AppKit wrapper around `AVCaptureVideoPreviewLayer` for the Home launcher's
/// muted device preview card.
struct LauncherVideoPreviewLayerView: NSViewRepresentable {
    let session: AVCaptureSession

    func makeNSView(context: Context) -> PreviewLayerHostView {
        let view = PreviewLayerHostView()
        view.attach(session: session)
        return view
    }

    func updateNSView(_ nsView: PreviewLayerHostView, context: Context) {
        nsView.attach(session: session)
    }

    final class PreviewLayerHostView: NSView {
        private let previewLayer = AVCaptureVideoPreviewLayer()

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer = CALayer()
            layer?.backgroundColor = NSColor.black.cgColor
            previewLayer.videoGravity = .resizeAspect
            previewLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
            layer?.addSublayer(previewLayer)
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            previewLayer.frame = bounds
            CATransaction.commit()
        }

        func attach(session: AVCaptureSession) {
            if previewLayer.session !== session {
                previewLayer.session = session
            }
        }
    }
}

/// Passively observes `NSWindow.didChangeOcclusionStateNotification` so the Home live preview
/// pauses and releases the camera/capture card whenever the window is hidden, minimized, or
/// covered by another window, then resumes automatically when visible again.
struct HomeWindowOcclusionObserver: NSViewRepresentable {
    let onOcclusionChange: (Bool) -> Void

    func makeNSView(context: Context) -> OcclusionObserverNSView {
        let view = OcclusionObserverNSView()
        view.onOcclusionChange = onOcclusionChange
        return view
    }

    func updateNSView(_ nsView: OcclusionObserverNSView, context: Context) {
        nsView.onOcclusionChange = onOcclusionChange
    }

    static func dismantleNSView(_ nsView: OcclusionObserverNSView, coordinator: ()) {
        nsView.onOcclusionChange = nil
        nsView.detach()
    }

    final class OcclusionObserverNSView: NSView {
        var onOcclusionChange: ((Bool) -> Void)?
        private nonisolated(unsafe) var observer: NSObjectProtocol?

        deinit {
            if let observer {
                NotificationCenter.default.removeObserver(observer)
            }
        }

        func detach() {
            if let observer {
                NotificationCenter.default.removeObserver(observer)
                self.observer = nil
            }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if newWindow == nil {
                detach()
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            detach()
            guard let window else { return }
            let initialOccluded = !window.occlusionState.contains(.visible)
            DispatchQueue.main.async { [weak self] in
                self?.onOcclusionChange?(initialOccluded)
            }
            observer = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let win = self.window else { return }
                    self.onOcclusionChange?(!win.occlusionState.contains(.visible))
                }
            }
        }
    }
}

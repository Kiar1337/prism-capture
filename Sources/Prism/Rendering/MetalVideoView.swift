import AppKit
import QuartzCore
import SwiftUI

public final class MetalCaptureNSView: NSView {
    public var metalLayer: CAMetalLayer? {
        layer as? CAMetalLayer
    }

    public override var wantsUpdateLayer: Bool { true }
    public override var mouseDownCanMoveWindow: Bool { true }

    public override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            window?.toggleFullScreen(nil)
            return
        }
        super.mouseDown(with: event)
    }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        layerContentsRedrawPolicy = .never
        layerContentsPlacement = .scaleAxesIndependently
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        layerContentsRedrawPolicy = .never
        layerContentsPlacement = .scaleAxesIndependently
        wantsLayer = true
    }

    public override func updateLayer() {
        // MetalRenderer drives CAMetalLayer drawables directly; prevent AppKit from clearing it.
    }

    public override func makeBackingLayer() -> CALayer {
        let layer = CAMetalLayer()
        layer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        layer.backgroundColor = NSColor.black.cgColor
        layer.isOpaque = true
        return layer
    }

    public weak var renderer: MetalRenderer? {
        didSet {
            // The probe has to be on screen with the video from the first frame on (see `PresentProbe`).
            guard let probeLayer = renderer?.presentProbe?.layer, let layer, probeLayer.superlayer !== layer else { return }
            layer.addSublayer(probeLayer)
            probeLayer.isHidden = metalLayer?.displaySyncEnabled == false
        }
    }

    /// Nothing is measured without VSync, so the probe doesn't lie over the video then.
    func setVSync(_ isOn: Bool) {
        metalLayer?.displaySyncEnabled = isOn
        renderer?.presentProbe?.layer.isHidden = !isOn
    }

    private nonisolated(unsafe) var windowScreenObserver: NSObjectProtocol?
    private nonisolated(unsafe) var screenParamsObserver: NSObjectProtocol?
    private nonisolated(unsafe) var delayLogObservers: [NSObjectProtocol] = []
    private var edrRefreshTask: Task<Void, Never>?
    private var displayMode: DisplayMode?
    private var isHDRActive = false

    deinit {
        if let observer = windowScreenObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = screenParamsObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        delayLogObservers.forEach(NotificationCenter.default.removeObserver)
        edrRefreshTask?.cancel()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removeScreenObservers()
        if let window {
            displayMode = window.screen.map(DisplayMode.init)
            windowScreenObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeScreenNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.relearnIfDisplayChanged()
                    self?.refreshEDRHeadroom()
                }
            }
            screenParamsObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshEDRHeadroom()
                }
            }
            refreshEDRHeadroom()
            observeForDelayLog(window)
        }
        updateEDRRefreshTimer()
    }

    /// macOS also posts `didChangeScreenNotification` when the window is still on the same display (seen on an iMac
    /// without a second one). Starting over then would throw away what is known about the display.
    private func relearnIfDisplayChanged() {
        guard let screen = window?.screen else { return }
        let current = DisplayMode(screen)
        defer { displayMode = current }
        guard let displayMode, displayMode != current else { return }
        renderer?.relearnVSyncTiming(because: .displayChanged)
    }

    /// What the VSync timing depends on.
    struct DisplayMode: Equatable {
        let number: UInt32?
        let size: CGSize
        let scale: CGFloat
        let framesPerSecond: Int

        @MainActor init(_ screen: NSScreen) {
            number = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
            size = screen.frame.size
            scale = screen.backingScaleFactor
            framesPerSecond = screen.maximumFramesPerSecond
        }
    }

    /// Tells the delay log about changes that WindowServer reacts to.
    private func observeForDelayLog(_ window: NSWindow) {
        func observe(
            _ name: Notification.Name, _ object: AnyObject?,
            _ event: @escaping @MainActor (MetalCaptureNSView) -> DisplayDelayLog.Event
        ) {
            delayLogObservers.append(NotificationCenter.default.addObserver(
                forName: name, object: object, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.renderer?.noteForDelayLog(event(self))
                }
            })
        }
        observe(NSWindow.didEnterFullScreenNotification, window) { _ in .fullScreen(entered: true) }
        observe(NSWindow.didExitFullScreenNotification, window) { _ in .fullScreen(entered: false) }
        observe(NSWindow.didChangeOcclusionStateNotification, window) {
            .windowVisible($0.window?.occlusionState.contains(.visible) ?? false)
        }
        observe(NSApplication.didBecomeActiveNotification, nil) { _ in .appActive(true) }
        observe(NSApplication.didResignActiveNotification, nil) { _ in .appActive(false) }
    }

    public func setHDRActive(_ active: Bool) {
        guard isHDRActive != active else { return }
        isHDRActive = active
        updateEDRRefreshTimer()
    }

    public func currentEDRHeadroom() -> Float {
        Float(
            window?.screen?.maximumExtendedDynamicRangeColorComponentValue
                ?? NSScreen.main?.maximumExtendedDynamicRangeColorComponentValue
                ?? 1.0
        )
    }

    public func refreshEDRHeadroom() {
        renderer?.setEDRHeadroom(currentEDRHeadroom())
    }

    private func removeScreenObservers() {
        delayLogObservers.forEach(NotificationCenter.default.removeObserver)
        delayLogObservers = []
        if let observer = windowScreenObserver {
            NotificationCenter.default.removeObserver(observer)
            windowScreenObserver = nil
        }
        if let observer = screenParamsObserver {
            NotificationCenter.default.removeObserver(observer)
            screenParamsObserver = nil
        }
    }

    private func updateEDRRefreshTimer() {
        if isHDRActive && window != nil {
            if edrRefreshTask == nil {
                edrRefreshTask = Task { @MainActor [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(1))
                        guard !Task.isCancelled, let self else { break }
                        self.refreshEDRHeadroom()
                    }
                }
            }
        } else {
            edrRefreshTask?.cancel()
            edrRefreshTask = nil
        }
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
        refreshEDRHeadroom()
    }

    public override func layout() {
        super.layout()
        updateDrawableSize()
    }

    public func updateDrawableSize() {
        guard let metalLayer else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        if metalLayer.contentsScale != scale {
            metalLayer.contentsScale = scale
        }
        let backingSize = convertToBacking(bounds.size)
        if backingSize.width > 0 && backingSize.height > 0 && metalLayer.drawableSize != backingSize {
            metalLayer.drawableSize = backingSize
        }
    }
}

public struct MetalVideoView: NSViewRepresentable {
    public let renderer: MetalRenderer?
    public let display: DisplaySettings
    public let hdrSignalDetected: Bool
    public let displayP3SignalDetected: Bool

    public init(
        renderer: MetalRenderer?,
        display: DisplaySettings,
        hdrSignalDetected: Bool = false,
        displayP3SignalDetected: Bool = false
    ) {
        self.renderer = renderer
        self.display = display
        self.hdrSignalDetected = hdrSignalDetected
        self.displayP3SignalDetected = displayP3SignalDetected
    }

    public func makeNSView(context: Context) -> MetalCaptureNSView {
        let view = MetalCaptureNSView()
        view.renderer = renderer
        if let layer = view.metalLayer {
            view.setVSync(display.vsyncEnabled)
            renderer?.attach(metalLayer: layer)
            configureColorLayer(layer, in: view)
        }
        applyRendererConfig(for: view)
        return view
    }

    public func updateNSView(_ nsView: MetalCaptureNSView, context: Context) {
        nsView.renderer = renderer
        if let layer = nsView.metalLayer {
            if layer.displaySyncEnabled != display.vsyncEnabled {
                nsView.setVSync(display.vsyncEnabled)
                nsView.renderer?.relearnVSyncTiming(because: .vsync(on: display.vsyncEnabled))
            }
            configureColorLayer(layer, in: nsView)
        }
        applyRendererConfig(for: nsView)
        nsView.updateDrawableSize()
    }

    private func applyRendererConfig(for view: MetalCaptureNSView) {
        renderer?.apply(display, edrHeadroom: view.currentEDRHeadroom())
    }

    func configureColorLayer(_ layer: CAMetalLayer, in view: MetalCaptureNSView) {
        let colorSpaceMode = display.colorSpaceMode
        let useHDR = colorSpaceMode.isHDR || (colorSpaceMode == .auto && hdrSignalDetected)
        view.setHDRActive(useHDR)
        let targetPixelFormat: MTLPixelFormat = useHDR ? .rgba16Float : .bgr10a2Unorm
        let targetColorSpaceName: CFString = if useHDR {
            CGColorSpace.extendedLinearDisplayP3
        } else if colorSpaceMode == .displayP3 || (colorSpaceMode == .auto && displayP3SignalDetected) {
            CGColorSpace.displayP3
        } else {
            CGColorSpace.sRGB
        }

        if layer.wantsExtendedDynamicRangeContent != useHDR {
            layer.wantsExtendedDynamicRangeContent = useHDR
            PrismLog.render.info(
                "EDR/HDR layer mode switched: edr=\(useHDR) mode=\(colorSpaceMode.rawValue, privacy: .public) colorSpace=\(String(targetColorSpaceName), privacy: .public)"
            )
            // Not a restart: an HDR layer needs only a few ms more, so a much higher delay after the switch is worth noting.
            view.renderer?.noteForDelayLog(.hdr(on: useHDR))
        }
        if layer.pixelFormat != targetPixelFormat {
            layer.pixelFormat = targetPixelFormat
        }
        if layer.colorspace?.name != targetColorSpaceName,
           let cs = CGColorSpace(name: targetColorSpaceName) {
            layer.colorspace = cs
        }
    }
}

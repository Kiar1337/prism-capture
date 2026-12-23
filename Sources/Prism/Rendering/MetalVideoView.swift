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

    public weak var renderer: MetalRenderer?
    nonisolated(unsafe) var frameSource: (any PreviewDisplayLinkSource)?
    private nonisolated(unsafe) var displayLinkPresenter: MetalDisplayLinkPresenter?
    private nonisolated(unsafe) var windowScreenObserver: NSObjectProtocol?
    private nonisolated(unsafe) var screenParamsObserver: NSObjectProtocol?
    private var edrRefreshTask: Task<Void, Never>?
    private var isHDRActive = false
    private var wantsDisplayLink = false

    deinit {
        if let observer = windowScreenObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = screenParamsObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        edrRefreshTask?.cancel()
        displayLinkPresenter?.stop()
        frameSource?.setDisplayLinkDriven(false)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removeScreenObservers()
        if let window {
            windowScreenObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeScreenNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshEDRHeadroom()
                    self?.refreshDisplayLinkRate()
                }
            }
            screenParamsObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshEDRHeadroom()
                    self?.refreshDisplayLinkRate()
                }
            }
            refreshEDRHeadroom()
        }
        updateEDRRefreshTimer()
        syncDisplayLinkState()
    }

    func setDisplayLinkActive(_ active: Bool) {
        wantsDisplayLink = active
        syncDisplayLinkState()
    }

    func teardownDisplayLink() {
        wantsDisplayLink = false
        syncDisplayLinkState()
    }

    private func currentMaxRefreshHz() -> Float {
        if #available(macOS 12.0, *) {
            let hz = window?.screen?.maximumFramesPerSecond ?? NSScreen.main?.maximumFramesPerSecond ?? 60
            return max(60, Float(hz))
        }
        return 60
    }

    private func refreshDisplayLinkRate() {
        displayLinkPresenter?.updatePreferredMaxRefreshRate(currentMaxRefreshHz())
    }

    private func syncDisplayLinkState() {
        let shouldRun = wantsDisplayLink && window != nil && frameSource != nil && metalLayer != nil
        if shouldRun {
            guard displayLinkPresenter == nil, let layer = metalLayer, let source = frameSource else { return }
            layer.displaySyncEnabled = true
            source.setDisplayLinkDriven(true)
            displayLinkPresenter = MetalDisplayLinkPresenter(
                layer: layer,
                frameSource: source,
                maxRefreshHz: currentMaxRefreshHz()
            )
        } else if displayLinkPresenter != nil {
            displayLinkPresenter?.stop()
            displayLinkPresenter = nil
            frameSource?.setDisplayLinkDriven(false)
        }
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
    public let frameSource: (any PreviewDisplayLinkSource)?

    public init(
        renderer: MetalRenderer?,
        display: DisplaySettings,
        hdrSignalDetected: Bool = false,
        displayP3SignalDetected: Bool = false,
        frameSource: (any PreviewDisplayLinkSource)? = nil
    ) {
        self.renderer = renderer
        self.display = display
        self.hdrSignalDetected = hdrSignalDetected
        self.displayP3SignalDetected = displayP3SignalDetected
        self.frameSource = frameSource
    }

    public func makeNSView(context: Context) -> MetalCaptureNSView {
        let view = MetalCaptureNSView()
        view.renderer = renderer
        view.frameSource = frameSource
        if let layer = view.metalLayer {
            layer.displaySyncEnabled = display.vsyncEnabled
            renderer?.attach(metalLayer: layer)
            configureColorLayer(layer, in: view)
        }
        applyRendererConfig(for: view)
        view.setDisplayLinkActive(display.isMetalDisplayLinkActive)
        return view
    }

    public func updateNSView(_ nsView: MetalCaptureNSView, context: Context) {
        nsView.renderer = renderer
        nsView.frameSource = frameSource
        if let layer = nsView.metalLayer {
            if layer.displaySyncEnabled != display.vsyncEnabled {
                layer.displaySyncEnabled = display.vsyncEnabled
            }
            configureColorLayer(layer, in: nsView)
        }
        applyRendererConfig(for: nsView)
        nsView.setDisplayLinkActive(display.isMetalDisplayLinkActive)
        nsView.updateDrawableSize()
    }

    public static func dismantleNSView(_ nsView: MetalCaptureNSView, coordinator: ()) {
        nsView.teardownDisplayLink()
    }

    private func applyRendererConfig(for view: MetalCaptureNSView) {
        renderer?.apply(display, edrHeadroom: view.currentEDRHeadroom())
    }

    private func configureColorLayer(_ layer: CAMetalLayer, in view: MetalCaptureNSView) {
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

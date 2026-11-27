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

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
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
        if let layer = view.metalLayer {
            layer.displaySyncEnabled = display.vsyncEnabled
            renderer?.attach(metalLayer: layer)
            configureColorLayer(layer, in: view)
        }
        applyRendererConfig(for: view)
        return view
    }

    public func updateNSView(_ nsView: MetalCaptureNSView, context: Context) {
        if let layer = nsView.metalLayer {
            if layer.displaySyncEnabled != display.vsyncEnabled {
                layer.displaySyncEnabled = display.vsyncEnabled
            }
            configureColorLayer(layer, in: nsView)
        }
        applyRendererConfig(for: nsView)
        nsView.updateDrawableSize()
    }

    private func applyRendererConfig(for view: MetalCaptureNSView) {
        let headroom = Float(
            view.window?.screen?.maximumExtendedDynamicRangeColorComponentValue
                ?? NSScreen.main?.maximumExtendedDynamicRangeColorComponentValue
                ?? 1.0
        )
        renderer?.apply(display, edrHeadroom: headroom)
    }

    private func configureColorLayer(_ layer: CAMetalLayer, in view: NSView) {
        let colorSpaceMode = display.colorSpaceMode
        let useHDR = colorSpaceMode.isHDR || (colorSpaceMode == .auto && hdrSignalDetected)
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

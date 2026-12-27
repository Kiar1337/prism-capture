import Foundation
import Metal
import os
import QuartzCore

/// Measures how long before a refresh macOS needs a finished frame right now.
///
/// A see-through layer of 2 x 2 points on the video shows a frame of its own a few times a second, handed over
/// at a chosen moment. WindowServer treats it like the video, so the time it is shown tells how early video
/// frames must be ready, without risking one of them (see `VSyncQueueGuard`).
final class PresentProbe: @unchecked Sendable {
    /// Added to the video layer by `MetalCaptureNSView`, on the main thread; not changed otherwise.
    let layer: CAMetalLayer
    private let commandQueue: MTLCommandQueue
    private let queue = DispatchQueue(label: "com.prism.render.present-probe", qos: .userInteractive)
    private let isSending = OSAllocatedUnfairLock(initialState: false)

    init?(device: MTLDevice) {
        guard let commandQueue = device.makeCommandQueue() else { return nil }
        commandQueue.label = "Prism Present Probe"
        self.commandQueue = commandQueue
        layer = CAMetalLayer()
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.isOpaque = false
        layer.displaySyncEnabled = true
        layer.presentsWithTransaction = false
        layer.contentsScale = 1
        layer.frame = CGRect(x: 0, y: 0, width: 2, height: 2)
        layer.drawableSize = CGSize(width: 2, height: 2)
        layer.actions = ["position": NSNull(), "bounds": NSNull(), "hidden": NSNull(), "onOrderIn": NSNull(), "onOrderOut": NSNull()]
    }

    /// Hands a frame over at `time`, or the same time before a later refresh if that has passed. Returns at once;
    /// does nothing while the previous one is still being sent.
    func send(at time: Double, refresh: Double, onShown: @escaping @Sendable (_ sentAt: Double, _ shownAt: Double) -> Void) {
        let isFree = isSending.withLock { sending -> Bool in
            guard !sending else { return false }
            sending = true
            return true
        }
        guard isFree else { return }
        queue.async { [self] in
            defer { isSending.withLock { $0 = false } }
            autoreleasepool {
                guard let drawable = layer.nextDrawable(), let buffer = commandQueue.makeCommandBuffer() else { return }
                let pass = MTLRenderPassDescriptor()
                pass.colorAttachments[0].texture = drawable.texture
                pass.colorAttachments[0].loadAction = .clear
                pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
                pass.colorAttachments[0].storeAction = .store
                guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
                encoder.endEncoding()

                var target = time
                let now = CACurrentMediaTime()
                if target < now, refresh > 0 { target += ((now - target) / refresh).rounded(.up) * refresh }
                // Never waits long, even if the times it was given make no sense.
                if target - now > 0, target - now < 0.1 { Thread.sleep(forTimeInterval: target - now) }

                let sentAt = CACurrentMediaTime()
                drawable.addPresentedHandler { onShown(sentAt, $0.presentedTime) }
                buffer.present(drawable)
                buffer.commit()
            }
        }
    }
}

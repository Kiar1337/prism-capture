import AppKit
import Foundation
import os
import QuartzCore

/// Frame mailbox consumer contract used by `CAMetalDisplayLink` to pull at most one fresh
/// captured frame per display refresh without presenting duplicates.
public protocol PreviewDisplayLinkSource: AnyObject, Sendable {
    func setDisplayLinkDriven(_ enabled: Bool)
    /// Pops the latest unconsumed frame (if any) BEFORE invoking `acquireDrawable()`.
    /// Returns `false` immediately without touching `update.drawable` when idle or frozen.
    func presentNextFrameIfAvailable(acquireDrawable: () -> CAMetalDrawable) -> Bool
}

/// Manages a `CAMetalDisplayLink` running on a dedicated `.userInteractive` thread with its
/// own `CFRunLoop`, keeping Metal encoding off `MainActor` and avoiding retain cycles.
final class MetalDisplayLinkPresenter: Sendable {
    private struct State: Sendable {
        var stopped = false
        var runLoop: UncheckedSendableBox<CFRunLoop>?
        var link = WeakBox<CAMetalDisplayLink>()
        var fpsRange: (min: Float, max: Float, preferred: Float)
    }

    private final class DelegateProxy: NSObject, CAMetalDisplayLinkDelegate, @unchecked Sendable {
        weak var frameSource: (any PreviewDisplayLinkSource)?
        private let state: OSAllocatedUnfairLock<State>

        init(frameSource: (any PreviewDisplayLinkSource)?, state: OSAllocatedUnfairLock<State>) {
            self.frameSource = frameSource
            self.state = state
            super.init()
        }

        func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
            let isStopped = state.withLock { $0.stopped }
            guard !isStopped else { return }
            _ = frameSource?.presentNextFrameIfAvailable {
                update.drawable
            }
        }
    }

    private let state: OSAllocatedUnfairLock<State>
    private let layerBox: WeakBox<CAMetalLayer>

    /// - Parameter willEnterRunLoop: Test hook, called on the presenter thread just before
    ///   `CFRunLoopRun()`, so a test can stop the presenter at that exact point.
    init(
        layer: CAMetalLayer,
        frameSource: any PreviewDisplayLinkSource,
        maxRefreshHz: Float,
        willEnterRunLoop: (@Sendable () -> Void)? = nil
    ) {
        let clampedMax = max(60, maxRefreshHz.isFinite ? maxRefreshHz : 60)
        self.state = OSAllocatedUnfairLock(
            initialState: State(fpsRange: (min: 30, max: clampedMax, preferred: clampedMax))
        )
        self.layerBox = WeakBox(layer)
        startThread(frameSource: frameSource, willEnterRunLoop: willEnterRunLoop)
    }

    deinit {
        stop()
    }

    private func startThread(frameSource: any PreviewDisplayLinkSource, willEnterRunLoop: (@Sendable () -> Void)?) {
        let state = self.state
        let layerBox = self.layerBox
        let proxy = DelegateProxy(frameSource: frameSource, state: state)

        let thread = Thread {
            guard let layer = layerBox.value,
                  let runLoop = CFRunLoopGetCurrent() else { return }
            let runLoopBox = UncheckedSendableBox(runLoop)
            let shouldAbortEarly = state.withLock { st -> Bool in
                guard !st.stopped else { return true }
                st.runLoop = runLoopBox
                return false
            }
            guard !shouldAbortEarly else { return }

            let link = CAMetalDisplayLink(metalLayer: layer)
            link.delegate = proxy
            link.preferredFrameLatency = 1.0
            let linkBox = WeakBox(link)
            let initialRange = state.withLock { st -> (min: Float, max: Float, preferred: Float) in
                st.link = linkBox
                return st.fpsRange
            }
            link.preferredFrameRateRange = CAFrameRateRange(
                minimum: initialRange.min,
                maximum: initialRange.max,
                preferred: initialRange.preferred
            )
            link.add(to: .current, forMode: .common)

            let stoppedBeforeRun = state.withLock { $0.stopped }
            if !stoppedBeforeRun {
                willEnterRunLoop?()
                CFRunLoopRun()
            }

            link.remove(from: .current, forMode: .common)
            link.invalidate()
            link.delegate = nil
            state.withLock { st in
                st.link = WeakBox()
                st.runLoop = nil
            }
        }
        thread.name = "com.prism.metal.displaylink"
        thread.qualityOfService = QualityOfService.userInteractive
        thread.start()
    }

    func updatePreferredMaxRefreshRate(_ maxRefreshHz: Float) {
        let clampedMax = max(60, maxRefreshHz.isFinite ? maxRefreshHz : 60)
        let targetRL = state.withLock { st -> UncheckedSendableBox<CFRunLoop>? in
            guard !st.stopped else { return nil }
            st.fpsRange = (min: 30, max: clampedMax, preferred: clampedMax)
            return st.runLoop
        }
        guard let rl = targetRL?.value else { return }
        let state = self.state
        CFRunLoopPerformBlock(rl, CFRunLoopMode.commonModes.rawValue) {
            let (linkBox, range, stopped) = state.withLock { st in
                (st.link, st.fpsRange, st.stopped)
            }
            guard !stopped, let activeLink = linkBox.value else { return }
            activeLink.preferredFrameRateRange = CAFrameRateRange(
                minimum: range.min,
                maximum: range.max,
                preferred: range.preferred
            )
        }
        CFRunLoopWakeUp(rl)
    }

    func stop() {
        let targetRL = state.withLock { st -> UncheckedSendableBox<CFRunLoop>? in
            if st.stopped { return nil }
            st.stopped = true
            let rl = st.runLoop
            st.runLoop = nil
            return rl
        }
        if let rl = targetRL?.value {
            // `CFRunLoopStop` is ignored if the thread hasn't entered `CFRunLoopRun()` yet. A queued
            // block waits for the loop to start, so the stop can't be lost.
            CFRunLoopPerformBlock(rl, CFRunLoopMode.commonModes.rawValue) {
                CFRunLoopStop(CFRunLoopGetCurrent())
            }
            CFRunLoopWakeUp(rl)
        }
    }
}

import AppKit
import SwiftUI

// MARK: - Scroll Edge Fades

private struct VerticalScrollFadeModifier: ViewModifier {
    let topFade: CGFloat
    let bottomFade: CGFloat

    @ViewBuilder
    func body(content: Content) -> some View {
        if topFade > 0 || bottomFade > 0 {
            content.mask(
                VStack(spacing: 0) {
                    if topFade > 0 {
                        LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                            .frame(height: topFade)
                    }
                    Color.black
                    if bottomFade > 0 {
                        LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                            .frame(height: bottomFade)
                    }
                }
            )
        } else {
            content
        }
    }
}

private struct HorizontalScrollFadeModifier: ViewModifier {
    let leadingFade: CGFloat
    let trailingFade: CGFloat

    @ViewBuilder
    func body(content: Content) -> some View {
        if leadingFade > 0 || trailingFade > 0 {
            content.mask(
                HStack(spacing: 0) {
                    if leadingFade > 0 {
                        LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                            .frame(width: leadingFade)
                    }
                    Color.black
                    if trailingFade > 0 {
                        LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                            .frame(width: trailingFade)
                    }
                }
            )
        } else {
            content
        }
    }
}

extension View {
    func verticalScrollFade(top: CGFloat = 16, bottom: CGFloat = 18) -> some View {
        modifier(VerticalScrollFadeModifier(topFade: top, bottomFade: bottom))
    }

    func horizontalScrollFade(leading: CGFloat = 10, trailing: CGFloat = 16) -> some View {
        modifier(HorizontalScrollFadeModifier(leadingFade: leading, trailingFade: trailing))
    }
}

private struct AdaptiveContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 {
            value = next
        }
    }
}

/// Automatically hugs content height when it fits within `maxHeight`, and engages
/// scrolling with symmetric top/bottom edge fades and a draggable Liquid Glass
/// auto-hiding overlay scrollbar only when content actually overflows.
struct AdaptiveScrollContainer<Content: View>: View {
    let maxHeight: CGFloat
    var topFade: CGFloat = 16
    var bottomFade: CGFloat = 18
    var overflowTopPadding: CGFloat = 12
    var overflowBottomPadding: CGFloat = 14
    var showsIndicators: Bool = true
    @ViewBuilder let content: Content

    @State private var contentHeight: CGFloat = 0
    @State private var measuredDocHeight: CGFloat = 0
    @State private var scrollOffset: CGFloat = 0
    @State private var isHoveringScrollbar = false
    @State private var isScrolling = false
    @State private var scrollHideTask: Task<Void, Never>?
    @State private var scrollController = PopoverScrollController()

    private var needsScroll: Bool {
        contentHeight > maxHeight + 0.5
    }

    private var effectiveContentHeight: CGFloat {
        needsScroll ? (contentHeight + overflowTopPadding + overflowBottomPadding) : contentHeight
    }

    private var viewportHeight: CGFloat {
        contentHeight > 0 ? min(effectiveContentHeight, maxHeight) : maxHeight
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            content
                .background(
                    GeometryReader { proxy in
                        Color.clear.preference(key: AdaptiveContentHeightKey.self, value: proxy.size.height)
                    }
                )
                .padding(.top, needsScroll ? overflowTopPadding : 0)
                .padding(.bottom, needsScroll ? overflowBottomPadding : 0)
                .background(
                    ScrollOverlayObserver(
                        controller: scrollController,
                        onScrollChange: { docHeight, viewHeight, offset in
                            if docHeight > 0, abs(docHeight - measuredDocHeight) > 0.5 {
                                let wasUnmeasured = measuredDocHeight < 1
                                measuredDocHeight = docHeight
                                if wasUnmeasured && docHeight > viewHeight + 2 {
                                    revealScrollbarTemporarily()
                                }
                            }
                            if abs(offset - scrollOffset) > 0.5 {
                                scrollOffset = offset
                                revealScrollbarTemporarily()
                            }
                        },
                        onHoverEdgeChange: { near in
                            if near != isHoveringScrollbar {
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    isHoveringScrollbar = near
                                }
                            }
                        }
                    )
                )
        }
        .onPreferenceChange(AdaptiveContentHeightKey.self) { height in
            guard height > 0, abs(height - contentHeight) > 0.5 else { return }
            let wasUnmeasured = contentHeight < 1
            contentHeight = height
            if wasUnmeasured && height > maxHeight + 2 {
                revealScrollbarTemporarily()
            }
        }
        .scrollIndicators(.never)
        .scrollDisabled(!needsScroll)
        .verticalScrollFade(
            top: needsScroll ? topFade : 0,
            bottom: needsScroll ? bottomFade : 0
        )
        .frame(height: contentHeight > 0 ? min(effectiveContentHeight, maxHeight) : nil, alignment: .top)
        .frame(maxHeight: maxHeight, alignment: .top)
        .overlay(alignment: .trailing) {
            if showsIndicators && needsScroll {
                LiquidOverlayScrollbar(
                    contentHeight: effectiveContentHeight,
                    viewportHeight: viewportHeight,
                    scrollOffset: scrollOffset,
                    isScrolling: isScrolling,
                    isHovering: isHoveringScrollbar,
                    controller: scrollController,
                    onDragEnded: { revealScrollbarTemporarily() }
                )
            }
        }
        .onDisappear {
            scrollHideTask?.cancel()
            scrollHideTask = nil
        }
    }

    private func revealScrollbarTemporarily() {
        guard showsIndicators && needsScroll else { return }
        if !isScrolling {
            withAnimation(.easeOut(duration: 0.14)) {
                isScrolling = true
            }
        }
        scrollHideTask?.cancel()
        scrollHideTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.25)) {
                isScrolling = false
            }
        }
    }
}

/// Shared translucent Liquid Glass overlay scrollbar pill that auto-hides when idle and
/// supports smooth direct dragging against the backing `NSScrollView`.
struct LiquidOverlayScrollbar: View {
    let contentHeight: CGFloat
    let viewportHeight: CGFloat
    let scrollOffset: CGFloat
    let isScrolling: Bool
    let isHovering: Bool
    let controller: PopoverScrollController
    let onDragEnded: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isDragging = false
    @State private var dragStartProgress: CGFloat?

    var body: some View {
        if contentHeight > viewportHeight + 2 {
            let trackInset: CGFloat = 6
            let trackHeight = max(viewportHeight - trackInset * 2, 24)
            let visibleRatio = min(max(viewportHeight / contentHeight, 0.14), 1.0)
            let thumbHeight = max(trackHeight * visibleRatio, 30)
            let maxScroll = max(contentHeight - viewportHeight, 1)
            let progress = min(max(scrollOffset / maxScroll, 0), 1)
            let maxThumbTravel = max(trackHeight - thumbHeight, 1)
            let thumbOffset = progress * maxThumbTravel
            let showThumb = isScrolling || isHovering || isDragging
            let isExpandedThumb = isHovering || isDragging

            ZStack(alignment: .topTrailing) {
                Capsule()
                    .fill(.ultraThinMaterial)
                    .overlay(
                        Capsule()
                            .fill(
                                Color.white.opacity(
                                    colorScheme == .dark
                                        ? (isExpandedThumb ? 0.65 : 0.44)
                                        : (isExpandedThumb ? 0.72 : 0.52)
                                )
                            )
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                Color.white.opacity(colorScheme == .dark ? 0.58 : 0.75),
                                lineWidth: 0.75
                            )
                    )
                    .shadow(color: Color.black.opacity(0.32), radius: 3, x: 0, y: 1)
                    .frame(width: isExpandedThumb ? 7.5 : 5.5, height: thumbHeight)
                    .padding(.trailing, 4)
                    .frame(width: 14, height: thumbHeight, alignment: .trailing)
                    .contentShape(Rectangle())
                    .offset(y: trackInset + thumbOffset)
                    .opacity(showThumb ? 1.0 : 0.42)
                    .gesture(
                        DragGesture(minimumDistance: 0, coordinateSpace: .named("liquidScrollbarTrack"))
                            .onChanged { value in
                                if !isDragging {
                                    isDragging = true
                                    dragStartProgress = progress
                                }
                                let start = dragStartProgress ?? progress
                                let deltaProgress = value.translation.height / maxThumbTravel
                                let nextProgress = min(max(start + deltaProgress, 0), 1)
                                controller.scrollTo(progress: nextProgress)
                            }
                            .onEnded { _ in
                                isDragging = false
                                dragStartProgress = nil
                                onDragEnded()
                            }
                    )
            }
            .frame(maxHeight: .infinity, alignment: .topTrailing)
            .coordinateSpace(name: "liquidScrollbarTrack")
        }
    }
}

@MainActor
final class PopoverScrollController {
    weak var scrollView: NSScrollView?

    func scrollTo(progress: CGFloat) {
        guard let scrollView else { return }
        let clamped = min(max(progress, 0), 1)
        let clipView = scrollView.contentView
        let docHeight = scrollView.documentView?.bounds.height ?? 0
        let viewportHeight = clipView.bounds.height
        let maxScroll = max(docHeight - viewportHeight, 0)
        let isFlippedDoc = scrollView.documentView?.isFlipped ?? clipView.isFlipped
        let targetY: CGFloat = isFlippedDoc ? (clamped * maxScroll) : ((1 - clamped) * maxScroll)
        clipView.scroll(to: NSPoint(x: clipView.bounds.origin.x, y: targetY))
        scrollView.reflectScrolledClipView(clipView)
    }
}

/// Observes the backing `NSScrollView`'s real AppKit scroll bounds and document height,
/// plus passive mouse proximity near the trailing edge (never intercepting clicks).
struct ScrollOverlayObserver: NSViewRepresentable {
    let controller: PopoverScrollController
    let onScrollChange: (CGFloat, CGFloat, CGFloat) -> Void
    let onHoverEdgeChange: (Bool) -> Void

    func makeNSView(context: Context) -> ObserverNSView {
        let view = ObserverNSView()
        view.controller = controller
        view.onScrollChange = onScrollChange
        view.onHoverEdgeChange = onHoverEdgeChange
        return view
    }

    func updateNSView(_ nsView: ObserverNSView, context: Context) {
        nsView.controller = controller
        nsView.onScrollChange = onScrollChange
        nsView.onHoverEdgeChange = onHoverEdgeChange
        nsView.attachIfNeeded()
        nsView.emitMetrics()
    }

    final class ObserverNSView: NSView {
        weak var controller: PopoverScrollController?
        var onScrollChange: ((CGFloat, CGFloat, CGFloat) -> Void)?
        var onHoverEdgeChange: ((Bool) -> Void)?

        private weak var observedClipView: NSClipView?
        private weak var observedDocView: NSView?
        private weak var observedScrollView: NSScrollView?
        private nonisolated(unsafe) var mouseMonitor: Any?

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if newWindow == nil {
                detach()
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                DispatchQueue.main.async { [weak self] in
                    self?.attachIfNeeded()
                    self?.emitMetrics()
                }
            }
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
            if let monitor = mouseMonitor {
                NSEvent.removeMonitor(monitor)
            }
        }

        func attachIfNeeded() {
            guard let scrollView = enclosingScrollView else { return }
            let clipView = scrollView.contentView
            let docView = scrollView.documentView

            if observedClipView !== clipView {
                if let old = observedClipView {
                    NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: old)
                }
                clipView.postsBoundsChangedNotifications = true
                NotificationCenter.default.addObserver(
                    self,
                    selector: #selector(handleBoundsOrFrameChange),
                    name: NSView.boundsDidChangeNotification,
                    object: clipView
                )
                observedClipView = clipView
            }

            if observedDocView !== docView {
                if let old = observedDocView {
                    NotificationCenter.default.removeObserver(self, name: NSView.frameDidChangeNotification, object: old)
                }
                if let docView {
                    docView.postsFrameChangedNotifications = true
                    NotificationCenter.default.addObserver(
                        self,
                        selector: #selector(handleBoundsOrFrameChange),
                        name: NSView.frameDidChangeNotification,
                        object: docView
                    )
                }
                observedDocView = docView
            }

            observedScrollView = scrollView
            controller?.scrollView = scrollView

            if mouseMonitor == nil {
                mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .mouseExited]) { [weak self] event in
                    self?.evaluateMouseProximity(event)
                    return event
                }
            }
        }

        private func detach() {
            NotificationCenter.default.removeObserver(self)
            observedClipView = nil
            observedDocView = nil
            observedScrollView = nil
            if let monitor = mouseMonitor {
                NSEvent.removeMonitor(monitor)
                mouseMonitor = nil
            }
        }

        @objc private func handleBoundsOrFrameChange(_ note: Notification) {
            emitMetrics()
        }

        func emitMetrics() {
            guard let scrollView = observedScrollView ?? enclosingScrollView else { return }
            let clipBounds = scrollView.contentView.bounds
            let docHeight = scrollView.documentView?.bounds.height ?? bounds.height
            let viewportHeight = clipBounds.height
            let rawOriginY = clipBounds.origin.y
            // Handle both flipped (top = 0) and non-flipped (bottom = 0) clip views cleanly.
            let isFlippedDoc = scrollView.documentView?.isFlipped ?? scrollView.contentView.isFlipped
            let offsetY: CGFloat = if isFlippedDoc {
                max(0, rawOriginY)
            } else {
                max(0, (docHeight - viewportHeight) - rawOriginY)
            }
            DispatchQueue.main.async { [weak self] in
                self?.onScrollChange?(docHeight, viewportHeight, offsetY)
            }
        }

        private func evaluateMouseProximity(_ event: NSEvent) {
            guard let scrollView = observedScrollView,
                  let win = scrollView.window,
                  event.window === win else {
                onHoverEdgeChange?(false)
                return
            }
            let pt = scrollView.convert(event.locationInWindow, from: nil)
            let inVertical = pt.y >= 0 && pt.y <= scrollView.bounds.height
            let nearRightEdge = pt.x >= (scrollView.bounds.width - 36) && pt.x <= scrollView.bounds.width
            onHoverEdgeChange?(inVertical && nearRightEdge)
        }
    }
}

// MARK: - Popover Resize Handle

struct PopoverResizeGrip: NSViewRepresentable {
    let currentHeight: CGFloat
    let minHeight: CGFloat
    let maxHeight: CGFloat
    let defaultHeight: CGFloat
    let onWindowLimitChange: (CGFloat) -> Void
    let onResize: (CGFloat) -> Void
    let onCommit: (CGFloat) -> Void

    func makeNSView(context: Context) -> ResizeGripNSView {
        let view = ResizeGripNSView()
        update(view)
        return view
    }

    func updateNSView(_ nsView: ResizeGripNSView, context: Context) {
        update(nsView)
    }

    private func update(_ view: ResizeGripNSView) {
        view.currentHeight = currentHeight
        view.minHeight = minHeight
        view.maxHeight = maxHeight
        view.defaultHeight = defaultHeight
        view.onWindowLimitChange = onWindowLimitChange
        view.onResize = onResize
        view.onCommit = onCommit
    }

    final class ResizeGripNSView: NSView {
        var currentHeight: CGFloat = 440
        var minHeight: CGFloat = 320
        var maxHeight: CGFloat = 800
        var defaultHeight: CGFloat = 440
        var onWindowLimitChange: ((CGFloat) -> Void)?
        var onResize: ((CGFloat) -> Void)?
        var onCommit: ((CGFloat) -> Void)?

        private var isHovered = false {
            didSet { needsDisplay = true }
        }
        private var trackingArea: NSTrackingArea?
        private nonisolated(unsafe) var windowObservers: [NSObjectProtocol] = []
        private var dragStartMouseY: CGFloat?
        private var dragStartHeight: CGFloat?
        private var lastAppliedHeight: CGFloat?

        override var isFlipped: Bool { true }

        deinit {
            for observer in windowObservers {
                NotificationCenter.default.removeObserver(observer)
            }
        }

        private func removeWindowObservers() {
            for observer in windowObservers {
                NotificationCenter.default.removeObserver(observer)
            }
            windowObservers.removeAll()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeWindowObservers()
            if let popoverWindow = window {
                let nc = NotificationCenter.default
                windowObservers.append(nc.addObserver(
                    forName: NSWindow.didChangeScreenNotification,
                    object: popoverWindow,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.reportAvailableWindowHeight()
                    }
                })
                if let parentWindow = popoverWindow.parent {
                    windowObservers.append(nc.addObserver(
                        forName: NSWindow.didResizeNotification,
                        object: parentWindow,
                        queue: .main
                    ) { [weak self] _ in
                        MainActor.assumeIsolated {
                            self?.reportAvailableWindowHeight()
                        }
                    })
                }
                reportAvailableWindowHeight()
            }
        }

        func reportAvailableWindowHeight() {
            guard let popoverWindow = window else { return }
            let screenTop = (popoverWindow.screen ?? NSScreen.main)?.visibleFrame.maxY ?? 1000
            let parentTop = popoverWindow.parent?.frame.maxY ?? screenTop
            // Keep the popover strictly inside the parent window & screen above the bottom control bar
            // so NSPopover never flips sideways out of the frame.
            let upperCeiling = min(parentTop - 44, screenTop - 24)
            let available = max(upperCeiling - popoverWindow.frame.minY - 32, minHeight)
            DispatchQueue.main.async { [weak self] in
                self?.onWindowLimitChange?(available)
            }
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let existing = trackingArea {
                removeTrackingArea(existing)
            }
            let area = NSTrackingArea(
                rect: bounds,
                options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
        }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .resizeUpDown)
        }

        override func mouseEntered(with event: NSEvent) {
            isHovered = true
        }

        override func mouseExited(with event: NSEvent) {
            isHovered = false
        }

        override func draw(_ dirtyRect: NSRect) {
            let pillWidth: CGFloat = 36
            let pillHeight: CGFloat = 3.5
            let pillRect = NSRect(
                x: (bounds.width - pillWidth) * 0.5,
                y: (bounds.height - pillHeight) * 0.5 + 1.5,
                width: pillWidth,
                height: pillHeight
            )
            let path = NSBezierPath(roundedRect: pillRect, xRadius: pillHeight * 0.5, yRadius: pillHeight * 0.5)
            NSColor.secondaryLabelColor.withAlphaComponent(isHovered ? 0.65 : 0.28).setFill()
            path.fill()
        }

        override func mouseDown(with event: NSEvent) {
            reportAvailableWindowHeight()
            if event.clickCount == 2 {
                let reset = min(max(defaultHeight, minHeight), maxHeight)
                onCommit?(reset)
                return
            }
            dragStartMouseY = NSEvent.mouseLocation.y
            dragStartHeight = currentHeight
            lastAppliedHeight = currentHeight
        }

        override func mouseDragged(with event: NSEvent) {
            guard let startY = dragStartMouseY, let startH = dragStartHeight else { return }
            let deltaY = NSEvent.mouseLocation.y - startY
            let clamped = min(max(startH + deltaY, minHeight), maxHeight)
            lastAppliedHeight = clamped
            onResize?(clamped)
        }

        override func mouseUp(with event: NSEvent) {
            if let finalHeight = lastAppliedHeight {
                onCommit?(finalHeight)
            }
            dragStartMouseY = nil
            dragStartHeight = nil
            lastAppliedHeight = nil
        }
    }
}

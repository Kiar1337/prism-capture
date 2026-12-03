import AppKit
import SwiftUI

// MARK: - Adaptive macOS 26+ Liquid Glass Modifiers

struct LiquidGlassHUDModifier: ViewModifier {
    var cornerRadius: CGFloat = 12
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(macOS 26.0, *) {
            content
                .background(DesignSurfaceTokens.recessedFill(for: colorScheme), in: shape)
                .glassEffect(.regular, in: shape)
                .overlay(
                    shape.strokeBorder(DesignSurfaceTokens.recessedBorder(for: colorScheme), lineWidth: 1)
                )
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .background(DesignSurfaceTokens.recessedFill(for: colorScheme), in: shape)
                .overlay(
                    shape.strokeBorder(DesignSurfaceTokens.recessedBorder(for: colorScheme), lineWidth: 1)
                )
        }
    }
}

struct LiquidGlassCardModifier: ViewModifier {
    var cornerRadius: CGFloat = 22

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        } else {
            content
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(.primary.opacity(0.14), lineWidth: 1)
                )
        }
    }
}

struct LiquidGlassCapsuleModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
                .glassEffect(.regular.interactive(), in: Capsule())
        } else {
            content
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(.white.opacity(0.16), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.35), radius: 18, y: 8)
        }
    }
}

struct AdaptiveGlassContainer<Content: View>: View {
    var spacing: CGFloat = 20
    @ViewBuilder let content: Content

    var body: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content
            }
        } else {
            content
        }
    }
}

// MARK: - Unified Design Surface Contrast Tokens

enum DesignSurfaceTokens {
    /// Level 1 section card fill (used identically across Audio, Display, Effects, and Capture popovers).
    static func sectionFill(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color.black.opacity(0.28) : Color.white.opacity(0.56)
    }

    static func sectionBorder(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color.white.opacity(0.13) : Color.black.opacity(0.10)
    }

    /// Level 2 recessed row / field / segmented-track fill.
    static func recessedFill(for colorScheme: ColorScheme, isEnabled: Bool = true) -> Color {
        if colorScheme == .dark {
            return isEnabled ? Color.black.opacity(0.44) : Color.black.opacity(0.24)
        } else {
            return isEnabled ? Color.white.opacity(0.80) : Color.white.opacity(0.46)
        }
    }

    static func recessedBorder(for colorScheme: ColorScheme, isEnabled: Bool = true) -> Color {
        colorScheme == .dark
            ? Color.white.opacity(isEnabled ? 0.16 : 0.08)
            : Color.black.opacity(isEnabled ? 0.12 : 0.06)
    }

    /// High-contrast secondary text tuned for Liquid Glass & recessed dark/light surfaces.
    static func secondaryText(for colorScheme: ColorScheme) -> Color {
        Color.primary.opacity(colorScheme == .dark ? 0.80 : 0.74)
    }

    /// Crisp subtle text for tick marks, hints, and compact annotations.
    static func subtleText(for colorScheme: ColorScheme) -> Color {
        Color.primary.opacity(colorScheme == .dark ? 0.68 : 0.64)
    }
}

struct PopoverSectionCard<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    var spacing: CGFloat = 10
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            content
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            DesignSurfaceTokens.sectionFill(for: colorScheme),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(DesignSurfaceTokens.sectionBorder(for: colorScheme), lineWidth: 1)
        )
    }
}

struct RecessedFieldSurfaceModifier: ViewModifier {
    var cornerRadius: CGFloat = 8
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .background(
                DesignSurfaceTokens.recessedFill(for: colorScheme),
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(DesignSurfaceTokens.recessedBorder(for: colorScheme), lineWidth: 1)
            )
    }
}

// MARK: - Scroll Edge Fades

private struct VerticalScrollFadeModifier: ViewModifier {
    let topFade: CGFloat
    let bottomFade: CGFloat

    func body(content: Content) -> some View {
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
    }
}

private struct HorizontalScrollFadeModifier: ViewModifier {
    let leadingFade: CGFloat
    let trailingFade: CGFloat

    func body(content: Content) -> some View {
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

    @State private var measuredHeight: CGFloat = 0
    @State private var scrollOffset: CGFloat = 0
    @State private var isHoveringScrollbar = false
    @State private var isScrolling = false
    @State private var scrollHideTask: Task<Void, Never>?
    @State private var scrollController = PopoverScrollController()

    private var needsScroll: Bool {
        measuredHeight > maxHeight + 0.5
    }

    private var viewportHeight: CGFloat {
        measuredHeight > 0 ? min(measuredHeight, maxHeight) : maxHeight
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            content
                .padding(.top, needsScroll ? overflowTopPadding : 0)
                .padding(.bottom, needsScroll ? overflowBottomPadding : 0)
                .background(
                    ScrollOverlayObserver(
                        controller: scrollController,
                        onScrollChange: { docHeight, viewHeight, offset in
                            if abs(docHeight - measuredHeight) > 0.5 {
                                let wasUnmeasured = measuredHeight < 1
                                measuredHeight = docHeight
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
        .scrollIndicators(.never)
        .scrollDisabled(!needsScroll)
        .verticalScrollFade(
            top: needsScroll ? topFade : 0,
            bottom: needsScroll ? bottomFade : 0
        )
        .frame(height: measuredHeight > 0 ? min(measuredHeight, maxHeight) : nil)
        .frame(maxHeight: maxHeight)
        .overlay(alignment: .trailing) {
            if showsIndicators && needsScroll {
                LiquidOverlayScrollbar(
                    contentHeight: measuredHeight,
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
                    .opacity(showThumb ? 1 : 0)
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

struct ListRowHighlightModifier: ViewModifier {
    var cornerRadius: CGFloat = 8
    var isSelected: Bool = false
    var isEnabled: Bool = true
    var selectedBorderOpacity: Double = 0
    var accent: Color = .accentColor

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    private var fillColor: Color {
        guard isEnabled else { return .clear }
        if isSelected {
            return accent.opacity(colorScheme == .dark ? 0.18 : 0.13)
        }
        if isHovered {
            return Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.06)
        }
        return .clear
    }

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(fillColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        (isSelected && selectedBorderOpacity > 0)
                            ? accent.opacity(selectedBorderOpacity)
                            : .clear,
                        lineWidth: 1
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .onHover { hovering in
                withAnimation(.easeInOut(duration: 0.12)) {
                    isHovered = hovering
                }
            }
    }
}

// MARK: - High-Contrast Selectable Surface (Recessed Dark/Light Row + Crisp Accent Rim)

struct SelectableCardSurfaceModifier: ViewModifier {
    var cornerRadius: CGFloat = 12
    var isSelected: Bool = false
    var isEnabled: Bool = true
    var accent: Color = .accentColor

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    private var baseFill: Color {
        DesignSurfaceTokens.recessedFill(for: colorScheme, isEnabled: isEnabled)
    }

    private var fillOverlay: Color {
        if !isEnabled { return .clear }
        if isSelected { return accent.opacity(colorScheme == .dark ? 0.16 : 0.12) }
        if isHovered { return accent.opacity(colorScheme == .dark ? 0.09 : 0.07) }
        return .clear
    }

    private var borderColor: Color {
        if isSelected {
            return accent.opacity(0.95)
        }
        if isEnabled && isHovered {
            return accent.opacity(0.60)
        }
        return DesignSurfaceTokens.recessedBorder(for: colorScheme, isEnabled: isEnabled)
    }

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background {
                ZStack {
                    shape.fill(baseFill)
                    shape.fill(fillOverlay)
                }
            }
            .overlay(
                shape.strokeBorder(borderColor, lineWidth: isSelected ? 1.5 : 1)
            )
            .contentShape(shape)
            .onHover { hovering in
                withAnimation(.easeInOut(duration: 0.12)) {
                    isHovered = hovering
                }
            }
    }
}

// MARK: - Native Glass Button Extension

extension View {
    @ViewBuilder
    func adaptiveGlassButton(prominent: Bool = false, tint: Color = .accentColor) -> some View {
        if #available(macOS 26.0, *) {
            if prominent {
                self.buttonStyle(.glassProminent).tint(tint)
            } else {
                self.buttonStyle(.glass)
            }
        } else {
            if prominent {
                self.buttonStyle(.borderedProminent).tint(tint)
            } else {
                self.buttonStyle(.bordered)
            }
        }
    }
}

// MARK: - Single Contrasted Capsule Pill Button Style

struct ContrastedCapsulePillStyle: ButtonStyle {
    var isActive: Bool = false
    var horizontalPadding: CGFloat = 10
    var verticalPadding: CGFloat = 4
    var usesGlassEffect: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        BodyView(
            configuration: configuration,
            isActive: isActive,
            horizontalPadding: horizontalPadding,
            verticalPadding: verticalPadding,
            usesGlassEffect: usesGlassEffect
        )
    }

    private struct BodyView: View {
        let configuration: Configuration
        let isActive: Bool
        let horizontalPadding: CGFloat
        let verticalPadding: CGFloat
        let usesGlassEffect: Bool

        @Environment(\.colorScheme) private var colorScheme
        @State private var isHovered = false

        private var fillOverlay: Color {
            if configuration.isPressed { return Color.primary.opacity(0.10) }
            if isActive { return Color.accentColor.opacity(colorScheme == .dark ? 0.18 : 0.14) }
            if isHovered { return Color.accentColor.opacity(colorScheme == .dark ? 0.09 : 0.07) }
            return .clear
        }

        private var borderColor: Color {
            if isActive { return Color.accentColor.opacity(0.88) }
            if isHovered { return Color.accentColor.opacity(0.55) }
            return DesignSurfaceTokens.recessedBorder(for: colorScheme)
        }

        var body: some View {
            let pillContent = configuration.label
                .padding(.horizontal, horizontalPadding)
                .padding(.vertical, verticalPadding)

            Group {
                if #available(macOS 26.0, *), usesGlassEffect {
                    let activeTint: Color? = {
                        if configuration.isPressed { return Color.primary.opacity(0.14) }
                        if isActive { return Color.accentColor.opacity(colorScheme == .dark ? 0.34 : 0.24) }
                        if isHovered { return Color.accentColor.opacity(colorScheme == .dark ? 0.14 : 0.10) }
                        return nil
                    }()
                    pillContent
                        .background(
                            DesignSurfaceTokens.recessedFill(for: colorScheme).opacity(0.56),
                            in: Capsule()
                        )
                        .glassEffect(
                            activeTint.map { .regular.tint($0).interactive() } ?? .regular.interactive(),
                            in: Capsule()
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(borderColor, lineWidth: isActive ? 1.25 : 1)
                        )
                } else {
                    pillContent
                        .background {
                            ZStack {
                                Capsule().fill(DesignSurfaceTokens.recessedFill(for: colorScheme))
                                Capsule().fill(fillOverlay)
                            }
                        }
                        .overlay(
                            Capsule()
                                .strokeBorder(borderColor, lineWidth: isActive ? 1.25 : 1)
                        )
                }
            }
            .contentShape(Capsule())
            .scaleEffect(configuration.isPressed ? 0.97 : 1.0)
            .onHover { hovering in
                withAnimation(.easeInOut(duration: 0.12)) {
                    isHovered = hovering
                }
            }
        }
    }
}

// MARK: - Unified Dropdown Picker (Right-Aligned Checkmark + Rounded Highlight)

struct DropdownMenuOption<Value: Hashable>: Identifiable {
    let value: Value
    let title: String
    var showDividerBefore: Bool = false

    var id: Value { value }
}

struct RecessedDropdownMenu<Value: Hashable>: View {
    let title: String
    let options: [DropdownMenuOption<Value>]
    @Binding var selection: Value
    @Binding var isExpanded: Bool
    var onExpand: (() -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    let opening = !isExpanded
                    if opening { onExpand?() }
                    isExpanded = opening
                }
            } label: {
                HStack(spacing: 8) {
                    Text(title)
                        .font(.callout)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 6)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2)
                        .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .modifier(SelectableCardSurfaceModifier(cornerRadius: 8, isSelected: isExpanded))
            }
            .buttonStyle(.plain)

            if isExpanded {
                AdaptiveScrollContainer(
                    maxHeight: 165,
                    topFade: 14,
                    bottomFade: 16,
                    overflowTopPadding: 8,
                    overflowBottomPadding: 10
                ) {
                    VStack(spacing: 2) {
                        ForEach(options) { option in
                            if option.showDividerBefore {
                                Divider()
                                    .padding(.vertical, 3)
                                    .padding(.horizontal, 6)
                            }
                            let isSelected = (selection == option.value)
                            Button {
                                selection = option.value
                                withAnimation(.easeInOut(duration: 0.14)) {
                                    isExpanded = false
                                }
                            } label: {
                                HStack(spacing: 8) {
                                    Text(option.title)
                                        .font(.callout.weight(isSelected ? .semibold : .regular))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)

                                    Spacer(minLength: 8)

                                    if isSelected {
                                        Image(systemName: "checkmark")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .modifier(ListRowHighlightModifier(cornerRadius: 8, isSelected: isSelected))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(4)
                }
                .modifier(RecessedFieldSurfaceModifier(cornerRadius: 9))
                .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
            }
        }
    }
}

// MARK: - Smooth Sliding Segmented Control

struct AnimatedSegmentedControl<Option: Identifiable & Hashable>: View {
    let options: [Option]
    @Binding var selection: Option
    var accent: Color = .accentColor
    var useCapsule: Bool = false
    var useGlassTrack: Bool = false
    let label: (Option) -> String

    @Environment(\.colorScheme) private var colorScheme

    private var selectedIndex: Int? {
        options.firstIndex(of: selection)
    }

    private var trackRadius: CGFloat {
        useCapsule ? 99 : 10
    }

    private var thumbRadius: CGFloat {
        useCapsule ? 99 : 7
    }

    var body: some View {
        let trackShape = RoundedRectangle(cornerRadius: trackRadius, style: .continuous)
        let thumbShape = RoundedRectangle(cornerRadius: thumbRadius, style: .continuous)

        let segments = HStack(spacing: 2) {
            ForEach(options) { option in
                let isSelected = (selection == option)
                Button {
                    selection = option
                } label: {
                    Text(label(option))
                        .font(.caption.weight(isSelected ? .semibold : .medium))
                        .foregroundStyle(
                            isSelected
                                ? AnyShapeStyle(.primary)
                                : AnyShapeStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                        )
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .background(alignment: .leading) {
            GeometryReader { geo in
                let count = max(1, options.count)
                let totalSpacing = CGFloat(max(0, count - 1)) * 2
                let segmentWidth = max(0, (geo.size.width - totalSpacing) / CGFloat(count))
                if let selectedIndex {
                    thumbShape
                        .fill(accent.opacity(colorScheme == .dark ? 0.34 : 0.24))
                        .overlay(
                            thumbShape
                                .strokeBorder(accent.opacity(0.90), lineWidth: 1)
                        )
                        .frame(width: segmentWidth, height: geo.size.height)
                        .offset(x: CGFloat(selectedIndex) * (segmentWidth + 2))
                        .animation(.spring(response: 0.25, dampingFraction: 0.84), value: selectedIndex)
                }
            }
        }
        .padding(3)

        Group {
            if #available(macOS 26.0, *), useGlassTrack {
                segments
                    .background(
                        DesignSurfaceTokens.recessedFill(for: colorScheme).opacity(0.55),
                        in: trackShape
                    )
                    .glassEffect(.regular, in: trackShape)
                    .overlay(
                        trackShape.strokeBorder(DesignSurfaceTokens.recessedBorder(for: colorScheme), lineWidth: 1)
                    )
            } else {
                segments
                    .background(
                        DesignSurfaceTokens.recessedFill(for: colorScheme),
                        in: trackShape
                    )
                    .overlay(
                        trackShape.strokeBorder(DesignSurfaceTokens.recessedBorder(for: colorScheme), lineWidth: 1)
                    )
            }
        }
        .geometryGroup()
    }
}

// MARK: - Click-to-Edit Numeric Field (Prevents AppKit Auto-Selection on Popover Open)

struct EditableNumberPill: View {
    @Binding var value: Int
    let range: ClosedRange<Int>
    let unit: String
    var numberWidth: CGFloat = 38

    @State private var isEditing = false
    @State private var draftText = ""
    @FocusState private var isFocused: Bool
    @State private var isHovered = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 4) {
            if isEditing {
                TextField("", text: $draftText)
                    .textFieldStyle(.plain)
                    .multilineTextAlignment(.trailing)
                    .font(.callout.monospacedDigit())
                    .frame(width: numberWidth)
                    .focused($isFocused)
                    .onSubmit { commitDraft() }
                    .onExitCommand { cancelDraft() }
                    .onChange(of: isFocused) { _, focused in
                        if !focused {
                            commitDraft()
                        }
                    }
            } else {
                Text("\(value)")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.primary)
                    .frame(minWidth: numberWidth, alignment: .trailing)
            }

            Text(unit)
                .font(.caption)
                .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(
            DesignSurfaceTokens.recessedFill(for: colorScheme),
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(
                    (isEditing || isHovered)
                        ? Color.accentColor.opacity(isEditing ? 0.90 : 0.55)
                        : DesignSurfaceTokens.recessedBorder(for: colorScheme),
                    lineWidth: isEditing ? 1.25 : 1
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
        .onTapGesture {
            guard !isEditing else { return }
            draftText = "\(value)"
            isEditing = true
            DispatchQueue.main.async {
                isFocused = true
            }
        }
        .onChange(of: value) { _, newValue in
            if isEditing {
                isEditing = false
                isFocused = false
            }
            draftText = "\(newValue)"
        }
    }

    private func commitDraft() {
        let trimmed = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let parsed = Int(trimmed) {
            value = min(max(parsed, range.lowerBound), range.upperBound)
        }
        isEditing = false
        isFocused = false
    }

    private func cancelDraft() {
        isEditing = false
        isFocused = false
    }
}

// MARK: - Shared Video Format Grouping & Goal Filtering

enum FormatFilterGoal: String, CaseIterable, Identifiable {
    case all = "All"
    case lowestLatency = "Lowest Latency"
    case bestQuality = "Best Quality"
    case lowBandwidth = "Low Bandwidth"

    var id: String { rawValue }

    var tooltip: String {
        switch self {
        case .all:
            return "Show all capture formats grouped by pixel encoding"
        case .lowestLatency:
            return "High-FPS uncompressed formats for minimal capture delay"
        case .bestQuality:
            return "Highest-resolution uncompressed formats sorted by fidelity"
        case .lowBandwidth:
            return "Compressed or lower-bitrate modes for USB 2.0 hubs and cables"
        }
    }
}

struct FormatCodecGroup: Identifiable {
    let label: String
    let isCompressed: Bool
    let formats: [VideoFormatOption]

    var id: String { label }
    var headerTitle: String {
        isCompressed ? "\(label) • Compressed" : "\(label) • Uncompressed"
    }
}

enum FormatCatalogHelper {
    static func formatsMatching(_ goal: FormatFilterGoal, in formats: [VideoFormatOption]) -> [VideoFormatOption] {
        switch goal {
        case .all:
            return formats
        case .lowestLatency:
            let peakFPS = formats.map(\.maxFPS).max() ?? 60
            let highFPSTarget = peakFPS >= 59.0 ? 59.0 : (peakFPS * 0.9)
            let nativeHighFPS = formats.filter { $0.isPreferredUncompressed && $0.maxFPS >= highFPSTarget }
            let list = nativeHighFPS.isEmpty ? formats.filter { $0.maxFPS >= highFPSTarget } : nativeHighFPS
            return list.sorted { lhs, rhs in
                if abs(lhs.maxFPS - rhs.maxFPS) > 0.1 { return lhs.maxFPS > rhs.maxFPS }
                return Int64(lhs.width) * Int64(lhs.height) > Int64(rhs.width) * Int64(rhs.height)
            }
        case .bestQuality:
            let uncompressed = formats.filter { $0.isPreferredUncompressed }
            let list = uncompressed.isEmpty ? formats : uncompressed
            return list.sorted { lhs, rhs in
                let lp = Int64(lhs.width) * Int64(lhs.height)
                let rp = Int64(rhs.width) * Int64(rhs.height)
                if lp != rp { return lp > rp }
                return lhs.maxFPS > rhs.maxFPS
            }
        case .lowBandwidth:
            return formats.filter {
                $0.isDecompressedFromCompressed || $0.estimatedBandwidthMbps <= 350.0
            }
        }
    }

    static func availableGoals(for formats: [VideoFormatOption]) -> [FormatFilterGoal] {
        FormatFilterGoal.allCases.filter { goal in
            goal == .all || !formatsMatching(goal, in: formats).isEmpty
        }
    }

    static func groupedFormats(for formats: [VideoFormatOption], goal: FormatFilterGoal) -> [FormatCodecGroup] {
        let matching = formatsMatching(goal, in: formats)
        var order: [String] = []
        var buckets: [String: [VideoFormatOption]] = [:]
        var compressedFlags: [String: Bool] = [:]

        for fmt in matching {
            let key = fmt.codecOrPixelLabel
            if buckets[key] == nil {
                order.append(key)
                buckets[key] = []
                compressedFlags[key] = fmt.isDecompressedFromCompressed
            }
            buckets[key]?.append(fmt)
        }

        let sortedKeys = order.sorted { lhs, rhs in
            let lComp = compressedFlags[lhs] ?? false
            let rComp = compressedFlags[rhs] ?? false
            if lComp != rComp { return !lComp && rComp }
            return false
        }

        return sortedKeys.map { key in
            FormatCodecGroup(
                label: key,
                isCompressed: compressedFlags[key] ?? false,
                formats: buckets[key] ?? []
            )
        }
    }
}

struct FormatSelectorListView: View {
    let formats: [VideoFormatOption]
    let selectedFormatID: String?
    @Binding var selectedGoal: FormatFilterGoal
    var maxScrollHeight: CGFloat = 240
    let onSelectFormat: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let goals = FormatCatalogHelper.availableGoals(for: formats)
        let groups = FormatCatalogHelper.groupedFormats(for: formats, goal: selectedGoal)

        VStack(alignment: .leading, spacing: 6) {
            if goals.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(goals) { goal in
                            let isActive = (selectedGoal == goal)
                            Button {
                                selectedGoal = goal
                            } label: {
                                Text(goal.rawValue)
                                    .font(.caption.weight(isActive ? .semibold : .medium))
                                    .foregroundStyle(
                                        isActive
                                            ? AnyShapeStyle(.primary)
                                            : AnyShapeStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                                    )
                            }
                            .buttonStyle(
                                ContrastedCapsulePillStyle(
                                    isActive: isActive,
                                    horizontalPadding: 10,
                                    verticalPadding: 5
                                )
                            )
                            .help(goal.tooltip)
                        }
                    }
                    .padding(.leading, 12)
                    .padding(.trailing, 16)
                    .padding(.vertical, 3)
                }
                .horizontalScrollFade(leading: 10, trailing: 16)
                .padding(.horizontal, -12)
            }

            AdaptiveScrollContainer(
                maxHeight: maxScrollHeight,
                topFade: 16,
                bottomFade: 18,
                overflowTopPadding: 12,
                overflowBottomPadding: 14
            ) {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(groups) { group in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(group.headerTitle.uppercased())
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                                .padding(.horizontal, 8)
                                .padding(.bottom, 2)

                            ForEach(group.formats) { format in
                                let isSelected = (format.id == selectedFormatID)
                                Button {
                                    onSelectFormat(format.id)
                                } label: {
                                    HStack(spacing: 8) {
                                        Text("\(format.resolutionLabel) • \(format.fpsLabel) fps")
                                            .font(.callout.monospacedDigit().weight(isSelected ? .semibold : .regular))
                                            .foregroundStyle(.primary)

                                        Spacer()

                                        if isSelected {
                                            Image(systemName: "checkmark")
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(Color.accentColor)
                                        }
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .modifier(
                                        ListRowHighlightModifier(
                                            cornerRadius: 8,
                                            isSelected: isSelected
                                        )
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(.top, 4)
                .padding(.bottom, 2)
                .padding(.trailing, 16)
            }
            .padding(.trailing, -16)
        }
    }
}

struct FormatPopoverContent: View {
    let formats: [VideoFormatOption]
    let selectedFormatID: String?
    @Binding var selectedGoal: FormatFilterGoal
    var maxScrollHeight: CGFloat = 260
    var bottleneckStatusMessage: String? = nil
    let onSelectFormat: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Video Format")
                    .font(.headline)
                Spacer()
                if let active = formats.first(where: { $0.id == selectedFormatID }) {
                    Text(active.codecOrPixelLabel)
                        .font(.caption2.bold())
                        .foregroundStyle(active.isPreferredUncompressed ? Color.green : Color.accentColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(
                            (active.isPreferredUncompressed ? Color.green : Color.accentColor).opacity(0.16),
                            in: Capsule()
                        )
                }
            }

            FormatSelectorListView(
                formats: formats,
                selectedFormatID: selectedFormatID,
                selectedGoal: $selectedGoal,
                maxScrollHeight: maxScrollHeight,
                onSelectFormat: onSelectFormat
            )

            if let notice = bottleneckStatusMessage {
                HStack(spacing: 6) {
                    Image(systemName: "bolt.horizontal.circle.fill")
                        .foregroundStyle(.orange)
                    Text(notice)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
                .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }
}

// MARK: - Recording Folder & Scrollable Steppers

enum RecordingDirectoryActions {
    @MainActor
    static func choose(initialDirectory: URL, onSelect: @escaping @MainActor (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Select Folder"
        panel.directoryURL = initialDirectory
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                onSelect(url)
            }
        }
    }

    @MainActor
    static func openInFinder(_ directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(directory)
    }
}

/// Compact recessed numeric stepper with up/down arrow buttons and hover scroll-wheel / Magic Mouse fine-tuning.
struct ScrollablePercentageStepper: View {
    let axisLabel: String
    @Binding var value: Float
    var range: ClosedRange<Float> = 0.0...0.15
    var buttonStep: Float = 0.002
    var scrollStep: Float = 0.001

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false
    @State private var scrollAccumulator: CGFloat = 0
    @State private var scrollMonitor: Any?

    private var isActive: Bool {
        value > 0.0005
    }

    var body: some View {
        HStack(spacing: 6) {
            Text(axisLabel)
                .font(.caption.weight(.semibold))
                .foregroundStyle(
                    isActive
                        ? AnyShapeStyle(Color.accentColor)
                        : AnyShapeStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                )
                .frame(width: 14, alignment: .leading)

            Text(String(format: "%.1f%%", value * 100))
                .font(.caption.monospacedDigit().weight(isActive ? .semibold : .regular))
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .trailing)

            VStack(spacing: 0) {
                Button {
                    adjust(by: buttonStep)
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 8, weight: .bold))
                        .frame(width: 18, height: 11)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(
                    value >= range.upperBound - 0.0001
                        ? DesignSurfaceTokens.subtleText(for: colorScheme).opacity(0.45)
                        : DesignSurfaceTokens.secondaryText(for: colorScheme)
                )
                .disabled(value >= range.upperBound - 0.0001)
                .accessibilityLabel("Increase \(axisLabel) overscan")

                Button {
                    adjust(by: -buttonStep)
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .frame(width: 18, height: 11)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(
                    value <= range.lowerBound + 0.0001
                        ? DesignSurfaceTokens.subtleText(for: colorScheme).opacity(0.45)
                        : DesignSurfaceTokens.secondaryText(for: colorScheme)
                )
                .disabled(value <= range.lowerBound + 0.0001)
                .accessibilityLabel("Decrease \(axisLabel) overscan")
            }
        }
        .padding(.leading, 9)
        .padding(.trailing, 5)
        .padding(.vertical, 3)
        .modifier(RecessedFieldSurfaceModifier(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    isHovered ? Color.accentColor.opacity(0.45) : .clear,
                    lineWidth: 1
                )
        )
        .onHover { hovering in
            isHovered = hovering
            if hovering {
                installScrollMonitor()
            } else {
                removeScrollMonitor()
            }
        }
        .onDisappear {
            removeScrollMonitor()
        }
    }

    private func adjust(by delta: Float) {
        let clamped = min(max(value + delta, range.lowerBound), range.upperBound)
        let rounded = (clamped * 1000).rounded() / 1000
        if abs(rounded - value) > 0.0001 {
            value = rounded
        }
    }

    private func installScrollMonitor() {
        guard scrollMonitor == nil else { return }
        scrollAccumulator = 0
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            guard isHovered else { return event }
            let rawDY = event.scrollingDeltaY
            guard abs(rawDY) > 0.001 else { return nil }
            // Normalize so physical upward finger/wheel motion always increases the value
            let dy = event.isDirectionInvertedFromDevice ? -rawDY : rawDY
            if event.hasPreciseScrollingDeltas {
                // Magic Mouse / trackpad smooth scroll: 1 fine 0.1% step per ~4pt of vertical travel
                scrollAccumulator += dy
                let threshold: CGFloat = 4.0
                if abs(scrollAccumulator) >= threshold {
                    let ticks = Int(scrollAccumulator / threshold)
                    scrollAccumulator -= CGFloat(ticks) * threshold
                    adjust(by: Float(ticks) * scrollStep)
                }
            } else {
                // Traditional notched scroll wheel: 1 fine 0.1% step per notch
                adjust(by: dy > 0 ? scrollStep : -scrollStep)
            }
            return nil
        }
    }

    private func removeScrollMonitor() {
        if let monitor = scrollMonitor {
            NSEvent.removeMonitor(monitor)
            scrollMonitor = nil
        }
        scrollAccumulator = 0
    }
}

/// Compact recessed integer stepper (e.g. milliseconds) with up/down arrows and scroll-wheel / Magic Mouse fine-tuning.
struct ScrollableIntStepper: View {
    @Binding var value: Int
    var range: ClosedRange<Int> = 0...250
    var unit: String = "ms"
    var buttonStep: Int = 5
    var scrollStep: Int = 1

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false
    @State private var scrollAccumulator: CGFloat = 0
    @State private var scrollMonitor: Any?

    private var isActive: Bool {
        value > range.lowerBound
    }

    var body: some View {
        HStack(spacing: 6) {
            Text(isActive ? "+\(value) \(unit)" : "\(value) \(unit)")
                .font(.caption.monospacedDigit().weight(isActive ? .semibold : .regular))
                .foregroundStyle(isActive ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.primary))
                .frame(minWidth: 52, alignment: .trailing)

            VStack(spacing: 0) {
                Button {
                    adjust(by: buttonStep)
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 8, weight: .bold))
                        .frame(width: 18, height: 11)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(
                    value >= range.upperBound
                        ? DesignSurfaceTokens.subtleText(for: colorScheme).opacity(0.45)
                        : DesignSurfaceTokens.secondaryText(for: colorScheme)
                )
                .disabled(value >= range.upperBound)
                .accessibilityLabel("Increase delay")

                Button {
                    adjust(by: -buttonStep)
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .frame(width: 18, height: 11)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(
                    value <= range.lowerBound
                        ? DesignSurfaceTokens.subtleText(for: colorScheme).opacity(0.45)
                        : DesignSurfaceTokens.secondaryText(for: colorScheme)
                )
                .disabled(value <= range.lowerBound)
                .accessibilityLabel("Decrease delay")
            }
        }
        .padding(.leading, 9)
        .padding(.trailing, 5)
        .padding(.vertical, 3)
        .modifier(RecessedFieldSurfaceModifier(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    isHovered ? Color.accentColor.opacity(0.45) : .clear,
                    lineWidth: 1
                )
        )
        .onHover { hovering in
            isHovered = hovering
            if hovering {
                installScrollMonitor()
            } else {
                removeScrollMonitor()
            }
        }
        .onDisappear {
            removeScrollMonitor()
        }
    }

    private func adjust(by delta: Int) {
        let clamped = min(max(value + delta, range.lowerBound), range.upperBound)
        if clamped != value {
            value = clamped
        }
    }

    private func installScrollMonitor() {
        guard scrollMonitor == nil else { return }
        scrollAccumulator = 0
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            guard isHovered else { return event }
            let rawDY = event.scrollingDeltaY
            guard abs(rawDY) > 0.001 else { return nil }
            let dy = event.isDirectionInvertedFromDevice ? -rawDY : rawDY
            if event.hasPreciseScrollingDeltas {
                scrollAccumulator += dy
                let threshold: CGFloat = 4.0
                if abs(scrollAccumulator) >= threshold {
                    let ticks = Int(scrollAccumulator / threshold)
                    scrollAccumulator -= CGFloat(ticks) * threshold
                    adjust(by: ticks * scrollStep)
                }
            } else {
                adjust(by: dy > 0 ? scrollStep : -scrollStep)
            }
            return nil
        }
    }

    private func removeScrollMonitor() {
        if let monitor = scrollMonitor {
            NSEvent.removeMonitor(monitor)
            scrollMonitor = nil
        }
        scrollAccumulator = 0
    }
}

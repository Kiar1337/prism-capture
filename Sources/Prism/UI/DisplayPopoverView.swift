import AppKit
import SwiftUI

// MARK: - Display & Latency Popover

struct DisplayPopoverView: View {
    @Bindable var engine: CaptureEngine
    @Binding var display: DisplaySettings
    let suggestedProfileName: String
    let onSaveProfile: (String) -> Void

    private static let defaultPopoverHeight: CGFloat = 440
    private static let minPopoverHeight: CGFloat = 320
    private static let heightStorageKey = "prism.displayPopoverHeight"

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.prismAccent) private var prismAccent
    @State private var popoverHeight: CGFloat = {
        let saved = UserDefaults.standard.double(forKey: DisplayPopoverView.heightStorageKey)
        return saved >= Double(DisplayPopoverView.minPopoverHeight) ? CGFloat(saved) : DisplayPopoverView.defaultPopoverHeight
    }()
    @State private var contentHeight: CGFloat = 0
    @State private var scrollOffset: CGFloat = 0
    @State private var isHoveringScrollbar = false
    @State private var isScrolling = false
    @State private var scrollHideTask: Task<Void, Never>?
    @State private var scrollController = PopoverScrollController()
    @State private var isNamingProfile = false
    @State private var profileName = ""
    @State private var showSavedFeedback = false

    @State private var maxWindowBoundHeight: CGFloat = 680

    private var effectiveViewportHeight: CGFloat {
        let ceiling = maxAllowedHeight
        let clamped = min(max(popoverHeight, Self.minPopoverHeight), ceiling)
        if contentHeight > 1 {
            return min(clamped, contentHeight)
        }
        return clamped
    }

    private var maxAllowedHeight: CGFloat {
        let baseLimit = max(maxWindowBoundHeight, Self.minPopoverHeight)
        if contentHeight > 1 {
            return min(contentHeight, baseLimit)
        }
        return baseLimit
    }

    var body: some View {
        VStack(spacing: 0) {
            PopoverResizeGrip(
                currentHeight: effectiveViewportHeight,
                minHeight: Self.minPopoverHeight,
                maxHeight: maxAllowedHeight,
                defaultHeight: Self.defaultPopoverHeight,
                onWindowLimitChange: { limit in
                    if abs(limit - maxWindowBoundHeight) > 1 {
                        maxWindowBoundHeight = limit
                        if popoverHeight > limit {
                            popoverHeight = limit
                        }
                    }
                },
                onResize: { newHeight in
                    popoverHeight = newHeight
                },
                onCommit: { finalHeight in
                    popoverHeight = finalHeight
                    UserDefaults.standard.set(Double(finalHeight), forKey: Self.heightStorageKey)
                }
            )
            .frame(height: 10)
            .help("Drag up or down to resize popover height (double-click to reset)")

            ScrollView(.vertical, showsIndicators: false) {
                contentBody
                    .background(
                        ScrollOverlayObserver(
                            controller: scrollController,
                            onScrollChange: { docHeight, viewHeight, offset in
                                if abs(docHeight - contentHeight) > 0.5 {
                                    let wasUnmeasured = contentHeight < 1
                                    contentHeight = docHeight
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
            .verticalScrollFade(top: 8, bottom: 16)
            .frame(height: effectiveViewportHeight)
            .overlay(alignment: .trailing) {
                LiquidOverlayScrollbar(
                    contentHeight: contentHeight,
                    viewportHeight: effectiveViewportHeight,
                    scrollOffset: scrollOffset,
                    isScrolling: isScrolling,
                    isHovering: isHoveringScrollbar,
                    controller: scrollController,
                    onDragEnded: { revealScrollbarTemporarily() }
                )
            }
        }
        .frame(minWidth: 355, idealWidth: 370, maxWidth: 390)
        .onDisappear {
            scrollHideTask?.cancel()
            scrollHideTask = nil
        }
    }

    private func revealScrollbarTemporarily() {
        guard contentHeight > effectiveViewportHeight + 2 else { return }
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

    private var contentBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Display & Latency")
                .font(.headline)

            PopoverSectionCard(spacing: 8) {
                let isAnamorphic = (display.aspectRatioOverride == .anamorphic16x9)

                PopoverDropdownRow(
                    label: "Aspect Ratio",
                    title: isAnamorphic ? "Anamorphic" : display.aspectRatioOverride.rawValue,
                    options: AspectRatioOverride.standardCases.map { DropdownMenuOption(value: $0, title: $0.rawValue) },
                    selection: $display.aspectRatioOverride,
                    menuWidth: 158
                )
                .disabled(isAnamorphic)
                .opacity(isAnamorphic ? 0.42 : 1.0)
                .help(
                    isAnamorphic
                        ? "Turn off Anamorphic 4:3 → 16:9 to select a standard aspect ratio"
                        : "Lock frame proportions (4:3 for retro consoles, 16:9 widescreen) or match the capture signal automatically"
                )

                HStack(spacing: 8) {
                    Image(systemName: "crop")
                        .foregroundStyle(
                            isAnamorphic
                                ? AnyShapeStyle(prismAccent)
                                : AnyShapeStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                        )
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Anamorphic 4:3 → 16:9")
                            .font(.callout)
                        Text("Crops 4:3 pillarbox & overscan to 16:9")
                            .font(.caption2)
                            .foregroundStyle(DesignSurfaceTokens.subtleText(for: colorScheme))
                            .lineLimit(1)
                    }
                    Spacer()
                    Toggle(
                        "Anamorphic 4:3 → 16:9",
                        isOn: Binding(
                            get: { isAnamorphic },
                            set: { enabled in
                                withAnimation(.easeInOut(duration: 0.16)) {
                                    display.aspectRatioOverride = enabled ? .anamorphic16x9 : .auto
                                }
                                if enabled && engine.isRunning && display.overscanX < 0.0005 && display.overscanY < 0.0005 {
                                    engine.detectOverscan(for: .anamorphic16x9) { x, y in
                                        engine.lastAutoOverscan = SIMD2<Float>(x, y)
                                        display.overscanX = x
                                        display.overscanY = y
                                    }
                                }
                            }
                        )
                    )
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                }
                .help("Fixes 16:9 anamorphic games captured inside a 4:3-in-16:9 pillarboxed HDMI feed by cropping side bars, auto-detecting black overscan borders, and stretching to 16:9")

                if isAnamorphic {
                    let isAutoActive: Bool = {
                        guard let auto = engine.lastAutoOverscan else { return false }
                        return abs(auto.x - display.overscanX) < 0.0005 && abs(auto.y - display.overscanY) < 0.0005
                    }()

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Text("Overscan Trim")
                                .font(.caption)
                                .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                            Spacer()
                            Button {
                                engine.detectOverscan(for: .anamorphic16x9) { x, y in
                                    engine.lastAutoOverscan = SIMD2<Float>(x, y)
                                    display.overscanX = x
                                    display.overscanY = y
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "viewfinder")
                                    Text("Auto")
                                }
                                .font(.caption2.weight(isAutoActive ? .semibold : .medium))
                                .foregroundStyle(
                                    !engine.isRunning
                                        ? AnyShapeStyle(Color.secondary)
                                        : (isAutoActive
                                            ? AnyShapeStyle(prismAccent)
                                            : AnyShapeStyle(DesignSurfaceTokens.secondaryText(for: colorScheme)))
                                )
                            }
                            .buttonStyle(ContrastedCapsulePillStyle(isActive: isAutoActive, horizontalPadding: 8, verticalPadding: 3))
                            .disabled(!engine.isRunning)
                            .help("Scan the live video frame and automatically trim black borders on all four edges")

                            if display.overscanX > 0.0005 || display.overscanY > 0.0005 {
                                Button("Reset") {
                                    engine.lastAutoOverscan = nil
                                    display.overscanX = 0
                                    display.overscanY = 0
                                }
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                                .buttonStyle(ContrastedCapsulePillStyle(isActive: false, horizontalPadding: 8, verticalPadding: 3))
                                .help("Reset X and Y overscan trim to 0.0%")
                            }
                        }

                        HStack(spacing: 8) {
                            ScrollablePercentageStepper(axisLabel: "X", value: $display.overscanX)
                                .help("Horizontal overscan crop (left & right). Click arrows or scroll with mouse wheel / Magic Mouse to fine-tune")
                            ScrollablePercentageStepper(axisLabel: "Y", value: $display.overscanY)
                                .help("Vertical overscan crop (top & bottom). Click arrows or scroll with mouse wheel / Magic Mouse to fine-tune")
                        }
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }

            PopoverSectionCard(spacing: 8) {
                PopoverDropdownRow(
                    label: "Scaling",
                    title: display.scalingMode.rawValue,
                    options: ScalingMode.allCases.map { DropdownMenuOption(value: $0, title: $0.rawValue) },
                    selection: $display.scalingMode,
                    menuWidth: 158
                )
                .help("Fit keeps the full image visible; Fill zooms to cover the window; Integer locks crisp 1×/2×/3× pixel multiples")

                let metalFXSupported = engine.renderer?.isMetalFXSupported ?? false
                let availableFilters = ScalingFilter.allCases.filter { $0 != .metalFX || metalFXSupported }
                let filterTitle = (display.scalingFilter == .metalFX && !metalFXSupported)
                    ? "Bicubic (MetalFX Unavailable)"
                    : display.scalingFilter.label
                PopoverDropdownRow(
                    label: "Filter",
                    title: filterTitle,
                    options: availableFilters.map { DropdownMenuOption(value: $0, title: $0.label) },
                    selection: $display.scalingFilter,
                    menuWidth: 158
                )
                .help("Bicubic sharpens HD menus, Smooth softens scaled video, Pixel preserves crisp pixel art, and MetalFX uses Apple GPU spatial upscaling (up to 2×) for cleaner edges at higher GPU cost")

                if display.scalingFilter == .metalFX && !metalFXSupported {
                    Text("MetalFX is unavailable on this GPU; falling back to Bicubic.")
                        .font(.caption2)
                        .foregroundStyle(DesignSurfaceTokens.subtleText(for: colorScheme))
                }

                let isPixelFilter = display.scalingFilter == .pixel
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text("Sharpness")
                            .font(.caption)
                            .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                        Spacer()
                        Text(isPixelFilter ? "Off" : (display.sharpness > 0.005 ? "\(Int((display.sharpness * 100).rounded()))%" : "Off"))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle((!isPixelFilter && display.sharpness > 0.005) ? .primary : DesignSurfaceTokens.secondaryText(for: colorScheme))
                            .frame(minWidth: 34, alignment: .trailing)
                    }
                    Slider(value: $display.sharpness, in: 0...1)
                        .frame(maxWidth: .infinity)
                        .transaction { $0.animation = nil }
                        .disabled(isPixelFilter)
                        .opacity(isPixelFilter ? 0.45 : 1.0)
                        .help(isPixelFilter
                              ? "Sharpness is disabled in Pixel mode to preserve exact nearest-neighbor pixels"
                              : "Contrast-adaptive luma sharpening that restores crispness on soft or compressed feeds without edge halos")
                }

                PopoverDropdownRow(
                    label: "Composite Sharpness",
                    title: display.compositeFilter.label,
                    options: CompositeFilterMode.allCases.map { DropdownMenuOption(value: $0, title: $0.label) },
                    selection: $display.compositeFilter,
                    menuWidth: 158
                )
                .help("Recovers crisp luma detail from soft composite or S-Video capture sources without edge ringing")
            }

            PopoverSectionCard(spacing: 8) {
                let isEDRActive = display.colorSpaceMode.isHDR || (display.colorSpaceMode == .auto && engine.isHDRSignalDetected)
                PopoverDropdownRow(
                    label: "Color Space",
                    badge: isEDRActive ? "EDR" : nil,
                    badgeColor: .yellow,
                    title: display.colorSpaceMode.label,
                    options: ColorSpaceMode.allCases.map { DropdownMenuOption(value: $0, title: $0.label) },
                    selection: $display.colorSpaceMode,
                    menuWidth: 158
                )
                .help("Match signal color primaries automatically or force Rec.709, Display P3, or BT.2020 HDR (PQ / HLG)")

                PopoverDropdownRow(
                    label: "Color Range",
                    title: display.colorRangeOverride.label,
                    options: ColorRangeOverride.allCases.map { DropdownMenuOption(value: $0, title: $0.label) },
                    selection: $display.colorRangeOverride,
                    menuWidth: 158
                )
                .help("Match Limited (16–235) console HDMI output or Full (0–255) PC levels to prevent washed-out or crushed blacks")

                PopoverDropdownRow(
                    label: "Deinterlacing",
                    title: display.deinterlaceMode.label,
                    options: DeinterlaceMode.allCases.map { DropdownMenuOption(value: $0, title: $0.label) },
                    selection: $display.deinterlaceMode,
                    menuWidth: 158
                )
                .help("Removes horizontal combing artifacts from 480i/1080i interlaced sources with zero added frame delay")
            }

            PopoverSectionCard {
                HStack(spacing: 8) {
                    Image(systemName: "display.2")
                        .foregroundStyle(
                            display.vsyncEnabled
                                ? AnyShapeStyle(prismAccent)
                                : AnyShapeStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                        )
                    Text("VSync (Tear-Free, +1 Frame)")
                        .font(.callout)
                    Spacer()
                    Toggle("VSync (Tear-Free, +1 Frame)", isOn: $display.vsyncEnabled)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                }
                .help("Syncs frames to your Mac display refresh rate to eliminate screen tearing (adds up to 1 frame of delay)")

                HStack(spacing: 8) {
                    Image(systemName: engine.autoBandwidthAdaptation ? "bolt.badge.clock.fill" : "bolt.slash")
                        .foregroundStyle(
                            engine.autoBandwidthAdaptation
                                ? AnyShapeStyle(prismAccent)
                                : AnyShapeStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                        )
                        .contentTransition(.symbolEffect(.replace))
                    Text("Automatic Latency Compensator")
                        .font(.callout)
                    Spacer()
                    Toggle("Automatic Latency Compensator", isOn: $engine.autoBandwidthAdaptation)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                }
                .help("Watches USB link speed and live frame drops, automatically stepping down capture bandwidth if bottlenecks cause stutter or added delay")

                if let notice = engine.bottleneckStatusMessage {
                    HStack(spacing: 6) {
                        Image(systemName: "bolt.horizontal.circle.fill")
                            .foregroundStyle(.orange)
                        Text(notice)
                            .font(.caption2)
                            .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(8)
                    .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(.orange.opacity(0.28), lineWidth: 0.5)
                    )
                }
            }

            Divider()

            if isNamingProfile {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Configuration Name")
                        .font(.caption)
                        .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                    HStack(spacing: 8) {
                        TextField("e.g. Console 1080p60", text: $profileName)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { commitSaveProfile() }

                        Button("Save") { commitSaveProfile() }
                            .adaptiveGlassButton(prominent: true)
                            .disabled(profileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                        Button {
                            isNamingProfile = false
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Cancel saving configuration")
                        .help("Cancel")
                    }
                }
            } else {
                HStack {
                    Button {
                        profileName = suggestedProfileName
                        isNamingProfile = true
                    } label: {
                        Label("Save Configuration…", systemImage: "bookmark")
                    }
                    .adaptiveGlassButton()
                    .help("Save your current device, resolution, audio gain, display, and filter effects as a quick-launch preset")

                    Spacer()

                    if showSavedFeedback {
                        Label("Saved", systemImage: "checkmark.circle.fill")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.green)
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 16)
    }

    private func commitSaveProfile() {
        let trimmed = profileName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onSaveProfile(trimmed)
        isNamingProfile = false
        showSavedFeedback = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.8))
            showSavedFeedback = false
        }
    }
}

private struct PopoverResizeGrip: NSViewRepresentable {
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

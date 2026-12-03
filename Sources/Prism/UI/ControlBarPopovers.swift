import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Audio Popover

struct AudioPopoverView: View {
    @Bindable var engine: CaptureEngine

    @Environment(\.colorScheme) private var colorScheme
    @State private var showInputDropdown = false
    @State private var showOutputDropdown = false

    private var selectedInputName: String {
        guard let id = engine.selectedAudioDeviceID,
              let dev = engine.audioDevices.first(where: { $0.id == id }) else {
            return "None (Audio Off)"
        }
        return dev.localizedName
    }

    private var selectedOutputName: String {
        guard let id = engine.selectedOutputDeviceID,
              let dev = engine.audioOutputDevices.first(where: { $0.id == id }) else {
            return "System Default (\(engine.defaultAudioOutputName))"
        }
        return dev.localizedName
    }

    private var inputOptions: [DropdownMenuOption<String?>] {
        var options: [DropdownMenuOption<String?>] = [
            DropdownMenuOption(value: nil, title: "None (Audio Off)")
        ]
        for (idx, audio) in engine.audioDevices.enumerated() {
            options.append(
                DropdownMenuOption(
                    value: Optional(audio.id),
                    title: audio.localizedName,
                    showDividerBefore: idx == 0
                )
            )
        }
        return options
    }

    private var outputOptions: [DropdownMenuOption<String?>] {
        var options: [DropdownMenuOption<String?>] = [
            DropdownMenuOption(value: nil, title: "System Default (\(engine.defaultAudioOutputName))")
        ]
        for (idx, output) in engine.audioOutputDevices.enumerated() {
            options.append(
                DropdownMenuOption(
                    value: Optional(output.id),
                    title: output.localizedName,
                    showDividerBefore: idx == 0
                )
            )
        }
        return options
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Audio")
                    .font(.headline)
                Spacer()
                Button {
                    engine.isMuted.toggle()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: engine.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .foregroundStyle(engine.isMuted ? Color.secondary : Color.accentColor)
                        Text(engine.isMuted ? "Muted" : "Live")
                            .foregroundStyle(
                                engine.isMuted
                                    ? AnyShapeStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                                    : AnyShapeStyle(.primary)
                            )
                    }
                    .font(.caption2.weight(.semibold))
                }
                .buttonStyle(
                    ContrastedCapsulePillStyle(
                        isActive: !engine.isMuted,
                        horizontalPadding: 10,
                        verticalPadding: 4
                    )
                )
                .help(engine.isMuted ? "Unmute live audio monitoring (⌘M)" : "Mute live audio monitoring (⌘M)")
            }

            PopoverSectionCard {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Input Device")
                        .font(.caption)
                        .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                    RecessedDropdownMenu(
                        title: selectedInputName,
                        options: inputOptions,
                        selection: Binding(
                            get: { engine.selectedAudioDeviceID },
                            set: { engine.selectAudioDevice(id: $0) }
                        ),
                        isExpanded: $showInputDropdown,
                        onExpand: { showOutputDropdown = false }
                    )
                    .help("Audio input source mixed into live monitoring and video recordings")
                }

                VStack(alignment: .leading, spacing: 5) {
                    Text("Output Device")
                        .font(.caption)
                        .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                    RecessedDropdownMenu(
                        title: selectedOutputName,
                        options: outputOptions,
                        selection: Binding(
                            get: { engine.selectedOutputDeviceID },
                            set: { engine.selectOutputDevice(id: $0) }
                        ),
                        isExpanded: $showOutputDropdown,
                        onExpand: { showInputDropdown = false }
                    )
                    .help("Playback destination for live audio monitoring")
                }
            }

            PopoverSectionCard {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text("Monitoring Gain")
                            .font(.caption)
                            .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                        Spacer()
                        EditableNumberPill(
                            value: Binding(
                                get: { Int((engine.volume * 100).rounded()) },
                                set: { pct in
                                    let clamped = min(max(pct, 0), 200)
                                    engine.volume = Float(clamped) / 100.0
                                }
                            ),
                            range: 0...200,
                            unit: "%",
                            numberWidth: 38
                        )
                        .help("Click to type an exact gain percentage from 0% to 200%")
                    }

                    Slider(value: $engine.volume, in: 0...2.0)
                        .frame(maxWidth: .infinity)
                        .help("Drag for smooth fine gain control, or click tick marks below for 25% increments")

                    gainTickMarks
                }

                Divider()
                    .opacity(0.35)

                HStack(spacing: 8) {
                    Text("Audio Sync Delay")
                        .font(.caption)
                        .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                    Spacer()
                    if engine.audioDelayMs > 0 {
                        Button("Reset") {
                            engine.audioDelayMs = 0
                        }
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                        .buttonStyle(ContrastedCapsulePillStyle(isActive: false, horizontalPadding: 8, verticalPadding: 3))
                        .help("Reset audio sync delay to 0 ms")
                    }
                    ScrollableIntStepper(value: $engine.audioDelayMs, range: 0...250, unit: "ms", buttonStep: 5, scrollStep: 1)
                        .help("Delay live audio monitoring (0–250 ms) to match video scalers or splitters. Click arrows or scroll to fine-tune in 1 ms steps")
                }
            }
        }
        .frame(minWidth: 300, idealWidth: 320, maxWidth: 345)
        .padding(16)
    }

    private var gainTickMarks: some View {
        let steps: [Float] = stride(from: Float(0), through: 2.0, by: 0.25).map { $0 }
        return VStack(spacing: 3) {
            GeometryReader { geo in
                let inset: CGFloat = 8
                let usableWidth = max(geo.size.width - inset * 2, 1)
                ZStack(alignment: .leading) {
                    ForEach(steps, id: \.self) { step in
                        let ratio = CGFloat(step / 2.0)
                        let xPos = inset + usableWidth * ratio
                        let isUnity = abs(step - 1.0) < 0.01
                        let isSelected = abs(engine.volume - step) < 0.02
                        Button {
                            engine.volume = step
                        } label: {
                            Rectangle()
                                .fill(isSelected ? Color.accentColor : (isUnity ? Color.primary.opacity(0.55) : Color.primary.opacity(0.28)))
                                .frame(width: isUnity || isSelected ? 1.5 : 1, height: isUnity ? 10 : 6)
                                .frame(width: 14, height: 14)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .position(x: xPos, y: 7)
                        .help("Set Gain to \(Int((step * 100).rounded()))%")
                    }
                }
            }
            .frame(height: 14)

            HStack {
                Text("0%")
                Spacer()
                Text("100%")
                Spacer()
                Text("200%")
            }
            .font(.system(size: 9).monospacedDigit())
            .foregroundStyle(DesignSurfaceTokens.subtleText(for: colorScheme))
        }
    }
}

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
    @State private var showColorSpaceDropdown = false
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
            .frame(height: 16)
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
            .verticalScrollFade(top: 12, bottom: 16)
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
        .frame(minWidth: 345, idealWidth: 365, maxWidth: 385)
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
        VStack(alignment: .leading, spacing: 12) {
            Text("Display & Latency")
                .font(.headline)

            PopoverSectionCard {
                let isAnamorphic = (display.aspectRatioOverride == .anamorphic16x9)

                VStack(alignment: .leading, spacing: 5) {
                    Text("Aspect Ratio")
                        .font(.caption)
                        .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                    AnimatedSegmentedControl(
                        options: AspectRatioOverride.standardCases,
                        selection: $display.aspectRatioOverride,
                        label: { $0.rawValue }
                    )
                    .disabled(isAnamorphic)
                    .opacity(isAnamorphic ? 0.42 : 1.0)
                    .help(
                        isAnamorphic
                            ? "Turn off Anamorphic 4:3 → 16:9 to select a standard aspect ratio"
                            : "Lock frame proportions (4:3 for retro consoles, 16:9 widescreen) or match the capture signal automatically"
                    )
                }

                HStack(spacing: 8) {
                    Image(systemName: "crop")
                        .foregroundStyle(
                            isAnamorphic
                                ? AnyShapeStyle(Color.accentColor)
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
                                            ? AnyShapeStyle(Color.accentColor)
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

            PopoverSectionCard {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Scaling")
                        .font(.caption)
                        .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                    AnimatedSegmentedControl(
                        options: ScalingMode.allCases,
                        selection: $display.scalingMode,
                        label: { $0.rawValue }
                    )
                    .help("Fit keeps the full image visible; Fill zooms to cover the window; Integer locks crisp 1×/2×/3× pixel multiples")
                }

                VStack(alignment: .leading, spacing: 5) {
                    Text("Filter")
                        .font(.caption)
                        .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                    AnimatedSegmentedControl(
                        options: ScalingFilter.allCases,
                        selection: $display.scalingFilter,
                        label: { $0.label }
                    )
                    .help("Bicubic sharpens HD menus, Smooth softens scaled video, Pixel preserves crisp pixel art, and MetalFX uses Apple GPU spatial upscaling (up to 2×) for cleaner edges at higher GPU cost")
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

                VStack(alignment: .leading, spacing: 5) {
                    Text("Composite Sharpness")
                        .font(.caption)
                        .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                    AnimatedSegmentedControl(
                        options: CompositeFilterMode.allCases,
                        selection: $display.compositeFilter,
                        label: { $0.label }
                    )
                    .help("Recovers crisp luma detail from soft composite or S-Video capture sources without edge ringing")
                }
            }

            PopoverSectionCard {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Color Range")
                        .font(.caption)
                        .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                    AnimatedSegmentedControl(
                        options: ColorRangeOverride.allCases,
                        selection: $display.colorRangeOverride,
                        label: { $0.label }
                    )
                    .help("Match Limited (16–235) console HDMI output or Full (0–255) PC levels to prevent washed-out or crushed blacks")
                }

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text("Color Space / HDR")
                            .font(.caption)
                            .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                        if display.colorSpaceMode.isHDR || (display.colorSpaceMode == .auto && engine.isHDRSignalDetected) {
                            Text("EDR")
                                .font(.caption2.bold())
                                .foregroundStyle(.yellow)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(.yellow.opacity(0.18), in: Capsule())
                        }
                    }

                    RecessedDropdownMenu(
                        title: display.colorSpaceMode.label,
                        options: ColorSpaceMode.allCases.map { DropdownMenuOption(value: $0, title: $0.label) },
                        selection: $display.colorSpaceMode,
                        isExpanded: $showColorSpaceDropdown
                    )
                    .help("Match signal color primaries automatically or force Rec.709, Display P3, or BT.2020 HDR (PQ / HLG)")
                }

                VStack(alignment: .leading, spacing: 5) {
                    Text("Deinterlacing (Zero-Delay)")
                        .font(.caption)
                        .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                    AnimatedSegmentedControl(
                        options: DeinterlaceMode.allCases,
                        selection: $display.deinterlaceMode,
                        label: { $0.label }
                    )
                    .help("Removes horizontal combing artifacts from 480i/1080i interlaced sources with zero added frame delay")
                }
            }

            PopoverSectionCard {
                HStack(spacing: 8) {
                    Image(systemName: "display.2")
                        .foregroundStyle(
                            display.vsyncEnabled
                                ? AnyShapeStyle(Color.accentColor)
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
                                ? AnyShapeStyle(Color.accentColor)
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
                    .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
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
        .padding(16)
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

// MARK: - Filter Effects Popover

struct EffectsPopoverView: View {
    let renderer: MetalRenderer?
    @Binding var effectSettings: EffectSettings

    @Environment(\.colorScheme) private var colorScheme
    @State private var selectedEffectKind: EffectKind = .crtScanlines
    @State private var customAssetError: String?

    var body: some View {
        AdaptiveScrollContainer(
            maxHeight: 600,
            topFade: 16,
            bottomFade: 18,
            overflowTopPadding: 0,
            overflowBottomPadding: 0
        ) {
            contentBody
        }
        .frame(minWidth: 335, idealWidth: 355, maxWidth: 380)
    }

    private var contentBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("Filter Effects")
                    .font(.headline)
                Spacer()
                Text(effectSettings.frameLatencyDescription)
                    .font(.caption2.bold())
                    .foregroundStyle(effectSettings.totalAddedFrames > 0 ? .orange : .green)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        (effectSettings.totalAddedFrames > 0 ? Color.orange : Color.green).opacity(0.16),
                        in: Capsule()
                    )
                if !effectSettings.activeKinds.isEmpty {
                    Button("Clear") {
                        effectSettings.clearAll()
                        customAssetError = nil
                    }
                    .font(.caption2.weight(.medium))
                    .adaptiveGlassButton()
                    .controlSize(.mini)
                    .help("Turn off all active GPU filter effects")
                }
            }

            PopoverSectionCard {
                LazyVGrid(
                    columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)],
                    spacing: 6
                ) {
                    ForEach(EffectKind.allCases) { kind in
                        let isEnabled = effectSettings.isEnabled(kind)
                        let isFocused = (selectedEffectKind == kind)
                        Button {
                            withAnimation(.easeInOut(duration: 0.14)) {
                                selectedEffectKind = kind
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(isEnabled ? Color.accentColor : Color.secondary.opacity(0.35))
                                    .frame(width: 7, height: 7)
                                Text(kind.label)
                                    .font(.caption.weight(isFocused ? .semibold : .medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer(minLength: 2)
                                Text(kind.hasAddedLatency ? "+1f" : "0f")
                                    .font(.system(size: 9, design: .monospaced).bold())
                                    .foregroundStyle(kind.hasAddedLatency ? .orange : .green)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 7)
                            .modifier(SelectableCardSurfaceModifier(cornerRadius: 8, isSelected: isFocused))
                        }
                        .buttonStyle(.plain)
                        .help("Configure \(kind.label) (\(kind.frameLatencyDescription))")
                    }
                }
            }

            PopoverSectionCard {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(selectedEffectKind.label)
                            .font(.callout.weight(.semibold))
                        Text(selectedEffectKind.frameLatencyDescription)
                            .font(.caption2)
                            .foregroundStyle(selectedEffectKind.hasAddedLatency ? .orange : .green)
                    }
                    Spacer()
                    Toggle("Enable \(selectedEffectKind.label)", isOn: Binding(
                        get: { effectSettings.isEnabled(selectedEffectKind) },
                        set: { effectSettings.setEnabled(selectedEffectKind, $0) }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                    .disabled(isToggleDisabled(for: selectedEffectKind))
                    .help("Toggle \(selectedEffectKind.label) on or off")
                }

                effectParametersView(for: selectedEffectKind)

                if let customAssetError,
                   selectedEffectKind == .customCubeLUT || selectedEffectKind == .customMetalShader {
                    Text(customAssetError)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(16)
    }

    private func isToggleDisabled(for kind: EffectKind) -> Bool {
        switch kind {
        case .customCubeLUT:
            return effectSettings.customCubeLUTPath == nil
        case .customMetalShader:
            return effectSettings.customMetalShaderPath == nil
        default:
            return false
        }
    }

    @ViewBuilder
    private func effectParametersView(for kind: EffectKind) -> some View {
        switch kind {
        case .crtScanlines:
            parameterSlider(title: "Intensity", value: $effectSettings.scanlineIntensity)
            parameterSlider(title: "Scanline Weight", value: $effectSettings.scanlineWeight)
        case .crtPhosphor:
            parameterSlider(title: "Aperture Grille", value: $effectSettings.phosphorIntensity)
            parameterSlider(title: "Phosphor Glow", value: $effectSettings.phosphorGlow)
        case .lcdGrid:
            parameterSlider(title: "Grid Intensity", value: $effectSettings.lcdGridIntensity)
        case .monochrome:
            parameterSlider(title: "Intensity", value: $effectSettings.monochromeIntensity)
            parameterSlider(title: "Phosphor Tint", value: $effectSettings.monochromeTint)
        case .vivid:
            parameterSlider(title: "Saturation", value: $effectSettings.vividIntensity)
            parameterSlider(title: "Contrast", value: $effectSettings.vividContrast)
        case .picture:
            rangedParameterSlider(
                title: "Brightness",
                value: $effectSettings.pictureBrightness,
                range: -0.5...0.5,
                formatted: { String(format: "%+.0f%%", $0 * 100) }
            )
            rangedParameterSlider(
                title: "Contrast",
                value: $effectSettings.pictureContrast,
                range: 0.5...1.5,
                formatted: { String(format: "%.0f%%", $0 * 100) }
            )
            rangedParameterSlider(
                title: "Gamma",
                value: $effectSettings.pictureGamma,
                range: 0.6...1.6,
                formatted: { String(format: "%.2f", $0) }
            )
            rangedParameterSlider(
                title: "Saturation",
                value: $effectSettings.pictureSaturation,
                range: 0.0...2.0,
                formatted: { String(format: "%.0f%%", $0 * 100) }
            )
            if abs(effectSettings.pictureBrightness) > 0.005
                || abs(effectSettings.pictureContrast - 1.0) > 0.005
                || abs(effectSettings.pictureGamma - 1.0) > 0.005
                || abs(effectSettings.pictureSaturation - 1.0) > 0.005 {
                HStack {
                    Spacer()
                    Button("Reset Picture") {
                        effectSettings.resetPicture()
                    }
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                    .buttonStyle(ContrastedCapsulePillStyle(isActive: false, horizontalPadding: 9, verticalPadding: 3))
                }
            }
        case .transform:
            VStack(alignment: .leading, spacing: 5) {
                Text("Rotation (TATE / Vertical)")
                    .font(.caption)
                    .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                AnimatedSegmentedControl(
                    options: [0, 1, 2, 3].map { RotationStep(quarterTurns: $0) },
                    selection: Binding(
                        get: { RotationStep(quarterTurns: effectSettings.rotationQuarterTurns & 3) },
                        set: { effectSettings.rotationQuarterTurns = $0.quarterTurns }
                    ),
                    label: { $0.label }
                )
            }
            HStack {
                Text("Mirror Horizontal")
                    .font(.callout)
                Spacer()
                Toggle("Mirror Horizontal", isOn: $effectSettings.flipHorizontal)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
            }
            HStack {
                Text("Flip Vertical")
                    .font(.callout)
                Spacer()
                Toggle("Flip Vertical", isOn: $effectSettings.flipVertical)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
            }
        case .lcdGhosting:
            parameterSlider(title: "Persistence", value: $effectSettings.ghostingIntensity)
        case .customCubeLUT:
            customFilePickerRow(
                filePath: effectSettings.customCubeLUTPath,
                placeholder: "No .cube LUT loaded",
                buttonTitle: "Choose .cube…",
                fileExtension: "cube",
                onChoose: loadCustomCubeLUT,
                onClear: {
                    renderer?.clearCubeLUT()
                    effectSettings.customCubeLUTPath = nil
                    effectSettings.customCubeLUTBookmark = nil
                    effectSettings.customCubeEnabled = false
                    customAssetError = nil
                }
            )
            parameterSlider(title: "LUT Mix", value: $effectSettings.customCubeIntensity)
        case .customMetalShader:
            customFilePickerRow(
                filePath: effectSettings.customMetalShaderPath,
                placeholder: "No .metal shader loaded",
                buttonTitle: "Choose .metal…",
                fileExtension: "metal",
                onChoose: loadCustomMetalShader,
                onClear: {
                    renderer?.clearCustomMetalShader()
                    effectSettings.customMetalShaderPath = nil
                    effectSettings.customMetalShaderBookmark = nil
                    effectSettings.customMetalEnabled = false
                    customAssetError = nil
                }
            )
            parameterSlider(title: "Shader Mix", value: $effectSettings.customMetalIntensity)
            Text("Requires fragmentCustomEffect(...) • Applies in SDR modes")
                .font(.caption2)
                .foregroundStyle(DesignSurfaceTokens.subtleText(for: colorScheme))
        }
    }

    private func customFilePickerRow(
        filePath: String?,
        placeholder: String,
        buttonTitle: String,
        fileExtension: String,
        onChoose: @escaping (URL) -> Void,
        onClear: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "doc")
                    .font(.caption)
                    .foregroundStyle(
                        filePath == nil
                            ? AnyShapeStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                            : AnyShapeStyle(Color.accentColor)
                    )
                Text(filePath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? placeholder)
                    .font(.caption.monospaced())
                    .foregroundStyle(
                        filePath == nil
                            ? AnyShapeStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                            : AnyShapeStyle(.primary)
                    )
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .modifier(RecessedFieldSurfaceModifier(cornerRadius: 7))

            HStack(spacing: 8) {
                Button(buttonTitle) {
                    chooseEffectFile(fileExtension: fileExtension, onSelect: onChoose)
                }
                .adaptiveGlassButton()
                .controlSize(.small)
                if filePath != nil {
                    Button("Remove", role: .destructive, action: onClear)
                        .adaptiveGlassButton()
                        .controlSize(.small)
                }
            }
        }
    }

    private func chooseEffectFile(fileExtension: String, onSelect: @escaping (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if let type = UTType(filenameExtension: fileExtension) {
            panel.allowedContentTypes = [type]
        }
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                onSelect(url)
            }
        }
    }

    private func loadCustomCubeLUT(from url: URL) {
        let targetRenderer = renderer
        customAssetError = nil
        Task { @MainActor in
            let outcome: Result<Data?, Error> = await Task.detached(priority: .userInitiated) {
                do {
                    try targetRenderer?.loadCubeLUT(url: url)
                    let bookmark = SecurityBookmark.create(for: url)
                    return .success(bookmark)
                } catch {
                    return .failure(error)
                }
            }.value
            switch outcome {
            case .success(let bookmark):
                effectSettings.customCubeLUTPath = url.path
                effectSettings.customCubeLUTBookmark = bookmark
                effectSettings.customCubeEnabled = true
                customAssetError = nil
            case .failure(let error):
                customAssetError = error.localizedDescription
            }
        }
    }

    private func loadCustomMetalShader(from url: URL) {
        let targetRenderer = renderer
        customAssetError = nil
        Task { @MainActor in
            let outcome: Result<Data?, Error> = await Task.detached(priority: .userInitiated) {
                do {
                    try targetRenderer?.loadCustomMetalShader(url: url)
                    let bookmark = SecurityBookmark.create(for: url)
                    return .success(bookmark)
                } catch {
                    return .failure(error)
                }
            }.value
            switch outcome {
            case .success(let bookmark):
                effectSettings.customMetalShaderPath = url.path
                effectSettings.customMetalShaderBookmark = bookmark
                effectSettings.customMetalEnabled = true
                customAssetError = nil
            case .failure(let error):
                customAssetError = error.localizedDescription
            }
        }
    }

    private func parameterSlider(title: String, value: Binding<Float>) -> some View {
        rangedParameterSlider(
            title: title,
            value: value,
            range: 0...1,
            formatted: { "\(Int($0 * 100))%" }
        )
    }

    private func rangedParameterSlider(
        title: String,
        value: Binding<Float>,
        range: ClosedRange<Float>,
        formatted: (Float) -> String
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                Spacer()
                Text(formatted(value.wrappedValue))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
            }
            Slider(value: value, in: range)
                .frame(maxWidth: .infinity)
        }
    }
}

private struct RotationStep: Identifiable, Hashable {
    let quarterTurns: Int
    var id: Int { quarterTurns }
    var label: String {
        switch quarterTurns {
        case 1: return "90°"
        case 2: return "180°"
        case 3: return "270°"
        default: return "0°"
        }
    }
}

// MARK: - Capture & Recording Options Popover

private enum ReplayDurationOption: Int, CaseIterable, Identifiable, Hashable {
    case sec15 = 15
    case sec30 = 30
    case sec60 = 60

    var id: Int { rawValue }
    var label: String { "\(rawValue)s" }
}

struct RecordingPopoverView: View {
    @Binding var recordingConfig: RecordingConfig
    @Binding var replayBufferEnabled: Bool
    @Binding var replayBufferSeconds: Int
    var isReplaySuspendedForMemoryPressure: Bool = false
    let isRecording: Bool
    var isHDRSource: Bool = false

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Capture & Recording")
                .font(.headline)

            PopoverSectionCard(spacing: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Screenshot Format")
                        .font(.caption)
                        .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                    AnimatedSegmentedControl(
                        options: ScreenshotFormat.allCases,
                        selection: $recordingConfig.screenshotFormat,
                        label: { $0.label }
                    )
                    .help("PNG saves lossless stills; JPEG creates compact universal photos; HEIC captures high-efficiency HDR-ready stills")
                }

                HStack {
                    Text("Apply Filters & Color")
                        .font(.callout)
                    Spacer()
                    Toggle("Apply Filters & Color", isOn: $recordingConfig.includeEffectsInScreenshots)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                }
                .help("Apply active GPU shaders, LUTs, aspect override, and color adjustments to saved screenshots; turn off to save raw frames")
            }

            PopoverSectionCard(spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Video Codec")
                        .font(.caption)
                        .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                    AnimatedSegmentedControl(
                        options: RecordingCodec.allCases,
                        selection: $recordingConfig.codec,
                        label: { $0.rawValue }
                    )
                    .help("H.264/HEVC record compact MP4 files (HEVC preserves 10-bit HDR); ProRes 422 writes editing-grade MOV files")

                    if isHDRSource && recordingConfig.codec == .h264 {
                        Label("HDR source: H.264 records 8-bit, which bands. Choose HEVC or ProRes 422 to keep 10-bit HDR.", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if recordingConfig.codec.supportsBitrateControl {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Bitrate")
                                .font(.caption)
                                .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                            Spacer()
                            Text("\(recordingConfig.effectiveBitrateMbps) Mbps")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                        }

                        AnimatedSegmentedControl(
                            options: RecordingBitrate.allCases,
                            selection: $recordingConfig.bitrate,
                            label: { $0.shortLabel }
                        )
                        .help("Higher bitrates preserve fast motion detail in recordings; choose Custom to type an exact Mbps target")

                        if recordingConfig.bitrate == .custom {
                            HStack(spacing: 10) {
                                Slider(
                                    value: Binding(
                                        get: { Double(recordingConfig.customBitrateMbps) },
                                        set: { recordingConfig.customBitrateMbps = Int($0.rounded()) }
                                    ),
                                    in: Double(RecordingConfig.minBitrateMbps)...Double(RecordingConfig.maxBitrateMbps)
                                )

                                EditableNumberPill(
                                    value: $recordingConfig.customBitrateMbps,
                                    range: RecordingConfig.minBitrateMbps...RecordingConfig.maxBitrateMbps,
                                    unit: "Mbps",
                                    numberWidth: 38
                                )
                                .help("Click to type an exact recording bitrate in Mbps")
                            }
                        }
                    }
                }

                HStack {
                    Text("Apply Filters & Color")
                        .font(.callout)
                    Spacer()
                    Toggle("Apply Filters & Color", isOn: $recordingConfig.includeEffectsInRecordings)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                }
                .help("Burn active GPU shaders, LUTs, color adjustments, and aspect override into saved video recordings")

                HStack {
                    Text("Include Audio")
                        .font(.callout)
                    Spacer()
                    Toggle("Include Audio", isOn: $recordingConfig.includeAudio)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                }
                .help("Include the active capture audio input track inside saved video recordings")
            }
            .disabled(isRecording)
            .opacity(isRecording ? 0.55 : 1.0)

            PopoverSectionCard(spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Instant Replay Buffer")
                            .font(.callout)
                        Text("Rolls last \(replayBufferSeconds)s in background (⌘⇧L to save)")
                            .font(.caption2)
                            .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                    }
                    Spacer()
                    Toggle("Instant Replay Buffer", isOn: $replayBufferEnabled)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                }
                .help("Continuously buffers rolling hardware-encoded segments with zero preview latency impact so you can clip the last \(replayBufferSeconds)s on demand")

                if replayBufferEnabled {
                    if isReplaySuspendedForMemoryPressure {
                        HStack(spacing: 5) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption2)
                            Text("Paused due to low system memory — resumes automatically")
                                .font(.caption2)
                        }
                        .foregroundStyle(.orange)
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Replay Length")
                            .font(.caption)
                            .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                        AnimatedSegmentedControl(
                            options: ReplayDurationOption.allCases,
                            selection: Binding(
                                get: { ReplayDurationOption(rawValue: replayBufferSeconds) ?? .sec30 },
                                set: { replayBufferSeconds = $0.rawValue }
                            ),
                            label: { $0.label }
                        )
                    }
                }
            }

            PopoverSectionCard {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Save Folder")
                        .font(.caption)
                        .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                    HStack(spacing: 8) {
                        HStack(spacing: 6) {
                            Image(systemName: "folder")
                                .font(.caption)
                                .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                            Text(recordingConfig.effectiveDirectory.lastPathComponent)
                                .font(.caption.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .modifier(RecessedFieldSurfaceModifier(cornerRadius: 7))
                        .help(recordingConfig.effectiveDirectory.path)

                        if recordingConfig.customDirectory != nil {
                            Button("Reset") {
                                recordingConfig.customDirectory = nil
                            }
                            .adaptiveGlassButton()
                            .controlSize(.small)
                            .help("Restore default ~/Movies/Prism Capture folder")
                        }

                        Button("Choose…") {
                            RecordingDirectoryActions.choose(
                                initialDirectory: recordingConfig.effectiveDirectory
                            ) { url in
                                recordingConfig.customDirectory = url
                            }
                        }
                        .adaptiveGlassButton()
                        .controlSize(.small)
                        .help("Choose folder where screenshots and recordings are saved")

                        Button("Open") {
                            RecordingDirectoryActions.openInFinder(recordingConfig.effectiveDirectory)
                        }
                        .adaptiveGlassButton()
                        .controlSize(.small)
                        .help("Open Save Folder in Finder")
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .frame(minWidth: 315, idealWidth: 340, maxWidth: 365)
        .padding(16)
    }
}

/// Native AppKit top-edge vertical resize grip for popovers. Uses `resetCursorRects()` for
/// leak-free `resizeUpDown` cursors and tracks `NSEvent.mouseLocation.y` in screen coordinates
/// so dragging up and down remains rock-solid while the popover resizes underneath.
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
            let pillWidth: CGFloat = 38
            let pillHeight: CGFloat = 4
            let pillRect = NSRect(
                x: (bounds.width - pillWidth) * 0.5,
                y: (bounds.height - pillHeight) * 0.5 + 1,
                width: pillWidth,
                height: pillHeight
            )
            let path = NSBezierPath(roundedRect: pillRect, xRadius: pillHeight * 0.5, yRadius: pillHeight * 0.5)
            NSColor.secondaryLabelColor.withAlphaComponent(isHovered ? 0.65 : 0.30).setFill()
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

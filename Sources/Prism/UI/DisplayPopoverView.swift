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
    @State private var maxWindowBoundHeight: CGFloat = 680
    @State private var isNamingProfile = false
    @State private var profileName = ""
    @State private var showSavedFeedback = false

    private var maxAllowedHeight: CGFloat {
        let baseLimit = max(maxWindowBoundHeight, Self.minPopoverHeight)
        return contentHeight > 1 ? min(contentHeight, baseLimit) : baseLimit
    }

    private var effectiveViewportHeight: CGFloat {
        let clamped = min(max(popoverHeight, Self.minPopoverHeight), maxAllowedHeight)
        return contentHeight > 1 ? min(clamped, contentHeight) : clamped
    }

    var body: some View {
        VStack(spacing: 0) {
            PopoverResizeGrip(
                currentHeight: effectiveViewportHeight,
                minHeight: min(Self.minPopoverHeight, maxAllowedHeight),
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

            AdaptiveScrollContainer(
                maxHeight: effectiveViewportHeight,
                topFade: 8,
                bottomFade: 16,
                overflowTopPadding: 0,
                overflowBottomPadding: 0
            ) {
                contentBody
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        if height > 0, abs(height - contentHeight) > 0.5 {
                            contentHeight = height
                        }
                    }
            }
            .frame(height: effectiveViewportHeight, alignment: .top)
        }
        .frame(minWidth: 355, idealWidth: 370, maxWidth: 390)
    }

    private var contentBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Display & Latency")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)

            aspectSection
            scalingSection
            colorSection
            latencySection

            Divider()

            savePresetSection
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 16)
    }

    // MARK: - Sections

    private var aspectSection: some View {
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
                    ? "Turn off Anamorphic 4:3 → 16:9 to choose a standard aspect ratio"
                    : "Match the capture signal automatically or lock a shape like 4:3 or 16:9"
            )

            HStack(spacing: 8) {
                Image(systemName: "crop")
                    .foregroundStyle(
                        isAnamorphic
                            ? AnyShapeStyle(prismAccent)
                            : AnyShapeStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                    )
                    .accessibilityHidden(true)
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
            .help("Fixes 16:9 games captured inside a 4:3-with-black-bars signal by cropping the bars and stretching to widescreen")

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
                                    .accessibilityHidden(true)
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
                        .accessibilityLabel("Auto-detect overscan borders")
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
                            .accessibilityLabel("Reset overscan trim")
                            .help("Reset X and Y overscan trim to 0.0%")
                        }
                    }

                    HStack(spacing: 8) {
                        ScrollablePercentageStepper(axisLabel: "X", value: $display.overscanX)
                            .help("Horizontal overscan crop (left & right). Click arrows or scroll to fine-tune")
                        ScrollablePercentageStepper(axisLabel: "Y", value: $display.overscanY)
                            .help("Vertical overscan crop (top & bottom). Click arrows or scroll to fine-tune")
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private var scalingSection: some View {
        PopoverSectionCard(spacing: 8) {
            PopoverDropdownRow(
                label: "Scaling",
                title: display.scalingMode.rawValue,
                options: ScalingMode.allCases.map { DropdownMenuOption(value: $0, title: $0.rawValue) },
                selection: $display.scalingMode,
                menuWidth: 158
            )
            .help("Fit keeps the full picture visible; Fill crops to fill the window; Integer uses exact 1×/2×/3× pixel multiples")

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
            .help("Bicubic keeps HD menus crisp, Smooth softens video, Pixel keeps retro pixel art sharp, and MetalFX uses Apple GPU upscaling (up to 2×)")

            if display.scalingFilter == .metalFX && !metalFXSupported {
                Text("MetalFX is unavailable on this GPU; falling back to Bicubic.")
                    .font(.caption2)
                    .foregroundStyle(DesignSurfaceTokens.subtleText(for: colorScheme))
            }

            let isPixelFilter = display.scalingFilter == .pixel
            let sharpnessValueText = (!isPixelFilter && display.sharpness > 0.005)
                ? "\(Int((display.sharpness * 100).rounded()))%"
                : "Off"
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text("Sharpness")
                        .font(.caption)
                        .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                    Spacer()
                    Text(sharpnessValueText)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle((!isPixelFilter && display.sharpness > 0.005) ? .primary : DesignSurfaceTokens.secondaryText(for: colorScheme))
                        .frame(minWidth: 34, alignment: .trailing)
                }
                Slider(value: $display.sharpness, in: 0...1)
                    .frame(maxWidth: .infinity)
                    .transaction { $0.animation = nil }
                    .disabled(isPixelFilter)
                    .opacity(isPixelFilter ? 0.45 : 1.0)
                    .accessibilityLabel("Sharpness")
                    .accessibilityValue(sharpnessValueText)
                    .help(isPixelFilter
                          ? "Sharpness is off in Pixel mode so pixels stay exact"
                          : "Gently sharpens soft or compressed video without harsh outlines")
            }

            PopoverDropdownRow(
                label: "Composite Sharpness",
                title: display.compositeFilter.label,
                options: CompositeFilterMode.allCases.map { DropdownMenuOption(value: $0, title: $0.label) },
                selection: $display.compositeFilter,
                menuWidth: 158
            )
            .help("Restores crisp detail from soft composite or S-Video capture sources")
        }
    }

    private var colorSection: some View {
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
            .help("Match the signal color space automatically, or pick Rec. 709, Display P3, or HDR (PQ / HLG)")

            PopoverDropdownRow(
                label: "Color Range",
                title: display.colorRangeOverride.label,
                options: ColorRangeOverride.allCases.map { DropdownMenuOption(value: $0, title: $0.label) },
                selection: $display.colorRangeOverride,
                menuWidth: 158
            )
            .help("Switch between Limited (TV/console) and Full (PC) brightness levels if blacks look washed out or crushed")

            PopoverDropdownRow(
                label: "Deinterlacing",
                title: display.deinterlaceMode.label,
                options: DeinterlaceMode.allCases.map { DropdownMenuOption(value: $0, title: $0.label) },
                selection: $display.deinterlaceMode,
                menuWidth: 158
            )
            .help("Smooths out horizontal combing lines on interlaced 480i/1080i video without adding delay")
        }
    }

    private var latencySection: some View {
        PopoverSectionCard {
            HStack(spacing: 8) {
                Image(systemName: "display.2")
                    .foregroundStyle(
                        display.vsyncEnabled
                            ? AnyShapeStyle(prismAccent)
                            : AnyShapeStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                    )
                    .accessibilityHidden(true)
                Text("VSync (Tear-Free, +1 Frame)")
                    .font(.callout)
                Spacer()
                Toggle("VSync (Tear-Free, +1 Frame)", isOn: $display.vsyncEnabled)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
            }
            .help("Prevents image tearing by showing each frame in step with your display. Adds about one frame of delay.")

            HStack(spacing: 8) {
                Image(systemName: engine.autoBandwidthAdaptation ? "bolt.badge.clock.fill" : "bolt.slash")
                    .foregroundStyle(
                        engine.autoBandwidthAdaptation
                            ? AnyShapeStyle(prismAccent)
                            : AnyShapeStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                    )
                    .contentTransition(.symbolEffect(.replace))
                    .accessibilityHidden(true)
                Text("Automatic Latency Compensator")
                    .font(.callout)
                Spacer()
                Toggle("Automatic Latency Compensator", isOn: $engine.autoBandwidthAdaptation)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
            }
            .help("Lowers capture bandwidth automatically if a slow USB link causes stutter or dropped frames")

            if let notice = engine.bottleneckStatusMessage {
                BottleneckNoticeBanner(message: notice)
            }
        }
    }

    @ViewBuilder
    private var savePresetSection: some View {
        if isNamingProfile {
            VStack(alignment: .leading, spacing: 8) {
                Text("Preset Name")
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
                    .accessibilityLabel("Cancel saving preset")
                    .help("Cancel")
                }
            }
        } else {
            HStack {
                Button {
                    profileName = suggestedProfileName
                    isNamingProfile = true
                } label: {
                    Label("Save Preset…", systemImage: "bookmark")
                }
                .adaptiveGlassButton()
                .help("Save your current device, resolution, audio gain, display, and effects as a quick-launch preset")

                Spacer()

                if showSavedFeedback {
                    Label("Saved", systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.green)
                }
            }
        }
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

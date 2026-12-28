import AppKit
import SwiftUI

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

// MARK: - Shared Recording Controls

enum ReplayDurationOption: Int, CaseIterable, Identifiable, Hashable {
    case sec15 = 15
    case sec30 = 30
    case sec60 = 60

    var id: Int { rawValue }
    var label: String { "\(rawValue)s" }
}

/// Shared custom recording bitrate slider used in both the Recording popover and Settings window.
struct CustomBitrateSlider: View {
    @Binding var bitrateMbps: Int
    @Binding var draftBitrate: Int?
    var useEditablePill: Bool = true

    private var displayedBitrate: Int {
        draftBitrate ?? bitrateMbps
    }

    var body: some View {
        HStack(spacing: 10) {
            Slider(
                value: Binding(
                    get: { Double(displayedBitrate) },
                    set: { draftBitrate = Int($0.rounded()) }
                ),
                in: Double(RecordingConfig.minBitrateMbps)...Double(RecordingConfig.maxBitrateMbps),
                onEditingChanged: { editing in
                    if !editing {
                        if let committed = draftBitrate, committed != bitrateMbps {
                            bitrateMbps = committed
                        }
                        draftBitrate = nil
                    }
                }
            )
            .frame(maxWidth: .infinity)
            .transaction { $0.animation = nil }
            .accessibilityLabel("Custom recording bitrate")
            .accessibilityValue("\(displayedBitrate) Mbps")

            if useEditablePill {
                EditableNumberPill(
                    label: "Custom recording bitrate",
                    value: Binding(
                        get: { draftBitrate ?? bitrateMbps },
                        set: { newValue in
                            draftBitrate = nil
                            bitrateMbps = newValue
                        }
                    ),
                    range: RecordingConfig.minBitrateMbps...RecordingConfig.maxBitrateMbps,
                    unit: "Mbps",
                    numberWidth: 38
                )
                .help("Click to type an exact recording bitrate in Mbps")
            } else {
                Text("\(displayedBitrate) Mbps")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 68, alignment: .trailing)
            }
        }
    }
}

// MARK: - Scrollable Steppers

/// Compact recessed numeric stepper with up/down arrow buttons and hover scroll-wheel / Magic Mouse fine-tuning.
private struct ScrollableStepperShell<LabelContent: View>: View {
    let accessibilityTitle: String
    let accessibilityValueText: String
    let canIncrement: Bool
    let canDecrement: Bool
    let onIncrement: () -> Void
    let onDecrement: () -> Void
    let onScrollSteps: (Int) -> Void
    @ViewBuilder let labelContent: () -> LabelContent

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.prismAccent) private var prismAccent
    @State private var isHovered = false
    @State private var scrollAccumulator: CGFloat = 0
    @State private var scrollMonitor: Any?

    var body: some View {
        HStack(spacing: 6) {
            labelContent()

            VStack(spacing: 0) {
                Button(action: onIncrement) {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 8, weight: .bold))
                        .frame(width: 18, height: 11)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(
                    !canIncrement
                        ? DesignSurfaceTokens.subtleText(for: colorScheme).opacity(0.45)
                        : DesignSurfaceTokens.secondaryText(for: colorScheme)
                )
                .disabled(!canIncrement)
                .accessibilityLabel("Increase \(accessibilityTitle)")

                Button(action: onDecrement) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .frame(width: 18, height: 11)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(
                    !canDecrement
                        ? DesignSurfaceTokens.subtleText(for: colorScheme).opacity(0.45)
                        : DesignSurfaceTokens.secondaryText(for: colorScheme)
                )
                .disabled(!canDecrement)
                .accessibilityLabel("Decrease \(accessibilityTitle)")
            }
        }
        .padding(.leading, 9)
        .padding(.trailing, 5)
        .padding(.vertical, 3)
        .modifier(RecessedFieldSurfaceModifier(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    isHovered ? prismAccent.opacity(0.45) : .clear,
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
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityTitle)
        .accessibilityValue(accessibilityValueText)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                if canIncrement { onIncrement() }
            case .decrement:
                if canDecrement { onDecrement() }
            @unknown default:
                break
            }
        }
    }

    private func installScrollMonitor() {
        guard scrollMonitor == nil else { return }
        scrollAccumulator = 0
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            guard isHovered else { return event }
            let rawDY = event.scrollingDeltaY
            guard abs(rawDY) > 0.001 else { return nil }
            // Normalize so physical upward finger/wheel motion always increases the value.
            let dy = event.isDirectionInvertedFromDevice ? -rawDY : rawDY
            if event.hasPreciseScrollingDeltas {
                // Magic Mouse / trackpad smooth scroll: 1 fine step per ~4pt of vertical travel.
                scrollAccumulator += dy
                let threshold: CGFloat = 4.0
                if abs(scrollAccumulator) >= threshold {
                    let ticks = Int(scrollAccumulator / threshold)
                    scrollAccumulator -= CGFloat(ticks) * threshold
                    onScrollSteps(ticks)
                }
            } else {
                onScrollSteps(dy > 0 ? 1 : -1)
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

struct ScrollablePercentageStepper: View {
    let axisLabel: String
    @Binding var value: Float
    var range: ClosedRange<Float> = 0.0...0.15
    var buttonStep: Float = 0.002
    var scrollStep: Float = 0.001

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.prismAccent) private var prismAccent

    private var isActive: Bool { value > 0.0005 }
    private var formattedValue: String { String(format: "%.1f%%", value * 100) }

    var body: some View {
        ScrollableStepperShell(
            accessibilityTitle: "\(axisLabel) overscan trim",
            accessibilityValueText: formattedValue,
            canIncrement: value < range.upperBound - 0.0001,
            canDecrement: value > range.lowerBound + 0.0001,
            onIncrement: { adjust(by: buttonStep) },
            onDecrement: { adjust(by: -buttonStep) },
            onScrollSteps: { adjust(by: Float($0) * scrollStep) }
        ) {
            Text(axisLabel)
                .font(.caption.weight(.semibold))
                .foregroundStyle(
                    isActive
                        ? AnyShapeStyle(prismAccent)
                        : AnyShapeStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                )
                .frame(width: 14, alignment: .leading)

            Text(formattedValue)
                .font(.caption.monospacedDigit().weight(isActive ? .semibold : .regular))
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private func adjust(by delta: Float) {
        let clamped = min(max(value + delta, range.lowerBound), range.upperBound)
        let rounded = (clamped * 1000).rounded() / 1000
        if abs(rounded - value) > 0.0001 {
            value = rounded
        }
    }
}

struct ScrollableIntStepper: View {
    @Binding var value: Int
    var range: ClosedRange<Int> = 0...250
    var unit: String = "ms"
    var buttonStep: Int = 5
    var scrollStep: Int = 1
    var accessibilityTitle: String = "Delay"

    @Environment(\.prismAccent) private var prismAccent

    private var isActive: Bool { value > range.lowerBound }
    private var formattedValue: String { isActive ? "+\(value) \(unit)" : "\(value) \(unit)" }

    var body: some View {
        ScrollableStepperShell(
            accessibilityTitle: accessibilityTitle,
            accessibilityValueText: formattedValue,
            canIncrement: value < range.upperBound,
            canDecrement: value > range.lowerBound,
            onIncrement: { adjust(by: buttonStep) },
            onDecrement: { adjust(by: -buttonStep) },
            onScrollSteps: { adjust(by: $0 * scrollStep) }
        ) {
            Text(formattedValue)
                .font(.caption.monospacedDigit().weight(isActive ? .semibold : .regular))
                .foregroundStyle(isActive ? AnyShapeStyle(prismAccent) : AnyShapeStyle(.primary))
                .frame(minWidth: 52, alignment: .trailing)
        }
    }

    private func adjust(by delta: Int) {
        let clamped = min(max(value + delta, range.lowerBound), range.upperBound)
        if clamped != value {
            value = clamped
        }
    }
}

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

/// Compact recessed numeric stepper with up/down arrow buttons and hover scroll-wheel / Magic Mouse fine-tuning.
struct ScrollablePercentageStepper: View {
    let axisLabel: String
    @Binding var value: Float
    var range: ClosedRange<Float> = 0.0...0.15
    var buttonStep: Float = 0.002
    var scrollStep: Float = 0.001

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.prismAccent) private var prismAccent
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
                        ? AnyShapeStyle(prismAccent)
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
    @Environment(\.prismAccent) private var prismAccent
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
                .foregroundStyle(isActive ? AnyShapeStyle(prismAccent) : AnyShapeStyle(.primary))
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

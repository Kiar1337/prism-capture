import AppKit
import SwiftUI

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
    @Environment(\.prismAccent) private var prismAccent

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
                                                .foregroundStyle(prismAccent)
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
    @Environment(\.prismAccent) private var prismAccent

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Video Format")
                    .font(.headline)
                Spacer()
                if let active = formats.first(where: { $0.id == selectedFormatID }) {
                    Text(active.codecOrPixelLabel)
                        .font(.caption2.bold())
                        .foregroundStyle(active.isPreferredUncompressed ? Color.green : prismAccent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(
                            (active.isPreferredUncompressed ? Color.green : prismAccent).opacity(0.16),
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
                .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(.orange.opacity(0.28), lineWidth: 0.5)
                )
            }
        }
    }
}

import AppKit
import SwiftUI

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

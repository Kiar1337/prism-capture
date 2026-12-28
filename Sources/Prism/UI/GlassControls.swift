import AppKit
import SwiftUI

// MARK: - Unified Dropdown Picker (Styled Recessed Trigger + Native macOS Floating Menu)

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
    var horizontalPadding: CGFloat = 10
    var verticalPadding: CGFloat = 6

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Menu {
            ForEach(options) { option in
                if option.showDividerBefore {
                    Divider()
                }
                Toggle(
                    option.title,
                    isOn: Binding(
                        get: { selection == option.value },
                        set: { _ in selection = option.value }
                    )
                )
            }
        } label: {
            HStack(spacing: 6) {
                Text(title)
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2)
                    .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .modifier(SelectableCardSurfaceModifier(cornerRadius: 8, isSelected: false))
    }
}

/// Compact single-row inspector control pairing a leading label with a right-aligned
/// native macOS floating dropdown menu (`RecessedDropdownMenu`).
struct PopoverDropdownRow<Value: Hashable>: View {
    let label: String
    var badge: String? = nil
    var badgeColor: Color = .yellow
    let title: String
    let options: [DropdownMenuOption<Value>]
    @Binding var selection: Value
    var menuWidth: CGFloat = 152

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Text(label)
                    .font(.callout)
                    .lineLimit(1)
                if let badge {
                    Text(badge)
                        .font(.caption2.bold())
                        .foregroundStyle(badgeColor)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(badgeColor.opacity(0.18), in: Capsule())
                }
            }
            Spacer(minLength: 4)
            RecessedDropdownMenu(
                title: title,
                options: options,
                selection: $selection,
                horizontalPadding: 9,
                verticalPadding: 5
            )
            .frame(width: menuWidth)
        }
    }
}

// MARK: - Smooth Sliding Segmented Control

struct AnimatedSegmentedControl<Option: Identifiable & Hashable>: View {
    let options: [Option]
    @Binding var selection: Option
    var useCapsule: Bool = false
    var useGlassTrack: Bool = false
    let label: (Option) -> String

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.prismAccent) private var prismAccent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .background(alignment: .leading) {
            GeometryReader { geo in
                let count = max(1, options.count)
                let totalSpacing = CGFloat(max(0, count - 1)) * 2
                let segmentWidth = max(0, (geo.size.width - totalSpacing) / CGFloat(count))
                if let selectedIndex {
                    thumbShape
                        .fill(prismAccent.opacity(colorScheme == .dark ? 0.34 : 0.24))
                        .overlay(
                            thumbShape
                                .strokeBorder(prismAccent.opacity(0.90), lineWidth: 1)
                        )
                        .frame(width: segmentWidth, height: geo.size.height)
                        .offset(x: CGFloat(selectedIndex) * (segmentWidth + 2))
                        .animation(
                            reduceMotion ? nil : .spring(response: 0.25, dampingFraction: 0.84),
                            value: selectedIndex
                        )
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

/// Shared recessed click-to-edit pill styling and accessibility/focus pattern.
struct EditablePillSurfaceModifier: ViewModifier {
    let cornerRadius: CGFloat
    let isEditing: Bool
    let isHovered: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.prismAccent) private var prismAccent

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background(DesignSurfaceTokens.recessedFill(for: colorScheme), in: shape)
            .overlay(
                shape.strokeBorder(
                    isEditing
                        ? prismAccent
                        : (isHovered ? prismAccent.opacity(0.55) : DesignSurfaceTokens.recessedBorder(for: colorScheme)),
                    lineWidth: isEditing ? 1.5 : 1
                )
            )
            .contentShape(shape)
    }
}

struct EditableNumberPill: View {
    var label: String = "Value"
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
                TextField(label, text: $draftText)
                    .textFieldStyle(.plain)
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .font(.callout.monospacedDigit())
                    .frame(width: numberWidth)
                    .focused($isFocused)
                    .onSubmit(commitDraft)
                    .onExitCommand(perform: cancelDraft)
                    .onChange(of: isFocused) { _, focused in
                        if !focused { commitDraft() }
                    }
            } else {
                Text("\(value)")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.primary)
                    .frame(minWidth: numberWidth, alignment: .trailing)
            }

            if !unit.isEmpty {
                Text(unit)
                    .font(.caption)
                    .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .modifier(EditablePillSurfaceModifier(cornerRadius: 7, isEditing: isEditing, isHovered: isHovered))
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
        .onTapGesture(perform: startEditing)
        .onChange(of: value) { _, newValue in
            if isEditing {
                isEditing = false
                isFocused = false
            }
            draftText = "\(newValue)"
        }
        .accessibilityElement(children: isEditing ? .contain : .ignore)
        .accessibilityLabel("\(label) value")
        .accessibilityValue("\(value) \(unit)".trimmingCharacters(in: .whitespaces))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, startEditing)
    }

    private func startEditing() {
        guard !isEditing else { return }
        draftText = "\(value)"
        isEditing = true
        DispatchQueue.main.async {
            isFocused = true
        }
    }

    private func commitDraft() {
        guard isEditing else { return }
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

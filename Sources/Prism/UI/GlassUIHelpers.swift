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

struct LiquidGlassNoticeBannerModifier: ViewModifier {
    let tint: Color

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
                .glassEffect(.regular.tint(tint.opacity(0.34)), in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(tint.opacity(0.45), lineWidth: 0.75)
                )
                .shadow(color: .black.opacity(0.28), radius: 12, y: 5)
        } else {
            content
                .background(.ultraThinMaterial, in: Capsule())
                .background(tint.opacity(0.42), in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(tint.opacity(0.5), lineWidth: 0.75)
                )
                .shadow(color: .black.opacity(0.3), radius: 12, y: 5)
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

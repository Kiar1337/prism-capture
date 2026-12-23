import AppKit
import SwiftUI

/// Decides when a notification that nobody reacts to moves away.
struct NoticeTimer: Equatable {
    static let secondsUntilIgnored = 8.5
    static let tick = 0.25

    private var ignoredFor = 0.0

    /// Returns true once the notification was on screen, untouched, for `secondsUntilIgnored`.
    /// Pointing at it (or VoiceOver, for one with a button) starts the wait over, and time while the app isn't visible doesn't count.
    mutating func advance(isHeld: Bool, isVisible: Bool) -> Bool {
        if isHeld {
            ignoredFor = 0
        } else if isVisible {
            ignoredFor += Self.tick
        }
        return ignoredFor >= Self.secondsUntilIgnored
    }
}

/// The one look for every notification: warnings, errors, saved files and copied frames.
struct NoticeCard: View {
    struct Action {
        let title: String
        let help: String
        let perform: () -> Void
    }

    let icon: String
    let tint: Color
    let message: String
    var action: Action?
    var moreCount = 0
    /// Called by the close button; `nil` hides it and keeps the notification until it is cleared.
    var onDismiss: (() -> Void)?
    /// Called after the notification was ignored long enough.
    var onIgnored: (() -> Void)?

    @Environment(\.prismAccent) private var prismAccent
    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(message)
                .foregroundStyle(.primary)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
            if let action {
                Button(action.title, action: action.perform)
                    .buttonStyle(.plain)
                    .fontWeight(.bold)
                    .foregroundStyle(prismAccent)
                    .help(action.help)
            }
            if moreCount > 0 {
                Text("+\(moreCount)")
                    .monospacedDigit()
                    .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                    .help("\(moreCount) more after this one")
            }
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss notification")
                .help("Dismiss")
            }
        }
        .font(.caption.weight(.medium))
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .modifier(LiquidGlassHUDModifier())
        .frame(maxWidth: Self.maxWidth, alignment: .trailing)
        .onHover { isHovered = $0 }
        .accessibilityElement(children: .contain)
        .task(id: message) {
            AccessibilityNotification.Announcement(message).post()
            guard let onIgnored else { return }
            var timer = NoticeTimer()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(NoticeTimer.tick))
                guard !Task.isCancelled else { return }
                // Reaching a button takes longer with VoiceOver, so those stay until closed.
                let isHeld = isHovered || (action != nil && NSWorkspace.shared.isVoiceOverEnabled)
                if timer.advance(isHeld: isHeld, isVisible: NSApp.occlusionState.contains(.visible)) {
                    onIgnored()
                    return
                }
            }
        }
    }

    static let maxWidth: CGFloat = 340
}

extension CaptureNotice.Severity {
    var icon: String {
        switch self {
        case .error: "exclamationmark.triangle.fill"
        case .warning: "exclamationmark.circle.fill"
        case .info: "info.circle.fill"
        }
    }

    func tint(accent: Color) -> Color {
        switch self {
        case .error: .red
        case .warning: .orange
        case .info: accent
        }
    }
}

/// Shown in place of the picture when capture failed, because the notification about it moves away.
struct CaptureFailureView: View {
    let message: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: CaptureNotice.Severity.error.icon)
                .font(.title2)
                .foregroundStyle(.red)
                .accessibilityHidden(true)
            Text("No Picture")
                .font(.headline)
                .foregroundStyle(.primary)
            Text(message)
                .font(.callout)
                .foregroundStyle(DesignSurfaceTokens.secondaryText(for: .dark))
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: 420)
        .padding(24)
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .combine)
    }
}

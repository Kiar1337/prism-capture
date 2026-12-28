import SwiftUI

/// Tells what the hidden control bar can't: that Prism is recording, was just muted, or shows the original
/// picture. It has the HUD's look.
/// Every change on the screen can hold back a game frame (with VSync off, 3 to 13 ms measured), so it shows
/// whole minutes and stands still in between.
struct StatusBadge: View {
    let engine: CaptureEngine
    let isRecording: Bool
    let isMuted: Bool
    let showsOriginal: Bool
    @Environment(\.prismAccent) private var prismAccent

    static let height: CGFloat = 32

    var body: some View {
        HStack(spacing: 14) {
            if showsOriginal {
                part("eye.fill", tint: prismAccent) { Text("Original") }
            }
            if isMuted {
                part("speaker.slash.fill", tint: prismAccent) { Text("Muted") }
            }
            if isRecording {
                part("record.circle.fill", tint: .red) { RecordingTime(engine: engine) }
                    .accessibilityLabel("Recording")
            }
        }
        .padding(.horizontal, 14)
        .frame(height: Self.height)
        .fixedSize()
        .modifier(LiquidGlassHUDModifier())
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .combine)
        // Clicks go to the picture, for example a double-click for full screen.
        .allowsHitTesting(false)
    }

    private func part(_ icon: String, tint: Color, @ViewBuilder text: () -> some View) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.subheadline)
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            text()
                .font(.system(.body, design: .rounded).weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.white)
        }
    }
}

struct RecordingTime: View {
    let engine: CaptureEngine

    var body: some View {
        Text(Self.text(minutes: engine.recordingMinutes))
    }

    static func text(minutes: Int) -> String {
        switch minutes {
        case ..<1: "<1 min"
        case ..<60: "\(minutes) min"
        default: "\(minutes / 60) h \(minutes % 60) min"
        }
    }
}

struct RecordingDurationLabel: View {
    let engine: CaptureEngine

    static func text(for duration: TimeInterval) -> String {
        let total = max(0, Int(duration))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    var body: some View {
        Text(Self.text(for: engine.recordingDuration))
            .font(.caption.monospacedDigit().weight(.semibold))
            .foregroundStyle(.red)
    }
}

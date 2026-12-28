import AppKit
import SwiftUI

// MARK: - Audio Popover

struct AudioPopoverView: View {
    @Bindable var engine: CaptureEngine

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.prismAccent) private var prismAccent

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
                            .foregroundStyle(engine.isMuted ? Color.secondary : prismAccent)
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
                .help(engine.isMuted ? "Unmute live audio monitoring (⌘⇧M)" : "Mute live audio monitoring (⌘⇧M)")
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
                        )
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
                        )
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
                            label: "Monitoring gain",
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
                        .transaction { $0.animation = nil }
                        .accessibilityLabel("Monitoring gain")
                        .accessibilityValue("\(Int((engine.volume * 100).rounded()))%")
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
                        .accessibilityLabel("Reset audio sync delay")
                        .help("Reset audio sync delay to 0 ms")
                    }
                    ScrollableIntStepper(
                        value: $engine.audioDelayMs,
                        range: 0...250,
                        unit: "ms",
                        buttonStep: 5,
                        scrollStep: 1,
                        accessibilityTitle: "Audio sync delay"
                    )
                    .help("Delay live audio monitoring (0–250 ms) to match video scalers or splitters. Click arrows or scroll to fine-tune in 1 ms steps")
                }
            }
        }
        .frame(minWidth: 300, idealWidth: 320, maxWidth: 345)
        .padding(16)
        .onAppear {
            engine.refreshOutputDevices()
        }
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
                                .fill(isSelected ? prismAccent : (isUnity ? Color.primary.opacity(0.55) : Color.primary.opacity(0.28)))
                                .frame(width: isUnity || isSelected ? 1.5 : 1, height: isUnity ? 10 : 6)
                                .frame(width: 14, height: 14)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .position(x: xPos, y: 7)
                        .accessibilityLabel("Set gain to \(Int((step * 100).rounded()))%")
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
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

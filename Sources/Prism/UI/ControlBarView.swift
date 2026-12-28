import SwiftUI

struct ControlBarView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.prismAccent) private var prismAccent
    @Bindable var engine: CaptureEngine
    let visibleDevices: [VideoDeviceOption]
    @Binding var display: DisplaySettings
    @Binding var showHUD: Bool
    @Binding var alwaysOnTop: Bool
    @Binding var showsOriginal: Bool
    @Binding var isPopoverOpen: Bool
    var onSaveProfile: (String) -> Void

    @State private var showSourcePopover = false
    @State private var showFormatPopover = false
    @State private var showAudioPopover = false
    @State private var showVideoPopover = false
    @State private var showEffectsPopover = false
    @State private var showRecordingPopover = false

    private var anyPopoverPresented: Bool {
        showSourcePopover || showFormatPopover || showAudioPopover
            || showVideoPopover || showEffectsPopover || showRecordingPopover
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            pillContent(compact: false)
            pillContent(compact: true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .modifier(LiquidGlassCapsuleModifier())
        .onChange(of: anyPopoverPresented) { _, open in
            isPopoverOpen = open
        }
        .onAppear {
            #if PRISM_DEMO
            guard let target = DemoModeConfig.active?.scene.popoverToOpen else { return }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(500))
                switch target {
                case .audio: showAudioPopover = true
                case .display: showVideoPopover = true
                case .effects: showEffectsPopover = true
                case .recording: showRecordingPopover = true
                }
            }
            #endif
        }
    }

    private func pillContent(compact: Bool) -> some View {
        HStack(spacing: compact ? 8 : 12) {
            // 1. Source Device & Format Popovers
            HStack(spacing: 6) {
                SourcePopoverButton(
                    isPresented: showSourcePopover,
                    onSetPresented: { showSourcePopover = $0 },
                    devices: visibleDevices,
                    selectedDeviceID: engine.selectedVideoDeviceID,
                    selectedDeviceName: selectedDevice?.localizedName ?? "No Video Device",
                    onSelectDevice: { engine.selectVideoDevice(id: $0) },
                    onRefresh: { engine.refreshDevices(autoSelectIfNeeded: false) }
                )
                .equatable()

                if let device = selectedDevice, !device.formats.isEmpty {
                    FormatPopoverButton(
                        isPresented: showFormatPopover,
                        onSetPresented: { showFormatPopover = $0 },
                        formats: device.formats,
                        selectedFormatID: engine.selectedFormatID,
                        bottleneckStatusMessage: engine.bottleneckStatusMessage,
                        onSelectFormat: { engine.selectFormat(id: $0) }
                    )
                    .equatable()
                }
            }

            Divider()
                .frame(height: 16)
                .opacity(0.4)

            // 2. Audio (Mute + Meter + Popover for Input & Gain)
            HStack(spacing: 4) {
                Button {
                    engine.isMuted.toggle()
                } label: {
                    Image(systemName: engine.isMuted || engine.selectedAudioDeviceID == nil
                          ? "speaker.slash.fill"
                          : "speaker.wave.2.fill")
                        .frame(width: 18)
                        .foregroundStyle(
                            engine.isMuted || engine.selectedAudioDeviceID == nil
                                ? DesignSurfaceTokens.secondaryText(for: colorScheme)
                                : Color.primary
                        )
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(ToolbarPillButtonStyle())
                .accessibilityLabel(engine.isMuted ? "Unmute live audio monitoring" : "Mute live audio monitoring")
                .help(engine.isMuted ? "Unmute live audio monitoring (⌘⇧M)" : "Mute live audio monitoring without affecting recordings (⌘⇧M)")

                Button {
                    showAudioPopover.toggle()
                } label: {
                    HStack(spacing: 6) {
                        AudioLevelMeterView(engine: engine)
                            .opacity(engine.selectedAudioDeviceID != nil && !engine.isMuted ? 1.0 : 0.35)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2)
                            .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(ToolbarPillButtonStyle(isActive: showAudioPopover))
                .accessibilityLabel("Audio routing and monitoring")
                .help("Choose audio input source, output speaker/headphones, and adjust monitoring gain")
                .popover(isPresented: $showAudioPopover, arrowEdge: .top) {
                    AudioPopoverView(engine: engine)
                }
            }

            Divider()
                .frame(height: 16)
                .opacity(0.4)

            // 3. Display & Latency Settings Popover
            Button {
                showVideoPopover.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "display")
                    if !compact {
                        Text("Display")
                            .font(.callout)
                            .lineLimit(1)
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(ToolbarPillButtonStyle(isActive: showVideoPopover))
            .accessibilityLabel("Display and latency settings")
            .help("Configure aspect ratio, scaling, color space / HDR, deinterlacing, VSync, and Automatic Latency Compensator")
            .popover(isPresented: $showVideoPopover, arrowEdge: .top) {
                DisplayPopoverView(
                    engine: engine,
                    display: $display,
                    suggestedProfileName: suggestedProfileName(),
                    onSaveProfile: onSaveProfile
                )
            }

            // 3b. Filter Effects Popover
            Button {
                showEffectsPopover.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "wand.and.stars")
                        .foregroundStyle(display.effects.hasAnyEffect ? prismAccent : Color.primary)
                    if !compact {
                        Text("Effects")
                            .font(.callout)
                            .lineLimit(1)
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(ToolbarPillButtonStyle(isActive: showEffectsPopover))
            .accessibilityLabel("Effects")
            .help("Add CRT, LCD and color effects, a .cube color LUT or a .metal shader")
            .popover(isPresented: $showEffectsPopover, arrowEdge: .top) {
                EffectsPopoverView(engine: engine, effectSettings: $display.effects, showsOriginal: $showsOriginal)
            }

            // 4. Screenshot + Record Button + Capture/Recording Options
            HStack(spacing: 4) {
                Button {
                    engine.takeScreenshot()
                } label: {
                    Image(systemName: "camera")
                        .foregroundStyle(.primary)
                }
                .buttonStyle(ToolbarPillButtonStyle())
                .disabled(!engine.isRunning)
                .accessibilityLabel("Save screenshot")
                .help("Save \(engine.recordingConfig.screenshotFormat == .avif ? "an" : "a") \(engine.recordingConfig.screenshotFormat.label) screenshot of the current frame to your Save Folder (⌘S)")

                if engine.isReplayBufferActive {
                    Button {
                        engine.saveInstantReplay()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.counterclockwise.circle.fill")
                                .foregroundStyle(engine.isSavingReplay ? .orange : prismAccent)
                                .symbolEffect(.pulse, isActive: engine.isSavingReplay)
                            if !compact {
                                Text("\(engine.replayBufferSeconds)s")
                                    .font(.caption.monospacedDigit().weight(.semibold))
                                    .lineLimit(1)
                            }
                        }
                        .fixedSize(horizontal: true, vertical: false)
                    }
                    .buttonStyle(ToolbarPillButtonStyle(isActive: engine.isSavingReplay))
                    .disabled(!engine.isRunning || engine.isSavingReplay)
                    .accessibilityLabel("Save \(engine.replayBufferSeconds)-second Instant Replay")
                    .help("Save Instant Replay of the last \(engine.replayBufferSeconds) seconds (⌘⇧L)")
                }

                HStack(spacing: 2) {
                    Button {
                        engine.toggleRecording()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: engine.isRecording ? "stop.circle.fill" : "record.circle")
                                .foregroundStyle(engine.isRecording ? .red : .primary)
                                .symbolEffect(.pulse, isActive: engine.isRecording)
                            if engine.isRecording {
                                RecordingDurationLabel(engine: engine)
                            }
                        }
                        .fixedSize(horizontal: true, vertical: false)
                    }
                    .buttonStyle(ToolbarPillButtonStyle(isActive: engine.isRecording || engine.isSplittingRecordingForHDR))
                    // Stopping must stay possible even if capture stopped mid-recording or an HDR split is pending.
                    .disabled((!engine.isRunning && !engine.isRecording && !engine.isSplittingRecordingForHDR) || (engine.isFinalizingRecording && !engine.isSplittingRecordingForHDR))
                    .accessibilityLabel(engine.isRecording ? "Stop recording" : (engine.isSplittingRecordingForHDR ? "Cancel HDR recording split" : "Start recording"))
                    .help(engine.isRecording ? "Stop video recording and finalize file (⌘⇧R)" : (engine.isSplittingRecordingForHDR ? "Cancel pending HDR recording restart (⌘⇧R)" : "Start hardware-accelerated video recording (⌘⇧R)"))

                    Button {
                        showRecordingPopover.toggle()
                    } label: {
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2)
                            .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                    }
                    .buttonStyle(ToolbarPillButtonStyle(isActive: showRecordingPopover))
                    .accessibilityLabel("Capture and recording options")
                    .help("Configure screenshot format (PNG, JPEG, HEIC), recording codec, bitrate, Instant Replay, and Save Folder")
                    .popover(isPresented: $showRecordingPopover, arrowEdge: .top) {
                        RecordingPopoverView(
                            recordingConfig: $engine.recordingConfig,
                            replayBufferEnabled: $engine.replayBufferEnabled,
                            replayBufferSeconds: $engine.replayBufferSeconds,
                            isReplaySuspendedForMemoryPressure: engine.isReplaySuspendedForMemoryPressure,
                            isRecording: engine.isRecording,
                            isHDRSource: engine.isHDRSignalDetected || engine.recordingConfig.colorSpaceMode.isHDR
                        )
                    }
                }
            }

            // 5. HUD Toggle
            Button {
                showHUD.toggle()
            } label: {
                Image(systemName: showHUD ? "gauge.with.dots.needle.67percent" : "gauge.with.dots.needle.0percent")
                    .foregroundStyle(showHUD ? prismAccent : DesignSurfaceTokens.secondaryText(for: colorScheme))
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(ToolbarPillButtonStyle(isActive: showHUD))
            .accessibilityLabel(showHUD ? "Hide telemetry HUD" : "Show telemetry HUD")
            .help("Toggle the live FPS, bandwidth, GPU render time, and drop counter HUD (⌘I)")

            // 6. Always on Top
            Button {
                alwaysOnTop.toggle()
            } label: {
                Image(systemName: alwaysOnTop ? "pin.fill" : "pin")
                    .foregroundStyle(alwaysOnTop ? prismAccent : DesignSurfaceTokens.secondaryText(for: colorScheme))
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(ToolbarPillButtonStyle(isActive: alwaysOnTop))
            .accessibilityLabel(alwaysOnTop ? "Disable float on top" : "Enable float on top")
            .help("Keep Prism Capture floating above all other windows while playing or multitasking (⌘T)")
        }
    }

    private func suggestedProfileName() -> String {
        let device = selectedDevice
        let deviceName = device?.localizedName ?? "Capture"
        let format = device?.formats.first(where: { $0.id == engine.selectedFormatID })
        if let format {
            return "\(deviceName) • \(format.resolutionLabel)"
        }
        return deviceName
    }

    private var selectedDevice: VideoDeviceOption? {
        engine.videoDevices.first { $0.id == engine.selectedVideoDeviceID }
    }
}

// MARK: - Isolated Source & Format Popovers (Shielded from 10 Hz Telemetry Ticks)

private struct SourcePopoverButton: View, Equatable {
    let isPresented: Bool
    let onSetPresented: (Bool) -> Void
    let devices: [VideoDeviceOption]
    let selectedDeviceID: String?
    let selectedDeviceName: String
    let onSelectDevice: (String?) -> Void
    let onRefresh: () -> Void

    @State private var searchText = ""
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.prismAccent) private var prismAccent

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.isPresented == rhs.isPresented
            && lhs.devices == rhs.devices
            && lhs.selectedDeviceID == rhs.selectedDeviceID
            && lhs.selectedDeviceName == rhs.selectedDeviceName
    }

    private var filteredDevices: [VideoDeviceOption] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return devices }
        return devices.filter {
            $0.localizedName.localizedCaseInsensitiveContains(query)
                || $0.manufacturer.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        Button {
            onSetPresented(!isPresented)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "cable.connector")
                    .foregroundStyle(prismAccent)
                    .fixedSize()
                Text(selectedDeviceName)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
        }
        .layoutPriority(-1)
        .buttonStyle(ToolbarPillButtonStyle(isActive: isPresented))
        .accessibilityLabel("Capture source")
        .accessibilityValue(selectedDeviceName)
        .help("Switch capture source, refresh devices, or return to the start screen")
        .popover(
            isPresented: Binding(get: { isPresented }, set: { onSetPresented($0) }),
            arrowEdge: .top
        ) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text("Capture Source")
                        .font(.headline)
                    Spacer()
                    Button(action: onRefresh) {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption.weight(.medium))
                    }
                    .adaptiveGlassButton()
                    .controlSize(.small)
                    .accessibilityLabel("Refresh capture devices")
                    .help("Refresh capture devices (⌘R)")

                    Button {
                        onSetPresented(false)
                        onSelectDevice(nil)
                    } label: {
                        Label("Home", systemImage: "house")
                            .font(.caption.weight(.medium))
                    }
                    .adaptiveGlassButton()
                    .controlSize(.small)
                    .help("Disconnect current feed and return to Home screen (⌥⌘E)")
                }

                if devices.count > 4 {
                    TextField("Filter sources…", text: $searchText)
                        .textFieldStyle(.roundedBorder)
                }

                if filteredDevices.isEmpty {
                    Text("No matching capture devices")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 20)
                } else {
                    AdaptiveScrollContainer(
                        maxHeight: 240,
                        topFade: 14,
                        bottomFade: 16,
                        overflowTopPadding: 8,
                        overflowBottomPadding: 10
                    ) {
                        VStack(spacing: 2) {
                            ForEach(filteredDevices) { device in
                                let isSelected = (device.id == selectedDeviceID)
                                let isBottlenecked = device.usbLink?.isBottleneckedFor1080p60 == true
                                Button {
                                    onSetPresented(false)
                                    onSelectDevice(device.id)
                                } label: {
                                    HStack(spacing: 9) {
                                        Image(systemName: device.connectionKind.symbolName)
                                            .font(.callout)
                                            .foregroundStyle(isSelected ? prismAccent : .primary.opacity(0.75))
                                            .frame(width: 18)

                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(device.localizedName)
                                                .font(.callout.weight(isSelected ? .semibold : .regular))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)

                                            Text(device.connectionSubtitle)
                                                .font(.caption2)
                                                .foregroundStyle(isBottlenecked ? DesignSurfaceTokens.warningText(for: colorScheme) : Color.primary.opacity(0.76))
                                                .lineLimit(1)
                                        }

                                        Spacer()

                                        if isSelected {
                                            Image(systemName: "checkmark")
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(prismAccent)
                                        }
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 6)
                                    .modifier(ListRowHighlightModifier(cornerRadius: 8, isSelected: isSelected))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.trailing, 14)
                    }
                    .padding(.trailing, -14)
                }
            }
            .frame(minWidth: 270, idealWidth: 290, maxWidth: 315)
            .padding(14)
        }
    }
}

private struct FormatPopoverButton: View, Equatable {
    let isPresented: Bool
    let onSetPresented: (Bool) -> Void
    let formats: [VideoFormatOption]
    let selectedFormatID: String?
    let bottleneckStatusMessage: String?
    let onSelectFormat: (String) -> Void

    @State private var selectedGoal: FormatFilterGoal = .all

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.isPresented == rhs.isPresented
            && lhs.formats == rhs.formats
            && lhs.selectedFormatID == rhs.selectedFormatID
            && lhs.bottleneckStatusMessage == rhs.bottleneckStatusMessage
    }

    private var selectedFormatLabel: String {
        guard let fmt = formats.first(where: { $0.id == selectedFormatID }) else {
            return "Auto"
        }
        return "\(fmt.resolutionLabel) • \(fmt.fpsLabel)fps"
    }

    var body: some View {
        Button {
            onSetPresented(!isPresented)
        } label: {
            HStack(spacing: 4) {
                if bottleneckStatusMessage != nil {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .fixedSize()
                }
                Text(selectedFormatLabel)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.primary.opacity(isPresented ? 1.0 : 0.92))
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9))
                    .foregroundStyle(.primary.opacity(0.72))
                    .fixedSize()
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .buttonStyle(ContrastedCapsulePillStyle(isActive: isPresented))
        .accessibilityLabel("Video format")
        .accessibilityValue(selectedFormatLabel)
        .help(bottleneckStatusMessage ?? "Filter by capture priority (Lowest Latency, Best Quality, Low Bandwidth) and pick resolution, FPS & encoding")
        .popover(
            isPresented: Binding(get: { isPresented }, set: { onSetPresented($0) }),
            arrowEdge: .top
        ) {
            FormatPopoverContent(
                formats: formats,
                selectedFormatID: selectedFormatID,
                selectedGoal: $selectedGoal,
                maxScrollHeight: 260,
                bottleneckStatusMessage: bottleneckStatusMessage,
                onSelectFormat: onSelectFormat
            )
            .frame(minWidth: 300, idealWidth: 330, maxWidth: 360)
            .padding(16)
        }
    }
}

private struct AudioLevelMeterView: View {
    let engine: CaptureEngine

    var body: some View {
        let level = CGFloat(min(max(engine.audioPeakLevel, 0), 1))
        ZStack(alignment: .leading) {
            Capsule()
                .fill(.primary.opacity(0.16))
                .frame(width: 28, height: 5)
            Capsule()
                .fill(level > 0.85 ? Color.red : (level > 0.6 ? Color.yellow : Color.green))
                .frame(width: max(3, 28 * level), height: 5)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Audio level meter")
        .accessibilityValue(
            engine.selectedAudioDeviceID == nil
                ? "No input"
                : (engine.isMuted ? "Muted" : "Input level \(Int(level * 100)) percent")
        )
        .help("Live Audio Input Level")
    }
}

// MARK: - Interactive Pill Styling

private struct ToolbarPillButtonStyle: ButtonStyle {
    var isActive: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        ToolbarPillButtonBody(configuration: configuration, isActive: isActive)
    }

    private struct ToolbarPillButtonBody: View {
        let configuration: Configuration
        let isActive: Bool
        @State private var isHovered = false
        @Environment(\.prismAccent) private var prismAccent

        private var fill: Color {
            if configuration.isPressed { return Color.primary.opacity(0.18) }
            if isActive { return prismAccent.opacity(0.16) }
            if isHovered { return Color.primary.opacity(0.10) }
            return .clear
        }

        private var stroke: Color {
            if isActive { return prismAccent.opacity(0.50) }
            if isHovered { return Color.primary.opacity(0.16) }
            return .clear
        }

        var body: some View {
            configuration.label
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(fill, in: Capsule())
                .overlay(Capsule().strokeBorder(stroke, lineWidth: 1))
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

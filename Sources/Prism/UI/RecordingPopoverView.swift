import SwiftUI

// MARK: - Capture & Recording Options Popover

private enum ReplayDurationOption: Int, CaseIterable, Identifiable, Hashable {
    case sec15 = 15
    case sec30 = 30
    case sec60 = 60

    var id: Int { rawValue }
    var label: String { "\(rawValue)s" }
}

struct RecordingPopoverView: View {
    @Binding var recordingConfig: RecordingConfig
    @Binding var replayBufferEnabled: Bool
    @Binding var replayBufferSeconds: Int
    var isReplaySuspendedForMemoryPressure: Bool = false
    let isRecording: Bool
    var isHDRSource: Bool = false

    @Environment(\.colorScheme) private var colorScheme
    @State private var draftCustomBitrate: Int?

    private var bitrateOptions: [DropdownMenuOption<RecordingBitrate>] {
        RecordingBitrate.allCases.map { bitrate in
            DropdownMenuOption(
                value: bitrate,
                title: bitrate == .custom ? "Custom…" : "\(bitrate.shortLabel) Mbps",
                showDividerBefore: bitrate == .custom
            )
        }
    }

    private var selectedBitrateTitle: String {
        recordingConfig.bitrate == .custom
            ? "Custom"
            : "\(recordingConfig.effectiveBitrateMbps) Mbps"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Capture & Recording")
                .font(.headline)

            PopoverSectionCard(spacing: 8) {
                PopoverDropdownRow(
                    label: "Screenshot Format",
                    title: recordingConfig.screenshotFormat.label,
                    options: ScreenshotFormat.allCases.map { DropdownMenuOption(value: $0, title: $0.label) },
                    selection: $recordingConfig.screenshotFormat,
                    menuWidth: 136
                )
                .help("PNG saves lossless stills (16-bit BT.2100 PQ in HDR); JPEG creates compact universal photos (ISO HDR gain map on macOS 15+); HEIC captures 10-bit HDR-ready stills")

                HStack {
                    Text("Apply Filters & Color")
                        .font(.callout)
                    Spacer()
                    Toggle("Apply Filters & Color", isOn: $recordingConfig.includeEffectsInScreenshots)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                }
                .help("Apply active GPU shaders, LUTs, aspect override, and color adjustments to saved screenshots; turn off to save raw frames")
            }

            PopoverSectionCard(spacing: 8) {
                PopoverDropdownRow(
                    label: "Video Codec",
                    title: recordingConfig.codec.rawValue,
                    options: RecordingCodec.allCases.map { DropdownMenuOption(value: $0, title: $0.rawValue) },
                    selection: $recordingConfig.codec,
                    menuWidth: 136
                )
                .help("H.264/HEVC record compact MP4 files (HEVC preserves 10-bit HDR); ProRes 422 writes editing-grade MOV files")

                if isHDRSource && recordingConfig.codec == .h264 {
                    Label("HDR active: upgrades H.264 to 10-bit HEVC Main10 (.mp4).", systemImage: "info.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if recordingConfig.codec.supportsBitrateControl {
                    PopoverDropdownRow(
                        label: "Bitrate",
                        title: selectedBitrateTitle,
                        options: bitrateOptions,
                        selection: $recordingConfig.bitrate,
                        menuWidth: 136
                    )
                    .help("Higher bitrates preserve fast motion detail in recordings; choose Custom to set an exact Mbps target")

                    if recordingConfig.bitrate == .custom {
                        let displayedBitrate = draftCustomBitrate ?? recordingConfig.customBitrateMbps
                        HStack(spacing: 10) {
                            Slider(
                                value: Binding(
                                    get: { Double(displayedBitrate) },
                                    set: { draftCustomBitrate = Int($0.rounded()) }
                                ),
                                in: Double(RecordingConfig.minBitrateMbps)...Double(RecordingConfig.maxBitrateMbps),
                                onEditingChanged: { editing in
                                    if !editing {
                                        if let committed = draftCustomBitrate,
                                           committed != recordingConfig.customBitrateMbps {
                                            recordingConfig.customBitrateMbps = committed
                                        }
                                        draftCustomBitrate = nil
                                    }
                                }
                            )
                            .frame(maxWidth: .infinity)
                            .transaction { $0.animation = nil }

                            EditableNumberPill(
                                value: Binding(
                                    get: { draftCustomBitrate ?? recordingConfig.customBitrateMbps },
                                    set: { newValue in
                                        draftCustomBitrate = nil
                                        recordingConfig.customBitrateMbps = newValue
                                    }
                                ),
                                range: RecordingConfig.minBitrateMbps...RecordingConfig.maxBitrateMbps,
                                unit: "Mbps",
                                numberWidth: 38
                            )
                            .help("Click to type an exact recording bitrate in Mbps")
                        }
                    }
                }

                Divider()
                    .opacity(0.35)

                HStack {
                    Text("Apply Filters & Color")
                        .font(.callout)
                    Spacer()
                    Toggle("Apply Filters & Color", isOn: $recordingConfig.includeEffectsInRecordings)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                }
                .help("Burn active GPU shaders, LUTs, color adjustments, and aspect override into saved video recordings")

                HStack {
                    Text("Include Audio")
                        .font(.callout)
                    Spacer()
                    Toggle("Include Audio", isOn: $recordingConfig.includeAudio)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                }
                .help("Include the active capture audio input track inside saved video recordings")

                HStack {
                    Text("Auto-Split on SDR → HDR")
                        .font(.callout)
                    Spacer()
                    Toggle("Auto-Split on SDR → HDR", isOn: $recordingConfig.autoSplitRecordingOnHDRSwitch)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                }
                .help("Automatically finishes the active SDR recording and starts a new 10-bit HDR clip when a console switches from SDR to HDR mid-recording")
            }
            .disabled(isRecording)
            .opacity(isRecording ? 0.55 : 1.0)

            PopoverSectionCard(spacing: 8) {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Instant Replay")
                            .font(.callout)
                        Text("Rolls last \(replayBufferSeconds)s · ⌘⇧L")
                            .font(.caption2)
                            .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if replayBufferEnabled {
                        RecessedDropdownMenu(
                            title: "\(replayBufferSeconds)s",
                            options: ReplayDurationOption.allCases.map { DropdownMenuOption(value: $0, title: $0.label) },
                            selection: Binding(
                                get: { ReplayDurationOption(rawValue: replayBufferSeconds) ?? .sec30 },
                                set: { replayBufferSeconds = $0.rawValue }
                            ),
                            horizontalPadding: 8,
                            verticalPadding: 4
                        )
                        .frame(width: 74)
                        .help("Rolling Instant Replay buffer duration")
                    }
                    Toggle("Instant Replay", isOn: $replayBufferEnabled)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                }
                .help("Continuously buffers rolling hardware-encoded segments with zero preview latency impact so you can clip the last \(replayBufferSeconds)s on demand")

                if replayBufferEnabled && isReplaySuspendedForMemoryPressure {
                    HStack(spacing: 5) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2)
                        Text("Paused due to low system memory — resumes automatically")
                            .font(.caption2)
                    }
                    .foregroundStyle(.orange)
                }
            }

            PopoverSectionCard {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Save Folder")
                        .font(.caption)
                        .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                    HStack(spacing: 8) {
                        HStack(spacing: 6) {
                            Image(systemName: "folder")
                                .font(.caption)
                                .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                            Text(recordingConfig.effectiveDirectory.lastPathComponent)
                                .font(.caption.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .modifier(RecessedFieldSurfaceModifier(cornerRadius: 7))
                        .help(recordingConfig.effectiveDirectory.path)

                        if recordingConfig.customDirectory != nil {
                            Button("Reset") {
                                recordingConfig.customDirectory = nil
                            }
                            .adaptiveGlassButton()
                            .controlSize(.small)
                            .help("Restore default ~/Movies/Prism Capture folder")
                        }

                        Button("Choose…") {
                            RecordingDirectoryActions.choose(
                                initialDirectory: recordingConfig.effectiveDirectory
                            ) { url in
                                recordingConfig.customDirectory = url
                            }
                        }
                        .adaptiveGlassButton()
                        .controlSize(.small)
                        .help("Choose folder where screenshots and recordings are saved")

                        Button("Open") {
                            RecordingDirectoryActions.openInFinder(recordingConfig.effectiveDirectory)
                        }
                        .adaptiveGlassButton()
                        .controlSize(.small)
                        .help("Open Save Folder in Finder")
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .frame(minWidth: 325, idealWidth: 340, maxWidth: 365)
        .padding(16)
    }
}

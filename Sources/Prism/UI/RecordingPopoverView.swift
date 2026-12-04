import AppKit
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

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Capture & Recording")
                .font(.headline)

            PopoverSectionCard(spacing: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Screenshot Format")
                        .font(.caption)
                        .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                    AnimatedSegmentedControl(
                        options: ScreenshotFormat.allCases,
                        selection: $recordingConfig.screenshotFormat,
                        label: { $0.label }
                    )
                    .help("PNG saves lossless stills; JPEG creates compact universal photos; HEIC captures high-efficiency HDR-ready stills")
                }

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

            PopoverSectionCard(spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Video Codec")
                        .font(.caption)
                        .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                    AnimatedSegmentedControl(
                        options: RecordingCodec.allCases,
                        selection: $recordingConfig.codec,
                        label: { $0.rawValue }
                    )
                    .help("H.264/HEVC record compact MP4 files (HEVC preserves 10-bit HDR); ProRes 422 writes editing-grade MOV files")

                    if isHDRSource && recordingConfig.codec == .h264 {
                        Label("HDR source: H.264 records 8-bit, which bands. Choose HEVC or ProRes 422 to keep 10-bit HDR.", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if recordingConfig.codec.supportsBitrateControl {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Bitrate")
                                .font(.caption)
                                .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                            Spacer()
                            Text("\(recordingConfig.effectiveBitrateMbps) Mbps")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                        }

                        AnimatedSegmentedControl(
                            options: RecordingBitrate.allCases,
                            selection: $recordingConfig.bitrate,
                            label: { $0.shortLabel }
                        )
                        .help("Higher bitrates preserve fast motion detail in recordings; choose Custom to type an exact Mbps target")

                        if recordingConfig.bitrate == .custom {
                            HStack(spacing: 10) {
                                Slider(
                                    value: Binding(
                                        get: { Double(recordingConfig.customBitrateMbps) },
                                        set: { recordingConfig.customBitrateMbps = Int($0.rounded()) }
                                    ),
                                    in: Double(RecordingConfig.minBitrateMbps)...Double(RecordingConfig.maxBitrateMbps)
                                )

                                EditableNumberPill(
                                    value: $recordingConfig.customBitrateMbps,
                                    range: RecordingConfig.minBitrateMbps...RecordingConfig.maxBitrateMbps,
                                    unit: "Mbps",
                                    numberWidth: 38
                                )
                                .help("Click to type an exact recording bitrate in Mbps")
                            }
                        }
                    }
                }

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
            }
            .disabled(isRecording)
            .opacity(isRecording ? 0.55 : 1.0)

            PopoverSectionCard(spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Instant Replay Buffer")
                            .font(.callout)
                        Text("Rolls last \(replayBufferSeconds)s in background (⌘⇧L to save)")
                            .font(.caption2)
                            .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                    }
                    Spacer()
                    Toggle("Instant Replay Buffer", isOn: $replayBufferEnabled)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                }
                .help("Continuously buffers rolling hardware-encoded segments with zero preview latency impact so you can clip the last \(replayBufferSeconds)s on demand")

                if replayBufferEnabled {
                    if isReplaySuspendedForMemoryPressure {
                        HStack(spacing: 5) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption2)
                            Text("Paused due to low system memory — resumes automatically")
                                .font(.caption2)
                        }
                        .foregroundStyle(.orange)
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Replay Length")
                            .font(.caption)
                            .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                        AnimatedSegmentedControl(
                            options: ReplayDurationOption.allCases,
                            selection: Binding(
                                get: { ReplayDurationOption(rawValue: replayBufferSeconds) ?? .sec30 },
                                set: { replayBufferSeconds = $0.rawValue }
                            ),
                            label: { $0.label }
                        )
                    }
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
        .frame(minWidth: 315, idealWidth: 340, maxWidth: 365)
        .padding(16)
    }
}

/// Native AppKit top-edge vertical resize grip for popovers. Uses `resetCursorRects()` for
/// leak-free `resizeUpDown` cursors and tracks `NSEvent.mouseLocation.y` in screen coordinates
/// so dragging up and down remains rock-solid while the popover resizes underneath.

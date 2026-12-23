import SwiftUI

extension PrismSettingsView {
    // MARK: - Recording Tab

    var recordingTab: some View {
        Form {
            Section("Screenshots (⌘S)") {
                LabeledContent("Format") {
                    AnimatedSegmentedControl(
                        options: ScreenshotFormat.allCases,
                        selection: $engine.recordingConfig.screenshotFormat,
                        useCapsule: false,
                        label: { $0.label }
                    )
                    .frame(width: 216)
                }

                settingsToggle(
                    "Apply Filters & Color",
                    subtitle: "Includes active shaders, LUTs, color adjustments, and aspect override in stills",
                    isOn: $engine.recordingConfig.includeEffectsInScreenshots
                )
            }

            Section("Video Recording (⌘⇧R)") {
                LabeledContent("Codec") {
                    AnimatedSegmentedControl(
                        options: RecordingCodec.allCases,
                        selection: $engine.recordingConfig.codec,
                        useCapsule: false,
                        label: { $0.rawValue }
                    )
                    .frame(width: 246)
                }
                .disabled(engine.isRecording)

                if engine.recordingConfig.codec.supportsBitrateControl {
                    Picker("Target Bitrate", selection: $engine.recordingConfig.bitrate) {
                        ForEach(RecordingBitrate.allCases) { bitrate in
                            Text(bitrate == .custom ? "Custom…" : "\(bitrate.shortLabel) Mbps")
                                .tag(bitrate)
                        }
                    }
                    .disabled(engine.isRecording)

                    if engine.recordingConfig.bitrate == .custom {
                        LabeledContent("Custom Bitrate") {
                            let displayedBitrate = draftCustomBitrate ?? engine.recordingConfig.customBitrateMbps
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
                                               committed != engine.recordingConfig.customBitrateMbps {
                                                engine.recordingConfig.customBitrateMbps = committed
                                            }
                                            draftCustomBitrate = nil
                                        }
                                    }
                                )
                                .transaction { $0.animation = nil }
                                Text("\(displayedBitrate) Mbps")
                                    .font(.callout.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .frame(width: 68, alignment: .trailing)
                            }
                            .frame(maxWidth: 230)
                        }
                        .disabled(engine.isRecording)
                    }
                }

                if engine.recordingConfig.codec == .h264
                    && (engine.isHDRSignalDetected || engine.recordingConfig.colorSpaceMode.isHDR) {
                    Text("HDR active: recordings automatically upgrade from H.264 to 10-bit HEVC Main10 (.mp4).")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                settingsToggle(
                    "Apply Filters & Color",
                    subtitle: "Burns active CRT/LCD shaders, LUTs, color adjustments, and aspect override into recordings and Instant Replay",
                    isOn: $engine.recordingConfig.includeEffectsInRecordings
                )
                .disabled(engine.isRecording)

                settingsToggle(
                    "Include Audio",
                    subtitle: "Records active capture audio alongside video",
                    isOn: $engine.recordingConfig.includeAudio
                )
                .disabled(engine.isRecording)

                settingsToggle(
                    "Auto-Split on SDR → HDR",
                    subtitle: "Stops the active SDR recording and immediately starts a new 10-bit HDR clip when the source switches to HDR",
                    isOn: $engine.recordingConfig.autoSplitRecordingOnHDRSwitch
                )
                .disabled(engine.isRecording)
            }

            Section("Instant Replay (⌘⇧L)") {
                settingsToggle(
                    "Instant Replay Buffer",
                    subtitle: "Rolls hardware-encoded segments in the background with zero preview latency impact",
                    isOn: $engine.replayBufferEnabled
                )

                if engine.replayBufferEnabled {
                    LabeledContent("Replay Length") {
                        AnimatedSegmentedControl(
                            options: SettingsReplayDuration.allCases,
                            selection: Binding(
                                get: { SettingsReplayDuration(rawValue: engine.replayBufferSeconds) ?? .sec30 },
                                set: { engine.replayBufferSeconds = $0.rawValue }
                            ),
                            useCapsule: false,
                            label: { $0.label }
                        )
                        .frame(width: 216)
                    }
                }
            }

            Section("Save Location") {
                LabeledContent {
                    HStack(spacing: 6) {
                        if engine.recordingConfig.customDirectory != nil {
                            Button("Reset") {
                                engine.recordingConfig.customDirectory = nil
                            }
                            .adaptiveGlassButton()
                            .controlSize(.small)
                            .help("Restore default ~/Movies/Prism Capture folder")
                        }

                        Button("Choose…") {
                            RecordingDirectoryActions.choose(
                                initialDirectory: engine.recordingConfig.effectiveDirectory
                            ) { url in
                                engine.recordingConfig.customDirectory = url
                            }
                        }
                        .adaptiveGlassButton()
                        .controlSize(.small)

                        Button("Open") {
                            RecordingDirectoryActions.openInFinder(engine.recordingConfig.effectiveDirectory)
                        }
                        .adaptiveGlassButton()
                        .controlSize(.small)
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "folder.fill")
                            .foregroundStyle(prismAccent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(engine.recordingConfig.effectiveDirectory.lastPathComponent)
                                .font(.body)
                                .lineLimit(1)
                            Text(abbreviatedPath(engine.recordingConfig.effectiveDirectory))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .help(engine.recordingConfig.effectiveDirectory.path)
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Sources Tab

    var sourcesTab: some View {
        let query = sourceSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let connectedIDs = Set(engine.videoDevices.map(\.id))
        let disconnectedHidden = settings.hiddenVideoSources.filter { !connectedIDs.contains($0.id) }
        let filteredConnected = query.isEmpty
            ? engine.videoDevices
            : engine.videoDevices.filter {
                $0.localizedName.localizedCaseInsensitiveContains(query)
                    || $0.connectionSubtitle.localizedCaseInsensitiveContains(query)
            }
        let filteredDisconnected = query.isEmpty
            ? disconnectedHidden
            : disconnectedHidden.filter { $0.name.localizedCaseInsensitiveContains(query) }
        let totalCount = engine.videoDevices.count + disconnectedHidden.count
        let hiddenCount = settings.hiddenVideoSources.count

        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("Search video sources…", text: $sourceSearchText)
                        .textFieldStyle(.plain)
                        .font(.callout)
                    if !sourceSearchText.isEmpty {
                        Button {
                            sourceSearchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear search")
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(.primary.opacity(0.12), lineWidth: 0.75)
                )

                Button {
                    engine.refreshDevices(autoSelectIfNeeded: false)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.callout)
                }
                .adaptiveGlassButton()
                .controlSize(.small)
                .accessibilityLabel("Refresh video sources")
                .help("Refresh connected video sources")

                if hiddenCount > 0 {
                    Button("Show All") {
                        settings.hiddenVideoSources.removeAll()
                    }
                    .adaptiveGlassButton()
                    .controlSize(.small)
                    .help("Show all hidden video sources")
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)
            .padding(.bottom, 10)

            Divider()

            Form {
                if totalCount == 0 {
                    Section {
                        Text("No video sources detected.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                } else if filteredConnected.isEmpty && filteredDisconnected.isEmpty {
                    Section {
                        HStack {
                            Text("No video sources match \"\(query)\".")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Clear Search") {
                                sourceSearchText = ""
                            }
                            .adaptiveGlassButton()
                            .controlSize(.small)
                        }
                    }
                } else {
                    if !filteredConnected.isEmpty {
                        Section {
                            ForEach(filteredConnected) { device in
                                Toggle(isOn: Binding(
                                    get: { !settings.isVideoSourceHidden(device.id) },
                                    set: { show in
                                        settings.setVideoSourceHidden(!show, id: device.id, name: device.localizedName)
                                    }
                                )) {
                                    HStack(spacing: 8) {
                                        Image(systemName: device.connectionKind.symbolName)
                                            .foregroundStyle(.secondary)
                                            .frame(width: 18)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(device.localizedName)
                                                .lineLimit(1)
                                            Text(device.connectionSubtitle)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                }
                            }
                        } header: {
                            Text("Connected (\(filteredConnected.count))")
                        } footer: {
                            Text("Hidden sources are omitted from the Home launcher and control bar. Saved presets and active capture sessions are unaffected.")
                        }
                    }

                    if !filteredDisconnected.isEmpty {
                        Section("Disconnected · Hidden (\(filteredDisconnected.count))") {
                            ForEach(filteredDisconnected) { hidden in
                                Toggle(isOn: Binding(
                                    get: { false },
                                    set: { show in
                                        if show {
                                            settings.setVideoSourceHidden(false, id: hidden.id, name: hidden.name)
                                        }
                                    }
                                )) {
                                    HStack(spacing: 8) {
                                        Image(systemName: "video.slash")
                                            .foregroundStyle(.secondary)
                                            .frame(width: 18)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(hidden.name)
                                                .lineLimit(1)
                                            Text("Disconnected · Hidden")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
        }
    }

    // MARK: - Advanced Tab

    var advancedTab: some View {
        Form {
            Section {
                settingsToggle(
                    "VSync DisplayLink Presenter (Experimental)",
                    subtitle: settings.display.vsyncEnabled
                        ? "Paces VSync presentation with CAMetalDisplayLink and skips idle refreshes when no new capture frame has arrived"
                        : "Enable VSync in the Display popover to activate CAMetalDisplayLink presentation",
                    isOn: $settings.display.useMetalDisplayLink
                )
                .disabled(!settings.display.vsyncEnabled)
            } header: {
                Text("Rendering")
            } footer: {
                Text("Only active when VSync is on. Off by default; turn off to return to immediate submission.")
            }

            Section("Audio") {
                settingsToggle(
                    "Adaptive Audio Ring Buffer (Experimental)",
                    subtitle: "Lowers live audio buffer target by 128 frames after 60 clean seconds (floor: max(2× device quantum, 512) frames). Restores 32 ms default immediately on any underrun.",
                    isOn: $engine.adaptiveAudioLatencyEnabled
                )
            }

            Section("Latency Measurement") {
                LabeledContent {
                    Button("Measure Latency…") {
                        showLatencyMeasurement = true
                    }
                    .adaptiveGlassButton()
                    .controlSize(.small)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("End-to-End Latency Test")
                        Text("Measure HDMI loopback latency automatically or open a 240 fps slow-mo clock")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("Diagnostics") {
                LabeledContent {
                    Button("Copy Diagnostics…") {
                        settings.showDiagnosticsSheet = true
                    }
                    .adaptiveGlassButton()
                    .controlSize(.small)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Support Report")
                        Text("Preview and copy a privacy-scrubbed snapshot of telemetry, settings, and recent logs")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

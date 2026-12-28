import SwiftUI

private enum PresetFilterOption: String, CaseIterable, Identifiable {
    case all = "All"
    case ready = "Ready"

    var id: String { rawValue }
    var readyOnly: Bool { self == .ready }

    init(readyOnly: Bool) {
        self = readyOnly ? .ready : .all
    }
}

extension HomeLauncherView {
    // MARK: - Video Sources

    func sourcesPanel(_ layout: HomeLayout) -> some View {
        VStack(alignment: .leading, spacing: HomeLayout.padding) {
            ScrollViewReader { scroller in
                AdaptiveScrollContainer(
                    maxHeight: layout.pictureSize.height,
                    topFade: 0,
                    bottomFade: 12,
                    overflowTopPadding: 0,
                    overflowBottomPadding: 8
                ) {
                    VStack(spacing: 4) {
                        ForEach(devices) { device in
                            sourceRow(device, isSmall: layout.isSmall)
                                .id(device.id)
                        }
                    }
                    .padding(.trailing, HomeLayout.padding)
                }
                .onChange(of: selectedDevice?.id) { _, id in
                    if let id { scroller.scrollTo(id) }
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
            // The scroll bar belongs in the margin, not on the rows.
            .padding(.trailing, -HomeLayout.padding)
            .focusable(interactions: .edit)
            .focused($isSourceListFocused)
            // The selection already shows where the keyboard acts, as in other lists.
            .focusEffectDisabled()
            .onMoveCommand(perform: moveSelection)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Video Sources")

            refreshButton
        }
        .padding(HomeLayout.padding)
        .onAppear { isSourceListFocused = true }
    }

    private func sourceRow(_ device: VideoDeviceOption, isSmall: Bool) -> some View {
        let isSelected = device.id == selectedDevice?.id
        let isSlow = device.usbLink?.isBottleneckedFor1080p60 == true
        return Button {
            select(device)
            isSourceListFocused = true
        } label: {
            HStack(spacing: isSmall ? 8 : 12) {
                Image(systemName: device.connectionKind.symbolName)
                    .font(.system(size: 15))
                    .foregroundStyle(isSelected ? Color.primary : DesignSurfaceTokens.secondaryText(for: colorScheme))
                    .frame(width: 22)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(device.localizedName)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                    HStack(spacing: 4) {
                        if isSlow {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 9))
                                .accessibilityHidden(true)
                        }
                        Text(isSlow ? "\(device.connectionSubtitle) • Slow" : device.connectionSubtitle)
                    }
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(isSlow ? DesignSurfaceTokens.warningText(for: colorScheme) : DesignSurfaceTokens.secondaryText(for: colorScheme))
                }
                .lineLimit(1)

                Spacer(minLength: 4)

                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.callout.weight(.semibold))
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, isSmall ? 10 : 12)
            .frame(height: isSmall ? 42 : 48)
            .modifier(ListRowHighlightModifier(cornerRadius: 8, isSelected: isSelected, selectedFillOpacity: 0.28))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .help(isSlow ? "This USB connection is too slow for uncompressed 1080p at 60 fps. Prism picks a format that fits." : device.localizedName)
    }

    private func select(_ device: VideoDeviceOption) {
        guard selectedLauncherDeviceID != device.id else { return }
        withAnimation(.easeInOut(duration: 0.14)) {
            selectedLauncherDeviceID = device.id
            pendingFormatID = nil
            pendingFormatGoal = .all
        }
    }

    private func moveSelection(_ direction: MoveCommandDirection) {
        guard direction == .up || direction == .down,
              let index = devices.firstIndex(where: { $0.id == selectedDevice?.id }) else { return }
        let next = index + (direction == .up ? -1 : 1)
        if devices.indices.contains(next) { select(devices[next]) }
    }

    // MARK: - Format & Launch

    /// Sits under the preview, because both apply to the source shown there.
    func launchBar(_ layout: HomeLayout) -> some View {
        HStack(spacing: 8) {
            if let device = selectedDevice, !device.formats.isEmpty, let active = selectedEffectiveFormat {
                if !layout.isSmall {
                    Text("Format")
                }
                formatButton(device: device, active: active)
            }

            Spacer(minLength: 4)

            Button {
                guard let device = selectedDevice else { return }
                onLaunchCapture(device.id, pendingFormatID)
            } label: {
                Text(layout.isSmall ? "Launch" : "Launch Capture")
                    .fontWeight(.semibold)
            }
            .adaptiveGlassButton(prominent: true)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .disabled(selectedDevice == nil)
            .fixedSize()
            .accessibilityLabel("Launch Capture")
            .help(selectedDevice.map { "Start capture for \($0.localizedName)" } ?? "Select a capture source")
        }
        .frame(height: HomeLayout.barHeight)
    }

    private func formatButton(device: VideoDeviceOption, active: VideoFormatOption) -> some View {
        let best = selectedBestFormat
        let isManual = pendingFormatID != nil && pendingFormatID != best?.id
        let isThrottled = !isManual && autoBandwidthAdaptation && device.usbLink?.isBottleneckedFor1080p60 == true
        let note: String? = isThrottled
            ? "\(device.usbLink?.label ?? "USB 2.0") detected — selected \(active.displayName) (~\(active.bandwidthLabel)) to prevent drops"
            : nil
        let title = "\(active.resolutionLabel) · \(active.fpsLabel) fps"
        let mode = isManual ? active.codecOrPixelLabel : "Auto"

        return Button {
            showLauncherFormatPopover.toggle()
        } label: {
            HStack(spacing: 6) {
                ViewThatFits(in: .horizontal) {
                    Text("\(mode) · \(title)")
                    Text("\(mode) · \(active.resolutionLabel)")
                    Text(mode)
                }
                .monospacedDigit()
                .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                    .accessibilityHidden(true)
            }
        }
        .adaptiveGlassButton()
        .buttonBorderShape(.capsule)
        .controlSize(.large)
        .accessibilityLabel("Format")
        .accessibilityValue(isManual ? title : "Automatic, \(title)")
        .help(note ?? "Choose resolution, frame rate and pixel format")
        .popover(isPresented: $showLauncherFormatPopover, arrowEdge: .bottom) {
            FormatPopoverContent(
                formats: device.formats,
                selectedFormatID: active.id,
                selectedGoal: $pendingFormatGoal,
                maxScrollHeight: 250,
                bottleneckStatusMessage: note
            ) { chosenID in
                pendingFormatID = (chosenID == best?.id) ? nil : chosenID
            }
            .frame(width: 320)
            .padding(16)
        }
    }

    // MARK: - Presets

    func configurationsPanel(_ layout: HomeLayout) -> some View {
        VStack(spacing: HomeLayout.padding) {
            if profiles.isEmpty {
                emptyMessage(
                    "bookmark",
                    "No Presets Yet",
                    "Launch a source, set it up the way you like, then choose Save Preset in the Display panel."
                )
            } else {
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField(layout.isSmall ? "Search" : "Search presets…", text: $profileSearchText)
                            .textFieldStyle(.plain)
                            .font(.callout)
                        if !profileSearchText.isEmpty {
                            Button {
                                profileSearchText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Clear search")
                            .help("Clear search")
                        }
                    }
                    .padding(.horizontal, 9)
                    .frame(height: HomeLayout.barHeight)
                    .modifier(SelectableCardSurfaceModifier(cornerRadius: 8))

                    AnimatedSegmentedControl(
                        options: PresetFilterOption.allCases,
                        selection: Binding(
                            get: { PresetFilterOption(readyOnly: showConnectedPresetsOnly) },
                            set: { showConnectedPresetsOnly = $0.readyOnly }
                        ),
                        useCapsule: true,
                        label: { $0.rawValue }
                    )
                    .frame(width: 118)
                    .help("Show all saved presets or filter to presets whose capture device is currently connected")
                }

                if filteredProfiles.isEmpty {
                    emptyMessage("magnifyingglass", "No Matching Presets", nil) {
                        Button("Clear Filter") {
                            profileSearchText = ""
                            showConnectedPresetsOnly = false
                        }
                        .adaptiveGlassButton()
                        .buttonBorderShape(.capsule)
                        .controlSize(.large)
                    }
                } else {
                    AdaptiveScrollContainer(
                        maxHeight: layout.cardHeight - HomeLayout.barHeight - HomeLayout.padding * 2,
                        topFade: 0,
                        bottomFade: 14,
                        overflowTopPadding: 0,
                        overflowBottomPadding: HomeLayout.padding
                    ) {
                        VStack(spacing: 6) {
                            ForEach(filteredProfiles) { profile in
                                savedProfileRow(
                                    profile: profile,
                                    isConnected: CaptureProfileStore.matchingDevice(for: profile, in: allConnectedDevices) != nil
                                )
                            }
                        }
                        .padding(.trailing, HomeLayout.padding)
                    }
                    .frame(maxHeight: .infinity, alignment: .top)
                    .padding(.trailing, -HomeLayout.padding)
                }
            }
        }
        .padding([.horizontal, .top], HomeLayout.padding)
    }

    private func emptyMessage(
        _ icon: String,
        _ title: String,
        _ text: String?,
        @ViewBuilder button: () -> some View = { EmptyView() }
    ) -> some View {
        VStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                .padding(.bottom, 4)
                .accessibilityHidden(true)
            Text(title)
                .font(.headline)
            if let text {
                Text(text)
                    .font(.callout)
                    .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 280)
            }
            button()
                .padding(.top, 6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func savedProfileRow(profile: SavedCaptureProfile, isConnected: Bool) -> some View {
        HStack(spacing: 10) {
            if renamingProfileID == profile.id {
                HStack(spacing: 8) {
                    TextField("Preset name", text: $renameProfileText)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { commitRename(id: profile.id) }

                    Button("Save") { commitRename(id: profile.id) }
                        .adaptiveGlassButton(prominent: true)
                        .disabled(renameProfileText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    Button {
                        renamingProfileID = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Cancel renaming the preset")
                    .help("Cancel rename")
                }
                .padding(.vertical, 4)
            } else {
                Button {
                    onApplyProfile(profile)
                } label: {
                    HStack(spacing: 12) {
                        Circle()
                            .fill(isConnected ? Color.green : Color.secondary.opacity(0.45))
                            .frame(width: 8, height: 8)

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(profile.name)
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(isConnected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                                    .lineLimit(1)

                                if !isConnected {
                                    Text("Offline")
                                        .font(.caption2.bold())
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(.primary.opacity(0.08), in: Capsule())
                                }
                            }

                            Text("\(profile.deviceName) • \(profile.isFormatAutomatic ? "Automatic format" : profile.formatSummary)")
                                .font(.caption)
                                .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                                .lineLimit(1)

                            let maxVisibleTags = 2
                            let visibleTags = Array(profile.settingsTags.prefix(maxVisibleTags))
                            let overflowCount = max(0, profile.settingsTags.count - visibleTags.count)
                            HStack(spacing: 5) {
                                ForEach(visibleTags, id: \.self) { tag in
                                    Text(tag)
                                        .font(.caption2.weight(.medium))
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .foregroundStyle(isConnected ? prismAccent : Color.secondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(prismAccent.opacity(isConnected ? 0.16 : 0.06), in: Capsule())
                                }
                                if overflowCount > 0 {
                                    Text("+\(overflowCount)")
                                        .font(.caption2)
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(.primary.opacity(0.08), in: Capsule())
                                }
                            }
                        }

                        Spacer()

                        if isConnected {
                            Image(systemName: "play.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(prismAccent)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!isConnected)

                Menu {
                    profileMenuItems(for: profile, isConnected: isConnected)
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(4)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Options for \(profile.name)")
                .help("Rename or delete preset")
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 70)
        .modifier(SelectableCardSurfaceModifier(cornerRadius: 8, isEnabled: isConnected))
        .contextMenu {
            profileMenuItems(for: profile, isConnected: isConnected)
        }
    }

    @ViewBuilder
    private func profileMenuItems(for profile: SavedCaptureProfile, isConnected: Bool) -> some View {
        if isConnected {
            Button {
                onApplyProfile(profile)
            } label: {
                Label("Launch", systemImage: "play.fill")
            }
        }
        Button {
            renameProfileText = profile.name
            renamingProfileID = profile.id
        } label: {
            Label("Rename…", systemImage: "pencil")
        }
        Divider()
        Button(role: .destructive) {
            onDeleteProfile(profile.id)
        } label: {
            Label("Delete", systemImage: "trash")
        }
    }

    private func commitRename(id: UUID) {
        onRenameProfile(id, renameProfileText)
        renamingProfileID = nil
    }
}

import AppKit
import SwiftUI

extension ContentView {
    // MARK: - Splash & Permission Views

    var splashBackground: some View {
        let base = colorScheme == .dark
            ? Color(red: 0.055, green: 0.06, blue: 0.08)
            : Color(red: 0.92, green: 0.94, blue: 0.97)
        return ZStack {
            base
            RadialGradient(
                colors: [
                    Color.accentColor.opacity(colorScheme == .dark ? 0.16 : 0.14),
                    Color.clear
                ],
                center: .topLeading,
                startRadius: 20,
                endRadius: 680
            )
            RadialGradient(
                colors: [
                    Color.indigo.opacity(colorScheme == .dark ? 0.14 : 0.10),
                    Color.clear
                ],
                center: .bottomTrailing,
                startRadius: 30,
                endRadius: 620
            )
        }
    }

    var permissionCheckingView: some View {
        VStack(spacing: 12) {
            ProgressView()
                .controlSize(.regular)
            Text("Checking Permissions…")
                .font(.headline)
                .foregroundStyle(.primary)
            Text("Approve Camera and Microphone access when prompted so Prism can detect your capture card.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 24)
        .modifier(LiquidGlassCardModifier(cornerRadius: 20))
    }

    var permissionDeniedView: some View {
        AdaptiveGlassContainer(spacing: 4) {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Prism Capture")
                        .font(.subheadline)
                        .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                    Text("Permissions required")
                        .font(.title.bold())
                        .foregroundStyle(.primary)
                }
                .padding(.horizontal, 4)

                VStack(alignment: .leading, spacing: 12) {
                    Text("macOS treats USB-C capture cards as Camera (video) and Microphone (audio) devices. Enable access in System Settings, then relaunch Prism Capture.")
                        .font(.callout)
                        .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)

                    VStack(spacing: 6) {
                        permissionStatusRow(
                            icon: "video.fill",
                            title: "Camera",
                            subtitle: "Required for capture card video",
                            state: engine.permissionState,
                            settingsURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera"
                        )
                        permissionStatusRow(
                            icon: "mic.fill",
                            title: "Microphone",
                            subtitle: "Required for capture card audio",
                            state: engine.audioPermissionState,
                            settingsURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
                        )
                    }
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
                .modifier(LiquidGlassCardModifier(cornerRadius: 18))

                // Bottom Action Bar (matches HomeLauncherView pill bar)
                HStack(spacing: 12) {
                    Text("Restart required after granting access.")
                        .font(.caption)
                        .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                        .padding(.leading, 8)

                    Spacer()

                    Button {
                        Self.relaunchApp()
                    } label: {
                        Text("Relaunch Prism")
                            .font(.callout.weight(.semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 4)
                    }
                    .adaptiveGlassButton(prominent: true)
                    .buttonBorderShape(.capsule)
                    .keyboardShortcut(.defaultAction)
                    .help("Relaunch Prism Capture so macOS applies newly granted permissions")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .modifier(LiquidGlassCardModifier(cornerRadius: 99))
            }
        }
        .frame(maxWidth: 520)
        .padding(.horizontal, 28)
        .padding(.vertical, 24)
    }

    private func permissionStatusRow(
        icon: String,
        title: String,
        subtitle: String,
        state: CaptureEngine.PermissionState,
        settingsURL: String
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.body)
                .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
            }

            Spacer(minLength: 8)

            switch state {
            case .authorized:
                Label("Allowed", systemImage: "checkmark.circle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.green)
            case .denied:
                HStack(spacing: 8) {
                    Label("Denied", systemImage: "xmark.circle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                    Button {
                        if let url = URL(string: settingsURL) {
                            NSWorkspace.shared.open(url)
                        }
                    } label: {
                        Text("Settings")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary)
                    }
                    .buttonStyle(ContrastedCapsulePillStyle(horizontalPadding: 10, verticalPadding: 4))
                }
            case .unknown:
                Label("Pending", systemImage: "questionmark.circle")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            DesignSurfaceTokens.recessedFill(for: colorScheme),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
    }

    // MARK: - Profile Persistence & App Relaunch

    func saveCurrentProfile(named name: String) {
        guard let deviceID = engine.selectedVideoDeviceID,
              let device = engine.videoDevices.first(where: { $0.id == deviceID }) else {
            return
        }
        let format = device.formats.first(where: { $0.id == engine.selectedFormatID })
            ?? CaptureEngine.pickLowestLatencyFormat(
                from: device.formats,
                usbLink: device.usbLink,
                respectLinkBudget: engine.autoBandwidthAdaptation
            )
        let profile = SavedCaptureProfile(
            name: name,
            deviceID: device.id,
            deviceName: device.localizedName,
            formatID: format?.id,
            formatSummary: format?.displayName ?? "Default",
            audioDeviceID: engine.selectedAudioDeviceID,
            audioOutputDeviceID: engine.selectedOutputDeviceID,
            volume: engine.volume,
            isMuted: engine.isMuted,
            audioDelayMs: engine.audioDelayMs,
            display: settings.display
        )
        profileStore.save(profile)
    }

    func applyProfile(_ profile: SavedCaptureProfile) {
        settings.display = profile.display
        engine.volume = profile.volume
        engine.isMuted = profile.isMuted
        engine.audioDelayMs = profile.audioDelayMs
        engine.selectOutputDevice(id: profile.audioOutputDeviceID)
        reloadCustomEffectAssets()
        let matchedDevice = CaptureProfileStore.matchingDevice(for: profile, in: engine.videoDevices)
        let targetDeviceID = matchedDevice?.id ?? profile.deviceID
        let targetFormatID = matchedDevice.flatMap {
            CaptureProfileStore.matchingFormatID(for: profile, on: $0)
        } ?? profile.formatID

        engine.selectVideoDevice(
            id: targetDeviceID,
            formatID: targetFormatID,
            overrideAudio: true,
            audioDeviceID: profile.audioDeviceID
        )
    }

    @MainActor
    static func relaunchApp() {
        let bundleURL = Bundle.main.bundleURL
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: bundleURL, configuration: config) { _, _ in
            Task { @MainActor in
                NSApp.terminate(nil)
            }
        }
    }
}

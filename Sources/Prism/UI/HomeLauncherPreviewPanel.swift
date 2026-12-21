import AppKit
import SwiftUI

extension HomeLauncherView {
    // MARK: - Live Device Preview Panel

    func livePreviewPanel(isCompactStacked: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ZStack {
                Color.black

                if previewController.isPreviewRequested, let _ = selectedDevice {
                    LauncherVideoPreviewLayerView(session: previewController.session)
                        .opacity(previewController.state == .live ? 1 : 0.01)
                        .animation(.easeInOut(duration: 0.2), value: previewController.state)
                }

                previewStateOverlay
            }
            .frame(maxWidth: .infinity)
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .frame(maxWidth: .infinity, maxHeight: isCompactStacked ? 260 : nil, alignment: .center)
            .background(Color.black)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        previewController.state == .live
                            ? AnyShapeStyle(PrismTheme.spectrumBorder(for: colorScheme, opacity: 0.52))
                            : AnyShapeStyle(DesignSurfaceTokens.sectionBorder(for: colorScheme)),
                        lineWidth: 1
                    )
            )
            .overlay(alignment: .topLeading) {
                previewStatusBadge
                    .padding(10)
            }
            .overlay(alignment: .topTrailing) {
                if selectedDevice != nil {
                    Button {
                        if previewController.isPreviewRequested {
                            previewController.stopUserPreview()
                        } else {
                            onPreviewStarted()
                            previewController.startUserPreview(debounceMs: 0)
                        }
                    } label: {
                        Image(systemName: previewController.isPreviewRequested ? "eye.fill" : "eye.slash")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white.opacity(previewController.isPreviewRequested ? 0.92 : 0.65))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(.black.opacity(0.55), in: Capsule())
                            .overlay(Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 0.75))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(previewController.isPreviewRequested ? "Stop live device preview" : "Start live device preview")
                    .help(previewController.isPreviewRequested ? "Stop live device preview" : "Start live muted preview")
                    .padding(10)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .onTapGesture(count: 2) {
                guard let device = selectedDevice else { return }
                onLaunchCapture(device.id, pendingFormatID)
            }
            .onTapGesture(count: 1) {
                guard selectedDevice != nil, !previewController.isPreviewRequested else { return }
                onPreviewStarted()
                // Debounce slightly past typical double-click interval so the first click of a
                // double-click never starts the camera before `onLaunchCapture` cancels it.
                let delayMs = min(max(Int((NSEvent.doubleClickInterval * 1000).rounded()), 220), 350)
                previewController.startUserPreview(debounceMs: delayMs)
            }

            // Selected Device Metadata Strip
            HStack(spacing: 10) {
                if let device = selectedDevice {
                    Image(systemName: device.connectionKind.symbolName)
                        .font(.callout)
                        .foregroundStyle(prismAccent)
                        .frame(width: 20)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(device.localizedName)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        let specParts: [String] = {
                            var parts = [device.connectionSubtitle]
                            if let fmt = selectedEffectiveFormat {
                                parts.append("\(fmt.resolutionLabel) · \(fmt.fpsLabel) fps")
                                parts.append(fmt.codecOrPixelLabel)
                            }
                            return parts
                        }()
                        Text(specParts.joined(separator: "  •  "))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                            .lineLimit(1)
                    }

                    Spacer(minLength: 8)

                    Text("Double-click to launch")
                        .font(.caption2)
                        .foregroundStyle(DesignSurfaceTokens.subtleText(for: colorScheme))
                        .lineLimit(1)
                } else {
                    Image(systemName: "sparkles.tv")
                        .font(.callout)
                        .foregroundStyle(PrismTheme.cyan)
                    Text("Select a capture card to preview its live signal before launching")
                        .font(.caption)
                        .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                        .lineLimit(1)
                    Spacer()
                }
            }
            .padding(.horizontal, 4)
        }
        .padding(14)
        .modifier(LiquidGlassCardModifier(cornerRadius: 18))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(PrismTheme.spectrumBorder(for: colorScheme, opacity: 0.34), lineWidth: 1)
        )
    }

    @ViewBuilder
    private var previewStateOverlay: some View {
        if allSourcesHidden {
            VStack(spacing: 10) {
                Image(systemName: "eye.slash")
                    .font(.system(size: 28, weight: .light))
                    .foregroundStyle(.white.opacity(0.75))
                Text("All Video Sources Hidden")
                    .font(.headline)
                    .foregroundStyle(.white.opacity(0.92))
                Text("Every connected video source is hidden in Settings.")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.62))
                Button("Open Settings…") {
                    openSettings()
                }
                .buttonStyle(ContrastedCapsulePillStyle(horizontalPadding: 14, verticalPadding: 6))
                .environment(\.colorScheme, .dark)
                .padding(.top, 2)
            }
            .padding(20)
        } else if selectedDevice == nil {
            VStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .antialiased(true)
                    .frame(width: 44, height: 44)
                    .opacity(0.88)
                Text("No Video Source")
                    .font(.headline)
                    .foregroundStyle(.white.opacity(0.9))
                Text("Connect a USB-C capture card or camera to preview it here.")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.6))
            }
            .padding(20)
        } else if !previewController.isPreviewRequested {
            VStack(spacing: 8) {
                Image(systemName: "play.circle")
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(.white.opacity(0.82))
                Text("Click to Preview")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.92))
                Text("Single-click for a live muted feed, or double-click to launch capture.")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.58))
                    .multilineTextAlignment(.center)
            }
            .padding(20)
        } else {
            switch previewController.state {
            case .live:
                EmptyView()
            case .connecting, .idle:
                VStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(PrismTheme.cyan)
                    if let name = selectedDevice?.localizedName {
                        Text("Opening \(name)…")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white.opacity(0.75))
                            .lineLimit(1)
                    }
                }
                .padding(16)
            case .unavailable(let reason):
                VStack(spacing: 8) {
                    Image(systemName: "video.slash")
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(.white.opacity(0.55))
                    Text(reason)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.white.opacity(0.82))
                    Text("You can still click Launch Capture to open this source.")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.52))
                }
                .padding(20)
            }
        }
    }

    private var previewStatusBadge: some View {
        let (dotColor, label): (Color, String) = {
            if allSourcesHidden { return (.secondary, "ALL HIDDEN") }
            guard selectedDevice != nil else { return (.secondary, "STANDBY") }
            guard previewController.isPreviewRequested else { return (.secondary, "PREVIEW OFF") }
            switch previewController.state {
            case .live:
                return (PrismTheme.cyan, "LIVE PREVIEW · MUTED")
            case .connecting, .idle:
                return (prismAccent, "CONNECTING")
            case .unavailable:
                return (.orange, "NO SIGNAL")
            }
        }()

        return HStack(spacing: 6) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
            Text(label)
                .font(.system(size: 10, weight: .bold))
                .tracking(0.5)
                .foregroundStyle(.white.opacity(0.92))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(.black.opacity(0.58), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 0.75))
    }
}

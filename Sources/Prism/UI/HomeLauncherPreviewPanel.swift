import AppKit
import SwiftUI

extension HomeLauncherView {
    // MARK: - Preview

    func previewPanel(_ layout: HomeLayout) -> some View {
        VStack(spacing: HomeLayout.padding) {
            previewPicture(layout)
            if homeTab == .sources {
                launchBar(layout)
            } else {
                selectedSourceBar(layout)
            }
        }
        .padding(HomeLayout.padding)
        .modifier(ContentCardModifier())
    }

    private func previewPicture(_ layout: HomeLayout) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return ZStack {
            Color.black

            if previewController.isPreviewRequested, selectedDevice != nil {
                LauncherVideoPreviewLayerView(session: previewController.session)
                    .opacity(previewController.state == .live ? 1 : 0.01)
                    .animation(.easeInOut(duration: 0.2), value: previewController.state)
            }

            previewMessage(layout)
        }
        .frame(width: layout.pictureSize.width, height: layout.pictureSize.height)
        .clipShape(shape)
        .overlay(shape.strokeBorder(DesignSurfaceTokens.sectionBorder(for: colorScheme), lineWidth: 1))
        .contentShape(shape)
        .onTapGesture(count: 2, perform: launchSelectedSource)
        .onTapGesture(count: 1) {
            // Debounce slightly past typical double-click interval so the first click of a
            // double-click never starts the camera before `onLaunchCapture` cancels it.
            startPreview(debounceMs: min(max(Int((NSEvent.doubleClickInterval * 1000).rounded()), 220), 350))
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Preview")
        .accessibilityAction(named: "Start Preview") { startPreview(debounceMs: 0) }
        .accessibilityAction(named: "Launch Capture", launchSelectedSource)
        .overlay(alignment: .topLeading) {
            if previewController.state == .live, previewController.isPreviewRequested {
                Label("Preview", systemImage: "speaker.slash.fill")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(.black.opacity(0.56), in: Capsule())
                    .padding(HomeLayout.padding)
                    .allowsHitTesting(false)
                    .accessibilityLabel("Live preview without sound")
            }
        }
        .overlay(alignment: .topTrailing) {
            if previewController.isPreviewRequested, selectedDevice != nil {
                Button {
                    previewController.stopUserPreview()
                } label: {
                    Image(systemName: "stop.fill")
                }
                .adaptiveGlassButton()
                .buttonBorderShape(.circle)
                .controlSize(.large)
                .environment(\.colorScheme, .dark)
                .padding(HomeLayout.padding)
                .accessibilityLabel("Stop Preview")
                .help("Stop the preview")
            }
        }
    }

    private func startPreview(debounceMs: Int) {
        guard selectedDevice != nil, !previewController.isPreviewRequested else { return }
        onPreviewStarted()
        previewController.startUserPreview(debounceMs: debounceMs)
    }

    private func launchSelectedSource() {
        guard let device = selectedDevice else { return }
        onLaunchCapture(device.id, pendingFormatID)
    }

    /// Next to the presets: which source the preview shows.
    private func selectedSourceBar(_ layout: HomeLayout) -> some View {
        HStack(spacing: 8) {
            if let device = selectedDevice {
                Image(systemName: device.connectionKind.symbolName)
                    .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                    .frame(width: 18)
                    .accessibilityHidden(true)
                Text(device.localizedName)
                    .fontWeight(.semibold)
                if !layout.isSmall, let format = selectedEffectiveFormat {
                    Text("\(format.resolutionLabel) · \(format.fpsLabel) fps")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                }
                Spacer(minLength: 4)
                Text("Double-click to launch")
                    .font(.subheadline)
                    .foregroundStyle(DesignSurfaceTokens.subtleText(for: colorScheme))
                    .fixedSize()
            }
        }
        .lineLimit(1)
        .frame(height: HomeLayout.barHeight)
    }

    @ViewBuilder
    private func previewMessage(_ layout: HomeLayout) -> some View {
        if selectedDevice == nil {
            message("cable.connector", allSourcesHidden ? "All Video Sources Are Hidden" : "No Video Source", nil, layout)
        } else if !previewController.isPreviewRequested {
            message("play.circle", "Click to Preview", nil, layout)
                .help("Click for a preview without sound, or double-click to launch")
        } else {
            switch previewController.state {
            case .live:
                EmptyView()
            case .connecting, .idle:
                VStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    if let name = selectedDevice?.localizedName {
                        Text("Opening \(name)…")
                            .font(.callout)
                            .lineLimit(1)
                    }
                }
                .foregroundStyle(.white.opacity(0.88))
                .environment(\.colorScheme, .dark)
                .padding(16)
            case .unavailable(let reason):
                message("video.slash", reason, "You can still launch this source.", layout)
            }
        }
    }

    private func message(_ icon: String, _ title: String, _ text: String?, _ layout: HomeLayout) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: layout.isSmall ? 26 : 34, weight: .light))
                .accessibilityHidden(true)
            Text(title)
                .font(.body.weight(.medium))
            if let text {
                Text(text)
                    .font(.callout)
                    .foregroundStyle(.white.opacity(0.72))
            }
        }
        .foregroundStyle(.white.opacity(0.88))
        .multilineTextAlignment(.center)
        .padding(16)
    }
}

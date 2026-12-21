import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Filter Effects Popover

struct EffectsPopoverView: View {
    let renderer: MetalRenderer?
    @Binding var effectSettings: EffectSettings

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.prismAccent) private var prismAccent
    @State private var selectedEffectKind: EffectKind = .crtScanlines
    @State private var customAssetError: String?
    @State private var lutLoadGeneration: UInt64 = 0
    @State private var shaderLoadGeneration: UInt64 = 0
    @State private var lutLoadTask: Task<Void, Never>?
    @State private var shaderLoadTask: Task<Void, Never>?

    var body: some View {
        AdaptiveScrollContainer(
            maxHeight: 600,
            topFade: 16,
            bottomFade: 18,
            overflowTopPadding: 0,
            overflowBottomPadding: 0
        ) {
            contentBody
        }
        .frame(minWidth: 335, idealWidth: 355, maxWidth: 380)
    }

    private var contentBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("Filter Effects")
                    .font(.headline)
                Spacer()
                Text(effectSettings.frameLatencyDescription)
                    .font(.caption2.bold())
                    .foregroundStyle(effectSettings.totalAddedFrames > 0 ? .orange : .green)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        (effectSettings.totalAddedFrames > 0 ? Color.orange : Color.green).opacity(0.16),
                        in: Capsule()
                    )
                if !effectSettings.activeKinds.isEmpty {
                    Button("Clear") {
                        lutLoadGeneration &+= 1
                        lutLoadTask?.cancel()
                        lutLoadTask = nil
                        shaderLoadGeneration &+= 1
                        shaderLoadTask?.cancel()
                        shaderLoadTask = nil
                        renderer?.clearCubeLUT()
                        renderer?.clearCustomMetalShader()
                        effectSettings.clearAll()
                        customAssetError = nil
                    }
                    .font(.caption2.weight(.medium))
                    .adaptiveGlassButton()
                    .controlSize(.mini)
                    .help("Turn off all active GPU filter effects")
                }
            }

            PopoverSectionCard {
                LazyVGrid(
                    columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)],
                    spacing: 6
                ) {
                    ForEach(EffectKind.allCases) { kind in
                        let isEnabled = effectSettings.isEnabled(kind)
                        let isFocused = (selectedEffectKind == kind)
                        Button {
                            withAnimation(.easeInOut(duration: 0.14)) {
                                selectedEffectKind = kind
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(isEnabled ? prismAccent : Color.secondary.opacity(0.35))
                                    .frame(width: 7, height: 7)
                                Text(kind.label)
                                    .font(.caption.weight(isFocused ? .semibold : .medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer(minLength: 2)
                                Text(kind.hasAddedLatency ? "+1f" : "0f")
                                    .font(.system(size: 9, design: .monospaced).bold())
                                    .foregroundStyle(kind.hasAddedLatency ? .orange : .green)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 7)
                            .modifier(SelectableCardSurfaceModifier(cornerRadius: 8, isSelected: isFocused))
                        }
                        .buttonStyle(.plain)
                        .help("Configure \(kind.label) (\(kind.frameLatencyDescription))")
                    }
                }
            }

            PopoverSectionCard {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(selectedEffectKind.label)
                            .font(.callout.weight(.semibold))
                        Text(selectedEffectKind.frameLatencyDescription)
                            .font(.caption2)
                            .foregroundStyle(selectedEffectKind.hasAddedLatency ? .orange : .green)
                    }
                    Spacer()
                    Toggle("Enable \(selectedEffectKind.label)", isOn: Binding(
                        get: { effectSettings.isEnabled(selectedEffectKind) },
                        set: { effectSettings.setEnabled(selectedEffectKind, $0) }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                    .disabled(isToggleDisabled(for: selectedEffectKind))
                    .help("Toggle \(selectedEffectKind.label) on or off")
                }

                effectParametersView(for: selectedEffectKind)

                if let customAssetError,
                   selectedEffectKind == .customCubeLUT || selectedEffectKind == .customMetalShader {
                    Text(customAssetError)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(16)
    }

    private func isToggleDisabled(for kind: EffectKind) -> Bool {
        switch kind {
        case .customCubeLUT:
            return effectSettings.customCubeLUTPath == nil
        case .customMetalShader:
            return effectSettings.customMetalShaderPath == nil
        default:
            return false
        }
    }

    @ViewBuilder
    private func effectParametersView(for kind: EffectKind) -> some View {
        switch kind {
        case .crtScanlines:
            parameterSlider(title: "Intensity", value: $effectSettings.scanlineIntensity)
            parameterSlider(title: "Scanline Weight", value: $effectSettings.scanlineWeight)
        case .crtPhosphor:
            parameterSlider(title: "Aperture Grille", value: $effectSettings.phosphorIntensity)
            parameterSlider(title: "Phosphor Glow", value: $effectSettings.phosphorGlow)
        case .lcdGrid:
            parameterSlider(title: "Grid Intensity", value: $effectSettings.lcdGridIntensity)
        case .monochrome:
            parameterSlider(title: "Intensity", value: $effectSettings.monochromeIntensity)
            parameterSlider(title: "Phosphor Tint", value: $effectSettings.monochromeTint)
        case .vivid:
            parameterSlider(title: "Saturation", value: $effectSettings.vividIntensity)
            parameterSlider(title: "Contrast", value: $effectSettings.vividContrast)
        case .picture:
            rangedParameterSlider(
                title: "Brightness",
                value: $effectSettings.pictureBrightness,
                range: -0.5...0.5,
                formatted: { String(format: "%+.0f%%", $0 * 100) }
            )
            rangedParameterSlider(
                title: "Contrast",
                value: $effectSettings.pictureContrast,
                range: 0.5...1.5,
                formatted: { String(format: "%.0f%%", $0 * 100) }
            )
            rangedParameterSlider(
                title: "Gamma",
                value: $effectSettings.pictureGamma,
                range: 0.6...1.6,
                formatted: { String(format: "%.2f", $0) }
            )
            rangedParameterSlider(
                title: "Saturation",
                value: $effectSettings.pictureSaturation,
                range: 0.0...2.0,
                formatted: { String(format: "%.0f%%", $0 * 100) }
            )
            if abs(effectSettings.pictureBrightness) > 0.005
                || abs(effectSettings.pictureContrast - 1.0) > 0.005
                || abs(effectSettings.pictureGamma - 1.0) > 0.005
                || abs(effectSettings.pictureSaturation - 1.0) > 0.005 {
                HStack {
                    Spacer()
                    Button("Reset Picture") {
                        effectSettings.resetPicture()
                    }
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                    .buttonStyle(ContrastedCapsulePillStyle(isActive: false, horizontalPadding: 9, verticalPadding: 3))
                }
            }
        case .transform:
            let currentRotation = RotationStep(quarterTurns: effectSettings.rotationQuarterTurns & 3)
            PopoverDropdownRow(
                label: "Rotation",
                title: currentRotation.label,
                options: [0, 1, 2, 3].map { step in
                    let rot = RotationStep(quarterTurns: step)
                    return DropdownMenuOption(value: rot, title: rot.label)
                },
                selection: Binding(
                    get: { currentRotation },
                    set: { effectSettings.rotationQuarterTurns = $0.quarterTurns }
                ),
                menuWidth: 112
            )
            .help("Rotate feed in 90° increments for vertical TATE arcade setups")
            HStack {
                Text("Mirror Horizontal")
                    .font(.callout)
                Spacer()
                Toggle("Mirror Horizontal", isOn: $effectSettings.flipHorizontal)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
            }
            HStack {
                Text("Flip Vertical")
                    .font(.callout)
                Spacer()
                Toggle("Flip Vertical", isOn: $effectSettings.flipVertical)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
            }
        case .lcdGhosting:
            parameterSlider(title: "Persistence", value: $effectSettings.ghostingIntensity)
        case .customCubeLUT:
            customFilePickerRow(
                filePath: effectSettings.customCubeLUTPath,
                placeholder: "No .cube LUT loaded",
                buttonTitle: "Choose .cube…",
                fileExtension: "cube",
                onChoose: loadCustomCubeLUT,
                onClear: {
                    lutLoadGeneration &+= 1
                    lutLoadTask?.cancel()
                    lutLoadTask = nil
                    renderer?.clearCubeLUT()
                    effectSettings.customCubeLUTPath = nil
                    effectSettings.customCubeLUTBookmark = nil
                    effectSettings.customCubeEnabled = false
                    customAssetError = nil
                }
            )
            parameterSlider(title: "LUT Mix", value: $effectSettings.customCubeIntensity)
        case .customMetalShader:
            customFilePickerRow(
                filePath: effectSettings.customMetalShaderPath,
                placeholder: "No .metal shader loaded",
                buttonTitle: "Choose .metal…",
                fileExtension: "metal",
                onChoose: loadCustomMetalShader,
                onClear: {
                    shaderLoadGeneration &+= 1
                    shaderLoadTask?.cancel()
                    shaderLoadTask = nil
                    renderer?.clearCustomMetalShader()
                    effectSettings.customMetalShaderPath = nil
                    effectSettings.customMetalShaderBookmark = nil
                    effectSettings.customMetalEnabled = false
                    customAssetError = nil
                }
            )
            parameterSlider(title: "Shader Mix", value: $effectSettings.customMetalIntensity)
            Text("Requires fragmentCustomEffect(...) • Applies in SDR modes")
                .font(.caption2)
                .foregroundStyle(DesignSurfaceTokens.subtleText(for: colorScheme))
        }
    }

    private func customFilePickerRow(
        filePath: String?,
        placeholder: String,
        buttonTitle: String,
        fileExtension: String,
        onChoose: @escaping (URL) -> Void,
        onClear: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "doc")
                    .font(.caption)
                    .foregroundStyle(
                        filePath == nil
                            ? AnyShapeStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                            : AnyShapeStyle(prismAccent)
                    )
                Text(filePath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? placeholder)
                    .font(.caption.monospaced())
                    .foregroundStyle(
                        filePath == nil
                            ? AnyShapeStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                            : AnyShapeStyle(.primary)
                    )
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .modifier(RecessedFieldSurfaceModifier(cornerRadius: 7))

            HStack(spacing: 8) {
                Button(buttonTitle) {
                    chooseEffectFile(fileExtension: fileExtension, onSelect: onChoose)
                }
                .adaptiveGlassButton()
                .controlSize(.small)
                if filePath != nil {
                    Button("Remove", role: .destructive, action: onClear)
                        .adaptiveGlassButton()
                        .controlSize(.small)
                }
            }
        }
    }

    private func chooseEffectFile(fileExtension: String, onSelect: @escaping (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if let type = UTType(filenameExtension: fileExtension) {
            panel.allowedContentTypes = [type]
        }
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                onSelect(url)
            }
        }
    }

    private func loadCustomCubeLUT(from url: URL) {
        let targetRenderer = renderer
        lutLoadGeneration &+= 1
        let expectedGen = lutLoadGeneration
        lutLoadTask?.cancel()
        customAssetError = nil
        lutLoadTask = Task { @MainActor in
            let outcome: Result<(MetalRenderer.PreparedCubeLUT?, Data?), Error> = await Task.detached(priority: .userInitiated) {
                do {
                    let prepared = try targetRenderer?.prepareCubeLUT(url: url)
                    let bookmark = SecurityBookmark.create(for: url)
                    return .success((prepared, bookmark))
                } catch {
                    return .failure(error)
                }
            }.value
            guard !Task.isCancelled, lutLoadGeneration == expectedGen else {
                return
            }
            switch outcome {
            case .success(let (prepared, bookmark)):
                if let prepared {
                    targetRenderer?.installCubeLUT(prepared)
                }
                effectSettings.customCubeLUTPath = url.path
                effectSettings.customCubeLUTBookmark = bookmark
                effectSettings.customCubeEnabled = true
                customAssetError = nil
            case .failure(let error):
                customAssetError = error.localizedDescription
            }
        }
    }

    private func loadCustomMetalShader(from url: URL) {
        let targetRenderer = renderer
        shaderLoadGeneration &+= 1
        let expectedGen = shaderLoadGeneration
        shaderLoadTask?.cancel()
        customAssetError = nil
        shaderLoadTask = Task { @MainActor in
            let outcome: Result<(MetalRenderer.PreparedCustomMetalShader?, Data?), Error> = await Task.detached(priority: .userInitiated) {
                do {
                    let prepared = try targetRenderer?.prepareCustomMetalShader(url: url)
                    let bookmark = SecurityBookmark.create(for: url)
                    return .success((prepared, bookmark))
                } catch {
                    return .failure(error)
                }
            }.value
            guard !Task.isCancelled, shaderLoadGeneration == expectedGen else {
                return
            }
            switch outcome {
            case .success(let (prepared, bookmark)):
                if let prepared {
                    targetRenderer?.installCustomMetalShader(prepared)
                }
                effectSettings.customMetalShaderPath = url.path
                effectSettings.customMetalShaderBookmark = bookmark
                effectSettings.customMetalEnabled = true
                customAssetError = nil
            case .failure(let error):
                customAssetError = error.localizedDescription
            }
        }
    }

    private func parameterSlider(title: String, value: Binding<Float>) -> some View {
        rangedParameterSlider(
            title: title,
            value: value,
            range: 0...1,
            formatted: { "\(Int($0 * 100))%" }
        )
    }

    private func rangedParameterSlider(
        title: String,
        value: Binding<Float>,
        range: ClosedRange<Float>,
        formatted: (Float) -> String
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                Spacer()
                Text(formatted(value.wrappedValue))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                    .frame(minWidth: 42, alignment: .trailing)
            }
            Slider(value: value, in: range)
                .frame(maxWidth: .infinity)
                .transaction { $0.animation = nil }
        }
    }
}

private struct RotationStep: Identifiable, Hashable {
    let quarterTurns: Int
    var id: Int { quarterTurns }
    var label: String {
        switch quarterTurns {
        case 1: return "90°"
        case 2: return "180°"
        case 3: return "270°"
        default: return "0°"
        }
    }
}

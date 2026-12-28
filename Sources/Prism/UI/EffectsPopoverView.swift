import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Effects Panel

/// Lists the effects in use with their sliders. Add Effect turns the same panel into a choice of pictures.
/// macOS gives the panel its Liquid Glass, so nothing in here adds more.
struct EffectsPopoverView: View {
    let engine: CaptureEngine
    @Binding var effectSettings: EffectSettings
    @Binding var showsOriginal: Bool

    private static let width: CGFloat = 340
    private static let margin: CGFloat = 18
    private static let defaultHeight: CGFloat = 460
    private static let minHeight: CGFloat = 240
    private static let heightStorageKey = "prism.effectsPopoverHeight"
    private static let pickerOrder: [EffectKind] = [
        .crtScanlines, .crtPhosphor, .lcdGrid, .lcdGhosting, .picture, .vivid, .monochrome,
        .customCubeLUT, .transform, .customMetalShader
    ]

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isAdding = false
    @State private var pictures: EffectPictures?
    @State private var scrollTarget: EffectKind?
    @State private var loadTasks: [EffectKind: Task<Void, Never>] = [:]
    @State private var contentHeight: CGFloat = 0
    @State private var windowLimit: CGFloat = 680
    @State private var panelHeight: CGFloat = {
        let saved = UserDefaults.standard.double(forKey: EffectsPopoverView.heightStorageKey)
        return saved >= Double(EffectsPopoverView.minHeight) ? CGFloat(saved) : EffectsPopoverView.defaultHeight
    }()

    private var showsPicker: Bool { isAdding || !effectSettings.hasAnyEffect }

    /// Handle and header, plus the footer of the list.
    private var fixedHeight: CGFloat { showsPicker ? 42 : 87 }
    private var fullHeight: CGFloat { fixedHeight + max(contentHeight, 1) }
    private var currentHeight: CGFloat { min(panelHeight, windowLimit, fullHeight) }

    var body: some View {
        VStack(spacing: 0) {
            PopoverResizeGrip(
                currentHeight: currentHeight,
                minHeight: min(Self.minHeight, fullHeight),
                maxHeight: min(windowLimit, fullHeight),
                defaultHeight: Self.defaultHeight,
                onWindowLimitChange: { windowLimit = $0 },
                onResize: { panelHeight = $0 },
                onCommit: { height in
                    panelHeight = height
                    UserDefaults.standard.set(Double(height), forKey: Self.heightStorageKey)
                }
            )
            .frame(height: 10)
            .help("Drag to resize (double-click to reset)")

            header
                .frame(height: 28)
                .padding(.horizontal, Self.margin)
                .padding(.top, 4)

            ScrollViewReader { scroller in
                AdaptiveScrollContainer(
                    maxHeight: max(currentHeight - fixedHeight, 80),
                    topFade: 10,
                    bottomFade: 12,
                    overflowTopPadding: 0,
                    overflowBottomPadding: 0
                ) {
                    Group {
                        if showsPicker { picker } else { list }
                    }
                    .padding(.horizontal, Self.margin)
                    .padding(.vertical, 14)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                }
                .task(id: scrollTarget) {
                    guard let scrollTarget else { return }
                    // The list has to be laid out before it can scroll.
                    try? await Task.sleep(for: .milliseconds(120))
                    guard !Task.isCancelled else { return }
                    withAnimation(pageAnimation) { scroller.scrollTo(scrollTarget) }
                    self.scrollTarget = nil
                }
            }

            if !showsPicker {
                Divider()
                    .padding(.horizontal, Self.margin)
                footer
                    .padding(.horizontal, Self.margin)
                    .frame(height: 44)
            }
        }
        .frame(width: Self.width)
        .onAppear(perform: loadPictures)
    }

    private var pageAnimation: Animation? { reduceMotion ? nil : .easeInOut(duration: 0.2) }

    /// One frame when the panel opens is enough; the pictures don't move.
    private func loadPictures() {
        engine.requestSmallPicture(covering: EffectPictures.pixelSize) { frame in
            Task.detached(priority: .utility) {
                let drawn = EffectPictures(frame: frame)
                await MainActor.run { pictures = drawn }
            }
        }
        // Without a signal no frame comes, so the drawn landscape stands in.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            guard pictures == nil else { return }
            let drawn = await Task.detached(priority: .utility) { EffectPictures(frame: nil) }.value
            if pictures == nil { pictures = drawn }
        }
    }

    // MARK: - Header & Footer

    private var header: some View {
        HStack(spacing: 10) {
            if isAdding && effectSettings.hasAnyEffect {
                Button {
                    withAnimation(pageAnimation) { isAdding = false }
                } label: {
                    Image(systemName: "chevron.backward")
                        .fontWeight(.semibold)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.circle)
                .controlSize(.large)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Back")
                .help("Back to your effects")
            }
            Text(isAdding && effectSettings.hasAnyEffect ? "Add Effect" : "Effects")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if !showsPicker {
                Button {
                    withAnimation(pageAnimation) { isAdding = true }
                } label: {
                    Label("Add Effect", systemImage: "plus")
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
                .help("Choose another effect")
            }
        }
    }

    private var footer: some View {
        HStack {
            ShowOriginalButton(isOn: $showsOriginal)
                .disabled(!effectSettings.hasAnyFilter)
            Spacer(minLength: 8)
            let frames = effectSettings.totalAddedFrames
            Text(frames > 0 ? "+\(frames) frame of delay" : "No frames added")
                .font(.subheadline)
                .foregroundStyle(frames > 0 ? DesignSurfaceTokens.warningText(for: colorScheme) : DesignSurfaceTokens.subtleText(for: colorScheme))
                .help("How many frames later the picture arrives because of the effects")
        }
    }

    // MARK: - Effects in Use

    private var list: some View {
        VStack(alignment: .leading, spacing: 14) {
            let kinds = effectSettings.activeKinds
            ForEach(kinds) { kind in
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        EffectPictureView(image: pictures?[kind], kind: kind, size: CGSize(width: 48, height: 30), cornerRadius: 6)
                        Text(kind.title)
                            .font(.body.weight(.semibold))
                            .lineLimit(1)
                        if kind.hasAddedLatency {
                            Text("+1 frame")
                                .font(.subheadline)
                                .foregroundStyle(DesignSurfaceTokens.warningText(for: colorScheme))
                        }
                        Spacer(minLength: 8)
                        RemoveEffectButton(title: kind.title) { remove(kind) }
                    }
                    .accessibilityElement(children: .contain)
                    controls(for: kind)
                }
                .id(kind)
                if kind != kinds.last {
                    Divider()
                }
            }
        }
        .contentShape(Rectangle())
        .contextMenu {
            Button("Remove All Effects") {
                withAnimation(pageAnimation) { effectSettings.clearAll() }
            }
        }
    }

    /// Keeps the effect's settings and its file for the next time.
    private func remove(_ kind: EffectKind) {
        loadTasks[kind]?.cancel()
        withAnimation(pageAnimation) { effectSettings.setEnabled(kind, false) }
    }

    @ViewBuilder
    private func controls(for kind: EffectKind) -> some View {
        switch kind {
        case .crtScanlines:
            slider(kind, "Intensity", $effectSettings.scanlineIntensity)
            slider(kind, "Thickness", $effectSettings.scanlineWeight)
        case .crtPhosphor:
            slider(kind, "Intensity", $effectSettings.phosphorIntensity)
            slider(kind, "Glow", $effectSettings.phosphorGlow)
        case .lcdGrid:
            slider(kind, "Intensity", $effectSettings.lcdGridIntensity)
        case .lcdGhosting:
            slider(kind, "Persistence", $effectSettings.ghostingIntensity)
        case .monochrome:
            slider(kind, "Intensity", $effectSettings.monochromeIntensity)
            slider(kind, "Tint", $effectSettings.monochromeTint)
                .help("Left is gray, the middle is green, and right is amber")
        case .vivid:
            slider(kind, "Saturation", $effectSettings.vividIntensity)
            slider(kind, "Contrast", $effectSettings.vividContrast)
        case .picture:
            slider(kind, "Brightness", $effectSettings.pictureBrightness, in: -0.5...0.5)
            slider(kind, "Contrast", $effectSettings.pictureContrast, in: 0.5...1.5)
            slider(kind, "Gamma", $effectSettings.pictureGamma, in: 0.6...1.6, format: .decimal)
            slider(kind, "Saturation", $effectSettings.pictureSaturation, in: 0...2)
            HStack {
                Spacer()
                Button("Reset Picture") { effectSettings.resetPicture() }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .disabled(!isPictureAdjusted)
            }
        case .transform:
            transformControls
        case .customCubeLUT:
            fileRow(kind, path: effectSettings.customCubeLUTPath)
            slider(kind, "Amount", $effectSettings.customCubeIntensity)
        case .customMetalShader:
            fileRow(kind, path: effectSettings.customMetalShaderPath)
            slider(kind, "Amount", $effectSettings.customMetalIntensity)
        }
    }

    private func slider(
        _ kind: EffectKind,
        _ title: String,
        _ value: Binding<Float>,
        in range: ClosedRange<Float> = 0...1,
        format: EffectValueFormat = .percent
    ) -> some View {
        EffectSliderRow(effect: kind.title, title: title, value: value, range: range, format: format)
    }

    private var isPictureAdjusted: Bool {
        abs(effectSettings.pictureBrightness) > 0.005
            || abs(effectSettings.pictureContrast - 1) > 0.005
            || abs(effectSettings.pictureGamma - 1) > 0.005
            || abs(effectSettings.pictureSaturation - 1) > 0.005
    }

    private var transformControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Rotation")
                    .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                Spacer()
                Picker("Rotation", selection: Binding(
                    get: { effectSettings.rotationQuarterTurns & 3 },
                    set: { effectSettings.rotationQuarterTurns = $0 }
                )) {
                    ForEach(0..<4) { Text("\($0 * 90)°").tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                .help("Turn the picture, for example for vertical arcade games")
            }
            HStack(spacing: 18) {
                Toggle("Flip Horizontally", isOn: $effectSettings.flipHorizontal)
                Toggle("Flip Vertically", isOn: $effectSettings.flipVertical)
            }
            .toggleStyle(.checkbox)
        }
        .font(.callout)
    }

    private func fileRow(_ kind: EffectKind, path: String?) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "doc")
                .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                .accessibilityHidden(true)
            Text(path.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "No file")
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            Button("Choose…") { chooseFile(for: kind) }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .help(kind == .customCubeLUT
                      ? "Choose another .cube file"
                      : "Choose another .metal file with a fragmentCustomEffect function")
        }
        .font(.callout)
        .frame(height: 24)
    }

    // MARK: - Picker

    private var picker: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(96), spacing: 8), count: 3), spacing: 12) {
            ForEach(Self.pickerOrder) { kind in
                EffectTile(
                    kind: kind,
                    image: pictures?[kind],
                    isInUse: effectSettings.isEnabled(kind),
                    needsFile: needsFile(kind)
                ) {
                    choose(kind)
                }
            }
        }
    }

    private func needsFile(_ kind: EffectKind) -> Bool {
        switch kind {
        case .customCubeLUT: effectSettings.customCubeLUTPath == nil
        case .customMetalShader: effectSettings.customMetalShaderPath == nil
        default: false
        }
    }

    private func choose(_ kind: EffectKind) {
        guard !needsFile(kind) else {
            chooseFile(for: kind)
            return
        }
        showInList(kind)
    }

    private func showInList(_ kind: EffectKind) {
        withAnimation(pageAnimation) {
            effectSettings.setEnabled(kind, true)
            isAdding = false
        }
        scrollTarget = kind
    }

    // MARK: - LUT & Shader Files

    private func chooseFile(for kind: EffectKind) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if let type = UTType(filenameExtension: kind == .customCubeLUT ? "cube" : "metal") {
            panel.allowedContentTypes = [type]
        }
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in load(url, for: kind) }
        }
    }

    /// Reads or compiles the file off the main thread. The panel may close meanwhile, so a problem is
    /// reported as a notification.
    private func load(_ url: URL, for kind: EffectKind) {
        enum Loaded: @unchecked Sendable {
            case lut(MetalRenderer.PreparedCubeLUT)
            case shader(MetalRenderer.PreparedCustomMetalShader)
        }
        guard let renderer = engine.renderer else { return }
        loadTasks[kind]?.cancel()
        loadTasks[kind] = Task { @MainActor in
            let outcome: Result<(Loaded, Data?), Error> = await Task.detached(priority: .userInitiated) {
                Result {
                    let loaded: Loaded = kind == .customCubeLUT
                        ? .lut(try renderer.prepareCubeLUT(url: url))
                        : .shader(try renderer.prepareCustomMetalShader(url: url))
                    return (loaded, SecurityBookmark.create(for: url))
                }
            }.value
            guard !Task.isCancelled else { return }
            switch outcome {
            case .success((.lut(let lut), let bookmark)):
                renderer.installCubeLUT(lut)
                effectSettings.customCubeLUTPath = url.path
                effectSettings.customCubeLUTBookmark = bookmark
                showInList(kind)
            case .success((.shader(let shader), let bookmark)):
                renderer.installCustomMetalShader(shader)
                effectSettings.customMetalShaderPath = url.path
                effectSettings.customMetalShaderBookmark = bookmark
                showInList(kind)
            case .failure(let error):
                engine.reportError("Couldn't load \"\(url.lastPathComponent)\" (\(error.localizedDescription)).", source: .effects)
            }
        }
    }
}

// MARK: - Parts

private struct EffectPictureView: View {
    let image: CGImage?
    let kind: EffectKind
    let size: CGSize
    let cornerRadius: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        ZStack {
            if kind == .customMetalShader {
                shape.fill(DesignSurfaceTokens.recessedFill(for: colorScheme))
                Image(systemName: "doc.badge.plus")
                    .font(.system(size: size.height * 0.3))
                    .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
            } else if let image {
                Image(decorative: image, scale: 2)
                    .resizable()
            } else {
                shape.fill(DesignSurfaceTokens.recessedFill(for: colorScheme))
            }
        }
        .frame(width: size.width, height: size.height)
        .clipShape(shape)
        .overlay(shape.strokeBorder(Color.primary.opacity(0.18), lineWidth: 1))
        .accessibilityHidden(true)
    }
}

private struct EffectTile: View {
    let kind: EffectKind
    let image: CGImage?
    let isInUse: Bool
    let needsFile: Bool
    let action: () -> Void

    @Environment(\.prismAccent) private var prismAccent
    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                EffectPictureView(image: image, kind: kind, size: CGSize(width: 96, height: 60), cornerRadius: 9)
                    .overlay {
                        if isHovered {
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(prismAccent, lineWidth: 2.5)
                        }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if isInUse {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 15))
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, prismAccent)
                                .padding(5)
                        }
                    }
                    .overlay(alignment: .bottomLeading) {
                        if kind.hasAddedLatency {
                            Text("+1 frame")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 6)
                                .frame(height: 16)
                                .background(.black.opacity(0.72), in: Capsule())
                                .padding(4)
                        }
                    }
                Text(needsFile ? "\(kind.title)…" : kind.title)
                    .font(.subheadline)
                    .foregroundStyle(isHovered ? Color.primary : DesignSurfaceTokens.secondaryText(for: colorScheme))
                    .lineLimit(1)
                    .fixedSize()
            }
            .frame(width: 96)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle())
        .onHover { isHovered = $0 }
        .accessibilityLabel(kind.title)
        .accessibilityValue(kind.hasAddedLatency ? "Adds 1 frame of delay" : "")
        .accessibilityAddTraits(isInUse ? .isSelected : [])
        .help(isInUse ? "In use. Click to see its settings." : (needsFile ? "Choose a file and add it" : "Add \(kind.title)"))
    }
}

private struct PressableStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}

private struct RemoveEffectButton: View {
    let title: String
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            // Drawn, because the bar of the "minus" symbol doesn't sit exactly in the middle of the circle.
            ZStack {
                Circle().fill(Color.primary.opacity(isHovered ? 0.36 : 0.24))
                Capsule().fill(Color.primary).frame(width: 10, height: 2)
            }
            .frame(width: 22, height: 22)
            .contentShape(Circle().inset(by: -3))
        }
        .buttonStyle(PressableStyle())
        .onHover { isHovered = $0 }
        .accessibilityLabel("Remove \(title)")
        .help("Remove \(title). Its settings are kept.")
    }
}

/// A click switches between the original and the effects; holding shows the original until let go.
private struct ShowOriginalButton: View {
    @Binding var isOn: Bool

    var body: some View {
        // The style does the switching, because only it knows how long the button is held.
        Button {} label: {
            Label("Show Original", systemImage: isOn ? "eye.fill" : "eye")
        }
        .buttonStyle(HoldStyle(isOn: $isOn))
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityAction { isOn.toggle() }
        .help("Show the picture without effects: click to switch, or hold (⌥⌘O). Recordings keep the effects.")
    }

    private struct HoldStyle: ButtonStyle {
        @Binding var isOn: Bool

        func makeBody(configuration: Configuration) -> some View {
            HoldLabel(configuration: configuration, isOn: $isOn)
        }
    }

    private struct HoldLabel: View {
        let configuration: ButtonStyleConfiguration
        @Binding var isOn: Bool
        @State private var pressedAt: Date?
        @State private var wasOn = false
        @State private var isHovered = false
        @Environment(\.colorScheme) private var colorScheme
        @Environment(\.prismAccent) private var prismAccent
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(.callout)
                .foregroundStyle(
                    isOn ? prismAccent
                        : (isHovered && isEnabled ? Color.primary : DesignSurfaceTokens.secondaryText(for: colorScheme))
                )
                .opacity(isEnabled ? 1 : 0.4)
                .frame(height: 28)
                .contentShape(Rectangle())
                .onHover { isHovered = $0 }
                .onChange(of: configuration.isPressed) { _, isPressed in
                    if isPressed {
                        wasOn = isOn
                        pressedAt = Date()
                        isOn = true
                    } else if let pressedAt {
                        let wasHeld = Date().timeIntervalSince(pressedAt) > 0.35
                        isOn = wasHeld ? false : !wasOn
                        self.pressedAt = nil
                    }
                }
        }
    }
}

// MARK: - Slider With an Editable Value

enum EffectValueFormat {
    case percent, decimal

    func text(_ value: Float) -> String {
        switch self {
        case .percent: "\(Int((value * 100).rounded()))"
        case .decimal: String(format: "%.2f", value)
        }
    }

    var unit: String { self == .percent ? "%" : "" }

    /// The typed number, or the closest allowed one. `nil` if it isn't a number.
    func value(from text: String, in range: ClosedRange<Float>) -> Float? {
        let cleaned = text.replacingOccurrences(of: ",", with: ".")
            .replacingOccurrences(of: "%", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let number = Float(cleaned), number.isFinite else { return nil }
        let value = self == .percent ? number / 100 : number
        return min(max(value, range.lowerBound), range.upperBound)
    }
}

private struct EffectSliderRow: View {
    let effect: String
    let title: String
    @Binding var value: Float
    let range: ClosedRange<Float>
    let format: EffectValueFormat
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.callout)
                .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
                .lineLimit(1)
                .frame(width: 72, alignment: .leading)
                .accessibilityHidden(true)
            Slider(value: $value, in: range)
                .frame(maxWidth: .infinity)
                .transaction { $0.animation = nil }
                .accessibilityLabel("\(effect) \(title)")
                .accessibilityValue(format.text(value) + format.unit)
            EffectValueField(label: "\(effect) \(title)", value: $value, range: range, format: format)
        }
        .frame(height: 24)
    }
}

/// Shows the value; a click makes it editable. It isn't a text field all the time, because the panel
/// would then open with the first one selected.
private struct EffectValueField: View {
    let label: String
    @Binding var value: Float
    let range: ClosedRange<Float>
    let format: EffectValueFormat

    @State private var isEditing = false
    @State private var draft = ""
    @FocusState private var isFocused: Bool
    @State private var isHovered = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.prismAccent) private var prismAccent

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        HStack(spacing: 2) {
            if isEditing {
                TextField(label, text: $draft)
                    .textFieldStyle(.plain)
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .focused($isFocused)
                    .onSubmit(commit)
                    .onExitCommand { isEditing = false }
                    .onChange(of: isFocused) { _, focused in
                        if !focused { commit() }
                    }
                    // As wide as the number it replaces, so nothing moves when editing starts.
                    .frame(width: 26)
            } else {
                Text(format.text(value))
                    .frame(minWidth: 26, alignment: .trailing)
            }
            if !format.unit.isEmpty {
                Text(format.unit)
                    .foregroundStyle(DesignSurfaceTokens.secondaryText(for: colorScheme))
            }
        }
        .font(.callout.monospacedDigit())
        .lineLimit(1)
        .padding(.trailing, 6)
        .frame(width: 52, height: 22, alignment: .trailing)
        .background(DesignSurfaceTokens.recessedFill(for: colorScheme), in: shape)
        .overlay(shape.strokeBorder(
            isEditing ? prismAccent : (isHovered ? prismAccent.opacity(0.55) : DesignSurfaceTokens.recessedBorder(for: colorScheme)),
            lineWidth: isEditing ? 2 : 1
        ))
        .contentShape(shape)
        .onHover { isHovered = $0 }
        .onTapGesture(perform: startEditing)
        .onChange(of: value) { isEditing = false }
        .accessibilityElement(children: isEditing ? .contain : .ignore)
        .accessibilityLabel("\(label) value")
        .accessibilityValue(format.text(value) + format.unit)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, startEditing)
        .help("Click to type a value")
    }

    private func startEditing() {
        guard !isEditing else { return }
        draft = format.text(value)
        isEditing = true
        DispatchQueue.main.async { isFocused = true }
    }

    private func commit() {
        guard isEditing else { return }
        isEditing = false
        if let typed = format.value(from: draft, in: range) { value = typed }
    }
}

import AppKit
import Metal
import QuartzCore
import SwiftUI

struct LatencyMeasurementSheet: View {
    let engine: CaptureEngine
    let settings: SettingsModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.prismAccent) private var prismAccent

    @State private var screens: [DisplayOption] = []
    @State private var selectedScreenIndex: Int = 0
    @State private var isRunningTest = false
    @State private var progressToggles = 0
    @State private var progressDetected = 0
    @State private var progressMissed = 0
    @State private var result: LatencyMeasurementResult?
    @State private var includeDeviceNames = false
    @State private var copiedConfirmation = false
    @State private var testTask: Task<Void, Never>?
    @State private var overlayWindow: LatencyOverlayWindow?
    @State private var flashView: LatencyFlashMetalView?
    @State private var activeProbe: LatencyLoopbackProbe?
    @State private var stopStatusMessage: String?
    @State private var escapeKeyMonitor: Any?

    private static let totalToggles = 20

    private struct DisplayOption: Identifiable, Hashable {
        let id: Int
        let screen: NSScreen
        let label: String
        let refreshHz: Double?

        static func == (lhs: DisplayOption, rhs: DisplayOption) -> Bool {
            lhs.id == rhs.id && lhs.label == rhs.label
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(id)
            hasher.combine(label)
        }
    }

    private var selectedOption: DisplayOption? {
        guard screens.indices.contains(selectedScreenIndex) else { return screens.first }
        return screens[selectedScreenIndex]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "stopwatch")
                    .font(.title2)
                    .foregroundStyle(prismAccent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Measure End-to-End Latency")
                        .font(.headline)
                    Text("See how long the picture takes to reach your screen.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            GroupBox("Prism's Own Delay (Live)") {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(liveScreenLatency)
                        .font(.title3.monospacedDigit().weight(.semibold))
                        .frame(width: 84, alignment: .leading)
                    caption("From a frame reaching Prism to it appearing on this screen. Always measured, no setup needed. Doesn't include the capture card.")
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 2)
            }

            GroupBox("Total Delay with a Cable (Automatic)") {
                VStack(alignment: .leading, spacing: 8) {
                    if screens.isEmpty {
                        caption("This test needs a video cable from this Mac to your capture card, so Prism can time its own picture coming back.")
                        VStack(alignment: .leading, spacing: 4) {
                            step(1, "Unplug your console from the capture card's HDMI input.")
                            step(2, "Connect this Mac's video output to that input. Most Macs need a USB-C to HDMI adapter.")
                            step(3, "The card then appears to your Mac as a second display. In System Settings → Displays, set it to extend, not mirror.")
                        }
                        Button("Check Again") {
                            refreshScreens()
                        }
                        .adaptiveGlassButton()
                        .controlSize(.small)
                    } else {
                        cableTestControls
                    }

                    if let stopStatusMessage, !isRunningTest {
                        Label(stopStatusMessage, systemImage: "info.circle.fill")
                            .font(.caption)
                            .foregroundStyle(DesignSurfaceTokens.warningText(for: colorScheme))
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let result {
                        Divider()
                        resultsTable(result)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 2)
            }

            GroupBox("Total Delay with a Console (Phone Camera)") {
                VStack(alignment: .leading, spacing: 4) {
                    caption("For capture cards with an HDMI output (passthrough):")
                    step(1, "Connect the card's HDMI output to a TV or monitor and place it next to Prism.")
                    step(2, "Film both screens with your phone's slow-motion mode at 240 fps while you press a button in a game.")
                    step(3, "Step through the video and count the frames between the action on the TV and in Prism. Each frame is about 4.2 ms.")
                    caption("The TV's own delay makes the result slightly too low.")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 2)
            }

            HStack {
                if let result {
                    Toggle("Include device names", isOn: $includeDeviceNames)
                        .font(.caption)
                        .toggleStyle(.checkbox)

                    Spacer()

                    Button {
                        copyResults(result)
                    } label: {
                        Label(
                            copiedConfirmation ? "Copied" : "Copy Results",
                            systemImage: copiedConfirmation ? "checkmark.circle.fill" : "doc.on.doc"
                        )
                    }
                    .adaptiveGlassButton()
                } else {
                    Spacer()
                }

                Button("Close") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(width: 560)
        .onAppear {
            refreshScreens()
        }
        .onDisappear {
            stopLoopbackTest(finalize: false)
            removeEscapeMonitor()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            // Also posted for HDR headroom changes, so stop only when the display in use is gone or moved.
            let displays = NSScreen.screens.map(\.overlayDisplay)
            if let overlayWindow, !overlayWindow.display.isUnchanged(in: displays) {
                stopLoopbackTest(finalize: false, reason: "Stopped: display configuration changed.")
            }
            refreshScreens()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            if isRunningTest || overlayWindow != nil {
                stopLoopbackTest(finalize: false, reason: "Stopped: app lost focus.")
            }
        }
        .onChange(of: engine.isRunning) { _, running in
            if !running && isRunningTest {
                stopLoopbackTest(finalize: false, reason: "Stopped: capture session ended.")
            }
        }
    }

    private var liveScreenLatency: String {
        let ms = engine.stats.screenLatencyMs
        return engine.isRunning && ms > 0 ? String(format: "%.1f ms", ms) : "—"
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func step(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("\(number).")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            Text(text)
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var cableTestControls: some View {
        caption("Choose the display that is really your capture card, and select that card as the source in Prism. A square flashes on it 20 times while Prism times each flash.")

        HStack(spacing: 10) {
            Image(systemName: "display")
                .foregroundStyle(.secondary)
            Picker("Display", selection: $selectedScreenIndex) {
                ForEach(screens) { option in
                    Text(option.label).tag(option.id)
                }
            }
            .labelsHidden()
            .disabled(isRunningTest)

            Button {
                refreshScreens()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .adaptiveGlassButton()
            .controlSize(.small)
            .disabled(isRunningTest)
            .accessibilityLabel("Refresh connected displays")
            .help("Refresh connected displays")
        }

        if !engine.isRunning {
            Label("Start a live capture first.", systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(DesignSurfaceTokens.warningText(for: colorScheme))
        }

        HStack(spacing: 10) {
            if isRunningTest {
                Button {
                    stopLoopbackTest(finalize: false)
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                .adaptiveGlassButton()

                ProgressView(value: Double(progressToggles), total: Double(Self.totalToggles))
                    .frame(maxWidth: 180)

                Text("Flash \(progressToggles)/\(Self.totalToggles) · \(progressDetected) seen · \(progressMissed) missed")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            } else {
                Button {
                    startLoopbackTest()
                } label: {
                    Label("Start Test", systemImage: "play.fill")
                }
                .adaptiveGlassButton(prominent: true)
                .disabled(!engine.isRunning || selectedOption == nil)

                caption("Press Esc anytime to stop")
            }
        }

        HStack(spacing: 6) {
            Image(systemName: "bolt.trianglebadge.exclamationmark")
                .foregroundStyle(.secondary)
            Text("Flashing-light warning: a gray square flashes twice a second for about 10 seconds, also in Prism's preview.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func resultsTable(_ result: LatencyMeasurementResult) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Results (\(result.totalToggles) flashes, \(result.missedToggles) missed)")
                    .font(.caption.weight(.semibold))
                Spacer()
                Text("VSync: \(result.vsyncEnabled ? "On" : "Off")")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                GridRow {
                    Text("Stage").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    Text("Median").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    Text("P95").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    Text("Samples").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                }
                resultRow("Capture (Card + Output)", result.capture)
                resultRow("Prism (Arrival → Screen)", result.prism)
                resultRow("End-to-End Total", result.total)
            }
        }
    }

    private func resultRow(_ title: String, _ dist: LatencyDistribution?) -> some View {
        GridRow {
            Text(title)
                .font(.caption)
            Text(dist.map { String(format: "%.1f ms", $0.medianMs) } ?? "—")
                .font(.caption.monospacedDigit())
            Text(dist.map { String(format: "%.1f ms", $0.p95Ms) } ?? "—")
                .font(.caption.monospacedDigit())
            Text(dist.map { "\($0.sampleCount)" } ?? "0")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    private func refreshScreens() {
        let previousID = selectedOption?.screen.overlayDisplay.id
        let all = NSScreen.screens
        let eligible = LatencyCableTest.eligibleDisplayIndices(
            isBuiltIn: all.map { CGDisplayIsBuiltin($0.overlayDisplay.id) != 0 }
        )
        let built = eligible.enumerated().map { idx, screenIndex -> DisplayOption in
            let screen = all[screenIndex]
            let hz = screen.maximumFramesPerSecond
            let isMain = (screen == NSScreen.main)
            let label = "\(screen.localizedName) — \(Int(screen.frame.width))×\(Int(screen.frame.height)) @ \(hz) Hz\(isMain ? " (Main)" : "")"
            return DisplayOption(id: idx, screen: screen, label: label, refreshHz: Double(hz))
        }
        screens = built
        if let previousID, let sameIdx = built.firstIndex(where: { $0.screen.overlayDisplay.id == previousID }) {
            selectedScreenIndex = sameIdx
        } else {
            selectedScreenIndex = built.firstIndex(where: { $0.screen != NSScreen.main }) ?? 0
        }
    }

    private func startLoopbackTest() {
        guard let option = selectedOption, engine.isRunning else { return }
        stopLoopbackTest(finalize: false)

        result = nil
        copiedConfirmation = false
        stopStatusMessage = nil
        progressToggles = 0
        progressDetected = 0
        progressMissed = 0

        let probe = LatencyLoopbackProbe()
        activeProbe = probe
        engine.setLatencyLoopbackProbe(probe)

        guard let view = LatencyFlashMetalView(metalFrame: option.screen.frame) else {
            engine.setLatencyLoopbackProbe(nil)
            activeProbe = nil
            return
        }
        let window = LatencyOverlayWindow(screen: option.screen)
        window.contentView = view
        window.onEscape = { [self] in
            stopLoopbackTest(finalize: false, reason: "Stopped: cancelled with Esc.")
        }
        window.makeKeyAndOrderFront(nil)
        view.renderFrame(showSquare: false, onPresented: nil)

        overlayWindow = window
        flashView = view
        isRunningTest = true
        installEscapeMonitor()

        let vsync = settings.display.vsyncEnabled
        let refreshHz = option.refreshHz

        testTask = Task { @MainActor in
            // Settle black baseline before the first flash.
            try? await Task.sleep(for: .milliseconds(400))
            for toggle in 1...Self.totalToggles {
                guard !Task.isCancelled else { break }
                flashView?.renderFrame(showSquare: true) { presentedTime in
                    probe.armToggle(presentedTime: presentedTime)
                }
                progressToggles = toggle
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { break }
                let snap = probe.progressSnapshot()
                progressDetected = snap.detected
                progressMissed = snap.missed

                flashView?.renderFrame(showSquare: false, onPresented: nil)
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { break }
                let afterBlack = probe.progressSnapshot()
                progressDetected = afterBlack.detected
                progressMissed = afterBlack.missed
                if LatencyCableTest.shouldGiveUp(flashes: toggle, detected: afterBlack.detected) {
                    stopLoopbackTest(finalize: false, reason: LatencyCableTest.notSeenMessage)
                    return
                }
            }
            if !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
            }
            if !Task.isCancelled {
                stopLoopbackTest(finalize: true, vsyncOverride: vsync, refreshHzOverride: refreshHz)
            }
        }
    }

    private func stopLoopbackTest(
        finalize: Bool,
        reason: String? = nil,
        vsyncOverride: Bool? = nil,
        refreshHzOverride: Double? = nil
    ) {
        let wasActive = isRunningTest || overlayWindow != nil
        testTask?.cancel()
        testTask = nil
        engine.setLatencyLoopbackProbe(nil)

        if let probe = activeProbe, finalize {
            let finalResult = probe.finish(
                vsyncEnabled: vsyncOverride ?? settings.display.vsyncEnabled,
                displayRefreshHz: refreshHzOverride ?? selectedOption?.refreshHz
            )
            result = finalResult
            progressToggles = finalResult.totalToggles
            progressDetected = finalResult.capture?.sampleCount ?? 0
            progressMissed = finalResult.missedToggles
        } else if let reason, wasActive {
            stopStatusMessage = reason
        }

        activeProbe = nil
        isRunningTest = false
        flashView = nil
        overlayWindow?.close()
        overlayWindow = nil
        removeEscapeMonitor()
    }

    private func copyResults(_ result: LatencyMeasurementResult) {
        let snapshot = DiagnosticsReportBuilder.makeSnapshot(engine: engine, settings: settings)
        let markdown = result.formattedMarkdown(snapshot: snapshot, includeDeviceNames: includeDeviceNames)
        if DiagnosticsReportBuilder.copyToPasteboard(markdown) {
            copiedConfirmation = true
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                copiedConfirmation = false
            }
        }
    }

    private func installEscapeMonitor() {
        removeEscapeMonitor()
        escapeKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [self] event in
            if event.keyCode == 53, isRunningTest || overlayWindow != nil {
                stopLoopbackTest(finalize: false, reason: "Stopped: cancelled with Esc.")
                return nil
            }
            return event
        }
    }

    private func removeEscapeMonitor() {
        if let monitor = escapeKeyMonitor {
            NSEvent.removeMonitor(monitor)
            escapeKeyMonitor = nil
        }
    }
}

private extension NSScreen {
    var overlayDisplay: OverlayDisplay {
        let number = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        return OverlayDisplay(id: number?.uint32Value ?? 0, frame: frame)
    }
}

private final class LatencyOverlayWindow: NSWindow {
    var onEscape: (() -> Void)?
    let display: OverlayDisplay

    init(screen: NSScreen) {
        display = screen.overlayDisplay
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        level = .screenSaver
        backgroundColor = .black
        isOpaque = true
        hasShadow = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        setFrame(screen.frame, display: true)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            onEscape?()
            return
        }
        super.keyDown(with: event)
    }
}

/// Lightweight Metal view that flashes black or a centered light gray square with hardware `presentedTime` callbacks.
private final class LatencyFlashMetalView: NSView {
    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;
    struct VOut { float4 pos [[position]]; float2 uv; };
    vertex VOut flashVert(uint vid [[vertex_id]]) {
        float2 p = float2((vid << 1) & 2, vid & 2);
        VOut out;
        out.pos = float4(p * 2.0 - 1.0, 0.0, 1.0);
        out.uv = float2(p.x, 1.0 - p.y);
        return out;
    }
    fragment float4 flashFrag(VOut in [[stage_in]], constant uint &showSquareFlag [[buffer(0)]]) {
        // Small and not full white to be easier on the eyes; still well above the detector's 0.45 threshold.
        bool inSquare = (in.uv.x >= 0.4 && in.uv.x <= 0.6 && in.uv.y >= 0.4 && in.uv.y <= 0.6);
        float c = (showSquareFlag != 0u && inSquare) ? 0.8 : 0.0;
        return float4(c, c, c, 1.0);
    }
    """

    private let metalLayer = CAMetalLayer()
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState

    init?(metalFrame frameRect: NSRect) {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: Self.shaderSource, options: nil),
              let vert = library.makeFunction(name: "flashVert"),
              let frag = library.makeFunction(name: "flashFrag") else {
            return nil
        }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vert
        desc.fragmentFunction = frag
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: desc) else {
            return nil
        }

        self.device = device
        self.commandQueue = queue
        self.pipeline = pipeline
        super.init(frame: frameRect)
        wantsLayer = true
        metalLayer.device = device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.displaySyncEnabled = true
        metalLayer.isOpaque = true
        metalLayer.maximumDrawableCount = 3
        layer = metalLayer
        updateDrawableSize()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        updateDrawableSize()
    }

    private func updateDrawableSize() {
        let scale = window?.backingScaleFactor ?? 2.0
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(
            width: max(1, bounds.width * scale),
            height: max(1, bounds.height * scale)
        )
    }

    func renderFrame(showSquare: Bool, onPresented: (@Sendable (Double) -> Void)?) {
        guard let drawable = metalLayer.nextDrawable(),
              let cmd = commandQueue.makeCommandBuffer() else {
            return
        }
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = drawable.texture
        rpd.colorAttachments[0].loadAction = .dontCare
        rpd.colorAttachments[0].storeAction = .store
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else {
            return
        }
        var flag: UInt32 = showSquare ? 1 : 0
        enc.setRenderPipelineState(pipeline)
        enc.setFragmentBytes(&flag, length: MemoryLayout<UInt32>.size, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()

        if let onPresented {
            drawable.addPresentedHandler { presented in
                let t = presented.presentedTime
                if t.isFinite && t > 0 {
                    onPresented(t)
                }
            }
        }
        cmd.present(drawable)
        cmd.commit()
    }
}

import AppKit
import Metal
import QuartzCore
import SwiftUI

struct LatencyMeasurementSheet: View {
    let engine: CaptureEngine
    let settings: SettingsModel
    @Environment(\.dismiss) private var dismiss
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
    @State private var clockWindow: LatencyOverlayWindow?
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
                    Text("Measures capture card delay and Prism's presentation time with no camera required.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            GroupBox("Target Display") {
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
                    .help("Refresh connected displays")
                }
                .padding(.vertical, 2)
            }

            if let stopStatusMessage, !isRunningTest {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(.orange)
                    Text(stopStatusMessage)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            GroupBox("Automatic Loopback Test (20 Toggles)") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Select the display output cabled back into your capture card, with live capture running. The display alternates black and a white square 20 times to measure hardware and app latency.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if !engine.isRunning {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Text("Start a live capture session before running the loopback test.")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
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

                            Text("Toggle \(progressToggles)/\(Self.totalToggles) · \(progressDetected) hit · \(progressMissed) missed")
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

                            Text("Press Esc anytime to cancel")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    HStack(spacing: 6) {
                        Image(systemName: "bolt.trianglebadge.exclamationmark")
                            .foregroundStyle(.secondary)
                        Text("Flashing-light warning: alternates black and white at 2 Hz (~10 s).")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }

                    if let result {
                        Divider()
                        resultsTable(result)
                    }
                }
                .padding(.vertical, 2)
            }

            GroupBox("Slow-Mo Camera Clock (No Loopback Needed)") {
                HStack(spacing: 12) {
                    Image(systemName: "camera")
                        .foregroundStyle(.secondary)
                    Text("Opens a full-screen millisecond clock to film alongside your capture preview at 240 fps with a phone camera.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Open Clock…") {
                        openSlowMoClock()
                    }
                    .adaptiveGlassButton()
                    .disabled(isRunningTest || selectedOption == nil)
                }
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
            closeClockWindow()
            removeEscapeMonitor()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            // Also posted for HDR headroom changes, so stop only when the display in use is gone or moved.
            let displays = NSScreen.screens.map(\.overlayDisplay)
            if let overlayWindow, !overlayWindow.display.isUnchanged(in: displays) {
                stopLoopbackTest(finalize: false, reason: "Stopped: display configuration changed.")
            }
            if let clockWindow, !clockWindow.display.isUnchanged(in: displays) {
                closeClockWindow(reason: "Stopped: display configuration changed.")
            }
            refreshScreens()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            if isRunningTest || overlayWindow != nil {
                stopLoopbackTest(finalize: false, reason: "Stopped: app lost focus.")
            }
            if clockWindow != nil {
                closeClockWindow(reason: "Stopped: app lost focus.")
            }
        }
        .onChange(of: engine.isRunning) { _, running in
            if !running && isRunningTest {
                stopLoopbackTest(finalize: false, reason: "Stopped: capture session ended.")
            }
        }
    }

    private func resultsTable(_ result: LatencyMeasurementResult) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Results (\(result.totalToggles) toggles, \(result.missedToggles) missed)")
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
        let built = NSScreen.screens.enumerated().map { idx, screen -> DisplayOption in
            let frame = screen.frame
            let hz: Double? = {
                if #available(macOS 12.0, *) {
                    return Double(screen.maximumFramesPerSecond)
                }
                return nil
            }()
            let hzSuffix = hz.map { String(format: " @ %.0f Hz", $0) } ?? ""
            let isMain = (screen == NSScreen.main)
            let name = screen.localizedName
            let label = "\(name) — \(Int(frame.width))×\(Int(frame.height))\(hzSuffix)\(isMain ? " (Main)" : "")"
            return DisplayOption(id: idx, screen: screen, label: label, refreshHz: hz)
        }
        screens = built
        if let previousID, let sameIdx = built.firstIndex(where: { $0.screen.overlayDisplay.id == previousID }) {
            selectedScreenIndex = sameIdx
        } else if let externalIdx = built.firstIndex(where: { $0.screen != NSScreen.main }) {
            selectedScreenIndex = externalIdx
        } else {
            selectedScreenIndex = 0
        }
    }

    private func startLoopbackTest() {
        guard let option = selectedOption, engine.isRunning else { return }
        stopLoopbackTest(finalize: false)
        closeClockWindow()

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
        view.renderFrame(showWhiteSquare: false, onPresented: nil)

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
                flashView?.renderFrame(showWhiteSquare: true) { presentedTime in
                    probe.armToggle(presentedTime: presentedTime)
                }
                progressToggles = toggle
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { break }
                let snap = probe.progressSnapshot()
                progressDetected = snap.detected
                progressMissed = snap.missed

                flashView?.renderFrame(showWhiteSquare: false, onPresented: nil)
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { break }
                let afterBlack = probe.progressSnapshot()
                progressDetected = afterBlack.detected
                progressMissed = afterBlack.missed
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
        if clockWindow == nil {
            removeEscapeMonitor()
        }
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

    private func openSlowMoClock() {
        guard let option = selectedOption else { return }
        closeClockWindow()
        stopStatusMessage = nil

        let window = LatencyOverlayWindow(screen: option.screen)
        window.onEscape = { [self] in
            closeClockWindow(reason: "Stopped: cancelled with Esc.")
        }
        let clockView = SlowMoClockOverlayView {
            closeClockWindow()
        }
        window.contentView = NSHostingView(rootView: clockView)
        window.makeKeyAndOrderFront(nil)
        clockWindow = window
        installEscapeMonitor()
    }

    private func closeClockWindow(reason: String? = nil) {
        let wasOpen = (clockWindow != nil)
        clockWindow?.close()
        clockWindow = nil
        if let reason, wasOpen {
            stopStatusMessage = reason
        }
        if !isRunningTest && overlayWindow == nil {
            removeEscapeMonitor()
        }
    }

    private func installEscapeMonitor() {
        removeEscapeMonitor()
        escapeKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [self] event in
            if event.keyCode == 53, (isRunningTest || overlayWindow != nil || clockWindow != nil) {
                stopLoopbackTest(finalize: false, reason: "Stopped: cancelled with Esc.")
                closeClockWindow()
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

/// Lightweight Metal view that flashes black or a centered white square with hardware `presentedTime` callbacks.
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
    fragment float4 flashFrag(VOut in [[stage_in]], constant uint &showWhite [[buffer(0)]]) {
        bool inSquare = (in.uv.x >= 0.3 && in.uv.x <= 0.7 && in.uv.y >= 0.3 && in.uv.y <= 0.7);
        float c = (showWhite != 0u && inSquare) ? 1.0 : 0.0;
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

    func renderFrame(showWhiteSquare: Bool, onPresented: (@Sendable (Double) -> Void)?) {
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
        var flag: UInt32 = showWhiteSquare ? 1 : 0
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

private struct SlowMoClockOverlayView: View {
    let onExit: () -> Void
    @State private var startDate = Date()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            TimelineView(.animation) { timeline in
                let elapsed = max(0, timeline.date.timeIntervalSince(startDate))
                let ms = Int((elapsed * 1000.0).rounded())
                let hours = ms / 3_600_000
                let minutes = (ms / 60_000) % 60
                let seconds = (ms / 1_000) % 60
                let millis = ms % 1_000
                let sweepPhase = elapsed.truncatingRemainder(dividingBy: 1.0)

                VStack(spacing: 32) {
                    Text(String(format: "%02d:%02d:%02d.%03d", hours, minutes, seconds, millis))
                        .font(.system(size: 112, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                        .minimumScaleFactor(0.4)
                        .lineLimit(1)

                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 8)
                                .fill(.white.opacity(0.16))
                            RoundedRectangle(cornerRadius: 8)
                                .fill(.white)
                                .frame(width: 48)
                                .offset(x: max(0, (proxy.size.width - 48) * sweepPhase))
                        }
                    }
                    .frame(maxWidth: 720, maxHeight: 36)

                    Text("Film this clock and the Prism Capture preview together at 240 fps.\nSubtract the two timestamps on a paused slow-mo frame to read end-to-end latency.")
                        .font(.title3)
                        .foregroundStyle(.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                }
                .padding(48)
            }

            VStack {
                HStack {
                    Spacer()
                    Button {
                        onExit()
                    } label: {
                        Label("Close (Esc)", systemImage: "xmark.circle.fill")
                            .font(.headline)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(.white.opacity(0.16), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(24)
                }
                Spacer()
            }
        }
    }
}

import SwiftUI

/// Problem counters for the Debug HUD: only the ones that happened, so a healthy stream stays short.
struct HUDCounter: Equatable {
    let title: String
    let value: String
    let help: String

    static func skippedFrames(_ s: LatencySnapshot) -> [HUDCounter] {
        var counters: [HUDCounter] = []
        if s.mailboxSupersededFrames > 0 {
            counters.append(HUDCounter(
                title: "Mailbox Skips", value: "\(s.mailboxSupersededFrames)",
                help: "Frames replaced by a newer one before Prism drew them. Does not affect recording."
            ))
        }
        if s.vsyncSkippedFrames > 0 {
            let percent = s.vsyncSkipPercent
            counters.append(HUDCounter(
                title: "VSync Trim",
                value: percent < 0.1 ? "<0.1%" : String(format: "%.1f%%", percent),
                help: "\(s.vsyncSkippedFrames) preview frames left out so VSync doesn't build up a queue. A few are normal. Does not affect recording."
            ))
        }
        if s.renderSkippedFrames > 0 {
            counters.append(HUDCounter(
                title: "Render Skips", value: "\(s.renderSkippedFrames)",
                help: "Preview frames the renderer could not draw because the GPU was still busy with earlier frames or no display buffer was free. Does not affect recording."
            ))
        }
        if s.notShownFrames > 0 {
            counters.append(HUDCounter(
                title: "Not Shown", value: "\(s.notShownFrames)",
                help: "Preview frames macOS never displayed. This counts up normally while the preview is covered or hidden by other windows. Does not affect recording."
            ))
        }
        return counters
    }

    static func soundProblems(_ d: AudioRingBuffer.Diagnostics) -> [HUDCounter] {
        var counters: [HUDCounter] = []
        if d.underruns > 0 {
            counters.append(HUDCounter(
                title: "Underruns", value: "\(d.underruns)",
                help: "Times the sound ran out before more arrived from the card. Each one can be heard as a short gap."
            ))
        }
        if d.overflows > 0 {
            counters.append(HUDCounter(
                title: "Overflows", value: "\(d.overflows)",
                help: "Times sound was left out because the buffer was full."
            ))
        }
        if d.driftDrops > 0 {
            counters.append(HUDCounter(
                title: "Drift Trims", value: "\(d.driftDrops)",
                help: "Smooth trims that keep the delay low. A few at the start are normal."
            ))
        }
        if d.rewindCount > 0 {
            counters.append(HUDCounter(
                title: "Rewinds", value: "\(d.rewindCount)",
                help: "Short crossfaded repeats that cover for a card clock slightly slower than the sound output."
            ))
        }
        return counters
    }
}

/// Decides which HUD numbers turn red: only those that stay really bad for 5 seconds.
struct HUDAlerts: Equatable {
    enum Metric: CaseIterable { case frameRate, picture, sound, dropped, recordingDropped }

    static let checkInterval = 0.5
    static let checksUntilRed = 10

    private(set) var red: Set<Metric> = []
    private var badness: [Metric: Int] = [:]
    private var lastCounts: [Metric: UInt64] = [:]
    private var checksSinceRise: [Metric: Int] = [:]

    /// Call once per `checkInterval`. `soundBreaks` and `recordingDropped` are running totals.
    mutating func check(
        stats s: LatencySnapshot,
        soundDelayMs: Double,
        soundBreaks: UInt64,
        recordingDropped: Int
    ) {
        let frameMs = s.targetFPS > 0 ? 1000 / s.targetFPS : 0
        // A steady 60 fps source in a 120 fps format is healthy. Low is only bad when frames get lost,
        // come unevenly, or stop.
        let dropsUp = keepsRising(.dropped, count: UInt64(max(0, s.droppedFrames)), checks: 2)
        let isLosingFrames = dropsUp || s.frameIntervalMs <= 0 || s.maxIntervalMs > s.frameIntervalMs * 1.45
        update(.frameRate, isBad: s.targetFPS > 0 && s.fps < s.targetFPS * 0.85 && isLosingFrames)
        update(.picture, isBad: s.deliveryLatencyMs + s.screenLatencyMs > max(85, frameMs * 5))
        let soundBreaksUp = keepsRising(.sound, count: soundBreaks, checks: 4)
        update(.sound, isBad: soundDelayMs > 80 || soundBreaksUp)
        let recordingDropsUp = keepsRising(.recordingDropped, count: UInt64(max(0, recordingDropped)), checks: 2)
        updateDrops(.dropped, total: s.droppedFrames, isRising: dropsUp)
        updateDrops(.recordingDropped, total: recordingDropped, isRising: recordingDropsUp)
    }

    /// Red only while frames are lost every second or more often, and never at zero.
    private mutating func updateDrops(_ metric: Metric, total: Int, isRising: Bool) {
        guard total > 0 else {
            badness[metric] = 0
            checksSinceRise[metric] = nil
            red.remove(metric)
            return
        }
        update(metric, isBad: isRising)
    }

    /// A short recovery doesn't reset the count, so a number that keeps going bad still turns red.
    private mutating func update(_ metric: Metric, isBad: Bool) {
        let score = min(max(badness[metric, default: 0] + (isBad ? 1 : -2), 0), Self.checksUntilRed)
        badness[metric] = score
        if score == Self.checksUntilRed {
            red.insert(metric)
        } else if score == 0 {
            red.remove(metric)
        }
    }

    /// True for this many checks after the total last went up.
    private mutating func keepsRising(_ metric: Metric, count: UInt64, checks: Int) -> Bool {
        defer { lastCounts[metric] = count }
        if let last = lastCounts[metric], count > last {
            checksSinceRise[metric] = 0
        } else {
            checksSinceRise[metric] = min(checksSinceRise[metric] ?? checks, checks - 1) + 1
        }
        return checksSinceRise[metric, default: checks] < checks
    }
}

/// Everything in the HUD that changes by itself, taken at one moment.
struct HUDReadings: Equatable {
    var stats: LatencySnapshot
    var sound: SoundLatency
    var audio: AudioRingBuffer.Diagnostics
    var audioSampleRate: Double
    var recordingDropped: Int
    var red: Set<HUDAlerts.Metric> = []

    @MainActor
    init(_ engine: CaptureEngine, red: Set<HUDAlerts.Metric> = []) {
        stats = engine.stats
        sound = engine.soundLatency
        audio = engine.audioDiagnostics
        audioSampleRate = engine.audioSampleRate
        recordingDropped = engine.recordingDroppedFrames
        self.red = red
    }
}

/// Looks for problems twice a second, but hands the HUD new numbers only once a second. Every change on
/// the screen can hold back a game frame: at 10 changes a second, 12 % of the frames came late (VSync off).
struct HUDSampler {
    static let checksPerUpdate = 2

    private var alerts = HUDAlerts()
    private var checks = 0

    /// Call once per `HUDAlerts.checkInterval`. Returns what to show when it is time for an update.
    @MainActor
    mutating func check(_ engine: CaptureEngine) -> HUDReadings? {
        alerts.check(
            stats: engine.stats,
            soundDelayMs: engine.soundLatency.prismMs - Double(engine.audioDelayMs),
            soundBreaks: engine.audioDiagnostics.underruns &+ engine.audioDiagnostics.overflows,
            recordingDropped: engine.isRecording ? engine.recordingDroppedFrames : 0
        )
        checks += 1
        return checks.isMultiple(of: Self.checksPerUpdate) ? HUDReadings(engine, red: alerts.red) : nil
    }
}

// Isolated Telemetry HUD (keeps its updates out of ContentView)

struct LatencyHUDView: View {
    let engine: CaptureEngine
    let selectedFormat: VideoFormatOption?
    let selectedUSBLink: USBLinkInfo?
    let colorSpaceMode: ColorSpaceMode
    let scalingFilter: ScalingFilter
    let vsyncEnabled: Bool
    let showDebugInfo: Bool
    var onOpenDiagnostics: (() -> Void)? = nil
    @Environment(\.prismAccent) private var prismAccent
    /// The body must read the live numbers only from here, or it is drawn again up to 10 times a second.
    @State private var latest: HUDReadings?

    var body: some View {
        let readings = latest ?? HUDReadings(engine)
        let s = readings.stats

        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .top, spacing: 18) {
                frameRateTile(readings)
                pictureTile(readings)
                soundTile(readings)
                droppedTile(readings)
            }

            infoLine(s)

            if showDebugInfo {
                Rectangle()
                    .fill(.white.opacity(0.14))
                    .frame(height: 1)
                debugGrid(readings)
            }
        }
        .monospacedDigit()
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .fixedSize(horizontal: true, vertical: false)
        .modifier(LiquidGlassHUDModifier())
        .environment(\.colorScheme, .dark)
        .task {
            var sampler = HUDSampler()
            latest = HUDReadings(engine)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(HUDAlerts.checkInterval))
                if let update = sampler.check(engine), update != latest {
                    latest = update
                }
            }
        }
    }

    // MARK: - Main Numbers

    private func frameRateTile(_ r: HUDReadings) -> some View {
        let s = r.stats
        return tile(
            .frameRate,
            red: r.red,
            "Frame Rate",
            icon: "speedometer",
            value: String(format: "%.1f", s.fps),
            unit: "fps",
            parts: [Part("Target", s.targetFPS > 0 ? String(format: "%.0f fps", s.targetFPS) : "—")]
        )
        .help("Frames arriving from the card each second, and the rate the format promises")
    }

    private func pictureTile(_ r: HUDReadings) -> some View {
        let s = r.stats
        return tile(
            .picture,
            red: r.red,
            "Picture Delay",
            icon: "display",
            value: s.screenLatencyMs > 0 ? String(format: "%.0f", s.deliveryLatencyMs + s.screenLatencyMs) : "—",
            unit: "ms",
            parts: [Part("Card", milliseconds(s.deliveryLatencyMs)), Part("Screen", milliseconds(s.screenLatencyMs))]
        )
        .help("Card: from the frame's own timestamp until Prism receives it. Screen: from then until the frame reaches the display. The card's and monitor's own processing are not included.")
    }

    private func soundTile(_ r: HUDReadings) -> some View {
        let sound = r.sound
        return tile(
            .sound,
            red: r.red,
            "Sound Delay",
            icon: "speaker.wave.2.fill",
            value: sound.isKnown ? String(format: "%.0f", sound.totalMs) : "—",
            unit: "ms",
            parts: [
                Part("Prism", milliseconds(sound.prismMs)),
                Part("Output", sound.isKnown ? String(format: "%.1f ms", sound.outputDeviceMs) : "—")
            ]
        )
        .help("Prism: from the card capturing the sound until the output receives it, including Audio Sync Delay. Output: what macOS reports the speakers or headphones add (Bluetooth adds the most).")
    }

    private func droppedTile(_ r: HUDReadings) -> some View {
        let s = r.stats
        return tile(
            .dropped,
            red: r.red,
            "Dropped",
            icon: "xmark.rectangle",
            value: "\(s.droppedFrames)",
            unit: "",
            parts: engine.isRecording
                ? [Part("Recording", "\(r.recordingDropped)", metric: .recordingDropped)]
                : []
        )
        .help("Frames lost before reaching Prism. While recording, also the frames left out because the encoder or disk fell behind.")
    }

    /// A live value that makes up a tile's main number, on its own row.
    private struct Part {
        let label: String
        let value: String
        let metric: HUDAlerts.Metric?

        init(_ label: String, _ value: String, metric: HUDAlerts.Metric? = nil) {
            self.label = label
            self.value = value
            self.metric = metric
        }
    }

    private func milliseconds(_ value: Double) -> String {
        value > 0 ? String(format: "%.1f ms", value) : "—"
    }

    private func tile(
        _ metric: HUDAlerts.Metric,
        red: Set<HUDAlerts.Metric>,
        _ title: String,
        icon: String,
        value: String,
        unit: String,
        parts: [Part]
    ) -> some View {
        let isRed = red.contains(metric)
        let isAnyRed = isRed || parts.contains { $0.metric.map(red.contains) ?? false }
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .foregroundStyle(isAnyRed ? Color.red : prismAccent)
                    .accessibilityHidden(true)
                Text(title)
                    .foregroundStyle(.white.opacity(0.6))
            }
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value)
                    .font(.system(.title3, design: .rounded).weight(.semibold))
                    .foregroundStyle(isRed ? Color.red : .white)
                Text(unit)
                    .foregroundStyle(.white.opacity(0.6))
            }
            ForEach(parts, id: \.label) { part in
                let isPartRed = part.metric.map(red.contains) ?? false
                HStack(spacing: 6) {
                    Text(part.label)
                        .foregroundStyle(.white.opacity(0.6))
                    Spacer(minLength: 0)
                    Text(part.value)
                        .foregroundStyle(isPartRed ? Color.red : .white.opacity(0.88))
                        .fixedSize()
                }
            }
        }
        .font(.caption2)
        .lineLimit(1)
        // A fixed width keeps the HUD still while the numbers change.
        .frame(width: 102, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityHint(isAnyRed ? "Problem lasting more than 5 seconds" : "")
    }

    // MARK: - Info Line

    private func infoLine(_ s: LatencySnapshot) -> some View {
        HStack(spacing: 14) {
            mode("aspectratio", s.activeResolution)
            if colorSpaceMode.isHDR || (colorSpaceMode == .auto && engine.isHDRSignalDetected) {
                mode("sun.max.fill", "HDR", tint: .yellow)
            } else if colorSpaceMode != .auto {
                mode("paintpalette.fill", colorSpaceMode.label)
            }
            if s.isMetalFXActive {
                mode("sparkles", "MetalFX")
                    .help("Apple MetalFX 2× spatial upscaling is active")
            } else if scalingFilter == .metalFX && engine.renderer?.isMetalFXSupported == true {
                mode("sparkles", "MetalFX (1:1)")
                    .help("MetalFX activates when upscaling above source resolution; currently using Bicubic")
            }
            if vsyncEnabled {
                mode("display.2", "VSync")
                    .help("Prevents image tearing by showing each frame in step with your display")
            }
            if engine.autoBandwidthAdaptation {
                // It never overrides a format the user picked.
                let isPaused = engine.isFormatManuallyOverridden
                mode(
                    "bolt.badge.clock.fill",
                    isPaused ? "Auto Comp (paused)" : "Auto Comp",
                    tint: isPaused ? .secondary : (engine.bottleneckStatusMessage != nil ? .orange : nil)
                )
                .help(isPaused
                    ? "Automatic Latency Compensator is on, but leaves the format you picked alone."
                    : engine.bottleneckStatusMessage ?? "Automatic Latency Compensator is on. It switches to a lighter format if the USB link can't keep up.")
            }
            if engine.isReplayBufferActive {
                mode("arrow.counterclockwise.circle.fill", "Replay \(engine.replayBufferSeconds)s")
            }
            if let link = selectedUSBLink, link.isBottleneckedFor1080p60 {
                mode("cable.connector", link.label, tint: .red)
                    .help("This USB connection is too slow for uncompressed 1080p60. Try another port or cable.")
            }
        }
        .font(.caption2)
        .foregroundStyle(.white.opacity(0.75))
        .lineLimit(1)
    }

    private func mode(_ icon: String, _ label: String, tint: Color? = nil) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .foregroundStyle(tint ?? prismAccent)
                .accessibilityHidden(true)
            Text(label)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - Debug Telemetry (Settings -> General or View menu)

    private func debugGrid(_ r: HUDReadings) -> some View {
        let s = r.stats
        let audio = r.audio
        let rate = max(r.audioSampleRate, 8_000)
        return Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 4) {
            row("3s Peak") {
                metric("Card", String(format: "%.1f ms", s.peakDeliveryLatencyMs))
                metric("Screen", s.peakScreenLatencyMs > 0 ? String(format: "%.1f ms", s.peakScreenLatencyMs) : "—")
                metric("GPU", String(format: "%.1f ms", s.peakRenderTimeMs))
                    .help("Longest preview render time including drawable wait, CPU encoding, and GPU completion")
                metric("Frame Gap", String(format: "%.1f ms", s.maxIntervalMs))
            }
            row("Skipped") {
                counterList(HUDCounter.skippedFrames(s))
            }
            row("Sound") {
                metric("Buffer", String(
                    format: "%.1f of %.1f ms",
                    Double(audio.bufferedFrames) / rate * 1000,
                    Double(audio.targetClampFrames) / rate * 1000
                ))
                .help("Sound held in reserve and its target. Output reads \(audio.observedDeviceQuantum) frames at a time; the card delivers \(audio.captureChunkFrames).")
                metric("Rate", String(format: "%g kHz", rate / 1000))
                counterList(HUDCounter.soundProblems(audio), whenEmpty: nil)
            }
            row("Setup") {
                metric("Format", s.activePixelFormat)
                if let selectedFormat {
                    Text("~\(selectedFormat.bandwidthLabel)")
                }
                if let selectedUSBLink {
                    Text(selectedUSBLink.label)
                }
                Text(s.renderPathLabel)
                if let onOpenDiagnostics {
                    Button("Diagnostics…", action: onOpenDiagnostics)
                        .buttonStyle(.plain)
                        .foregroundStyle(prismAccent)
                        .accessibilityLabel("Open diagnostics report")
                        .help("Review and copy a privacy-scrubbed diagnostics report")
                }
            }
        }
        .font(.caption2)
        .foregroundStyle(.white.opacity(0.88))
        .lineLimit(1)
    }

    private func row(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        GridRow {
            Text(title)
                .foregroundStyle(.white.opacity(0.5))
            HStack(spacing: 14) {
                content()
            }
        }
    }

    private func metric(_ title: String, _ value: String) -> some View {
        HStack(spacing: 4) {
            Text(title)
                .foregroundStyle(.white.opacity(0.6))
            Text(value)
        }
    }

    @ViewBuilder
    private func counterList(_ counters: [HUDCounter], whenEmpty: String? = "None") -> some View {
        if counters.isEmpty, let whenEmpty {
            Text(whenEmpty)
        }
        ForEach(counters, id: \.title) { counter in
            metric(counter.title, counter.value)
                .help(counter.help)
        }
    }
}

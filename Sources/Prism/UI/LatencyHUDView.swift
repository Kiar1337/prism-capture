import SwiftUI

// Isolated Telemetry HUD (prevents 10 Hz re-renders of ContentView)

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

    var body: some View {
        let s = engine.stats
        let fpsText = s.targetFPS > 0
            ? String(format: "%.1f / %.0f FPS", s.fps, s.targetFPS)
            : String(format: "%.1f FPS", s.fps)
        let isThrottled = s.targetFPS > 0 && s.fps > 0 && s.fps < (s.targetFPS * 0.85)
        let captureElevated = s.deliveryLatencyMs > 22.0
        let gpuElevated = s.renderTimeMs > 12.0
        let screenElevated = s.screenLatencyMs > 30.0

        VStack(alignment: .leading, spacing: 5) {
            // Row 1: Stream rate, format, bandwidth, USB link, color mode
            HStack(spacing: 8) {
                Text(fpsText)
                    .font(.system(.caption, design: .monospaced).bold())
                    .foregroundStyle(isThrottled ? .yellow : .green)
                separatorDot
                Text("\(s.activeResolution) \(s.activePixelFormat)")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.primary)
                if let fmt = selectedFormat {
                    separatorDot
                    Text("~\(fmt.bandwidthLabel)")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.88))
                }
                if let link = selectedUSBLink {
                    separatorDot
                    Text(link.label)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(link.isBottleneckedFor1080p60 ? Color.orange : Color.green)
                }
                if colorSpaceMode.isHDR || (colorSpaceMode == .auto && engine.isHDRSignalDetected) {
                    hudBadge("HDR", tint: .yellow)
                } else if colorSpaceMode != .auto {
                    Text(colorSpaceMode.label)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(prismAccent)
                }
            }

            // Row 2: Clear performance metrics + active feature badges
            HStack(spacing: 10) {
                metricLabel(
                    title: "GPU",
                    value: String(format: "%.2f ms", s.renderTimeMs),
                    valueColor: gpuElevated ? .orange : .white.opacity(0.92)
                )
                .help("Total preview render time including drawable wait, CPU encoding, and GPU completion")

                metricLabel(
                    title: "Capture",
                    value: String(format: "%.1f ms", s.deliveryLatencyMs),
                    valueColor: captureElevated ? .orange : .white.opacity(0.92)
                )
                .help("Smoothed USB/AVFoundation capture ingest latency (frame arrival minus PTS)")

                metricLabel(
                    title: "Screen",
                    value: s.screenLatencyMs > 0 ? String(format: "%.1f ms", s.screenLatencyMs) : "—",
                    valueColor: screenElevated ? .orange : .white.opacity(0.92)
                )
                .help("Smoothed time from capture arrival until the frame reaches the display (excludes the monitor's own processing)")

                metricLabel(
                    title: "Drops",
                    value: "\(s.droppedFrames)",
                    valueColor: s.droppedFrames > 0 ? .orange : .white.opacity(0.88)
                )
                .help("Frames dropped by AVFoundation before reaching Prism")

                if engine.isRecording {
                    metricLabel(
                        title: "Rec Drops",
                        value: "\(engine.recordingDroppedFrames)",
                        valueColor: engine.recordingDroppedFrames > 0 ? .orange : .white.opacity(0.88)
                    )
                    .help("Frames left out of the recording because the encoder or disk fell behind")
                }

                if vsyncEnabled {
                    hudPill(icon: "display.2", label: "VSync", tint: prismAccent)
                }
                if s.isMetalFXActive {
                    hudPill(icon: "sparkles", label: "MetalFX", tint: prismAccent)
                        .help("Apple MetalFX 2× spatial upscaling is active")
                } else if scalingFilter == .metalFX && (engine.renderer?.isMetalFXSupported == true) {
                    hudPill(icon: "sparkles", label: "MetalFX (1:1)", tint: .secondary)
                        .help("MetalFX activates when upscaling above source resolution; currently using Bicubic")
                }
                if engine.isReplayBufferActive {
                    hudPill(icon: "arrow.counterclockwise.circle.fill", label: "Replay \(engine.replayBufferSeconds)s", tint: prismAccent)
                }
                if engine.autoBandwidthAdaptation {
                    hudPill(
                        icon: "bolt.badge.clock.fill",
                        label: "Auto Comp",
                        tint: engine.bottleneckStatusMessage != nil ? .orange : prismAccent
                    )
                }
                if engine.adaptiveAudioLatencyEnabled {
                    let targetFrames = engine.audioDiagnostics.targetClampFrames
                    let rate = max(engine.audioSampleRate, 8_000)
                    let targetMs = Double(targetFrames) / rate * 1000.0
                    hudPill(
                        icon: "waveform",
                        label: String(format: "Audio Target %.1f ms", targetMs),
                        tint: prismAccent
                    )
                    .help("Adaptive audio ring buffer target: \(targetFrames) frames at \(Int(rate)) Hz")
                }
            }
            .font(.system(.caption2, design: .monospaced))

            // Optional Debug Telemetry Section (enabled in Settings -> General or View menu)
            if showDebugInfo {
                Rectangle()
                    .fill(.white.opacity(0.14))
                    .frame(height: 1)
                    .padding(.vertical, 1)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 10) {
                        metricLabel(
                            title: "Frame Δ",
                            value: String(format: "%.1f ms (max %.1f)", s.frameIntervalMs, s.maxIntervalMs),
                            valueColor: s.maxIntervalMs > 24.0 ? .orange : .white.opacity(0.86)
                        )
                        metricLabel(
                            title: "Capture Now",
                            value: String(format: "%.1f ms (3s peak %.1f)", s.instantDeliveryLatencyMs, s.peakDeliveryLatencyMs),
                            valueColor: s.peakDeliveryLatencyMs > 22.0 ? .orange : .white.opacity(0.86)
                        )
                        metricLabel(
                            title: "GPU 3s Peak",
                            value: String(format: "%.2f ms", s.peakRenderTimeMs),
                            valueColor: s.peakRenderTimeMs > 12.0 ? .orange : .white.opacity(0.86)
                        )
                        metricLabel(
                            title: "Screen 3s Peak",
                            value: s.peakScreenLatencyMs > 0 ? String(format: "%.1f ms", s.peakScreenLatencyMs) : "—",
                            valueColor: s.peakScreenLatencyMs > 30.0 ? .orange : .white.opacity(0.86)
                        )
                    }

                    HStack(spacing: 10) {
                        metricLabel(title: "Path", value: s.renderPathLabel, valueColor: .white.opacity(0.92))
                        metricLabel(
                            title: "Mailbox Skips",
                            value: "\(s.mailboxSupersededFrames)",
                            valueColor: s.mailboxSupersededFrames > 0 ? .yellow : .white.opacity(0.82)
                        )
                        metricLabel(
                            title: "VSync Trim",
                            value: vsyncTrimText(for: s),
                            valueColor: vsyncTrimColor(for: s)
                        )
                        .help("Excess preview frames trimmed by the VSync anti-buildup guard to prevent display queue latency. Occasional trims occur from clock drift or background presentation delays; does not affect recording.")
                        metricLabel(
                            title: "Render Skips",
                            value: "\(s.renderSkippedFrames)",
                            valueColor: s.renderSkippedFrames > 0 ? .yellow : .white.opacity(0.82)
                        )
                        .help("Preview frames the renderer could not draw because the GPU was still busy with earlier frames or no display buffer was free. Does not affect recording.")
                        metricLabel(
                            title: "Not Shown",
                            value: "\(s.notShownFrames)",
                            valueColor: s.notShownFrames > 0 ? .yellow : .white.opacity(0.82)
                        )
                        .help("Presented frames whose drawable reported presentedTime == 0 (never displayed)")
                        metricLabel(
                            title: "Frames",
                            value: "\(s.totalFrames)",
                            valueColor: .white.opacity(0.75)
                        )
                    }

                    let audioDiag = engine.audioDiagnostics
                    HStack(spacing: 10) {
                        metricLabel(
                            title: "Underrun",
                            value: "\(audioDiag.underruns)",
                            valueColor: audioDiag.underruns > 0 ? .orange : .white.opacity(0.82)
                        )
                        .help("Number of times the audio output buffer ran short of captured frames before the ring buffer re-primed.")
                        metricLabel(
                            title: "Overflow",
                            value: "\(audioDiag.overflows)",
                            valueColor: audioDiag.overflows > 0 ? .orange : .white.opacity(0.82)
                        )
                        .help("Number of incoming audio writes that dropped oldest samples because the ring buffer was full.")
                        metricLabel(
                            title: "Drift Drop",
                            value: "\(audioDiag.driftDrops)",
                            valueColor: .white.opacity(0.82)
                        )
                        .help("Smooth crossfaded trims applied when the capture clock ran ahead of the audio output clock.")
                        metricLabel(
                            title: "Rewind",
                            value: "\(audioDiag.rewindCount)",
                            valueColor: .white.opacity(0.82)
                        )
                        .help("Crossfaded 512-frame concealment rewinds applied when the capture clock drifted slightly behind the output clock.")
                        let bufRate = max(engine.audioSampleRate, 8_000)
                        let bufferedMs = Double(audioDiag.bufferedFrames) / bufRate * 1000.0
                        let bufMs = Double(audioDiag.targetClampFrames) / bufRate * 1000.0
                        metricLabel(
                            title: "Audio Buf",
                            value: String(format: "%.1f / %.1f ms", bufferedMs, bufMs),
                            valueColor: engine.adaptiveAudioLatencyEnabled ? prismAccent : .white.opacity(0.82)
                        )
                        .help("Currently buffered audio vs. ring buffer target: \(audioDiag.bufferedFrames) buffered / \(audioDiag.targetClampFrames) target / \(audioDiag.maxClampFrames) max frames (device quantum: \(audioDiag.observedDeviceQuantum) frames)")
                        if let onOpenDiagnostics {
                            Button("Diagnostics…") {
                                onOpenDiagnostics()
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(prismAccent)
                            .accessibilityLabel("Open diagnostics report")
                            .help("Review and copy a privacy-scrubbed diagnostics report")
                        }
                    }
                }
                .font(.system(.caption2, design: .monospaced))
            }

            if let notice = engine.bottleneckStatusMessage {
                Text(notice)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .fixedSize(horizontal: true, vertical: false)
        .modifier(LiquidGlassHUDModifier())
        .environment(\.colorScheme, .dark)
    }

    private var separatorDot: some View {
        Text("•")
            .foregroundStyle(.white.opacity(0.5))
    }

    private func metricLabel(title: String, value: String, valueColor: Color) -> some View {
        HStack(spacing: 4) {
            Text(title)
                .foregroundStyle(.white.opacity(0.58))
            Text(value)
                .foregroundStyle(valueColor)
        }
    }

    private func vsyncTrimText(for s: LatencySnapshot) -> String {
        guard s.vsyncSkippedFrames > 0 else { return "0" }
        let pct = s.vsyncSkipPercent
        if pct < 0.1 {
            return "\(s.vsyncSkippedFrames) (<0.1%)"
        }
        return String(format: "%d (%.1f%%)", s.vsyncSkippedFrames, pct)
    }

    private func vsyncTrimColor(for s: LatencySnapshot) -> Color {
        let pct = s.vsyncSkipPercent
        if pct >= 10.0 {
            return .orange
        }
        if pct >= 3.0 {
            return .yellow
        }
        return .white.opacity(0.82)
    }

    private func hudBadge(_ label: String, tint: Color) -> some View {
        Text(label)
            .font(.system(.caption2, design: .monospaced).bold())
            .foregroundStyle(tint)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(tint.opacity(0.18), in: Capsule())
    }

    private func hudPill(icon: String, label: String, tint: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
            Text(label)
                .lineLimit(1)
        }
        .fixedSize(horizontal: true, vertical: false)
        .font(.system(.caption2, design: .monospaced).bold())
        .foregroundStyle(tint)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(tint.opacity(0.18), in: Capsule())
    }
}

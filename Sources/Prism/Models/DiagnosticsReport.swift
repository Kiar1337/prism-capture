import AppKit
import Foundation
import Metal
import OSLog

/// Redacts machine-specific paths, local usernames, emails, secrets, and personal device names
/// before diagnostics text is displayed to the user for copying or saving.
public enum DiagnosticsScrubber {
    private static let genericUsernames: Set<String> = [
        "root", "admin", "administrator", "user", "runner", "runneradmin",
        "mac", "macos", "prism", "build", "builder", "nobody", "daemon",
        "guest", "test", "tester", "ci", "github", "actions", "ec2-user",
        "ubuntu", "debian", "distiller", "vagrant",
        "apple", "system", "owner", "default", "local", "account", "service",
        "capture", "studio", "support", "unknown"
    ]

    private static let unixHomePathRegex = try? NSRegularExpression(
        pattern: #"/(?:Users|home)/(?:(?:[^\s/\n\r\t:"'<>|=](?:[^/\n\r\t:"'<>|=]{0,62}[^\s/\n\r\t:"'<>|=])?)(?=/|["'])|(?:[A-Za-z0-9._+-]|%[0-9A-Fa-f]{2})+)"#
    )
    private static let windowsHomePathRegex = try? NSRegularExpression(
        pattern: #"[A-Za-z]:\\Users\\(?:(?:[^\s\\\n\r\t:"'<>|=](?:[^\\\n\r\t:"'<>|=]{0,62}[^\s\\\n\r\t:"'<>|=])?)(?=\\|["'])|(?:[A-Za-z0-9._+-]|%[0-9A-Fa-f]{2})+)"#
    )
    private static let volumesPathRegex = try? NSRegularExpression(
        pattern: #"/Volumes/(?:(?:[^\s/\n\r\t:"'<>|=](?:[^/\n\r\t:"'<>|=]{0,62}[^\s/\n\r\t:"'<>|=])?)(?=/|["'])|(?:[A-Za-z0-9._'~+-]|%[0-9A-Fa-f]{2})+)"#
    )
    private static let varFoldersPathRegex = try? NSRegularExpression(
        pattern: #"(?:/private)?/var/folders/[A-Za-z0-9._+=-]+/[A-Za-z0-9._+=-]+"#
    )
    private static let emailRegex = try? NSRegularExpression(
        pattern: #"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b"#
    )
    private static let secretPatterns: [(String, NSRegularExpression?)] = [
        ("[REDACTED_PRIVATE_KEY]", try? NSRegularExpression(pattern: #"BEGIN [A-Z0-9 ]*PRIVATE KEY"#)),
        ("[REDACTED_TOKEN]", try? NSRegularExpression(pattern: #"\b(?:ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})\b"#)),
        ("[REDACTED_KEY]", try? NSRegularExpression(pattern: #"\bAIza[0-9A-Za-z_-]{30,}\b"#)),
        ("[REDACTED_KEY]", try? NSRegularExpression(pattern: #"\bsk-(?:live|test|proj)?-?[A-Za-z0-9]{20,}\b"#)),
        ("[REDACTED_KEY]", try? NSRegularExpression(pattern: #"\bAKIA[0-9A-Z]{16}\b"#))
    ]

    private static func wordBoundedPattern(for literal: String) -> String {
        let escaped = NSRegularExpression.escapedPattern(for: literal)
        let startsWord = literal.first.map { $0.isLetter || $0.isNumber || $0 == "_" } ?? false
        let endsWord = literal.last.map { $0.isLetter || $0.isNumber || $0 == "_" } ?? false
        return (startsWord ? #"(?<!\w)"# : "") + escaped + (endsWord ? #"(?!\w)"# : "")
    }

    public static func scrub(
        _ input: String,
        username: String? = nil,
        fullName: String? = nil,
        homeDirectory: String? = nil
    ) -> String {
        var out = input

        // 1. Replace explicit home directory first (percent-encoded and raw, boundary-guarded).
        var normalizedHome = homeDirectory ?? NSHomeDirectory()
        while normalizedHome.count > 1 && normalizedHome.hasSuffix("/") {
            normalizedHome.removeLast()
        }
        if normalizedHome.count > 1 {
            var homeCandidates: [String] = []
            if let encoded = normalizedHome.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
               encoded != normalizedHome {
                homeCandidates.append(encoded)
            }
            homeCandidates.append(normalizedHome)
            homeCandidates.sort { $0.count > $1.count }
            for candidate in homeCandidates {
                let pattern = NSRegularExpression.escapedPattern(for: candidate) + #"(?=$|[/\\:\s"'<>|)\],;?])"#
                if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                    let range = NSRange(out.startIndex..., in: out)
                    out = regex.stringByReplacingMatches(in: out, range: range, withTemplate: "~")
                }
            }
        }

        // 2. Generic home, volume, and temporary folder paths.
        let pathReplacements: [(String, NSRegularExpression?)] = [
            ("~", unixHomePathRegex),
            ("~", windowsHomePathRegex),
            ("/Volumes/[VOLUME]", volumesPathRegex),
            ("/var/folders/[REDACTED]", varFoldersPathRegex)
        ]
        for (replacement, regex) in pathReplacements {
            guard let regex else { continue }
            let range = NSRange(out.startIndex..., in: out)
            out = regex.stringByReplacingMatches(in: out, range: range, withTemplate: replacement)
        }

        // 3. Emails and secret tokens.
        if let regex = emailRegex {
            let range = NSRange(out.startIndex..., in: out)
            out = regex.stringByReplacingMatches(in: out, range: range, withTemplate: "[REDACTED_EMAIL]")
        }
        for (replacement, regex) in secretPatterns {
            guard let regex else { continue }
            let range = NSRange(out.startIndex..., in: out)
            out = regex.stringByReplacingMatches(in: out, range: range, withTemplate: replacement)
        }

        // 4. Full name (whole + >=4-char tokens) and username (>=3 chars) with Unicode word boundaries.
        var nameCandidates: [String] = []
        var seenLower = Set<String>()
        func addCandidate(_ raw: String, minLength: Int) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = trimmed.lowercased()
            guard trimmed.count >= minLength,
                  !genericUsernames.contains(lower),
                  seenLower.insert(lower).inserted else {
                return
            }
            nameCandidates.append(trimmed)
        }
        let detectedFullName = (fullName ?? NSFullUserName()).trimmingCharacters(in: .whitespacesAndNewlines)
        addCandidate(detectedFullName, minLength: 3)
        let tokenSeparators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-"))
        for token in detectedFullName.components(separatedBy: tokenSeparators) {
            addCandidate(token, minLength: 4)
        }
        let detectedUser = (username ?? ProcessInfo.processInfo.userName).trimmingCharacters(in: .whitespacesAndNewlines)
        addCandidate(detectedUser, minLength: 3)

        nameCandidates.sort { $0.count > $1.count }
        for candidate in nameCandidates {
            if let regex = try? NSRegularExpression(pattern: wordBoundedPattern(for: candidate), options: [.caseInsensitive]) {
                let range = NSRange(out.startIndex..., in: out)
                out = regex.stringByReplacingMatches(in: out, range: range, withTemplate: "[USER]")
            }
        }
        return out
    }

    public static func maskDeviceName(connectionKind: VideoConnectionKind, uniqueID: String) -> String {
        if let parsed = USBLinkInspector.parseAVCaptureUniqueID(uniqueID) {
            return String(
                format: "%@ (VID:0x%04X PID:0x%04X)",
                connectionKind.label,
                parsed.vendorID,
                parsed.productID
            )
        }
        return "\(connectionKind.label) (Unparsed ID)"
    }
}

public enum DiagnosticsReportBuilder {
    public struct Snapshot: Sendable {
        public let appVersion: String
        public let buildNumber: String
        public let osVersion: String
        public let macModel: String
        public let gpuName: String
        public let metalFXSupported: Bool
        public let sourceDisplayName: String?
        public let sourceConnectionKind: VideoConnectionKind?
        public let sourceUniqueID: String?
        public let formatSummary: String
        public let fourCC: String
        public let targetFPS: Double
        public let actualFPS: Double
        public let usbTier: String
        public let hdrState: String
        public let displayP3Detected: Bool
        public let deliveryLatencyMs: Double
        public let gpuRenderMs: Double
        public let screenLatencyMs: Double
        public let peakScreenLatencyMs: Double
        public let notShownFrames: Int
        public let droppedFrames: Int
        public let mailboxSuperseded: Int
        public let vsyncSkips: Int
        public let renderSkips: Int
        public let renderPathLabel: String
        public let metalFXActive: Bool
        public let audioDiagnostics: AudioRingBuffer.Diagnostics
        public let replayDrops: ReplayBufferManager.DropCounts
        public let isRecording: Bool
        public let recordingCodec: String
        public let recordingBitrateMbps: Int
        public let recordingIncludesEffects: Bool
        public let recordingIncludesAudio: Bool
        public let replayEnabled: Bool
        public let replayDurationSeconds: Int
        public let replaySuspendedForMemory: Bool
        public let nonDefaultSettings: [String]
        public let isFullScreen: Bool
        public let vsyncEnabled: Bool
        public let soundLatency: SoundLatency
        public let displayDelayLines: [String]

        public init(
            appVersion: String,
            buildNumber: String,
            osVersion: String,
            macModel: String,
            gpuName: String,
            metalFXSupported: Bool,
            sourceDisplayName: String?,
            sourceConnectionKind: VideoConnectionKind?,
            sourceUniqueID: String?,
            formatSummary: String,
            fourCC: String,
            targetFPS: Double,
            actualFPS: Double,
            usbTier: String,
            hdrState: String,
            displayP3Detected: Bool,
            deliveryLatencyMs: Double,
            gpuRenderMs: Double,
            screenLatencyMs: Double = 0,
            peakScreenLatencyMs: Double = 0,
            notShownFrames: Int = 0,
            droppedFrames: Int,
            mailboxSuperseded: Int,
            vsyncSkips: Int,
            renderSkips: Int,
            renderPathLabel: String,
            metalFXActive: Bool,
            audioDiagnostics: AudioRingBuffer.Diagnostics,
            replayDrops: ReplayBufferManager.DropCounts,
            isRecording: Bool,
            recordingCodec: String,
            recordingBitrateMbps: Int,
            recordingIncludesEffects: Bool,
            recordingIncludesAudio: Bool,
            replayEnabled: Bool,
            replayDurationSeconds: Int,
            replaySuspendedForMemory: Bool,
            nonDefaultSettings: [String],
            isFullScreen: Bool = false,
            vsyncEnabled: Bool = false,
            soundLatency: SoundLatency = SoundLatency(),
            displayDelayLines: [String] = []
        ) {
            self.appVersion = appVersion
            self.buildNumber = buildNumber
            self.osVersion = osVersion
            self.macModel = macModel
            self.gpuName = gpuName
            self.metalFXSupported = metalFXSupported
            self.sourceDisplayName = sourceDisplayName
            self.sourceConnectionKind = sourceConnectionKind
            self.sourceUniqueID = sourceUniqueID
            self.formatSummary = formatSummary
            self.fourCC = fourCC
            self.targetFPS = targetFPS
            self.actualFPS = actualFPS
            self.usbTier = usbTier
            self.hdrState = hdrState
            self.displayP3Detected = displayP3Detected
            self.deliveryLatencyMs = deliveryLatencyMs
            self.gpuRenderMs = gpuRenderMs
            self.screenLatencyMs = screenLatencyMs
            self.peakScreenLatencyMs = peakScreenLatencyMs
            self.notShownFrames = notShownFrames
            self.droppedFrames = droppedFrames
            self.mailboxSuperseded = mailboxSuperseded
            self.vsyncSkips = vsyncSkips
            self.renderSkips = renderSkips
            self.renderPathLabel = renderPathLabel
            self.metalFXActive = metalFXActive
            self.audioDiagnostics = audioDiagnostics
            self.replayDrops = replayDrops
            self.isRecording = isRecording
            self.recordingCodec = recordingCodec
            self.recordingBitrateMbps = recordingBitrateMbps
            self.recordingIncludesEffects = recordingIncludesEffects
            self.recordingIncludesAudio = recordingIncludesAudio
            self.replayEnabled = replayEnabled
            self.replayDurationSeconds = replayDurationSeconds
            self.replaySuspendedForMemory = replaySuspendedForMemory
            self.nonDefaultSettings = nonDefaultSettings
            self.isFullScreen = isFullScreen
            self.vsyncEnabled = vsyncEnabled
            self.soundLatency = soundLatency
            self.displayDelayLines = displayDelayLines
        }

        public func formattedSourceName(includeDeviceNames: Bool) -> String {
            guard let kind = sourceConnectionKind, let uid = sourceUniqueID else {
                return "None"
            }
            if includeDeviceNames, let name = sourceDisplayName {
                return "\(name) (\(kind.label))"
            }
            return DiagnosticsScrubber.maskDeviceName(connectionKind: kind, uniqueID: uid)
        }
    }

    @MainActor
    public static func makeSnapshot(engine: CaptureEngine, settings: SettingsModel) -> Snapshot {
        let device = engine.videoDevices.first(where: { $0.id == engine.selectedVideoDeviceID })
        let format = device?.formats.first(where: { $0.id == engine.selectedFormatID })
        let stats = engine.stats
        let rendererDiag = engine.renderer?.rendererDiagnostics() ?? (vsyncSkips: 0, renderSkips: 0, pathLabel: "—", metalFXActive: false)
        let replayDrops = engine.replayBufferManager.dropCounts
        let appVersion = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "dev"
        let buildNumber = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "0"
        let hdrLabel: String = {
            if settings.display.colorSpaceMode.isHDR {
                return "\(settings.display.colorSpaceMode.label) (forced)"
            }
            if engine.isHDRSignalDetected {
                return engine.renderer?.activeHDRMode?.label ?? "HDR (auto)"
            }
            return "SDR"
        }()

        return Snapshot(
            appVersion: appVersion,
            buildNumber: buildNumber,
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            macModel: macModelIdentifier(),
            gpuName: engine.renderer?.device.name ?? (MTLCreateSystemDefaultDevice()?.name ?? "Unknown"),
            metalFXSupported: engine.renderer?.isMetalFXSupported ?? false,
            sourceDisplayName: device?.localizedName,
            sourceConnectionKind: device?.connectionKind,
            sourceUniqueID: device?.id,
            formatSummary: format.map { "\($0.resolutionLabel) @ \($0.fpsLabel) fps" } ?? "None",
            fourCC: format?.codecOrPixelLabel ?? "—",
            targetFPS: stats.targetFPS,
            actualFPS: stats.fps,
            usbTier: device?.usbLink?.label ?? "N/A",
            hdrState: hdrLabel,
            displayP3Detected: engine.isDisplayP3SignalDetected,
            deliveryLatencyMs: stats.deliveryLatencyMs,
            gpuRenderMs: stats.renderTimeMs,
            screenLatencyMs: stats.screenLatencyMs,
            peakScreenLatencyMs: stats.peakScreenLatencyMs,
            notShownFrames: stats.notShownFrames,
            droppedFrames: stats.droppedFrames,
            mailboxSuperseded: stats.mailboxSupersededFrames,
            vsyncSkips: rendererDiag.vsyncSkips,
            renderSkips: rendererDiag.renderSkips,
            renderPathLabel: rendererDiag.pathLabel,
            metalFXActive: rendererDiag.metalFXActive,
            audioDiagnostics: engine.audioEngine.ringBufferDiagnostics,
            replayDrops: replayDrops,
            isRecording: engine.isRecording,
            recordingCodec: engine.recordingConfig.codec.rawValue,
            recordingBitrateMbps: engine.recordingConfig.effectiveBitrateMbps,
            recordingIncludesEffects: engine.recordingConfig.includeEffectsInRecordings,
            recordingIncludesAudio: engine.recordingConfig.includeAudio,
            replayEnabled: engine.replayBufferEnabled,
            replayDurationSeconds: engine.replayBufferSeconds,
            replaySuspendedForMemory: engine.isReplaySuspendedForMemoryPressure,
            nonDefaultSettings: diffSettings(display: settings.display, recording: engine.recordingConfig),
            isFullScreen: NSApplication.shared.windows.contains { $0.isVisible && $0.styleMask.contains(.fullScreen) },
            vsyncEnabled: settings.display.vsyncEnabled,
            soundLatency: engine.audioEngine.soundLatency,
            displayDelayLines: engine.renderer?.displayDelayReport() ?? []
        )
    }

    public static func render(
        snapshot: Snapshot,
        recentLogs: [String] = [],
        includeDeviceNames: Bool = false
    ) -> String {
        var lines: [String] = []
        lines.append("# Prism Capture Diagnostics")
        lines.append("")
        lines.append("## App & System")
        lines.append("- Version: \(snapshot.appVersion) (\(snapshot.buildNumber))")
        lines.append("- macOS: \(snapshot.osVersion)")
        lines.append("- Model: \(snapshot.macModel)")
        lines.append("- GPU: \(snapshot.gpuName)")
        lines.append("- MetalFX Supported: \(snapshot.metalFXSupported ? "Yes" : "No")")
        lines.append("")
        lines.append("## Active Source & Signal")
        lines.append("- Source: \(snapshot.formattedSourceName(includeDeviceNames: includeDeviceNames))")
        lines.append("- Format: \(snapshot.formatSummary) (\(snapshot.fourCC))")
        lines.append(String(format: "- FPS: %.1f / %.1f target", snapshot.actualFPS, snapshot.targetFPS))
        lines.append("- USB Tier: \(snapshot.usbTier)")
        lines.append("- HDR / Color: \(snapshot.hdrState)\(snapshot.displayP3Detected ? " (Display P3)" : "")")
        lines.append("")
        lines.append("## Telemetry & Audio")
        lines.append(String(format: "- Delivery Latency: %.2f ms", snapshot.deliveryLatencyMs))
        lines.append(String(format: "- GPU Render Time: %.2f ms", snapshot.gpuRenderMs))
        lines.append(String(format: "- Screen Latency: %.2f ms (3s peak %.2f ms, not shown %d)", snapshot.screenLatencyMs, snapshot.peakScreenLatencyMs, snapshot.notShownFrames))
        lines.append("- Preview: \(snapshot.isFullScreen ? "Full screen" : "Window"), VSync \(snapshot.vsyncEnabled ? "on" : "off")")
        lines.append("- Render Path: \(snapshot.renderPathLabel) (MetalFX Active: \(snapshot.metalFXActive ? "Yes" : "No"))")
        lines.append("- Video Drops: \(snapshot.droppedFrames) | Mailbox Skips: \(snapshot.mailboxSuperseded) | VSync Trims: \(snapshot.vsyncSkips) | Render Skips: \(snapshot.renderSkips)")
        lines.append(snapshot.soundLatency.isKnown
            ? String(format: "- Sound Latency: %.1f ms in Prism + %.1f ms reported by the output device", snapshot.soundLatency.prismMs, snapshot.soundLatency.outputDeviceMs)
            : "- Sound Latency: not measured")
        lines.append("- Audio Ring: Underruns \(snapshot.audioDiagnostics.underruns) | Overflows \(snapshot.audioDiagnostics.overflows) | Drift Drops \(snapshot.audioDiagnostics.driftDrops) | Rewinds \(snapshot.audioDiagnostics.rewindCount) | Buffered \(snapshot.audioDiagnostics.bufferedFrames)f | Target \(snapshot.audioDiagnostics.targetClampFrames)/\(snapshot.audioDiagnostics.maxClampFrames)f (quantum \(snapshot.audioDiagnostics.observedDeviceQuantum)f, card \(snapshot.audioDiagnostics.captureChunkFrames)f)")
        let rd = snapshot.replayDrops
        lines.append("- Replay Drops: total=\(rd.total) (backlog=\(rd.backlogCap), sparePrep=\(rd.sparePreparing), sink=\(rd.sinkNotReady), backpressure=\(rd.encoderBackpressure), mismatch=\(rd.writerMismatch), nonMonotonic=\(rd.nonMonotonicPTS), gpu=\(rd.gpuFailed))")
        lines.append("")
        if !snapshot.displayDelayLines.isEmpty {
            lines.append("## Screen Delay with VSync")
            lines.append(contentsOf: snapshot.displayDelayLines)
            lines.append("")
        }
        lines.append("## Recording & Replay")
        lines.append("- Recording: \(snapshot.isRecording ? "Active" : "Idle") | Codec: \(snapshot.recordingCodec) | Bitrate: \(snapshot.recordingBitrateMbps) Mbps | Effects: \(snapshot.recordingIncludesEffects ? "On" : "Off") | Audio: \(snapshot.recordingIncludesAudio ? "On" : "Off")")
        lines.append("- Instant Replay: \(snapshot.replayEnabled ? "Enabled (\(snapshot.replayDurationSeconds)s)" : "Disabled")\(snapshot.replaySuspendedForMemory ? " [Paused: Memory Pressure]" : "")")
        lines.append("")
        lines.append("## Non-Default Settings")
        if snapshot.nonDefaultSettings.isEmpty {
            lines.append("- All display & recording settings at defaults")
        } else {
            for item in snapshot.nonDefaultSettings {
                lines.append("- \(item)")
            }
        }
        lines.append("")
        lines.append("## Recent Logs (Last 15 min)")
        if recentLogs.isEmpty {
            lines.append("- (No recent entries collected)")
        } else {
            for entry in recentLogs {
                lines.append(entry)
            }
        }
        return DiagnosticsScrubber.scrub(lines.joined(separator: "\n"))
    }

    public static func fetchRecentLogs(maxEntries: Int = 200) -> [String] {
        guard let store = try? OSLogStore(scope: .currentProcessIdentifier) else {
            return []
        }
        let startDate = Date().addingTimeInterval(-15 * 60)
        let position = store.position(date: startDate)
        let predicate = NSPredicate(format: "subsystem == %@", PrismLog.subsystem)
        guard let entries = try? store.getEntries(at: position, matching: predicate) else {
            return []
        }
        let formatter = ISO8601DateFormatter()
        var lines: [String] = []
        for case let entry as OSLogEntryLog in entries {
            let line = "[\(formatter.string(from: entry.date))] [\(entry.category)] \(entry.composedMessage)"
            lines.append(DiagnosticsScrubber.scrub(line))
        }
        if lines.count > maxEntries {
            return Array(lines.suffix(maxEntries))
        }
        return lines
    }

    @discardableResult
    public static func copyToPasteboard(_ text: String, pasteboard: NSPasteboard = .general) -> Bool {
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }

    private static func macModelIdentifier() -> String {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else {
            return "Unknown"
        }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 else {
            return "Unknown"
        }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func diffSettings(display: DisplaySettings, recording: RecordingConfig) -> [String] {
        let dd = DisplaySettings()
        let dr = RecordingConfig()
        var diffs: [String] = []
        if display.scalingMode != dd.scalingMode { diffs.append("scalingMode=\(display.scalingMode.rawValue)") }
        if display.scalingFilter != dd.scalingFilter { diffs.append("scalingFilter=\(display.scalingFilter.label)") }
        if display.aspectRatioOverride != dd.aspectRatioOverride { diffs.append("aspectRatio=\(display.aspectRatioOverride.rawValue)") }
        if abs(display.overscanX - dd.overscanX) > 0.0001 || abs(display.overscanY - dd.overscanY) > 0.0001 {
            diffs.append(String(format: "overscan=%.1f%%,%.1f%%", display.overscanX * 100, display.overscanY * 100))
        }
        if display.colorRangeOverride != dd.colorRangeOverride { diffs.append("colorRange=\(display.colorRangeOverride.label)") }
        if display.colorSpaceMode != dd.colorSpaceMode { diffs.append("colorSpace=\(display.colorSpaceMode.label)") }
        if display.deinterlaceMode != dd.deinterlaceMode { diffs.append("deinterlace=\(display.deinterlaceMode.label)") }
        if display.compositeFilter != dd.compositeFilter { diffs.append("compositeFilter=\(display.compositeFilter.label)") }
        if abs(display.sharpness - dd.sharpness) > 0.001 { diffs.append(String(format: "sharpness=%.0f%%", display.sharpness * 100)) }
        if display.vsyncEnabled != dd.vsyncEnabled { diffs.append("vsync=\(display.vsyncEnabled)") }
        let activeEffects = display.effects.activeKinds.map(\.label)
        if !activeEffects.isEmpty { diffs.append("effects=\(activeEffects.joined(separator: ","))") }
        if recording.codec != dr.codec { diffs.append("recording.codec=\(recording.codec.rawValue)") }
        if recording.bitrate != dr.bitrate || recording.customBitrateMbps != dr.customBitrateMbps {
            diffs.append("recording.bitrate=\(recording.effectiveBitrateMbps)Mbps")
        }
        if recording.screenshotFormat != dr.screenshotFormat { diffs.append("screenshotFormat=\(recording.screenshotFormat.label)") }
        if recording.includeEffectsInScreenshots != dr.includeEffectsInScreenshots {
            diffs.append("effectsInScreenshots=\(recording.includeEffectsInScreenshots)")
        }
        if recording.includeEffectsInRecordings != dr.includeEffectsInRecordings {
            diffs.append("effectsInRecordings=\(recording.includeEffectsInRecordings)")
        }
        if recording.includeAudio != dr.includeAudio { diffs.append("includeAudio=\(recording.includeAudio)") }
        if recording.autoSplitRecordingOnHDRSwitch != dr.autoSplitRecordingOnHDRSwitch {
            diffs.append("autoSplitHDR=\(recording.autoSplitRecordingOnHDRSwitch)")
        }
        return diffs
    }
}

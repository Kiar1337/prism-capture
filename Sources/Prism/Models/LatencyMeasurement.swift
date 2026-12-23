import CoreVideo
import Foundation
import os

/// The display a latency overlay window was opened on.
public struct OverlayDisplay: Sendable, Equatable {
    public let id: UInt32
    public let frame: CGRect

    public init(id: UInt32, frame: CGRect) {
        self.id = id
        self.frame = frame
    }

    /// True while this display is still connected with the same position and size.
    public func isUnchanged(in displays: [OverlayDisplay]) -> Bool {
        displays.contains(self)
    }
}

/// Rules for the cable latency test, where a Mac video output feeds the capture card.
public enum LatencyCableTest {
    /// Flashes after which the test gives up if the capture card hasn't shown any of them.
    static let flashesBeforeGivingUp = 3

    static let notSeenMessage = "Your capture card isn't seeing this display. Check that the cable goes into the card's HDMI input, that this card is the source in Prism, and that you chose the right display."

    /// Displays that could be a capture card: never a built-in screen, and never the only display.
    public static func eligibleDisplayIndices(isBuiltIn: [Bool]) -> [Int] {
        guard isBuiltIn.count > 1 else { return [] }
        return isBuiltIn.indices.filter { !isBuiltIn[$0] }
    }

    public static func shouldGiveUp(flashes: Int, detected: Int) -> Bool {
        detected == 0 && flashes >= flashesBeforeGivingUp
    }
}

/// Summary statistics (median, linear-interpolated P95, min, max) for a series of latency samples in ms.
public struct LatencyDistribution: Sendable, Equatable {
    public let sampleCount: Int
    public let medianMs: Double
    public let p95Ms: Double
    public let minMs: Double
    public let maxMs: Double

    public init(sampleCount: Int, medianMs: Double, p95Ms: Double, minMs: Double, maxMs: Double) {
        self.sampleCount = sampleCount
        self.medianMs = medianMs
        self.p95Ms = p95Ms
        self.minMs = minMs
        self.maxMs = maxMs
    }

    public static func compute(from samples: [Double]) -> LatencyDistribution? {
        let valid = samples.filter { $0.isFinite && $0 >= 0 }.sorted()
        guard !valid.isEmpty else { return nil }
        return LatencyDistribution(
            sampleCount: valid.count,
            medianMs: percentile(sorted: valid, p: 0.50),
            p95Ms: percentile(sorted: valid, p: 0.95),
            minMs: valid[0],
            maxMs: valid[valid.count - 1]
        )
    }

    private static func percentile(sorted: [Double], p: Double) -> Double {
        guard sorted.count > 1 else { return sorted[0] }
        let clampedP = min(max(p, 0), 1)
        let index = clampedP * Double(sorted.count - 1)
        let lower = Int(index.rounded(.down))
        let upper = Int(index.rounded(.up))
        if lower == upper {
            return sorted[lower]
        }
        let weight = index - Double(lower)
        return sorted[lower] * (1.0 - weight) + sorted[upper] * weight
    }
}

/// Detects rising dark-to-bright transitions produced by the HDMI loopback flash window.
public struct LoopbackEdgeDetector: Sendable {
    public struct EdgeMatch: Sendable, Equatable {
        public let latencyMs: Double
        public let arrivalTime: Double
    }

    private struct Sample: Sendable {
        let luma: Double
        let arrivalTime: Double
    }

    private static let maxRecentSamples = 16

    public let riseThreshold: Double
    public let fallThreshold: Double
    public let minDeltaFromBaseline: Double
    public let maxWindowSeconds: Double

    private var armedToggleTime: Double?
    private var armedBaselineLuma: Double = 0
    private var darkBaselineLuma: Double = 0
    private var hasDarkBaseline = false
    private var recentSamples: [Sample] = []

    public private(set) var missedToggles: Int = 0
    public private(set) var totalToggles: Int = 0

    public var isArmed: Bool { armedToggleTime != nil }

    public init(
        riseThreshold: Double = 0.45,
        fallThreshold: Double = 0.25,
        minDeltaFromBaseline: Double = 0.25,
        maxWindowSeconds: Double = 0.45
    ) {
        self.riseThreshold = riseThreshold
        self.fallThreshold = fallThreshold
        self.minDeltaFromBaseline = minDeltaFromBaseline
        self.maxWindowSeconds = maxWindowSeconds
        self.recentSamples.reserveCapacity(Self.maxRecentSamples)
    }

    @discardableResult
    public mutating func armToggle(at toggleTime: Double) -> Double? {
        armToggleWithMatch(at: toggleTime)?.latencyMs
    }

    /// Arms a toggle and retroactively scans recently buffered samples in case a bright
    /// loopback frame arrived before the flash window's `presentedTime` callback fired.
    public mutating func armToggleWithMatch(at toggleTime: Double) -> EdgeMatch? {
        guard toggleTime.isFinite, toggleTime > 0 else { return nil }
        if armedToggleTime != nil {
            missedToggles += 1
        }
        totalToggles += 1
        armedToggleTime = toggleTime
        armedBaselineLuma = hasDarkBaseline ? darkBaselineLuma : 0.0

        for sample in recentSamples where sample.arrivalTime >= toggleTime {
            if (sample.arrivalTime - toggleTime) > maxWindowSeconds {
                missedToggles += 1
                armedToggleTime = nil
                recentSamples.removeAll { $0.arrivalTime <= sample.arrivalTime }
                return nil
            }
            if sample.luma >= riseThreshold && (sample.luma - armedBaselineLuma) >= minDeltaFromBaseline {
                armedToggleTime = nil
                recentSamples.removeAll { $0.arrivalTime <= sample.arrivalTime }
                return EdgeMatch(
                    latencyMs: (sample.arrivalTime - toggleTime) * 1000.0,
                    arrivalTime: sample.arrivalTime
                )
            }
        }
        return nil
    }

    /// Processes one captured frame luma sample (`0...1`).
    /// Returns the measured capture latency in ms on the first frame crossing the rising edge after an armed toggle.
    public mutating func processSample(luma: Double, arrivalTime: Double) -> Double? {
        guard luma.isFinite, arrivalTime.isFinite else { return nil }
        let clampedLuma = min(max(luma, 0.0), 1.0)

        guard let toggleTime = armedToggleTime else {
            if recentSamples.count >= Self.maxRecentSamples {
                recentSamples.removeFirst()
            }
            recentSamples.append(Sample(luma: clampedLuma, arrivalTime: arrivalTime))
            if clampedLuma <= fallThreshold {
                darkBaselineLuma = hasDarkBaseline
                    ? (darkBaselineLuma * 0.75 + clampedLuma * 0.25)
                    : clampedLuma
                hasDarkBaseline = true
            }
            return nil
        }

        if arrivalTime < toggleTime {
            return nil
        }
        if (arrivalTime - toggleTime) > maxWindowSeconds {
            missedToggles += 1
            armedToggleTime = nil
            return nil
        }
        if clampedLuma >= riseThreshold && (clampedLuma - armedBaselineLuma) >= minDeltaFromBaseline {
            armedToggleTime = nil
            recentSamples.removeAll { $0.arrivalTime <= arrivalTime }
            return (arrivalTime - toggleTime) * 1000.0
        }
        return nil
    }

    public mutating func finalizePendingToggle() {
        if armedToggleTime != nil {
            missedToggles += 1
            armedToggleTime = nil
        }
    }
}

/// Completed loopback latency measurement result with optional Markdown formatting.
public struct LatencyMeasurementResult: Sendable, Equatable {
    public let totalToggles: Int
    public let missedToggles: Int
    public let capture: LatencyDistribution?
    public let prism: LatencyDistribution?
    public let total: LatencyDistribution?
    public let vsyncEnabled: Bool
    public let displayRefreshHz: Double?

    public init(
        totalToggles: Int,
        missedToggles: Int,
        capture: LatencyDistribution?,
        prism: LatencyDistribution?,
        total: LatencyDistribution?,
        vsyncEnabled: Bool,
        displayRefreshHz: Double?
    ) {
        self.totalToggles = totalToggles
        self.missedToggles = missedToggles
        self.capture = capture
        self.prism = prism
        self.total = total
        self.vsyncEnabled = vsyncEnabled
        self.displayRefreshHz = displayRefreshHz
    }

    public func formattedMarkdown(
        snapshot: DiagnosticsReportBuilder.Snapshot,
        includeDeviceNames: Bool = false
    ) -> String {
        var lines: [String] = []
        lines.append("# Prism Capture Latency Measurement")
        lines.append("")
        lines.append("## Environment")
        lines.append("- App: \(snapshot.appVersion) (\(snapshot.buildNumber))")
        lines.append("- macOS: \(snapshot.osVersion)")
        lines.append("- Model: \(snapshot.macModel)")
        lines.append("- GPU: \(snapshot.gpuName)")
        let sourceName: String = {
            guard let kind = snapshot.sourceConnectionKind, let uid = snapshot.sourceUniqueID else {
                return "None"
            }
            if includeDeviceNames, let name = snapshot.sourceDisplayName {
                return "\(name) (\(kind.label))"
            }
            return DiagnosticsScrubber.maskDeviceName(connectionKind: kind, uniqueID: uid)
        }()
        lines.append("- Source: \(sourceName)")
        lines.append("- Format: \(snapshot.formatSummary) (\(snapshot.fourCC))")
        lines.append("- USB Tier: \(snapshot.usbTier)")
        lines.append("- VSync: \(vsyncEnabled ? "On" : "Off")")
        if let hz = displayRefreshHz, hz.isFinite, hz > 0 {
            lines.append(String(format: "- Test Display Refresh: %.0f Hz", hz))
        }
        lines.append("")
        lines.append("## Results (\(totalToggles) toggles, \(missedToggles) missed)")
        lines.append("| Stage | Samples | Median | P95 | Min | Max |")
        lines.append("| :--- | ---: | ---: | ---: | ---: | ---: |")
        lines.append(Self.row(label: "Capture (Card + Output)", dist: capture))
        lines.append(Self.row(label: "Prism (Arrival → Screen)", dist: prism))
        lines.append(Self.row(label: "End-to-End Total", dist: total))
        return DiagnosticsScrubber.scrub(lines.joined(separator: "\n"))
    }

    private static func row(label: String, dist: LatencyDistribution?) -> String {
        guard let d = dist else {
            return "| \(label) | 0 | — | — | — | — |"
        }
        return String(
            format: "| %@ | %d | %.1f ms | %.1f ms | %.1f ms | %.1f ms |",
            label, d.sampleCount, d.medianMs, d.p95Ms, d.minMs, d.maxMs
        )
    }
}

/// Active loopback latency probe attached to `VideoSampleDelegate` only while a test runs.
public final class LatencyLoopbackProbe: Sendable {
    private struct PendingTotalMatch: Sendable {
        let arrivalTime: Double
        let toggleTime: Double
    }

    private struct RecentPreview: Sendable {
        let arrivalTime: Double
        let presentedTime: Double
    }

    private struct State: Sendable {
        var detector = LoopbackEdgeDetector()
        var lastArmedToggleTime: Double?
        var captureSamplesMs: [Double] = []
        var prismSamplesMs: [Double] = []
        var totalSamplesMs: [Double] = []
        var pendingTotalMatch: PendingTotalMatch?
        var recentPreviews: [RecentPreview] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    /// Samples the mean normalized luma (`0...1`) of a centered region (up to 32×32) with zero allocations.
    public static func sampleCenterMeanLuma(pixelBuffer: CVPixelBuffer) -> Double? {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width >= 2, height >= 2 else { return nil }
        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let regionW = min(32, width)
        let regionH = min(32, height)
        let startX = (width - regionW) / 2
        let startY = (height - regionH) / 2
        let endX = startX + regionW
        let endY = startY + regionH

        var sum: Double = 0
        var count: Int = 0

        switch format {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            guard let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else { return nil }
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            let isFull = (format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
            for y in startY..<endY {
                let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
                for x in startX..<endX {
                    let raw = Double(row[x])
                    let luma = isFull ? (raw / 255.0) : ((raw - 16.0) / 219.0)
                    sum += min(max(luma, 0.0), 1.0)
                    count += 1
                }
            }

        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarFullRange:
            guard let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else { return nil }
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            let isFull = (format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
                || format == kCVPixelFormatType_422YpCbCr10BiPlanarFullRange)
            for y in startY..<endY {
                let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt16.self)
                for x in startX..<endX {
                    let raw = Double(row[x] >> 6)
                    let luma = isFull ? (raw / 1023.0) : ((raw - 64.0) / 876.0)
                    sum += min(max(luma, 0.0), 1.0)
                    count += 1
                }
            }

        case kCVPixelFormatType_422YpCbCr8: // 2vuy (UYVY)
            guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
            let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)
            for y in startY..<endY {
                let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
                for x in startX..<endX {
                    let raw = Double(row[x * 2 + 1])
                    let luma = (raw - 16.0) / 219.0
                    sum += min(max(luma, 0.0), 1.0)
                    count += 1
                }
            }

        case kCVPixelFormatType_422YpCbCr8_yuvs: // yuvs (YUY2)
            guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
            let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)
            for y in startY..<endY {
                let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
                for x in startX..<endX {
                    let raw = Double(row[x * 2])
                    let luma = (raw - 16.0) / 219.0
                    sum += min(max(luma, 0.0), 1.0)
                    count += 1
                }
            }

        case kCVPixelFormatType_32BGRA:
            guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
            let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)
            for y in startY..<endY {
                let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
                for x in startX..<endX {
                    let b = Double(row[x * 4 + 0]) / 255.0
                    let g = Double(row[x * 4 + 1]) / 255.0
                    let r = Double(row[x * 4 + 2]) / 255.0
                    let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
                    sum += min(max(luma, 0.0), 1.0)
                    count += 1
                }
            }

        case kCVPixelFormatType_64RGBAHalf:
            guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
            let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)
            for y in startY..<endY {
                let row = base.advanced(by: y * stride).assumingMemoryBound(to: Float16.self)
                for x in startX..<endX {
                    let r = Double(row[x * 4 + 0])
                    let g = Double(row[x * 4 + 1])
                    let b = Double(row[x * 4 + 2])
                    let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
                    if luma.isFinite {
                        sum += min(max(luma, 0.0), 1.0)
                        count += 1
                    }
                }
            }

        case kCVPixelFormatType_ARGB2101010LEPacked:
            guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
            let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)
            for y in startY..<endY {
                let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt32.self)
                for x in startX..<endX {
                    let packed = row[x]
                    let r = Double((packed >> 20) & 0x3FF) / 1023.0
                    let g = Double((packed >> 10) & 0x3FF) / 1023.0
                    let b = Double(packed & 0x3FF) / 1023.0
                    let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
                    sum += min(max(luma, 0.0), 1.0)
                    count += 1
                }
            }

        default:
            return nil
        }

        guard count > 0 else { return nil }
        return sum / Double(count)
    }

    public func armToggle(presentedTime: Double) {
        guard presentedTime.isFinite, presentedTime > 0 else { return }
        state.withLock { st in
            st.lastArmedToggleTime = presentedTime
            st.pendingTotalMatch = nil
            if let match = st.detector.armToggleWithMatch(at: presentedTime) {
                st.captureSamplesMs.append(match.latencyMs)
                if let preview = st.recentPreviews.first(where: {
                    $0.arrivalTime >= match.arrivalTime && $0.presentedTime >= presentedTime
                }) {
                    let totalMs = (preview.presentedTime - presentedTime) * 1000.0
                    if totalMs.isFinite && totalMs >= 0 && totalMs < 2000.0 {
                        st.totalSamplesMs.append(totalMs)
                    }
                } else {
                    st.pendingTotalMatch = PendingTotalMatch(
                        arrivalTime: match.arrivalTime,
                        toggleTime: presentedTime
                    )
                }
            }
        }
    }

    public func processVideoFrame(pixelBuffer: CVPixelBuffer, arrivalMediaTime: Double) {
        guard let luma = Self.sampleCenterMeanLuma(pixelBuffer: pixelBuffer) else { return }
        processLumaSample(luma: luma, arrivalMediaTime: arrivalMediaTime)
    }

    public func processLumaSample(luma: Double, arrivalMediaTime: Double) {
        state.withLock { st in
            if let captureMs = st.detector.processSample(luma: luma, arrivalTime: arrivalMediaTime) {
                st.captureSamplesMs.append(captureMs)
                if let toggleTime = st.lastArmedToggleTime {
                    st.pendingTotalMatch = PendingTotalMatch(arrivalTime: arrivalMediaTime, toggleTime: toggleTime)
                }
            }
        }
    }

    public func recordPreviewPresentation(presentedTime: Double, arrivalTime: Double, screenLatencyMs: Double) {
        guard presentedTime.isFinite, presentedTime > 0, screenLatencyMs.isFinite, screenLatencyMs >= 0 else { return }
        state.withLock { st in
            st.prismSamplesMs.append(screenLatencyMs)
            if st.recentPreviews.count >= 8 {
                st.recentPreviews.removeFirst()
            }
            st.recentPreviews.append(RecentPreview(arrivalTime: arrivalTime, presentedTime: presentedTime))
            if let pending = st.pendingTotalMatch,
               arrivalTime >= pending.arrivalTime,
               presentedTime >= pending.toggleTime {
                let totalMs = (presentedTime - pending.toggleTime) * 1000.0
                if totalMs.isFinite && totalMs >= 0 && totalMs < 2000.0 {
                    st.totalSamplesMs.append(totalMs)
                }
                st.pendingTotalMatch = nil
            }
        }
    }

    public func progressSnapshot() -> (toggles: Int, detected: Int, missed: Int) {
        state.withLock { st in
            (st.detector.totalToggles, st.captureSamplesMs.count, st.detector.missedToggles)
        }
    }

    public func finish(vsyncEnabled: Bool, displayRefreshHz: Double?) -> LatencyMeasurementResult {
        state.withLock { st in
            st.detector.finalizePendingToggle()
            return LatencyMeasurementResult(
                totalToggles: st.detector.totalToggles,
                missedToggles: st.detector.missedToggles,
                capture: LatencyDistribution.compute(from: st.captureSamplesMs),
                prism: LatencyDistribution.compute(from: st.prismSamplesMs),
                total: LatencyDistribution.compute(from: st.totalSamplesMs),
                vsyncEnabled: vsyncEnabled,
                displayRefreshHz: displayRefreshHz
            )
        }
    }
}

import Foundation
import os

/// Centralized unified logging (`os.Logger`) for low-frequency lifecycle and error events.
///
/// Never log from real-time audio callbacks (`AudioRingBuffer`, `AVAudioSourceNode`),
/// `VideoSampleDelegate.captureOutput`, `MetalRenderer.render`, or any per-frame/per-buffer path.
/// Always mark file paths and device names `privacy: .private`, and never log bookmark data.
enum PrismLog {
    private static let subsystem = Bundle.main.bundleIdentifier ?? "com.prism.capture"

    static let capture = Logger(subsystem: subsystem, category: "capture")
    static let audio = Logger(subsystem: subsystem, category: "audio")
    static let recording = Logger(subsystem: subsystem, category: "recording")
    static let replay = Logger(subsystem: subsystem, category: "replay")
    static let render = Logger(subsystem: subsystem, category: "render")
    static let persistence = Logger(subsystem: subsystem, category: "persistence")
    static let lifecycle = Logger(subsystem: subsystem, category: "lifecycle")
}

#if PRISM_DEMO
import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import QuartzCore
import VideoToolbox

public enum DemoPopoverKind: String, Sendable {
    case audio
    case display
    case effects
    case recording
}

public enum DemoScene: String, CaseIterable, Sendable {
    case homeSources = "home-sources"
    case homePresets = "home-presets"
    case liveOverview = "live-overview"
    case displayPopover = "display-popover"
    case effectsCRT = "effects-crt"
    case audioPopover = "audio-popover"
    case recordingPopover = "recording-popover"
    case hudDebug = "hud-debug"

    public var opensLiveCapture: Bool {
        switch self {
        case .homeSources, .homePresets:
            return false
        case .liveOverview, .displayPopover, .effectsCRT, .audioPopover, .recordingPopover, .hudDebug:
            return true
        }
    }

    public var initialHomeTabIsPresets: Bool {
        self == .homePresets
    }

    public var popoverToOpen: DemoPopoverKind? {
        switch self {
        case .displayPopover: return .display
        case .effectsCRT: return .effects
        case .audioPopover: return .audio
        case .recordingPopover: return .recording
        default: return nil
        }
    }

    public var showHUD: Bool {
        switch self {
        case .liveOverview, .hudDebug, .effectsCRT:
            return true
        default:
            return false
        }
    }

    public var showDebugHUD: Bool {
        self == .hudDebug
    }

    public var enableCRTEffects: Bool {
        self == .effectsCRT
    }

    public var enableReplayBuffer: Bool {
        self == .recordingPopover || self == .hudDebug
    }

    public var hdrDetected: Bool {
        self == .liveOverview || self == .hudDebug || self == .displayPopover
    }
}

public enum DemoVideoFade {
    public static let defaultFadeDuration: Double = 0.2

    public static func opacity(
        at currentTime: Double,
        duration: Double,
        fadeDuration: Double = defaultFadeDuration
    ) -> Double {
        guard duration.isFinite, duration > 0, currentTime.isFinite else {
            return 1.0
        }
        let fade = min(max(fadeDuration, 0.0), duration / 2.0)
        guard fade > 0 else {
            return 1.0
        }
        let t = min(max(currentTime, 0.0), duration)
        if t < fade {
            return t / fade
        }
        if t > duration - fade {
            return (duration - t) / fade
        }
        return 1.0
    }
}

public struct DemoModeConfig: Sendable {
    public let scene: DemoScene
    public let readyFilePath: String?
    public let videoPath: String?

    public static var active: DemoModeConfig? {
        let args = CommandLine.arguments
        let env = ProcessInfo.processInfo.environment

        var sceneRaw: String? = env["PRISM_DEMO_SCENE"]
        var readyPath: String? = env["PRISM_DEMO_READY_FILE"]
        var videoPath: String? = env["PRISM_DEMO_VIDEO"]

        var i = 1
        while i < args.count {
            let arg = args[i]
            if arg == "--demo", i + 1 < args.count {
                sceneRaw = args[i + 1]
                i += 2
                continue
            }
            if arg == "--demo-ready-file", i + 1 < args.count {
                readyPath = args[i + 1]
                i += 2
                continue
            }
            if arg == "--demo-video", i + 1 < args.count {
                videoPath = args[i + 1]
                i += 2
                continue
            }
            i += 1
        }

        guard let raw = sceneRaw, let scene = DemoScene(rawValue: raw) else {
            return nil
        }
        return DemoModeConfig(scene: scene, readyFilePath: readyPath, videoPath: videoPath)
    }

    public func resolvedDemoVideoURL() -> URL? {
        let fm = FileManager.default
        if let explicit = videoPath, !explicit.isEmpty, fm.fileExists(atPath: explicit) {
            return URL(fileURLWithPath: explicit)
        }
        if let bundled = Bundle.main.url(forResource: "demo-gen-example", withExtension: "mp4"),
           fm.fileExists(atPath: bundled.path) {
            return bundled
        }
        let cwdURL = URL(fileURLWithPath: fm.currentDirectoryPath)
            .appendingPathComponent("demo-assets/demo-gen-example.mp4")
        if fm.fileExists(atPath: cwdURL.path) {
            return cwdURL
        }
        return nil
    }

    public static func mockProfiles() -> [SavedCaptureProfile] {
        var hdrDisplay = DisplaySettings()
        hdrDisplay.colorSpaceMode = .hdr10PQ
        hdrDisplay.scalingFilter = .bicubic

        var crtDisplay = DisplaySettings()
        crtDisplay.aspectRatioOverride = .ratio4x3
        crtDisplay.scalingMode = .integer
        crtDisplay.effects.crtScanlinesEnabled = true
        crtDisplay.effects.crtPhosphorEnabled = true
        crtDisplay.effects.scanlineIntensity = 0.72
        crtDisplay.effects.phosphorIntensity = 0.75

        var lcdDisplay = DisplaySettings()
        lcdDisplay.scalingMode = .integer
        lcdDisplay.scalingFilter = .pixel
        lcdDisplay.effects.lcdGridEnabled = true
        lcdDisplay.effects.lcdGhostingEnabled = true

        return [
            SavedCaptureProfile(
                name: "Console 1080p60 HDR",
                deviceID: "demo-usb3-hd60x",
                deviceName: "Elgato HD60 X",
                formatID: "demo-1080p60-420v",
                formatSummary: "1080p · 60 fps · NV12",
                audioDeviceID: "demo-audio-hd60x",
                volume: 1.0,
                display: hdrDisplay
            ),
            SavedCaptureProfile(
                name: "Retro 480i CRT",
                deviceID: "demo-usb3-hd60x",
                deviceName: "Elgato HD60 X",
                formatID: "demo-720p60-2vuy",
                formatSummary: "720p · 60 fps · UYVY",
                audioDeviceID: "demo-audio-hd60x",
                volume: 1.15,
                audioDelayMs: 12,
                display: crtDisplay
            ),
            SavedCaptureProfile(
                name: "Handheld 720p LCD",
                deviceID: "demo-usb2-dongle",
                deviceName: "USB-C Capture Dongle",
                formatID: "demo-720p60-420f",
                formatSummary: "720p · 60 fps · NV12",
                audioDeviceID: "demo-audio-dongle",
                volume: 0.9,
                display: lcdDisplay
            ),
        ]
    }
}

public enum DemoFrameGenerator {
    /// Generates a Metal-compatible 32-bit BGRA test frame suitable for live rendering and shader screenshots.
    public static func makeTestPixelBuffer(width: Int = 1920, height: Int = 1080) -> CVPixelBuffer? {
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let buffer = pixelBuffer else {
            return nil
        }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(buffer) else {
            return nil
        }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

        guard let ctx = CGContext(
            data: baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        let w = CGFloat(width)
        let h = CGFloat(height)
        let horizonY = h * 0.44

        // 1. Deep twilight sky gradient
        let skyColors = [
            CGColor(srgbRed: 0.05, green: 0.06, blue: 0.14, alpha: 1.0),
            CGColor(srgbRed: 0.14, green: 0.08, blue: 0.28, alpha: 1.0),
            CGColor(srgbRed: 0.44, green: 0.13, blue: 0.36, alpha: 1.0),
            CGColor(srgbRed: 0.92, green: 0.38, blue: 0.28, alpha: 1.0),
        ] as CFArray
        if let skyGrad = CGGradient(colorsSpace: colorSpace, colors: skyColors, locations: [0.0, 0.38, 0.74, 1.0]) {
            ctx.drawLinearGradient(
                skyGrad,
                start: CGPoint(x: 0, y: h),
                end: CGPoint(x: 0, y: horizonY),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }

        // 2. Ground base gradient
        let groundColors = [
            CGColor(srgbRed: 0.10, green: 0.05, blue: 0.18, alpha: 1.0),
            CGColor(srgbRed: 0.03, green: 0.04, blue: 0.09, alpha: 1.0),
        ] as CFArray
        if let groundGrad = CGGradient(colorsSpace: colorSpace, colors: groundColors, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(
                groundGrad,
                start: CGPoint(x: 0, y: horizonY),
                end: CGPoint(x: 0, y: 0),
                options: []
            )
        }

        // 3. Subtle stars
        ctx.setFillColor(CGColor(srgbRed: 1.0, green: 0.98, blue: 1.0, alpha: 0.7))
        for idx in 0..<58 {
            let sx = CGFloat((idx * 397 + 123) % width)
            let sy = horizonY + 80 + CGFloat((idx * 251 + 77) % Int(h - horizonY - 120))
            let sr: CGFloat = (idx % 5 == 0) ? 2.6 : 1.5
            ctx.fillEllipse(in: CGRect(x: sx, y: sy, width: sr, height: sr))
        }

        // 4. Glowing retro-modern sun with horizontal slice bands
        let sunCenter = CGPoint(x: w * 0.5, y: horizonY + h * 0.09)
        let sunRadius = h * 0.19
        ctx.saveGState()
        let glowColors = [
            CGColor(srgbRed: 1.0, green: 0.62, blue: 0.22, alpha: 0.48),
            CGColor(srgbRed: 0.96, green: 0.26, blue: 0.46, alpha: 0.0),
        ] as CFArray
        if let glow = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0.0, 1.0]) {
            ctx.drawRadialGradient(
                glow,
                startCenter: sunCenter,
                startRadius: sunRadius * 0.4,
                endCenter: sunCenter,
                endRadius: sunRadius * 2.1,
                options: []
            )
        }
        ctx.addEllipse(in: CGRect(x: sunCenter.x - sunRadius, y: sunCenter.y - sunRadius, width: sunRadius * 2, height: sunRadius * 2))
        ctx.clip()
        let sunColors = [
            CGColor(srgbRed: 1.0, green: 0.94, blue: 0.42, alpha: 1.0),
            CGColor(srgbRed: 1.0, green: 0.50, blue: 0.20, alpha: 1.0),
            CGColor(srgbRed: 0.95, green: 0.18, blue: 0.48, alpha: 1.0),
        ] as CFArray
        if let sunGrad = CGGradient(colorsSpace: colorSpace, colors: sunColors, locations: [0.0, 0.52, 1.0]) {
            ctx.drawLinearGradient(
                sunGrad,
                start: CGPoint(x: sunCenter.x, y: sunCenter.y + sunRadius),
                end: CGPoint(x: sunCenter.x, y: sunCenter.y - sunRadius),
                options: []
            )
        }
        ctx.setBlendMode(.destinationOut)
        ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
        for band in 0..<5 {
            let y = sunCenter.y - sunRadius * 0.85 + CGFloat(band) * 28.0
            let bh = CGFloat(14 - band * 2)
            ctx.fill(CGRect(x: sunCenter.x - sunRadius, y: y, width: sunRadius * 2, height: max(4, bh)))
        }
        ctx.restoreGState()

        // 5. Mountain silhouette ridge
        ctx.beginPath()
        ctx.move(to: CGPoint(x: 0, y: horizonY))
        let ridge: [(CGFloat, CGFloat)] = [
            (0.08, 0.11), (0.16, 0.05), (0.24, 0.14), (0.33, 0.06),
            (0.41, 0.09), (0.48, 0.02), (0.54, 0.02), (0.61, 0.10),
            (0.69, 0.06), (0.78, 0.15), (0.87, 0.07), (0.94, 0.12), (1.0, 0.04)
        ]
        for (rx, ry) in ridge {
            ctx.addLine(to: CGPoint(x: rx * w, y: horizonY + ry * h))
        }
        ctx.addLine(to: CGPoint(x: w, y: horizonY))
        ctx.closePath()
        ctx.setFillColor(CGColor(srgbRed: 0.07, green: 0.05, blue: 0.14, alpha: 1.0))
        ctx.fillPath()

        ctx.setStrokeColor(CGColor(srgbRed: 0.22, green: 0.74, blue: 0.97, alpha: 0.65))
        ctx.setLineWidth(2.5)
        ctx.beginPath()
        ctx.move(to: CGPoint(x: 0, y: horizonY))
        for (rx, ry) in ridge {
            ctx.addLine(to: CGPoint(x: rx * w, y: horizonY + ry * h))
        }
        ctx.strokePath()

        // 6. Perspective neon floor grid
        ctx.saveGState()
        ctx.clip(to: CGRect(x: 0, y: 0, width: w, height: horizonY))
        ctx.setStrokeColor(CGColor(srgbRed: 0.22, green: 0.78, blue: 0.99, alpha: 0.42))
        ctx.setLineWidth(2.0)
        // Horizon line
        ctx.move(to: CGPoint(x: 0, y: horizonY - 1))
        ctx.addLine(to: CGPoint(x: w, y: horizonY - 1))
        ctx.strokePath()
        // Horizontal receding lines
        for row in 1...14 {
            let t = CGFloat(row) / 14.0
            let y = horizonY * (1.0 - t * t)
            ctx.setStrokeColor(CGColor(srgbRed: 0.72, green: 0.42, blue: 0.98, alpha: 0.22 + 0.34 * t))
            ctx.move(to: CGPoint(x: 0, y: y))
            ctx.addLine(to: CGPoint(x: w, y: y))
            ctx.strokePath()
        }
        // Converging vertical lines
        let vanishX = w * 0.5
        for col in -12...12 {
            let bottomX = vanishX + CGFloat(col) * (w / 10.0)
            ctx.setStrokeColor(CGColor(srgbRed: 0.22, green: 0.78, blue: 0.99, alpha: col == 0 ? 0.68 : 0.38))
            ctx.move(to: CGPoint(x: vanishX, y: horizonY))
            ctx.addLine(to: CGPoint(x: bottomX, y: 0))
            ctx.strokePath()
        }
        ctx.restoreGState()

        // 7. Calibration color bar & grayscale ramp card (bottom-left, subtle)
        let cardX: CGFloat = 68
        let cardY: CGFloat = 152
        let cardW: CGFloat = 336
        let cardH: CGFloat = 76
        let barColors: [CGColor] = [
            CGColor(srgbRed: 0.92, green: 0.94, blue: 0.98, alpha: 0.95),
            CGColor(srgbRed: 0.98, green: 0.80, blue: 0.16, alpha: 0.95),
            CGColor(srgbRed: 0.22, green: 0.76, blue: 0.97, alpha: 0.95),
            CGColor(srgbRed: 0.29, green: 0.87, blue: 0.50, alpha: 0.95),
            CGColor(srgbRed: 0.78, green: 0.44, blue: 0.99, alpha: 0.95),
            CGColor(srgbRed: 0.97, green: 0.33, blue: 0.38, alpha: 0.95),
            CGColor(srgbRed: 0.24, green: 0.48, blue: 0.98, alpha: 0.95),
        ]
        ctx.setFillColor(CGColor(srgbRed: 0.04, green: 0.06, blue: 0.10, alpha: 0.72))
        ctx.addPath(CGPath(roundedRect: CGRect(x: cardX - 8, y: cardY - 8, width: cardW + 16, height: cardH + 16), cornerWidth: 10, cornerHeight: 10, transform: nil))
        ctx.fillPath()
        let barW = cardW / CGFloat(barColors.count)
        for (idx, col) in barColors.enumerated() {
            ctx.setFillColor(col)
            ctx.fill(CGRect(x: cardX + CGFloat(idx) * barW, y: cardY + 20, width: barW, height: cardH - 20))
        }
        // Grayscale ramp
        for step in 0..<8 {
            let v = CGFloat(step) / 7.0
            ctx.setFillColor(CGColor(srgbRed: v, green: v, blue: v, alpha: 1.0))
            ctx.fill(CGRect(x: cardX + CGFloat(step) * (cardW / 8.0), y: cardY, width: cardW / 8.0, height: 18))
        }

        // 8. Corner signal label badge (top-right)
        let badgeRect = CGRect(x: w - 344, y: h - 102, width: 280, height: 48)
        ctx.setFillColor(CGColor(srgbRed: 0.04, green: 0.06, blue: 0.10, alpha: 0.65))
        ctx.addPath(CGPath(roundedRect: badgeRect, cornerWidth: 12, cornerHeight: 12, transform: nil))
        ctx.fillPath()
        ctx.setStrokeColor(CGColor(srgbRed: 0.22, green: 0.74, blue: 0.97, alpha: 0.55))
        ctx.setLineWidth(1.5)
        ctx.addPath(CGPath(roundedRect: badgeRect, cornerWidth: 12, cornerHeight: 12, transform: nil))
        ctx.strokePath()

        let textAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 22, weight: .bold),
            .foregroundColor: NSColor(srgbRed: 0.95, green: 0.97, blue: 1.0, alpha: 0.95),
        ]
        let label = NSAttributedString(string: "1080p60 · DEMO", attributes: textAttrs)
        let line = CTLineCreateWithAttributedString(label)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        let textWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(
            x: badgeRect.midX - textWidth / 2.0,
            y: badgeRect.midY - (ascent - descent) / 2.0
        )
        CTLineDraw(line, ctx)

        return buffer
    }

    /// Creates a CGImage directly from a raw demo CVPixelBuffer for unfiltered screenshots.
    public static func makeCGImage(from pixelBuffer: CVPixelBuffer) -> CGImage? {
        var cgImage: CGImage?
        let status = VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &cgImage)
        guard status == noErr else { return nil }
        return cgImage
    }
}

@MainActor
final class DemoVideoPlayer {
    private let asset: AVURLAsset
    private let playerItem: AVPlayerItem
    private let player: AVPlayer
    private let videoOutput: AVPlayerItemVideoOutput
    private var endObserver: NSObjectProtocol?
    private var durationSeconds: Double = 0
    private var lastPixelBuffer: CVPixelBuffer?
    private var isStopped = false

    init(url: URL) {
        let asset = AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
        let attrs: [String: any Sendable] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: attrs)
        item.add(output)

        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.actionAtItemEnd = .none
        player.automaticallyWaitsToMinimizeStalling = false

        self.asset = asset
        self.playerItem = item
        self.player = player
        self.videoOutput = output

        self.endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.restartLoop()
            }
        }

        // Wait until duration is resolved before starting playback so the first frame
        // never flashes at 100% opacity before the 0.2s fade-in begins.
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let cmDuration = try? await self.asset.load(.duration) {
                let secs = CMTimeGetSeconds(cmDuration)
                if secs.isFinite, secs > 0 {
                    self.durationSeconds = secs
                }
            }
            guard !self.isStopped else { return }
            self.player.play()
        }
    }

    private func restartLoop() {
        guard !isStopped else { return }
        player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isStopped else { return }
                self.player.play()
            }
        }
    }

    func copyCurrentFrame() -> (pixelBuffer: CVPixelBuffer?, fadeOpacity: Double) {
        let itemTime = videoOutput.itemTime(forHostTime: CACurrentMediaTime())
        if itemTime.isValid, itemTime.isNumeric, videoOutput.hasNewPixelBuffer(forItemTime: itemTime) {
            if let buffer = videoOutput.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil) {
                lastPixelBuffer = buffer
            }
        }

        guard durationSeconds > 0 else {
            return (lastPixelBuffer, 0.0)
        }
        let currentSeconds = CMTimeGetSeconds(playerItem.currentTime())
        let opacity = DemoVideoFade.opacity(
            at: currentSeconds.isFinite ? currentSeconds : 0.0,
            duration: durationSeconds,
            fadeDuration: DemoVideoFade.defaultFadeDuration
        )
        return (lastPixelBuffer, opacity)
    }

    func stop() {
        isStopped = true
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        player.pause()
        lastPixelBuffer = nil
    }
}

@MainActor
extension CaptureEngine {
    func startDemoMode(scene: DemoScene) {
        demoFrameTask?.cancel()
        demoFrameTask = nil
        demoVideoPlayer?.stop()
        demoVideoPlayer = nil
        demoVideoFadeOpacity = 1.0

        permissionState = .authorized
        audioPermissionState = .authorized

        let format1080p60 = VideoFormatOption(
            id: "demo-1080p60-420v",
            formatIndex: 0,
            width: 1920,
            height: 1080,
            mediaSubType: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            pixelFormatName: "NV12",
            maxFPS: 60,
            minFPS: 60
        )
        let format4k60 = VideoFormatOption(
            id: "demo-4k60-420v",
            formatIndex: 1,
            width: 3840,
            height: 2160,
            mediaSubType: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            pixelFormatName: "NV12",
            maxFPS: 60,
            minFPS: 60
        )
        let format720p60 = VideoFormatOption(
            id: "demo-720p60-2vuy",
            formatIndex: 2,
            width: 1280,
            height: 720,
            mediaSubType: kCVPixelFormatType_422YpCbCr8,
            pixelFormatName: "UYVY",
            maxFPS: 60,
            minFPS: 60
        )
        let dongle720p60 = VideoFormatOption(
            id: "demo-720p60-420f",
            formatIndex: 0,
            width: 1280,
            height: 720,
            mediaSubType: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            pixelFormatName: "NV12",
            maxFPS: 60,
            minFPS: 60
        )

        videoDevices = [
            VideoDeviceOption(
                id: "demo-usb3-hd60x",
                localizedName: "Elgato HD60 X",
                manufacturer: "Corsair",
                isExternal: true,
                connectionKind: .usbCapture,
                usbLink: USBLinkInfo.from(rawSpeed: 3),
                formats: [format1080p60, format4k60, format720p60]
            ),
            VideoDeviceOption(
                id: "demo-usb2-dongle",
                localizedName: "USB-C Capture Dongle",
                manufacturer: "Generic UVC",
                isExternal: true,
                connectionKind: .usbCapture,
                usbLink: USBLinkInfo.from(rawSpeed: 2),
                formats: [dongle720p60]
            ),
            VideoDeviceOption(
                id: "demo-builtin-facetime",
                localizedName: "FaceTime HD Camera",
                manufacturer: "Apple",
                isExternal: false,
                connectionKind: .builtInCamera,
                usbLink: nil,
                formats: [format720p60]
            ),
        ]

        audioDevices = [
            AudioDeviceOption(id: "demo-audio-hd60x", localizedName: "Elgato HD60 X Audio", manufacturer: "Corsair"),
            AudioDeviceOption(id: "demo-audio-dongle", localizedName: "USB-C Capture Audio", manufacturer: "Generic UVC"),
        ]
        audioOutputDevices = [
            AudioOutputDeviceOption(id: "demo-out-speakers", deviceID: 1, localizedName: "MacBook Pro Speakers", isBluetooth: false),
            AudioOutputDeviceOption(id: "demo-out-dac", deviceID: 2, localizedName: "USB Audio DAC", isBluetooth: false),
        ]
        selectedAudioDeviceID = "demo-audio-hd60x"
        defaultAudioOutputName = "MacBook Pro Speakers"
        volume = 1.0
        isMuted = false
        audioDelayMs = 0
        recordingConfig = RecordingConfig()
        audioPeakLevel = 0.62
        isHDRSignalDetected = scene.hdrDetected
        replayBufferSeconds = 30
        replayBufferEnabled = scene.enableReplayBuffer
        autoBandwidthAdaptation = true

        stats = LatencySnapshot(
            fps: 59.9,
            targetFPS: 60.0,
            frameIntervalMs: 16.7,
            maxIntervalMs: 17.4,
            renderTimeMs: 1.2,
            peakRenderTimeMs: 1.8,
            deliveryLatencyMs: 3.4,
            instantDeliveryLatencyMs: 3.2,
            peakDeliveryLatencyMs: 4.1,
            screenLatencyMs: 18.9,
            peakScreenLatencyMs: 21.0,
            droppedFrames: 0,
            mailboxSupersededFrames: 0,
            vsyncSkippedFrames: 0,
            renderSkippedFrames: 0,
            totalFrames: 3600,
            activeResolution: "1920×1080",
            activePixelFormat: "420v",
            renderPathLabel: "Direct YUV"
        )
        soundLatency = SoundLatency(prismMs: 19.0, outputDeviceMs: 1.4)

        guard scene.opensLiveCapture else {
            selectedVideoDeviceID = nil
            selectedFormatID = nil
            lastDemoPixelBuffer = nil
            isRunning = false
            return
        }

        selectedVideoDeviceID = "demo-usb3-hd60x"
        selectedFormatID = "demo-1080p60-420v"
        startDemoPlaybackForCurrentSelection()
    }

    /// Starts or restarts demo frame playback for the currently selected mock device/format.
    func startDemoPlaybackForCurrentSelection() {
        demoFrameTask?.cancel()
        demoFrameTask = nil
        demoVideoPlayer?.stop()
        demoVideoPlayer = nil
        isRunning = true

        if let device = videoDevices.first(where: { $0.id == selectedVideoDeviceID }),
           let format = device.formats.first(where: { $0.id == selectedFormatID }) {
            stats.activeResolution = "\(format.width)×\(format.height)"
            stats.activePixelFormat = PixelFormatClassifier.fourCCString(format.mediaSubType)
            stats.targetFPS = format.maxFPS
        }

        if let videoURL = DemoModeConfig.active?.resolvedDemoVideoURL() {
            let player = DemoVideoPlayer(url: videoURL)
            demoVideoPlayer = player
            demoVideoFadeOpacity = 0.0

            demoFrameTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    guard let self, self.isRunning, let player = self.demoVideoPlayer else { break }
                    if self.isVideoFrozen {
                        if let frozen = self.lastDemoPixelBuffer {
                            self.renderer?.render(pixelBuffer: frozen)
                        }
                    } else {
                        let (frame, opacity) = player.copyCurrentFrame()
                        if abs(self.demoVideoFadeOpacity - opacity) > 0.002 || opacity == 0.0 || opacity == 1.0 {
                            self.demoVideoFadeOpacity = opacity
                        }
                        if let frame {
                            self.lastDemoPixelBuffer = frame
                            self.renderer?.render(pixelBuffer: frame)
                        }
                    }
                    try? await Task.sleep(for: .milliseconds(16))
                }
            }
            return
        }

        demoVideoFadeOpacity = 1.0
        guard let frame = DemoFrameGenerator.makeTestPixelBuffer(width: 1920, height: 1080) else {
            return
        }
        lastDemoPixelBuffer = frame

        demoFrameTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.isRunning else { break }
                self.renderer?.render(pixelBuffer: frame)
                try? await Task.sleep(for: .milliseconds(33))
            }
        }
    }
}
#endif

#if PRISM_DEMO
import CoreVideo
import Foundation
import Testing
@testable import Prism

@Suite("Demo Mode Tests")
struct DemoModeTests {
    @Test("DemoModeConfig is inactive during normal launches and tests")
    func inactiveByDefault() {
        #expect(DemoModeConfig.active == nil)
    }

    @Test("DemoFrameGenerator produces a valid 1920x1080 BGRA Metal-compatible pixel buffer and CGImage")
    func generatesTestFrame() {
        let buffer = DemoFrameGenerator.makeTestPixelBuffer(width: 1920, height: 1080)
        #expect(buffer != nil)
        guard let buffer else { return }
        #expect(CVPixelBufferGetWidth(buffer) == 1920)
        #expect(CVPixelBufferGetHeight(buffer) == 1080)
        #expect(CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA)

        let cgImage = DemoFrameGenerator.makeCGImage(from: buffer)
        #expect(cgImage != nil)
        #expect(cgImage?.width == 1920)
        #expect(cgImage?.height == 1080)
    }

    @Test("DemoVideoFade computes exact 0.2s linear fade-in and fade-out and clamps short clips")
    func fadeCurve() {
        let duration = 8.726
        #expect(abs(DemoVideoFade.opacity(at: 0.0, duration: duration) - 0.0) < 0.0001)
        #expect(abs(DemoVideoFade.opacity(at: 0.1, duration: duration) - 0.5) < 0.0001)
        #expect(abs(DemoVideoFade.opacity(at: 0.2, duration: duration) - 1.0) < 0.0001)
        #expect(abs(DemoVideoFade.opacity(at: 4.0, duration: duration) - 1.0) < 0.0001)
        #expect(abs(DemoVideoFade.opacity(at: duration - 0.2, duration: duration) - 1.0) < 0.0001)
        #expect(abs(DemoVideoFade.opacity(at: duration - 0.1, duration: duration) - 0.5) < 0.0001)
        #expect(abs(DemoVideoFade.opacity(at: duration, duration: duration) - 0.0) < 0.0001)

        // Short clip (< 2 * 0.2s) clamps fade to duration / 2
        #expect(abs(DemoVideoFade.opacity(at: 0.0, duration: 0.2) - 0.0) < 0.0001)
        #expect(abs(DemoVideoFade.opacity(at: 0.1, duration: 0.2) - 1.0) < 0.0001)
        #expect(abs(DemoVideoFade.opacity(at: 0.2, duration: 0.2) - 0.0) < 0.0001)
    }

    @MainActor
    @Test("DemoVideoPlayer starts at 0.0 opacity before duration resolves to avoid fade-in flash")
    func videoPlayerStartsFadedOut() {
        let dummyURL = URL(fileURLWithPath: "/nonexistent/demo.mp4")
        let player = DemoVideoPlayer(url: dummyURL)
        let (_, opacity) = player.copyCurrentFrame()
        #expect(opacity == 0.0)
        player.stop()
    }
}
#endif

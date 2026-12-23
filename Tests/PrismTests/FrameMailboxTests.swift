import AVFoundation
import CoreVideo
import Foundation
import Testing
@testable import Prism

/// The 1-slot mailbox between frame delivery and the render thread.
@Suite("Frame Mailbox Tests")
struct FrameMailboxTests {
    private func makeDelegate() -> (VideoSampleDelegate, LatencyTracker) {
        let tracker = LatencyTracker()
        let delegate = VideoSampleDelegate(
            session: AVCaptureSession(),
            renderer: nil,
            latencyTracker: tracker,
            recordingManager: RecordingManager(),
            replayBufferManager: nil
        )
        return (delegate, tracker)
    }

    private func makeBuffer() throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, nil, &pb)
        return try #require(status == kCVReturnSuccess ? pb : nil)
    }

    @Test("Only the newest frame is rendered when several arrive while the renderer is busy")
    func burstRendersOnlyNewestFrame() async throws {
        let (delegate, tracker) = makeDelegate()
        let frames = [try makeBuffer(), try makeBuffer(), try makeBuffer()]

        delegate.withRenderingHeldForTesting {
            for frame in frames { delegate.enqueueForTesting(frame) }
        }
        await delegate.drainRenderQueue()
        #expect(delegate.lastRenderedPixelBufferIdentity == ObjectIdentifier(frames[2]))
        #expect(tracker.snapshot().mailboxSupersededFrames == 2)

        // The next frame renders by itself and replaces nothing.
        let next = try makeBuffer()
        delegate.enqueueForTesting(next)
        await delegate.drainRenderQueue()
        #expect(delegate.lastRenderedPixelBufferIdentity == ObjectIdentifier(next))
        #expect(tracker.snapshot().mailboxSupersededFrames == 2)
    }

    @Test("A frame waiting when the picture is frozen is never rendered")
    func frozenDropsWaitingFrame() async throws {
        let (delegate, _) = makeDelegate()
        let waiting = try makeBuffer()
        delegate.withRenderingHeldForTesting {
            delegate.enqueueForTesting(waiting)
            delegate.setFrozen(true)
        }
        await delegate.drainRenderQueue()
        #expect(!delegate.hasLastRenderedPixelBuffer)

        delegate.setFrozen(false)
        let live = try makeBuffer()
        delegate.enqueueForTesting(live)
        await delegate.drainRenderQueue()
        #expect(delegate.lastRenderedPixelBufferIdentity == ObjectIdentifier(live))
    }
}

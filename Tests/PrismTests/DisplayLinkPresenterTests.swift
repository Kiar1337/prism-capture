import AVFoundation
import CoreVideo
import Foundation
import Metal
import QuartzCore
import Testing
@testable import Prism

@Suite("DisplayLink Presenter Tests")
struct DisplayLinkPresenterTests {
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

    private func makeBuffer(marker: UInt8) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, nil, &pb)
        let buffer = try #require(status == kCVReturnSuccess ? pb : nil)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        if let base = CVPixelBufferGetBaseAddress(buffer) {
            memset(base, Int32(marker), CVPixelBufferGetBytesPerRow(buffer) * 16)
        }
        return buffer
    }

    @Test("30 fps camera on 60 Hz display presents each frame once and skips idle ticks")
    func camera30fpsOn60HzDisplayNeverPresentsTwice() throws {
        let (delegate, tracker) = makeDelegate()
        delegate.setDisplayLinkDriven(true)

        var presentedSequences: [UInt64] = []
        var idleTicks = 0

        for tick in 0..<12 {
            if tick % 2 == 0 {
                let buf = try makeBuffer(marker: UInt8(tick))
                delegate.enqueueForTesting(buf, arrivalMediaTime: Double(tick) * 0.01667)
            }
            if let popped = delegate.popPendingFrameForDisplayLink() {
                presentedSequences.append(popped.slot.sequence)
            } else {
                idleTicks += 1
            }
        }

        #expect(presentedSequences.count == 6)
        #expect(idleTicks == 6)
        #expect(Set(presentedSequences).count == 6)
        #expect(tracker.snapshot().mailboxSupersededFrames == 0)
    }

    @Test("60 fps camera on 120 Hz display skips idle refreshes with zero duplicates")
    func camera60fpsOn120HzDisplaySkipsIdleRefreshes() throws {
        let (delegate, tracker) = makeDelegate()
        delegate.setDisplayLinkDriven(true)

        var presentedSequences: [UInt64] = []
        var idleTicks = 0

        for tick in 0..<20 {
            if tick % 2 == 0 {
                let buf = try makeBuffer(marker: UInt8(tick))
                delegate.enqueueForTesting(buf, arrivalMediaTime: Double(tick) * 0.00833)
            }
            if let popped = delegate.popPendingFrameForDisplayLink() {
                presentedSequences.append(popped.slot.sequence)
            } else {
                idleTicks += 1
            }
        }

        #expect(presentedSequences.count == 10)
        #expect(idleTicks == 10)
        #expect(Set(presentedSequences).count == 10)
        #expect(presentedSequences == presentedSequences.sorted())
        #expect(tracker.snapshot().mailboxSupersededFrames == 0)
    }

    @Test("120 fps camera on 60 Hz display presents only the newest frame per refresh")
    func camera120fpsOn60HzDisplayShowsOnlyNewestFrame() throws {
        let (delegate, tracker) = makeDelegate()
        delegate.setDisplayLinkDriven(true)

        var shownIDs: [ObjectIdentifier] = []
        var expectedIDs: [ObjectIdentifier] = []
        var keepAlive: [CVPixelBuffer] = []

        for tick in 0..<10 {
            let older = try makeBuffer(marker: UInt8(tick * 2))
            let newer = try makeBuffer(marker: UInt8(tick * 2 + 1))
            keepAlive.append(older)
            keepAlive.append(newer)
            expectedIDs.append(ObjectIdentifier(newer))
            delegate.enqueueForTesting(older, arrivalMediaTime: Double(tick) * 0.01667)
            delegate.enqueueForTesting(newer, arrivalMediaTime: Double(tick) * 0.01667 + 0.00833)
            if let popped = delegate.popPendingFrameForDisplayLink() {
                shownIDs.append(ObjectIdentifier(popped.slot.pixelBuffer.value))
            }
        }

        withExtendedLifetime(keepAlive) {
            #expect(shownIDs == expectedIDs)
            #expect(Set(shownIDs).count == 10)
        }
        #expect(tracker.snapshot().mailboxSupersededFrames == 10)
    }

    @Test("Burst followed by idle tick keeps newest frame and skips empty tick")
    func camera60fpsOn60HzJitterBurstAndIdleTick() throws {
        let (delegate, tracker) = makeDelegate()
        delegate.setDisplayLinkDriven(true)

        let f1 = try makeBuffer(marker: 1)
        let f2 = try makeBuffer(marker: 2)
        let f3 = try makeBuffer(marker: 3)

        delegate.enqueueForTesting(f1, arrivalMediaTime: 0.001)
        delegate.enqueueForTesting(f2, arrivalMediaTime: 0.015)
        let p1 = try #require(delegate.popPendingFrameForDisplayLink())
        #expect(ObjectIdentifier(p1.slot.pixelBuffer.value) == ObjectIdentifier(f2))

        // Idle tick
        #expect(delegate.popPendingFrameForDisplayLink() == nil)

        delegate.enqueueForTesting(f3, arrivalMediaTime: 0.033)
        let p3 = try #require(delegate.popPendingFrameForDisplayLink())
        #expect(ObjectIdentifier(p3.slot.pixelBuffer.value) == ObjectIdentifier(f3))
        #expect(tracker.snapshot().mailboxSupersededFrames == 1)
    }

    @Test("DisplayLink pull respects frozen state")
    func displayLinkRespectsFrozenState() throws {
        let (delegate, _) = makeDelegate()
        delegate.setDisplayLinkDriven(true)

        let f1 = try makeBuffer(marker: 10)
        let f2 = try makeBuffer(marker: 20)
        delegate.enqueueForTesting(f1)
        delegate.setFrozen(true)
        #expect(delegate.popPendingFrameForDisplayLink() == nil)

        delegate.setFrozen(false)
        delegate.enqueueForTesting(f2)
        let popped = try #require(delegate.popPendingFrameForDisplayLink())
        #expect(ObjectIdentifier(popped.slot.pixelBuffer.value) == ObjectIdentifier(f2))
    }

    @Test("Immediate path is unaffected when DisplayLink is off and drains queued frame on toggle off")
    func immediatePathUnaffectedWhenToggleOffAndCleanModeSwitch() async throws {
        let (delegate, _) = makeDelegate()

        // Default: immediate path consumes frame automatically on renderQueue
        let f1 = try makeBuffer(marker: 1)
        delegate.enqueueForTesting(f1)
        await delegate.drainRenderQueue()
        #expect(delegate.hasLastRenderedPixelBuffer)
        #expect(delegate.popPendingFrameForDisplayLink() == nil)

        // DisplayLink ON: frame stays in mailbox until pulled
        delegate.setDisplayLinkDriven(true)
        let f2 = try makeBuffer(marker: 2)
        delegate.enqueueForTesting(f2)
        await delegate.drainRenderQueue()
        // Toggling DisplayLink OFF immediately kicks renderTrigger to drain f2
        delegate.setDisplayLinkDriven(false)
        await delegate.drainRenderQueue()
        #expect(delegate.popPendingFrameForDisplayLink() == nil)
    }

    @Test("R18 regression: stopping just before the run loop starts still ends the thread")
    func stopJustBeforeRunLoopEndsThread() async throws {
        final class IdleSource: PreviewDisplayLinkSource {
            func setDisplayLinkDriven(_ enabled: Bool) {}
            func presentNextFrameIfAvailable(acquireDrawable: () -> CAMetalDrawable) -> Bool { false }
        }
        func presenterThreads() -> Int {
            var threads: thread_act_array_t?
            var count: mach_msg_type_number_t = 0
            guard task_threads(mach_task_self_, &threads, &count) == KERN_SUCCESS, let threads else { return -1 }
            var matches = 0
            for index in 0..<Int(count) {
                if let thread = pthread_from_mach_thread_np(threads[index]) {
                    var name = [CChar](repeating: 0, count: 64)
                    pthread_getname_np(thread, &name, name.count)
                    if String(cString: name) == "com.prism.metal.displaylink" { matches += 1 }
                }
                mach_port_deallocate(mach_task_self_, threads[index])
            }
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: threads), vm_size_t(Int(count) * MemoryLayout<thread_act_t>.stride))
            return matches
        }
        let layer = CAMetalLayer()
        layer.device = MTLCreateSystemDefaultDevice()
        layer.drawableSize = CGSize(width: 64, height: 64)
        let reachedRunLoop = DispatchSemaphore(value: 0)
        let stopSent = DispatchSemaphore(value: 0)
        let presenter = MetalDisplayLinkPresenter(layer: layer, frameSource: IdleSource(), maxRefreshHz: 60) {
            reachedRunLoop.signal()
            stopSent.wait()
        }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                reachedRunLoop.wait()
                done.resume()
            }
        }
        #expect(presenterThreads() == 1)
        presenter.stop()
        stopSent.signal()
        for _ in 0..<150 where presenterThreads() > 0 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(presenterThreads() == 0)
    }
}

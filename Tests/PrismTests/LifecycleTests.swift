import AVFoundation
import CoreServices
import CoreVideo
import Foundation
import os
import Testing
@testable import Prism

extension PrismTests {
    @Test("QuitRequestPolicy declines only Apple linkd idle-lease quits for user-activated sessions")
    func quitRequestPolicyLinkdIdleLeaseFiltering() {
        let coreClass = AEEventClass(kCoreEventClass)
        let quitID = AEEventID(kAEQuitApplication)
        let openID = AEEventID(kAEOpenApplication)
        let otherClass = AEEventClass(0x74657374) // 'test'

        // 1. /usr/libexec/linkd, verified Apple linkd, no quit reason, user activated -> decline
        #expect(
            QuitRequestPolicy.shouldDecline(
                eventClass: coreClass,
                eventID: quitID,
                senderExecutablePath: "/usr/libexec/linkd",
                senderIsAppleLinkd: true,
                hasQuitReason: false,
                userHasActivatedApp: true
            ) == true
        )

        // 2. Same path but signature check failed -> allow quit
        #expect(
            QuitRequestPolicy.shouldDecline(
                eventClass: coreClass,
                eventID: quitID,
                senderExecutablePath: "/usr/libexec/linkd",
                senderIsAppleLinkd: false,
                hasQuitReason: false,
                userHasActivatedApp: true
            ) == false
        )

        // 3. Same sender with kAEQuitReason (logout/restart/shutdown) -> allow quit
        #expect(
            QuitRequestPolicy.shouldDecline(
                eventClass: coreClass,
                eventID: quitID,
                senderExecutablePath: "/usr/libexec/linkd",
                senderIsAppleLinkd: true,
                hasQuitReason: true,
                userHasActivatedApp: true
            ) == false
        )

        // 4. User never activated the app (true background cold-launch) -> allow quit
        #expect(
            QuitRequestPolicy.shouldDecline(
                eventClass: coreClass,
                eventID: quitID,
                senderExecutablePath: "/usr/libexec/linkd",
                senderIsAppleLinkd: true,
                hasQuitReason: false,
                userHasActivatedApp: false
            ) == false
        )

        // 5. Dock Quit -> allow quit
        #expect(
            QuitRequestPolicy.shouldDecline(
                eventClass: coreClass,
                eventID: quitID,
                senderExecutablePath: "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock",
                senderIsAppleLinkd: false,
                hasQuitReason: false,
                userHasActivatedApp: true
            ) == false
        )

        // 6. AppleScript / osascript Quit -> allow quit
        #expect(
            QuitRequestPolicy.shouldDecline(
                eventClass: coreClass,
                eventID: quitID,
                senderExecutablePath: "/usr/bin/osascript",
                senderIsAppleLinkd: false,
                hasQuitReason: false,
                userHasActivatedApp: true
            ) == false
        )

        // 7. Non-system paths named linkd -> allow quit
        #expect(
            QuitRequestPolicy.shouldDecline(
                eventClass: coreClass,
                eventID: quitID,
                senderExecutablePath: "/tmp/linkd",
                senderIsAppleLinkd: true,
                hasQuitReason: false,
                userHasActivatedApp: true
            ) == false
        )
        #expect(
            QuitRequestPolicy.shouldDecline(
                eventClass: coreClass,
                eventID: quitID,
                senderExecutablePath: "/Users/x/linkd",
                senderIsAppleLinkd: true,
                hasQuitReason: false,
                userHasActivatedApp: true
            ) == false
        )

        // 8. nil path -> allow quit
        #expect(
            QuitRequestPolicy.shouldDecline(
                eventClass: coreClass,
                eventID: quitID,
                senderExecutablePath: nil,
                senderIsAppleLinkd: true,
                hasQuitReason: false,
                userHasActivatedApp: true
            ) == false
        )

        // 9. Non-quit event ID or non-core event class -> false
        #expect(
            QuitRequestPolicy.shouldDecline(
                eventClass: coreClass,
                eventID: openID,
                senderExecutablePath: "/usr/libexec/linkd",
                senderIsAppleLinkd: true,
                hasQuitReason: false,
                userHasActivatedApp: true
            ) == false
        )
        #expect(
            QuitRequestPolicy.shouldDecline(
                eventClass: otherClass,
                eventID: quitID,
                senderExecutablePath: "/usr/libexec/linkd",
                senderIsAppleLinkd: true,
                hasQuitReason: false,
                userHasActivatedApp: true
            ) == false
        )
    }

    @Test("S2 regression: superseded Home preview start never tears down a newer active preview session")
    @MainActor
    func launcherPreviewSupersededStartDoesNotKillNewerSession() async {
        final class MockPreviewDriver: LauncherPreviewSessionDriver, Sendable {
            struct State: Sendable {
                var activeDeviceID: String?
                var isRunning = false
                var events: [String] = []
            }

            let state = OSAllocatedUnfairLock(initialState: State())
            let releaseStartA = DispatchSemaphore(value: 0)

            func start(deviceID: String) -> LauncherPreviewStartResult {
                state.withLock {
                    $0.isRunning = false
                    $0.activeDeviceID = nil
                    $0.events.append("start:\(deviceID)")
                }
                if deviceID == "device-A" {
                    releaseStartA.wait()
                }
                state.withLock {
                    $0.activeDeviceID = deviceID
                    $0.isRunning = true
                }
                return .started(resolutionLabel: "1920×1080")
            }

            func teardown() {
                state.withLock {
                    $0.isRunning = false
                    $0.activeDeviceID = nil
                    $0.events.append("teardown")
                }
            }
        }

        let driver = MockPreviewDriver()
        let controller = LauncherPreviewController(driver: driver)

        // 1. Start device-A (0 ms debounce so it enters driver.start immediately) and hold it open.
        controller.updatePreview(deviceID: "device-A", enabled: true, debounceMs: 0)
        let enteredA = await waitUntil {
            driver.state.withLock { $0.events.contains("start:device-A") }
        }
        #expect(enteredA == true)

        // 2. While device-A is still blocked on previewQueue, rapidly switch to device-B.
        controller.updatePreview(deviceID: "device-B", enabled: true, debounceMs: 0)
        // Yield briefly so device-B's start task is enqueued behind device-A on previewQueue.
        try? await Task.sleep(for: .milliseconds(30))

        // 3. Release device-A: A finishes, B runs on previewQueue, and A's superseded main-actor
        // completion must NOT enqueue a late teardown that kills B.
        driver.releaseStartA.signal()

        #expect(await waitUntil {
            await MainActor.run {
                controller.state == .live && controller.activeDeviceID == "device-B"
            }
        })
        // Allow any stray queued work on previewQueue to drain.
        try? await Task.sleep(for: .milliseconds(50))

        let snap = driver.state.withLock { $0 }
        #expect(snap.isRunning == true, "device-B must still be running after superseded device-A finishes")
        #expect(snap.activeDeviceID == "device-B")
        #expect(snap.events == ["start:device-A", "start:device-B"])

        // 4. Stopping must cleanly tear down device-B and invoke the handoff completion.
        let stopped = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            controller.stop {
                cont.resume(returning: true)
            }
        }
        #expect(stopped == true)
        #expect(controller.state == .idle)
        #expect(driver.state.withLock { !$0.isRunning && $0.activeDeviceID == nil })
    }

    @Test("D1 regression: Home preview never auto-starts on launch, source change, refresh, or window reveal until clicked")
    @MainActor
    func launcherPreviewRequiresExplicitClickToStart() async {
        final class RecordingPreviewDriver: LauncherPreviewSessionDriver, Sendable {
            struct State: Sendable {
                var starts: [String] = []
                var teardowns = 0
                var isRunning = false
            }

            let state = OSAllocatedUnfairLock(initialState: State())

            func start(deviceID: String) -> LauncherPreviewStartResult {
                state.withLock {
                    $0.starts.append(deviceID)
                    $0.isRunning = true
                }
                return .started(resolutionLabel: "1920×1080")
            }

            func teardown() {
                state.withLock {
                    $0.teardowns += 1
                    $0.isRunning = false
                }
            }
        }

        let driver = RecordingPreviewDriver()
        let controller = LauncherPreviewController(driver: driver)

        // 1. Launch / initial selection -> must NOT start camera.
        controller.setTargetDevice("usb-cam-1", authorized: true)
        // 2. Source change -> must NOT start camera.
        controller.setTargetDevice("usb-card-2", authorized: true)
        // 3. Refresh (same device re-evaluated) -> must NOT start camera.
        controller.setTargetDevice("usb-card-2", authorized: true)
        // 4. Window hide + reveal without a prior click -> must NOT start camera.
        controller.setWindowOccluded(true)
        controller.setWindowOccluded(false)

        try? await Task.sleep(for: .milliseconds(60))
        #expect(driver.state.withLock { $0.starts.isEmpty })
        #expect(controller.isPreviewRequested == false)
        #expect(controller.state == .idle)

        // 5. Explicit user click -> starts exactly once.
        controller.startUserPreview(debounceMs: 0)
        #expect(await waitUntil {
            await MainActor.run { controller.state == .live }
        })
        #expect(driver.state.withLock { $0.starts == ["usb-card-2"] })

        // 6. Occluding pauses hardware, revealing resumes the user-started preview.
        controller.setWindowOccluded(true)
        #expect(controller.isPreviewRequested == true)
        #expect(await waitUntil { driver.state.withLock { !$0.isRunning } })

        controller.setWindowOccluded(false)
        #expect(await waitUntil {
            await MainActor.run { controller.state == .live }
        })
        #expect(driver.state.withLock { $0.starts == ["usb-card-2", "usb-card-2"] })

        // 7. Selecting another source stops the preview and requires a new click.
        controller.setTargetDevice("usb-cam-1", authorized: true)
        #expect(controller.isPreviewRequested == false)
        #expect(await waitUntil { driver.state.withLock { !$0.isRunning } })
        try? await Task.sleep(for: .milliseconds(50))
        #expect(driver.state.withLock { $0.starts == ["usb-card-2", "usb-card-2"] })
    }

    @Test("V2 & V3 regression: auto-reconnect resumes within 10s preserving format & audio intent, blocks after 10s, on dismiss/preview, and for Continuity Camera")
    @MainActor
    func boundedAutoReconnectRespectsWindowDismissalContinuityAndRestoresSettings() throws {
        let baseInstant = SuspendingClock.now
        var clockOffset = Duration.zero

        let cardFormatAuto = VideoFormatOption(
            id: "0-1920x1080-yuvs-60-raw",
            formatIndex: 0,
            width: 1920,
            height: 1080,
            mediaSubType: kCVPixelFormatType_422YpCbCr8_yuvs,
            pixelFormatName: "yuvs",
            maxFPS: 60,
            minFPS: 60
        )
        let cardFormatAlt = VideoFormatOption(
            id: "1-1280x720-yuvs-60-raw",
            formatIndex: 1,
            width: 1280,
            height: 720,
            mediaSubType: kCVPixelFormatType_422YpCbCr8_yuvs,
            pixelFormatName: "yuvs",
            maxFPS: 60,
            minFPS: 60
        )
        let usbCard = VideoDeviceOption(
            id: "0x142000000fd9007b",
            localizedName: "Elgato Cam Link 4K",
            manufacturer: "Elgato",
            isExternal: true,
            connectionKind: .usbCapture,
            usbLink: USBLinkInfo.from(rawSpeed: 3),
            formats: [cardFormatAuto, cardFormatAlt]
        )
        let cardAudio = AudioDeviceOption(
            id: "AppleUSBAudioEngine:Elgato:Cam Link 4K:0x14200000:2",
            localizedName: "Cam Link 4K",
            manufacturer: "Elgato"
        )
        let iphone = VideoDeviceOption(
            id: "continuity-iphone-1",
            localizedName: "User's iPhone Camera",
            manufacturer: "Apple Inc.",
            isExternal: false,
            connectionKind: .continuityCamera,
            usbLink: nil,
            formats: [cardFormatAuto]
        )

        let engine = CaptureEngine()
        engine.suspendingNow = { baseInstant.advanced(by: clockOffset) }

        // 1. Auto format + user explicitly chose None for audio -> disconnect -> reconnect at 9 s -> resumes with BOTH settings preserved!
        engine.applyDiscoveredDevices(
            video: [usbCard],
            audio: [cardAudio],
            presentVideoIDs: [usbCard.id],
            presentAudioIDs: [cardAudio.id],
            autoSelectIfNeeded: false
        )
        engine.selectVideoDevice(id: usbCard.id)
        engine.selectAudioDevice(id: nil)
        #expect(engine.selectedVideoDeviceID == usbCard.id)
        #expect(engine.isFormatManuallyOverridden == false)
        #expect(engine.selectedAudioDeviceID == nil)
        #expect(engine.userSelectedNoAudio == true)

        // Disconnect at t = 0
        clockOffset = .zero
        engine.applyDiscoveredDevices(video: [], audio: [], presentVideoIDs: [], presentAudioIDs: [], autoSelectIfNeeded: false)
        #expect(engine.selectedVideoDeviceID == nil)
        #expect(engine.pendingDeviceReconnect?.deviceID == usbCard.id)
        #expect(engine.notices.contains { $0.source == .capture && $0.message.contains("10 seconds") })

        // Reconnect at t = 9 s -> resumes automatically, keeping isFormatManuallyOverridden == false and audio == None.
        clockOffset = .seconds(9)
        engine.applyDiscoveredDevices(
            video: [usbCard],
            audio: [cardAudio],
            presentVideoIDs: [usbCard.id],
            presentAudioIDs: [cardAudio.id],
            autoSelectIfNeeded: false
        )
        #expect(engine.selectedVideoDeviceID == usbCard.id)
        #expect(engine.selectedFormatID == cardFormatAuto.id)
        #expect(engine.isFormatManuallyOverridden == false)
        #expect(engine.selectedAudioDeviceID == nil)
        #expect(engine.userSelectedNoAudio == true)

        // 1b. Manual format override + explicit audio device -> reconnect at 5 s preserves manual override and audio device.
        engine.selectFormat(id: cardFormatAlt.id)
        engine.selectAudioDevice(id: cardAudio.id)
        #expect(engine.isFormatManuallyOverridden == true)
        #expect(engine.selectedFormatID == cardFormatAlt.id)
        #expect(engine.selectedAudioDeviceID == cardAudio.id)
        #expect(engine.userSelectedNoAudio == false)

        // 1c. Picking the format that is already running notes the choice but doesn't restart capture.
        engine.isRunning = true
        engine.isFormatManuallyOverridden = false
        engine.isVideoFrozen = true
        engine.selectFormat(id: cardFormatAlt.id)
        #expect(engine.isFormatManuallyOverridden == true)
        #expect(engine.isVideoFrozen, "Restarting capture would have unfrozen the picture")
        engine.isVideoFrozen = false
        engine.isRunning = false

        clockOffset = .seconds(12)
        engine.applyDiscoveredDevices(video: [], audio: [], presentVideoIDs: [], presentAudioIDs: [], autoSelectIfNeeded: false)
        clockOffset = .seconds(17)
        engine.applyDiscoveredDevices(
            video: [usbCard],
            audio: [cardAudio],
            presentVideoIDs: [usbCard.id],
            presentAudioIDs: [cardAudio.id],
            autoSelectIfNeeded: false
        )
        #expect(engine.selectedVideoDeviceID == usbCard.id)
        #expect(engine.selectedFormatID == cardFormatAlt.id)
        #expect(engine.isFormatManuallyOverridden == true)
        #expect(engine.selectedAudioDeviceID == cardAudio.id)
        #expect(engine.userSelectedNoAudio == false)
        #expect(engine.didResumeAfterReconnect)

        // 2. Disconnect and wait 11 s -> must NOT resume, must forget device and drop the "resume" promise from notice.
        clockOffset = .seconds(20)
        engine.applyDiscoveredDevices(video: [], audio: [], presentVideoIDs: [], presentAudioIDs: [], autoSelectIfNeeded: false)
        #expect(engine.pendingDeviceReconnect != nil)

        clockOffset = .seconds(31) // 11 s elapsed
        engine.applyDiscoveredDevices(
            video: [usbCard],
            audio: [cardAudio],
            presentVideoIDs: [usbCard.id],
            presentAudioIDs: [cardAudio.id],
            autoSelectIfNeeded: false
        )
        #expect(engine.selectedVideoDeviceID == nil)
        #expect(engine.pendingDeviceReconnect == nil)
        #expect(!engine.notices.contains { $0.message.contains("resume") })

        // 3. Dismissing the disconnect notice cancels auto-resume even if device returns at 2 s.
        engine.selectVideoDevice(id: usbCard.id)
        clockOffset = .seconds(40)
        engine.applyDiscoveredDevices(video: [], audio: [], presentVideoIDs: [], presentAudioIDs: [], autoSelectIfNeeded: false)
        let noticeID = try #require(engine.pendingDeviceReconnect?.noticeID)
        engine.dismissNotice(id: noticeID)
        #expect(engine.pendingDeviceReconnect == nil)
        clockOffset = .seconds(42)
        engine.applyDiscoveredDevices(
            video: [usbCard],
            audio: [cardAudio],
            presentVideoIDs: [usbCard.id],
            presentAudioIDs: [cardAudio.id],
            autoSelectIfNeeded: false
        )
        #expect(engine.selectedVideoDeviceID == nil)

        // 3b. A disconnect notice that was only ignored goes away, but the card is still awaited.
        engine.selectVideoDevice(id: usbCard.id)
        engine.bottleneckStatusMessage = "Switched to a lighter format"
        engine.bandwidthMonitor.recordFallbackAttempt()
        clockOffset = .seconds(50)
        engine.applyDiscoveredDevices(video: [], audio: [], presentVideoIDs: [], presentAudioIDs: [], autoSelectIfNeeded: false)
        let ignoredID = try #require(engine.pendingDeviceReconnect?.noticeID)
        engine.hideIgnoredNotice(id: ignoredID)
        #expect(engine.activeNotice == nil)
        #expect(engine.pendingDeviceReconnect != nil)
        clockOffset = .seconds(59)
        engine.applyDiscoveredDevices(
            video: [usbCard],
            audio: [cardAudio],
            presentVideoIDs: [usbCard.id],
            presentAudioIDs: [cardAudio.id],
            autoSelectIfNeeded: false
        )
        #expect(engine.selectedVideoDeviceID == usbCard.id)
        // What the compensator did before the unplug still counts.
        #expect(engine.bottleneckStatusMessage == "Switched to a lighter format")
        #expect(engine.bandwidthMonitor.autoFallbackAttempts == 1)

        // It never switches formats while a recording is being split for HDR.
        let formatBefore = engine.selectedFormatID
        func throttle() {
            engine.isRunning = true
            engine.bandwidthMonitor.resetAll(now: Date(timeIntervalSinceNow: -60))
            for tick in 1...50 where engine.selectedFormatID == formatBefore {
                engine.evaluateBandwidthBottleneck(with: LatencySnapshot(
                    fps: 20, targetFPS: 60, frameIntervalMs: 50, maxIntervalMs: 90,
                    droppedFrames: tick * 5, totalFrames: 100 + tick
                ))
            }
        }
        engine.isSplittingRecordingForHDR = true
        engine.cancelPendingHDRSplitRestart = false
        throttle()
        #expect(engine.selectedFormatID == formatBefore)
        #expect(!engine.cancelPendingHDRSplitRestart)
        engine.isSplittingRecordingForHDR = false
        throttle()
        #expect(engine.selectedFormatID != formatBefore)
        #expect(engine.activeNotice?.message.contains("Switched to") == true)
        engine.clearNotices(for: .system)
        engine.selectVideoDevice(id: nil)

        // 3a. A capture the user starts while a card is still awaited is not a reconnect.
        engine.selectVideoDevice(id: usbCard.id)
        #expect(!engine.didResumeAfterReconnect)
        let otherCard = VideoDeviceOption(
            id: "usb-card-other", localizedName: "Other Card", manufacturer: "Other",
            isExternal: true, usbLink: nil, formats: [cardFormatAuto]
        )
        clockOffset = .seconds(43)
        engine.applyDiscoveredDevices(
            video: [otherCard], audio: [], presentVideoIDs: [otherCard.id], presentAudioIDs: [], autoSelectIfNeeded: false
        )
        #expect(engine.pendingDeviceReconnect != nil)
        engine.selectVideoDevice(id: otherCard.id)
        #expect(engine.selectedVideoDeviceID == otherCard.id)
        #expect(!engine.didResumeAfterReconnect)
        engine.selectVideoDevice(id: nil)
        engine.applyDiscoveredDevices(
            video: [usbCard], audio: [cardAudio], presentVideoIDs: [usbCard.id], presentAudioIDs: [cardAudio.id], autoSelectIfNeeded: false
        )

        // 3b. Starting a Home preview cancels auto-resume and drops the "resume" promise from the notice.
        engine.selectVideoDevice(id: usbCard.id)
        clockOffset = .seconds(45)
        engine.applyDiscoveredDevices(video: [], audio: [], presentVideoIDs: [], presentAudioIDs: [], autoSelectIfNeeded: false)
        #expect(engine.pendingDeviceReconnect != nil)
        engine.cancelPendingDeviceReconnect(updateNotice: true)
        #expect(engine.pendingDeviceReconnect == nil)
        #expect(!engine.notices.contains { $0.message.contains("resume") })
        clockOffset = .seconds(47)
        engine.applyDiscoveredDevices(
            video: [usbCard],
            audio: [cardAudio],
            presentVideoIDs: [usbCard.id],
            presentAudioIDs: [cardAudio.id],
            autoSelectIfNeeded: false
        )
        #expect(engine.selectedVideoDeviceID == nil)

        // 4. Continuity Camera must NEVER auto-resume on reconnect, even after 1 s.
        engine.applyDiscoveredDevices(
            video: [iphone],
            audio: [],
            presentVideoIDs: [iphone.id],
            presentAudioIDs: [],
            autoSelectIfNeeded: false
        )
        engine.selectVideoDevice(id: iphone.id)
        clockOffset = .seconds(50)
        engine.applyDiscoveredDevices(video: [], audio: [], presentVideoIDs: [], presentAudioIDs: [], autoSelectIfNeeded: false)
        #expect(engine.pendingDeviceReconnect == nil)
        clockOffset = .seconds(51)
        engine.applyDiscoveredDevices(
            video: [iphone],
            audio: [],
            presentVideoIDs: [iphone.id],
            presentAudioIDs: [],
            autoSelectIfNeeded: false
        )
        #expect(engine.selectedVideoDeviceID == nil)
    }

    @Test("X1 regression: refreshPermissions on app activation preserves 10s reconnect window and notices when already authorized")
    @MainActor
    func refreshPermissionsPreservesReconnectWhenAlreadyAuthorized() async {
        let baseInstant = SuspendingClock.now
        var clockOffset = Duration.zero

        let fmt = VideoFormatOption(
            id: "0-1920x1080-yuvs-60-raw",
            formatIndex: 0,
            width: 1920,
            height: 1080,
            mediaSubType: kCVPixelFormatType_422YpCbCr8_yuvs,
            pixelFormatName: "yuvs",
            maxFPS: 60,
            minFPS: 60
        )
        let usbCard = VideoDeviceOption(
            id: "0x142000000fd9007b",
            localizedName: "Elgato Cam Link 4K",
            manufacturer: "Elgato",
            isExternal: true,
            connectionKind: .usbCapture,
            usbLink: USBLinkInfo.from(rawSpeed: 3),
            formats: [fmt]
        )

        let engine = CaptureEngine()
        engine.suspendingNow = { baseInstant.advanced(by: clockOffset) }
        var simulatedVideoAuth: Bool = false
        engine.videoAuthorizationStatusProvider = { simulatedVideoAuth ? .authorized : .denied }
        engine.audioAuthorizationStatusProvider = { .denied }

        // First transition from .denied -> .authorized MUST clear the stale camera-permission error notice.
        await engine.refreshPermissions()
        #expect(engine.permissionState == .denied)
        #expect(engine.notices.contains { $0.source == .capture && $0.severity == .error })

        simulatedVideoAuth = true
        await engine.refreshPermissions()
        #expect(engine.permissionState == .authorized)
        #expect(!engine.notices.contains { $0.source == .capture })

        // Start capturing, then unplug at t = 0.
        engine.applyDiscoveredDevices(
            video: [usbCard],
            audio: [],
            presentVideoIDs: [usbCard.id],
            presentAudioIDs: [],
            autoSelectIfNeeded: false
        )
        engine.selectVideoDevice(id: usbCard.id)
        #expect(engine.selectedVideoDeviceID == usbCard.id)

        clockOffset = .zero
        engine.applyDiscoveredDevices(video: [], audio: [], presentVideoIDs: [], presentAudioIDs: [], autoSelectIfNeeded: false)
        #expect(engine.pendingDeviceReconnect?.deviceID == usbCard.id)
        #expect(engine.notices.contains { $0.source == .capture && $0.message.contains("10 seconds") })

        // At t = 2 s, app becomes active (or Settings opens) with Microphone off -> calls refreshPermissions().
        clockOffset = .seconds(2)
        await engine.refreshPermissions()
        #expect(engine.pendingDeviceReconnect?.deviceID == usbCard.id)
        #expect(engine.notices.contains { $0.source == .capture && $0.message.contains("10 seconds") })

        // At t = 4 s, card is replugged -> capture MUST resume automatically.
        clockOffset = .seconds(4)
        engine.applyDiscoveredDevices(
            video: [usbCard],
            audio: [],
            presentVideoIDs: [usbCard.id],
            presentAudioIDs: [],
            autoSelectIfNeeded: false
        )
        #expect(engine.selectedVideoDeviceID == usbCard.id)
        #expect(engine.pendingDeviceReconnect == nil)
    }

    @Test("X2 regression: preset audio override falls back to card audio when USB port moves, keeps exact match on same port, and respects None")
    @MainActor
    func presetAudioOverrideHandlesMovedUSBPortSamePortAndNone() {
        let fmt = VideoFormatOption(
            id: "0-1920x1080-yuvs-60-raw",
            formatIndex: 0,
            width: 1920,
            height: 1080,
            mediaSubType: kCVPixelFormatType_422YpCbCr8_yuvs,
            pixelFormatName: "yuvs",
            maxFPS: 60,
            minFPS: 60
        )
        let movedCard = VideoDeviceOption(
            id: "0x021000000fd9007b",
            localizedName: "Elgato Cam Link 4K",
            manufacturer: "Elgato",
            isExternal: true,
            connectionKind: .usbCapture,
            usbLink: USBLinkInfo.from(rawSpeed: 3),
            formats: [fmt]
        )
        let newPortCardAudio = AudioDeviceOption(
            id: "AppleUSBAudioEngine:Elgato:Cam Link 4K:0x02100000:2",
            localizedName: "Cam Link 4K",
            manufacturer: "Elgato"
        )
        let usbMic = AudioDeviceOption(
            id: "AppleUSBAudioEngine:Blue:Yeti Stereo Microphone:0x02200000:1",
            localizedName: "Yeti Stereo Microphone",
            manufacturer: "Blue"
        )
        let oldPortCardAudioID = "AppleUSBAudioEngine:Elgato:Cam Link 4K:0x14200000:2"

        let engine = CaptureEngine()
        engine.applyDiscoveredDevices(
            video: [movedCard],
            audio: [usbMic, newPortCardAudio],
            presentVideoIDs: [movedCard.id],
            presentAudioIDs: [usbMic.id, newPortCardAudio.id],
            autoSelectIfNeeded: false
        )

        // 1. Moved port: saved audio UID references the old USB port -> falls back to card's matched audio on the new port.
        engine.selectVideoDevice(
            id: movedCard.id,
            formatID: fmt.id,
            overrideAudio: true,
            audioDeviceID: oldPortCardAudioID
        )
        #expect(engine.selectedVideoDeviceID == movedCard.id)
        #expect(engine.selectedAudioDeviceID == newPortCardAudio.id)
        #expect(engine.userSelectedNoAudio == false)

        // 2. Same port / existing explicit audio device: exact saved audio UID is preserved.
        engine.selectVideoDevice(
            id: movedCard.id,
            formatID: fmt.id,
            overrideAudio: true,
            audioDeviceID: usbMic.id
        )
        #expect(engine.selectedAudioDeviceID == usbMic.id)
        #expect(engine.userSelectedNoAudio == false)

        // 3. Explicit None saved in preset: stays None and never auto-pairs.
        engine.selectVideoDevice(
            id: movedCard.id,
            formatID: fmt.id,
            overrideAudio: true,
            audioDeviceID: nil
        )
        #expect(engine.selectedAudioDeviceID == nil)
        #expect(engine.userSelectedNoAudio == true)
    }

    @Test("Freeze-frame clears lastRenderedPixelBuffer and swaps to an off-pool copy")
    func freezeFrameReleasesCapturePoolReference() async throws {
        let attrs: [CFString: Any] = [
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        var bufOut: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &bufOut) == kCVReturnSuccess)
        let poolBuffer = try #require(bufOut)
        let originalID = ObjectIdentifier(poolBuffer)

        let session = AVCaptureSession()
        let delegate = VideoSampleDelegate(
            session: session,
            renderer: nil,
            latencyTracker: LatencyTracker(),
            recordingManager: RecordingManager()
        )
        delegate.seedLastRenderedPixelBufferForTesting(poolBuffer)
        #expect(delegate.hasLastRenderedPixelBuffer)

        delegate.setFrozen(true)
        #expect(!delegate.hasLastRenderedPixelBuffer)
        await delegate.drainSnapshotQueue()

        #expect(!delegate.hasLastRenderedPixelBuffer)
        let frozenID = delegate.frozenPixelBufferIdentity
        #expect(frozenID != nil)
        #expect(frozenID != originalID)
    }

    @Test("Frozen frame skips late mailbox frames popped during drainLatestRenderFrame")
    func frozenFrameSkipsLateMailboxDrain() throws {
        let attrs: [CFString: Any] = [
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        var bufA: CVPixelBuffer?
        var bufB: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &bufA) == kCVReturnSuccess)
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &bufB) == kCVReturnSuccess)
        let frameA = try #require(bufA)
        let frameB = try #require(bufB)

        let delegate = VideoSampleDelegate(
            session: AVCaptureSession(),
            renderer: nil,
            latencyTracker: LatencyTracker(),
            recordingManager: RecordingManager()
        )
        delegate.seedLastRenderedPixelBufferForTesting(frameA)
        delegate.setFrozen(true)
        delegate.enqueueAndDrainForTesting(frameB)

        #expect(!delegate.hasLastRenderedPixelBuffer)
        #expect(delegate.frozenPixelBufferIdentity == ObjectIdentifier(frameA))
    }

    @Test("The reason for a missing picture outlives its notification")
    @MainActor
    func captureFailureStaysKnown() throws {
        let engine = CaptureEngine()
        engine.postNotice("A preset is missing", source: .effects, severity: .error)
        #expect(engine.captureFailureMessage == nil)
        engine.postNotice("Capture setup failed", source: .capture, severity: .error)
        let id = try #require(engine.notices.first { $0.source == .capture }?.id)
        engine.hideIgnoredNotice(id: id)
        #expect(engine.captureFailureMessage == "Capture setup failed")
        engine.clearNotices(for: .capture)
        #expect(engine.captureFailureMessage == nil)
    }

    @Test("An ignored notification leaves after 8.5 seconds; pointing at it or hiding the app stops the wait")
    func noticeTimer() {
        /// Seconds of `isHovered`/`isVisible` until the timer runs out, or nil.
        func wait(_ timer: inout NoticeTimer, upTo limit: Double, isHeld: Bool = false, isVisible: Bool = true) -> Double? {
            var elapsed = 0.0
            while elapsed < limit {
                elapsed += NoticeTimer.tick
                if timer.advance(isHeld: isHeld, isVisible: isVisible) { return elapsed }
            }
            return nil
        }
        var timer = NoticeTimer()
        #expect(wait(&timer, upTo: 20) == 8.5)

        timer = NoticeTimer()
        #expect(wait(&timer, upTo: 8) == nil)
        #expect(wait(&timer, upTo: 60, isVisible: false) == nil)
        #expect(wait(&timer, upTo: 20) == 0.5)

        timer = NoticeTimer()
        #expect(wait(&timer, upTo: 8) == nil)
        #expect(wait(&timer, upTo: 60, isHeld: true) == nil)
        #expect(wait(&timer, upTo: 20) == 8.5)
    }
}

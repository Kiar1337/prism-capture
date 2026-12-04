import CoreServices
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
}

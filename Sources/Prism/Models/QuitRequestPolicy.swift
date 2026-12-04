import AppKit
import CoreServices
import Darwin
import Foundation
import Security

/// Decides whether a Quit Apple Event is the App Intents daemon's idle-lease cleanup (see AUDIT R11)
/// rather than a quit the user or the system asked for.
enum QuitRequestPolicy {
    /// Executable names whose Quit we decline. Confirmed from the 2026-12-03 incident and repro.
    static let declinedSenderNames: Set<String> = ["linkd"]
    /// Only system binaries qualify; a user-writable binary named "linkd" must never qualify.
    static let systemPathPrefixes = ["/usr/libexec/", "/System/"]

    static func shouldDecline(
        eventClass: AEEventClass,
        eventID: AEEventID,
        senderExecutablePath: String?,
        senderIsAppleLinkd: Bool,
        hasQuitReason: Bool,
        userHasActivatedApp: Bool
    ) -> Bool {
        guard eventClass == AEEventClass(kCoreEventClass),
              eventID == AEEventID(kAEQuitApplication),
              !hasQuitReason,
              userHasActivatedApp,
              senderIsAppleLinkd,
              let path = senderExecutablePath,
              systemPathPrefixes.contains(where: { path.hasPrefix($0) }) else {
            return false
        }
        let executableName = (path as NSString).lastPathComponent
        return declinedSenderNames.contains(executableName)
    }

    @MainActor
    static func currentQuitRequest() -> (
        eventClass: AEEventClass,
        eventID: AEEventID,
        senderPID: pid_t?,
        senderPath: String?,
        senderIsAppleLinkd: Bool,
        hasQuitReason: Bool
    )? {
        guard let event = NSAppleEventManager.shared().currentAppleEvent else {
            return nil
        }

        let eventClass = event.eventClass
        let eventID = event.eventID
        let senderPID: pid_t? = event.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr)).map {
            pid_t($0.int32Value)
        }
        let senderPath = senderPID.flatMap(resolveExecutablePath(pid:))
        let auditTokenData = event.attributeDescriptor(forKeyword: AEKeyword(keySenderAuditTokenAttr))?.data
        let isAppleLinkd = verifyAppleLinkdSignature(auditTokenData: auditTokenData, pid: senderPID)
        let hasQuitReason = event.paramDescriptor(forKeyword: AEKeyword(kAEQuitReason)) != nil

        return (
            eventClass: eventClass,
            eventID: eventID,
            senderPID: senderPID,
            senderPath: senderPath,
            senderIsAppleLinkd: isAppleLinkd,
            hasQuitReason: hasQuitReason
        )
    }

    private static func resolveExecutablePath(pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        // PROC_PIDPATHINFO_MAXSIZE is defined as (4 * MAXPATHLEN) in <sys/proc_info.h>.
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        let bytes = buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func verifyAppleLinkdSignature(auditTokenData: Data?, pid: pid_t?) -> Bool {
        var attributes: [CFString: Any] = [:]
        if let auditTokenData, !auditTokenData.isEmpty {
            attributes[kSecGuestAttributeAudit] = auditTokenData as CFData
        } else if let pid, pid > 0 {
            attributes[kSecGuestAttributePid] = NSNumber(value: pid)
        } else {
            return false
        }

        var guestCode: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, SecCSFlags(), &guestCode) == errSecSuccess,
              let code = guestCode else {
            return false
        }

        var requirement: SecRequirement?
        let reqString = #"identifier "com.apple.linkd" and anchor apple"# as CFString
        guard SecRequirementCreateWithString(reqString, SecCSFlags(), &requirement) == errSecSuccess,
              let requirement else {
            return false
        }

        return SecCodeCheckValidity(code, SecCSFlags(), requirement) == errSecSuccess
    }
}

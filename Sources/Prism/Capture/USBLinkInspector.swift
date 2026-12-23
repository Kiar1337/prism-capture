import Foundation
import IOKit
import IOKit.usb

public struct USBLinkInfo: Hashable, Sendable {
    public enum SpeedTier: Int, Sendable, Comparable {
        case unknown = -1
        case low = 0         // 1.5 Mbps
        case full = 1        // 12 Mbps
        case high = 2        // 480 Mbps (USB 2.0)
        case superSpeed = 3  // 5 Gbps (USB 3.0 / 3.2 Gen 1)
        case superSpeedPlus10 = 4 // 10 Gbps (USB 3.1 / 3.2 Gen 2)
        case superSpeedPlus20 = 5 // 20 Gbps (USB 3.2 Gen 2x2)
        case usb4 = 6             // 40 Gbps (USB4 / Thunderbolt)

        public static func < (lhs: SpeedTier, rhs: SpeedTier) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    public let speedTier: SpeedTier
    public let label: String
    public let isBottleneckedFor1080p60: Bool

    /// Practical sustained UVC payload ceiling in Mbps for this negotiated USB link tier.
    public var usablePayloadMbps: Double {
        switch speedTier {
        case .low: return 1.0
        case .full: return 8.0
        case .high: return 320.0
        case .superSpeed: return 3200.0
        case .superSpeedPlus10: return 6400.0
        case .superSpeedPlus20: return 12800.0
        case .usb4: return 24000.0
        case .unknown: return 3200.0
        }
    }

    public static func from(rawSpeed: Int) -> USBLinkInfo {
        switch rawSpeed {
        case 0:
            return USBLinkInfo(speedTier: .low, label: "USB 1.0 • 1.5 Mbps", isBottleneckedFor1080p60: true)
        case 1:
            return USBLinkInfo(speedTier: .full, label: "USB 1.1 • 12 Mbps", isBottleneckedFor1080p60: true)
        case 2:
            return USBLinkInfo(speedTier: .high, label: "USB 2.0 • 480 Mbps", isBottleneckedFor1080p60: true)
        case 3:
            return USBLinkInfo(speedTier: .superSpeed, label: "USB 3.0 • 5 Gbps", isBottleneckedFor1080p60: false)
        case 4:
            return USBLinkInfo(speedTier: .superSpeedPlus10, label: "USB 3.1 • 10 Gbps", isBottleneckedFor1080p60: false)
        case 5:
            return USBLinkInfo(speedTier: .superSpeedPlus20, label: "USB 3.2 • 20 Gbps", isBottleneckedFor1080p60: false)
        case 6:
            return USBLinkInfo(speedTier: .usb4, label: "USB4 • 40 Gbps", isBottleneckedFor1080p60: false)
        default:
            return USBLinkInfo(speedTier: .unknown, label: "USB Speed Unknown", isBottleneckedFor1080p60: false)
        }
    }
}

public enum USBLinkInspector {
    public struct ParsedUniqueID: Equatable, Sendable {
        public let locationID: UInt32
        public let vendorID: UInt16
        public let productID: UInt16
    }

    /// macOS UVC AVCaptureDevice.uniqueID encodes `0x<locationID><4-hex-vid><4-hex-pid>`. The number is
    /// not zero-padded, so a card at location `0x02100000` reports 15 digits instead of 16.
    public static func parseAVCaptureUniqueID(_ uniqueID: String) -> ParsedUniqueID? {
        let hasPrefix = uniqueID.hasPrefix("0x") || uniqueID.hasPrefix("0X")
        let hex = hasPrefix ? String(uniqueID.dropFirst(2)) : uniqueID
        // At least one location digit must precede the 8 VID/PID digits. Without the prefix, only the
        // full width counts, so an unrelated hex-looking name is never taken for a USB ID.
        guard hasPrefix ? (9...16).contains(hex.count) : hex.count == 16,
              hex.allSatisfy(\.isHexDigit),
              let value = UInt64(hex, radix: 16) else {
            return nil
        }
        let locationID = UInt32((value >> 32) & 0xFFFF_FFFF)
        let vendorID = UInt16((value >> 16) & 0xFFFF)
        let productID = UInt16(value & 0xFFFF)
        return ParsedUniqueID(locationID: locationID, vendorID: vendorID, productID: productID)
    }

    /// Queries IOKit's IOUSBHostDevice registry to find the negotiated USB link speed for an external capture device.
    public static func inspectLinkSpeed(uniqueID: String, localizedName: String) -> USBLinkInfo? {
        let parsed = parseAVCaptureUniqueID(uniqueID)
        let matching = IOServiceMatching("IOUSBHostDevice")
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        var vidPidMatch: USBLinkInfo?
        var exactNameMatch: USBLinkInfo?
        var substringMatch: USBLinkInfo?
        var ambiguousSubstring = false
        var service = IOIteratorNext(iterator)

        while service != 0 {
            defer {
                IOObjectRelease(service)
                service = IOIteratorNext(iterator)
            }

            var propsRef: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(service, &propsRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let props = propsRef?.takeRetainedValue() as? [String: Any] else {
                continue
            }

            guard let rawSpeed = (props["USBSpeed"] as? NSNumber)?.intValue
                    ?? (props["UsbDeviceSpeed"] as? NSNumber)?.intValue else {
                continue
            }

            let regLocation = (props["locationID"] as? NSNumber)?.uint32Value
            let regVendor = (props["idVendor"] as? NSNumber)?.uint16Value
            let regProduct = (props["idProduct"] as? NSNumber)?.uint16Value
            let regName = (props["USB Product Name"] as? String) ?? ""

            if let parsed,
               let regLocation, regLocation == parsed.locationID {
                return USBLinkInfo.from(rawSpeed: rawSpeed)
            }

            if let parsed,
               let regVendor, let regProduct,
               regVendor == parsed.vendorID, regProduct == parsed.productID {
                if vidPidMatch == nil {
                    vidPidMatch = USBLinkInfo.from(rawSpeed: rawSpeed)
                }
            } else if !regName.isEmpty && localizedName.caseInsensitiveCompare(regName) == .orderedSame {
                if exactNameMatch == nil {
                    exactNameMatch = USBLinkInfo.from(rawSpeed: rawSpeed)
                }
            } else if !regName.isEmpty && localizedName.localizedCaseInsensitiveContains(regName) {
                if substringMatch == nil {
                    substringMatch = USBLinkInfo.from(rawSpeed: rawSpeed)
                } else {
                    ambiguousSubstring = true
                }
            }
        }

        return vidPidMatch ?? exactNameMatch ?? (ambiguousSubstring ? nil : substringMatch)
    }
}

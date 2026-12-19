@preconcurrency import AVFoundation
import Foundation

/// Discovers connected video/audio capture devices and caches off-main-thread
/// IOKit USB link speed inspections so `CaptureEngine` stays focused on session orchestration.
@MainActor
final class CaptureDeviceDiscovery {
    struct Snapshot {
        let videoDevices: [VideoDeviceOption]
        let audioDevices: [AudioDeviceOption]
    }

    private(set) var rawVideoDevices: [String: AVCaptureDevice] = [:]
    private(set) var rawAudioDevices: [String: AVCaptureDevice] = [:]
    /// Cached IOKit USB link info keyed by `AVCaptureDevice.uniqueID` (which encodes locationID + VID/PID).
    private var usbLinkCache: [String: USBLinkInfo] = [:]
    private var usbInspectionTask: Task<Void, Never>?

    /// Awaits any in-flight off-main-thread IOKit USB link inspection.
    func awaitPendingUSBInspection() async {
        await usbInspectionTask?.value
    }

    /// Queries connected video/audio devices, prunes disconnected entries from `usbLinkCache`,
    /// and inspects any newly-seen external devices off the main thread.
    func discover(
        extractFormats: (AVCaptureDevice) -> [VideoFormatOption],
        onUSBLinksUpdated: @escaping @MainActor ([String: USBLinkInfo]) -> Void
    ) -> Snapshot {
        let videoDiscovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.external, .builtInWideAngleCamera, .continuityCamera],
            mediaType: .video,
            position: .unspecified
        )

        let audioDiscovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        )

        var newRawVideo: [String: AVCaptureDevice] = [:]
        var uncachedExternal: [(id: String, name: String)] = []
        let mappedVideo: [VideoDeviceOption] = VideoDeviceOption.sortedForLauncher(
            videoDiscovery.devices.map { device in
                newRawVideo[device.uniqueID] = device
                let isContinuity = Self.isContinuityCameraDevice(device)
                let isVirtual = !isContinuity && (
                    device.localizedName.localizedCaseInsensitiveContains("virtual")
                        || device.manufacturer.localizedCaseInsensitiveContains("obs")
                        || device.manufacturer.localizedCaseInsensitiveContains("virtual")
                )
                let isExt = device.deviceType == .external && !isContinuity && !isVirtual
                let usbLink = isExt ? usbLinkCache[device.uniqueID] : nil
                if isExt, usbLink == nil {
                    uncachedExternal.append((id: device.uniqueID, name: device.localizedName))
                }
                let connectionKind: VideoConnectionKind
                if isContinuity {
                    connectionKind = .continuityCamera
                } else if isVirtual {
                    connectionKind = .virtualCamera
                } else if usbLink != nil {
                    connectionKind = .usbCapture
                } else if device.deviceType == .builtInWideAngleCamera {
                    connectionKind = .builtInCamera
                } else {
                    connectionKind = isExt ? .externalOther : .builtInCamera
                }
                return VideoDeviceOption(
                    id: device.uniqueID,
                    localizedName: device.localizedName,
                    manufacturer: device.manufacturer,
                    isExternal: isExt,
                    connectionKind: connectionKind,
                    usbLink: usbLink,
                    formats: extractFormats(device)
                )
            }
        )

        // Prune disconnected devices from the USB link cache.
        let connectedIDs = Set(newRawVideo.keys)
        usbLinkCache = usbLinkCache.filter { connectedIDs.contains($0.key) }

        var newRawAudio: [String: AVCaptureDevice] = [:]
        let mappedAudio: [AudioDeviceOption] = audioDiscovery.devices.map { device in
            newRawAudio[device.uniqueID] = device
            return AudioDeviceOption(
                id: device.uniqueID,
                localizedName: device.localizedName,
                manufacturer: device.manufacturer
            )
        }

        self.rawVideoDevices = newRawVideo
        self.rawAudioDevices = newRawAudio

        // Inspect newly-seen external devices via IOKit off the main thread.
        usbInspectionTask?.cancel()
        if !uncachedExternal.isEmpty {
            let pending = uncachedExternal
            usbInspectionTask = Task { @MainActor [weak self] in
                let discovered: [(id: String, link: USBLinkInfo?)] = await Task.detached(priority: .utility) {
                    pending.map { item in
                        (item.id, USBLinkInspector.inspectLinkSpeed(uniqueID: item.id, localizedName: item.name))
                    }
                }.value
                guard !Task.isCancelled, let self else { return }
                var updated = false
                for entry in discovered {
                    if let link = entry.link {
                        self.usbLinkCache[entry.id] = link
                        updated = true
                    }
                }
                guard updated else { return }
                onUSBLinksUpdated(self.usbLinkCache)
            }
        } else {
            usbInspectionTask = nil
        }

        return Snapshot(videoDevices: mappedVideo, audioDevices: mappedAudio)
    }

    private static func isContinuityCameraDevice(_ device: AVCaptureDevice) -> Bool {
        if device.deviceType == .continuityCamera || device.isContinuityCamera {
            return true
        }
        let lowerName = device.localizedName.lowercased()
        let lowerModel = device.modelID.lowercased()
        return lowerName.contains("iphone")
            || lowerName.contains("ipad")
            || lowerName.contains("continuity")
            || lowerModel.contains("iphone")
            || lowerModel.contains("ipad")
            || lowerModel.contains("continuity")
    }

    static func applyingUSBLinks(
        _ links: [String: USBLinkInfo],
        to devices: [VideoDeviceOption]
    ) -> [VideoDeviceOption] {
        VideoDeviceOption.sortedForLauncher(devices.map { option in
            guard let link = links[option.id], option.usbLink != link else {
                return option
            }
            let kind: VideoConnectionKind = (option.connectionKind == .externalOther) ? .usbCapture : option.connectionKind
            return VideoDeviceOption(
                id: option.id,
                localizedName: option.localizedName,
                manufacturer: option.manufacturer,
                isExternal: option.isExternal,
                connectionKind: kind,
                usbLink: link,
                formats: option.formats
            )
        })
    }
}

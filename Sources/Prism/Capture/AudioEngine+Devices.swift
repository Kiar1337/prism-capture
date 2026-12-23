import CoreAudio
import Foundation
import os

extension AudioEngine {
    // MARK: - CoreAudio Route Listeners

    func handleDefaultOutputChanged() {
        let callback = onOutputConfigurationChanged
        callback?()

        engineState.withLock { state in
            if state.shouldBeRunning && state.selectedOutputDeviceUID == nil {
                let newDefault = Self.defaultOutputDeviceID() ?? AudioDeviceID(kAudioObjectUnknown)
                if newDefault != state.activeOutputDeviceID || state.audioEngine?.isRunning != true {
                    let newName = Self.stringProperty(selector: kAudioObjectPropertyName, on: newDefault) ?? "unknown"
                    PrismLog.audio.info("Default audio output route changed to \(newName, privacy: .private); rebuilding")
                    ringBuffer.clear()
                    resetAdaptiveAudioLatencyLocked(&state)
                    state.startupRetryCount = 0
                    resetRebuildBackoffLocked(&state)
                    scheduleRebuildLocked(&state, delayMs: 80)
                }
            }
        }
    }

    func handleAudioDevicesChanged() {
        let callback = onOutputConfigurationChanged
        callback?()

        engineState.withLock { state in
            if state.shouldBeRunning, let uid = state.selectedOutputDeviceUID, Self.deviceID(forUID: uid) == nil {
                PrismLog.audio.warning("Selected audio output device disconnected; falling back to system default")
                state.selectedOutputDeviceUID = nil
                ringBuffer.clear()
                resetAdaptiveAudioLatencyLocked(&state)
                state.startupRetryCount = 0
                resetRebuildBackoffLocked(&state)
                scheduleRebuildLocked(&state, delayMs: 80)
            }
        }
    }

    func installSystemAudioListeners() {
        var defaultAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let defaultBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleDefaultOutputChanged()
        }
        if AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultAddr,
            engineQueue,
            defaultBlock
        ) == noErr {
            engineState.withLock { $0.defaultOutputListenerBlock = defaultBlock }
        }

        var devicesAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let devicesBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleAudioDevicesChanged()
        }
        if AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &devicesAddr,
            engineQueue,
            devicesBlock
        ) == noErr {
            engineState.withLock { $0.devicesListenerBlock = devicesBlock }
        }
    }

    func removeSystemAudioListeners() {
        let (defaultBlock, devicesBlock) = engineState.withLock { state -> (AudioObjectPropertyListenerBlock?, AudioObjectPropertyListenerBlock?) in
            let d = state.defaultOutputListenerBlock
            let v = state.devicesListenerBlock
            state.defaultOutputListenerBlock = nil
            state.devicesListenerBlock = nil
            return (d, v)
        }
        if let block = defaultBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                engineQueue,
                block
            )
        }
        if let block = devicesBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDevices,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                engineQueue,
                block
            )
        }
    }

    // MARK: - CoreAudio Output Enumeration

    public static func availableOutputDevices() -> [AudioOutputDeviceOption] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &size
        ) == noErr, size >= UInt32(MemoryLayout<AudioDeviceID>.size) else {
            return []
        }

        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        guard count > 0 else { return [] }
        var querySize = UInt32(count * MemoryLayout<AudioDeviceID>.size)
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        let status = deviceIDs.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return kAudioHardwareUnspecifiedError }
            return AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                0,
                nil,
                &querySize,
                base
            )
        }
        guard status == noErr else { return [] }
        let actualCount = min(count, Int(querySize) / MemoryLayout<AudioDeviceID>.size)

        return deviceIDs.prefix(actualCount).compactMap { devID in
            guard outputChannelCount(for: devID) > 0,
                  let uid = stringProperty(selector: kAudioDevicePropertyDeviceUID, on: devID),
                  let name = stringProperty(selector: kAudioObjectPropertyName, on: devID) else {
                return nil
            }
            return AudioOutputDeviceOption(
                id: uid,
                deviceID: devID,
                localizedName: name,
                isBluetooth: isBluetoothDevice(devID)
            )
        }
    }

    public static func defaultOutputDeviceName() -> String {
        guard let devID = defaultOutputDeviceID(),
              let name = stringProperty(selector: kAudioObjectPropertyName, on: devID) else {
            return "System Default"
        }
        return name
    }

    static func defaultOutputDeviceID() -> AudioDeviceID? {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    static func deviceID(forUID uid: String) -> AudioDeviceID? {
        availableOutputDevices().first(where: { $0.id == uid })?.deviceID
    }

    private static func outputChannelCount(for deviceID: AudioDeviceID) -> Int {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioBufferList>.size) else {
            return 0
        }
        let rawBuffer = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawBuffer.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, rawBuffer) == noErr else {
            return 0
        }
        let ablPtr = rawBuffer.assumingMemoryBound(to: AudioBufferList.self)
        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func stringProperty(
        selector: AudioObjectPropertySelector,
        on deviceID: AudioDeviceID
    ) -> String? {
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &cfStr)
        guard status == noErr, let value = cfStr?.takeRetainedValue() else { return nil }
        return value as String
    }

    private static func isBluetoothDevice(_ deviceID: AudioDeviceID) -> Bool {
        var transportType: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transportType)
        guard status == noErr else { return false }
        return transportType == kAudioDeviceTransportTypeBluetooth
            || transportType == kAudioDeviceTransportTypeBluetoothLE
    }
}

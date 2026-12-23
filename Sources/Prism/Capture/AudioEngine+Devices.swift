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

    static func deviceID(forInputUID uid: String) -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfUID = uid as CFString
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafeMutablePointer(to: &cfUID) {
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &addr, UInt32(MemoryLayout<CFString>.size), $0, &size, &deviceID
            )
        }
        return status == noErr && deviceID != kAudioObjectUnknown ? deviceID : nil
    }

    // MARK: - Device Buffer Size

    /// Sound pieces requested from the output (played) and the capture card (delivered), at 48 kHz.
    static let preferredOutputFrames = 128
    static let preferredCaptureFrames = 256

    /// Keeps the requested duration the same at higher sample rates and stays inside the device's range.
    static func bufferFrames(preferred: Int, sampleRate: Double, allowed: ClosedRange<Int>) -> Int {
        min(max(max(preferred, 1) * rateScale(sampleRate), allowed.lowerBound), allowed.upperBound)
    }

    /// 1 at 44.1/48 kHz, 2 at 88.2/96 kHz, 4 at 176.4/192 kHz, 8 at 352.8/384 kHz and above.
    static func rateScale(_ sampleRate: Double) -> Int {
        guard sampleRate.isFinite else { return 1 }
        var scale = 1
        while scale < 8, 48_000.0 * Double(scale) * 1.5 < sampleRate {
            scale *= 2
        }
        return scale
    }

    /// Asks CoreAudio for smaller buffers than its default 512 frames. The size belongs to this
    /// process only (other apps keep theirs); a device that refuses keeps its current size.
    static func requestSmallBuffers(on deviceID: AudioDeviceID, preferred: Int) {
        func read<T>(_ selector: AudioObjectPropertySelector, _ value: T) -> T? {
            var addr = AudioObjectPropertyAddress(
                mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
            )
            var out = value
            var size = UInt32(MemoryLayout<T>.size)
            let status = withUnsafeMutablePointer(to: &out) {
                AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, $0)
            }
            return status == noErr ? out : nil
        }
        guard let current = read(kAudioDevicePropertyBufferFrameSize, UInt32(0)),
              let range = read(kAudioDevicePropertyBufferFrameSizeRange, AudioValueRange()),
              range.mMinimum >= 1, range.mMaximum >= range.mMinimum, range.mMaximum <= 1_048_576 else {
            return
        }
        let rate = read(kAudioDevicePropertyNominalSampleRate, Float64(0)) ?? 48_000
        let wanted = bufferFrames(
            preferred: preferred,
            sampleRate: rate,
            allowed: Int(range.mMinimum)...Int(range.mMaximum)
        )
        // Never raise a device's own smaller size at 48 kHz; at higher rates the same length needs more frames.
        guard wanted < Int(current) || (rateScale(rate) > 1 && wanted != Int(current)) else { return }
        var frames = UInt32(wanted)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectSetPropertyData(
            deviceID, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &frames
        )
        if status != noErr {
            PrismLog.audio.info("Audio device kept its \(current)-frame buffer (status \(status))")
        }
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

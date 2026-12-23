@preconcurrency import AVFoundation
import CoreAudio
import CoreMedia
import Foundation

extension AudioEngine {
    // MARK: - Clock Retiming & Sample Ingestion

    private func retimeSampleBufferToVideoClock(_ sampleBuffer: CMSampleBuffer) -> CMSampleBuffer {
        let (srcSession, dstSession) = routingState.withLock { ($0.sourceAudioSession.value, $0.targetVideoSession.value) }
        guard let srcClock = srcSession?.synchronizationClock,
              let dstClock = dstSession?.synchronizationClock,
              srcClock !== dstClock else {
            return sampleBuffer
        }
        let origPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard origPTS.isValid, origPTS.isNumeric else { return sampleBuffer }
        let convertedPTS = CMSyncConvertTime(origPTS, from: srcClock, to: dstClock)
        guard convertedPTS.isValid, convertedPTS.isNumeric else { return sampleBuffer }
        let offset = CMTimeSubtract(convertedPTS, origPTS)
        if offset == .zero { return sampleBuffer }

        // Shift every timing entry by the same offset and keep its per-sample duration. (A single
        // entry carrying the whole buffer's duration would be applied to each sample, making a
        // 1024-frame buffer 1024x too long.)
        var entryCount: CMItemCount = 0
        guard CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: 0, arrayToFill: nil, entriesNeededOut: &entryCount) == noErr,
              entryCount > 0 else {
            return sampleBuffer
        }
        var timings = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: entryCount)
        guard CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: entryCount, arrayToFill: &timings, entriesNeededOut: &entryCount) == noErr else {
            return sampleBuffer
        }
        for i in timings.indices {
            if timings[i].presentationTimeStamp.isValid {
                timings[i].presentationTimeStamp = CMTimeAdd(timings[i].presentationTimeStamp, offset)
            }
            if timings[i].decodeTimeStamp.isValid {
                timings[i].decodeTimeStamp = CMTimeAdd(timings[i].decodeTimeStamp, offset)
            }
        }
        var retimed: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sampleBuffer,
            sampleTimingEntryCount: entryCount,
            sampleTimingArray: &timings,
            sampleBufferOut: &retimed
        )
        return (status == noErr ? retimed : nil) ?? sampleBuffer
    }

    public func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard isAcceptingInput else { return }

        let (rec, replay) = routingState.withLock { ($0.recordingManager, $0.replayBufferManager) }
        let needsRec = rec?.isRecordingActive == true
        let needsReplay = replay?.isArmed == true
        if needsRec || needsReplay {
            let syncedBuffer = retimeSampleBufferToVideoClock(sampleBuffer)
            if needsRec {
                rec?.appendAudioSampleBuffer(syncedBuffer)
            }
            if needsReplay {
                replay?.appendAudioSampleBuffer(syncedBuffer)
            }
        }

        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return
        }

        let asbd = asbdPtr.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM else { return }

        let validRate = (asbd.mSampleRate.isFinite && asbd.mSampleRate >= 8000 && asbd.mSampleRate <= 384000)
            ? asbd.mSampleRate
            : 48000
        startIfNeeded(sampleRate: validRate)

        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frameCount > 0 else { return }

        let hostClock = CMClockGetHostTimeClock()
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let sourceClock = routingState.withLock { $0.sourceAudioSession.value }?.synchronizationClock ?? hostClock
        let captureHostSeconds = CMSyncConvertTime(pts, from: sourceClock, to: hostClock).seconds

        var bufferListSizeNeeded = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &bufferListSizeNeeded,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard bufferListSizeNeeded >= MemoryLayout<AudioBufferList>.size else { return }

        let ablSize = bufferListSizeNeeded
        let boxedSample = UncheckedSendableBox(sampleBuffer)
        captureScratch.withLock { scratch in
            if scratch.ablStorage.count < ablSize {
                scratch.ablStorage = [UInt8](repeating: 0, count: ablSize)
            }

            var blockBuffer: CMBlockBuffer?
            let status: OSStatus = scratch.ablStorage.withUnsafeMutableBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return -1 }
                let ablPtr = base.assumingMemoryBound(to: AudioBufferList.self)
                return CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
                    boxedSample.value,
                    bufferListSizeNeededOut: nil,
                    bufferListOut: ablPtr,
                    bufferListSize: ablSize,
                    blockBufferAllocator: kCFAllocatorDefault,
                    blockBufferMemoryAllocator: kCFAllocatorDefault,
                    flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
                    blockBufferOut: &blockBuffer
                )
            }
            guard status == noErr else { return }

            let converted = withExtendedLifetime(blockBuffer) {
                scratch.ablStorage.withUnsafeMutableBytes { rawBuf -> Bool in
                    guard let base = rawBuf.baseAddress else { return false }
                    let abl = UnsafeMutableAudioBufferListPointer(base.assumingMemoryBound(to: AudioBufferList.self))
                    return Self.convertPCMToStereoFloat(
                        abl: abl,
                        asbd: asbd,
                        frameCount: frameCount,
                        into: &scratch.scratchStereo
                    )
                }
            }

            guard converted else { return }

            scratch.scratchStereo.withUnsafeBufferPointer { ptr in
                if let base = ptr.baseAddress {
                    ringBuffer.noteCapture(hostSeconds: captureHostSeconds, sampleRate: validRate)
                    ringBuffer.writeInterleavedStereo(from: base, frameCount: frameCount)
                }
            }
        }
    }

    // MARK: - PCM Format Conversion

    /// Converts little-endian linear PCM (`Float32`, `Int16`, packed/container `Int24`, or `Int32`)
    /// from an `AudioBufferList` into interleaved stereo `Float` samples in `[-1, 1]`.
    public static func convertPCMToStereoFloat(
        abl: UnsafeMutableAudioBufferListPointer,
        asbd: AudioStreamBasicDescription,
        frameCount: Int,
        into destination: inout [Float]
    ) -> Bool {
        guard frameCount > 0,
              asbd.mFormatID == kAudioFormatLinearPCM,
              (asbd.mFormatFlags & kAudioFormatFlagIsBigEndian) == 0,
              !abl.isEmpty else {
            return false
        }

        let channels = Int(asbd.mChannelsPerFrame)
        guard channels >= 1 else { return false }

        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isSignedInt = (asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let isAlignedHigh = (asbd.mFormatFlags & kAudioFormatFlagIsAlignedHigh) != 0
        let bits = Int(asbd.mBitsPerChannel)

        guard let firstData = abl[0].mData else { return false }

        func ensureDestination() {
            let neededFloats = frameCount * 2
            if destination.count < neededFloats {
                destination = [Float](repeating: 0, count: neededFloats)
            }
        }

        if isNonInterleaved {
            let rightIdx = abl.count >= 2 ? 1 : 0
            guard let rightData = abl[rightIdx].mData else { return false }
            let bytesPerSample = max(bits / 8, 1)
            let (minBytesPerChannel, overflow) = frameCount.multipliedReportingOverflow(by: bytesPerSample)
            guard !overflow,
                  Int(abl[0].mDataByteSize) >= minBytesPerChannel,
                  Int(abl[rightIdx].mDataByteSize) >= minBytesPerChannel else {
                return false
            }

            if isFloat && bits == 32 {
                ensureDestination()
                convertNonInterleaved(firstData, rightData, as: Float.self, frameCount: frameCount, into: &destination) { $0 }
                return true
            } else if isSignedInt && bits == 16 {
                ensureDestination()
                let scale: Float = 1.0 / 32768.0
                convertNonInterleaved(firstData, rightData, as: Int16.self, frameCount: frameCount, into: &destination) {
                    Float($0) * scale
                }
                return true
            } else if isSignedInt && bits == 24 {
                let bytesPerFrame = Int(asbd.mBytesPerFrame)
                if bytesPerFrame == 3 || bytesPerFrame == 0 {
                    ensureDestination()
                    convertNonInterleavedInt24Packed(firstData, rightData, frameCount: frameCount, into: &destination)
                    return true
                } else if bytesPerFrame == 4 {
                    let (minBytes4, ov4) = frameCount.multipliedReportingOverflow(by: 4)
                    guard !ov4,
                          Int(abl[0].mDataByteSize) >= minBytes4,
                          Int(abl[rightIdx].mDataByteSize) >= minBytes4 else {
                        return false
                    }
                    ensureDestination()
                    convertNonInterleaved(firstData, rightData, as: Int32.self, frameCount: frameCount, into: &destination) {
                        decodeContainerInt24($0, alignedHigh: isAlignedHigh)
                    }
                    return true
                }
            } else if isSignedInt && bits == 32 {
                ensureDestination()
                let scale: Float = 1.0 / 2147483648.0
                convertNonInterleaved(firstData, rightData, as: Int32.self, frameCount: frameCount, into: &destination) {
                    Float($0) * scale
                }
                return true
            }
            return false
        }

        let bytesPerSampleContainer = max(bits / 8, 1)
        let (minFrameBytes, chOverflow) = bytesPerSampleContainer.multipliedReportingOverflow(by: channels)
        guard !chOverflow else { return false }
        let bytesPerFrame = max(Int(asbd.mBytesPerFrame), minFrameBytes)
        let (totalNeededBytes, byteOverflow) = frameCount.multipliedReportingOverflow(by: bytesPerFrame)
        guard !byteOverflow, Int(abl[0].mDataByteSize) >= totalNeededBytes else {
            return false
        }

        if isFloat && bits == 32 && bytesPerFrame == channels * 4 {
            ensureDestination()
            convertInterleaved(firstData, as: Float.self, channels: channels, frameCount: frameCount, into: &destination) { $0 }
            return true
        } else if isSignedInt && bits == 16 && bytesPerFrame == channels * 2 {
            ensureDestination()
            let scale: Float = 1.0 / 32768.0
            convertInterleaved(firstData, as: Int16.self, channels: channels, frameCount: frameCount, into: &destination) {
                Float($0) * scale
            }
            return true
        } else if isSignedInt && bits == 24 {
            if bytesPerFrame == channels * 3 {
                ensureDestination()
                convertInterleavedInt24Packed(firstData, channels: channels, frameCount: frameCount, into: &destination)
                return true
            } else if bytesPerFrame == channels * 4 {
                ensureDestination()
                convertInterleaved(firstData, as: Int32.self, channels: channels, frameCount: frameCount, into: &destination) {
                    decodeContainerInt24($0, alignedHigh: isAlignedHigh)
                }
                return true
            }
        } else if isSignedInt && bits == 32 && bytesPerFrame == channels * 4 {
            ensureDestination()
            let scale: Float = 1.0 / 2147483648.0
            convertInterleaved(firstData, as: Int32.self, channels: channels, frameCount: frameCount, into: &destination) {
                Float($0) * scale
            }
            return true
        }
        return false
    }

    @inline(__always)
    private static func decodePackedInt24(_ ptr: UnsafePointer<UInt8>, byteOffset: Int) -> Float {
        let low = Int32(ptr[byteOffset])
        let mid = Int32(ptr[byteOffset + 1]) << 8
        let high = Int32(Int8(bitPattern: ptr[byteOffset + 2])) << 16
        return Float(high | mid | low) * (1.0 / 8388608.0)
    }

    @inline(__always)
    private static func decodeContainerInt24(_ sample: Int32, alignedHigh: Bool) -> Float {
        if alignedHigh {
            return Float(sample) * (1.0 / 2147483648.0)
        }
        // Sign-extend low 24 bits before normalizing
        let extended = (sample << 8) >> 8
        return Float(extended) * (1.0 / 8388608.0)
    }

    @inline(__always)
    private static func convertNonInterleavedInt24Packed(
        _ leftData: UnsafeMutableRawPointer,
        _ rightData: UnsafeMutableRawPointer,
        frameCount: Int,
        into destination: inout [Float]
    ) {
        let lSrc = leftData.assumingMemoryBound(to: UInt8.self)
        let rSrc = rightData.assumingMemoryBound(to: UInt8.self)
        for i in 0..<frameCount {
            let offset = i * 3
            destination[i * 2] = decodePackedInt24(lSrc, byteOffset: offset)
            destination[i * 2 + 1] = decodePackedInt24(rSrc, byteOffset: offset)
        }
    }

    @inline(__always)
    private static func convertInterleavedInt24Packed(
        _ data: UnsafeMutableRawPointer,
        channels: Int,
        frameCount: Int,
        into destination: inout [Float]
    ) {
        let src = data.assumingMemoryBound(to: UInt8.self)
        let frameBytes = channels * 3
        if channels >= 2 {
            for i in 0..<frameCount {
                let base = i * frameBytes
                destination[i * 2] = decodePackedInt24(src, byteOffset: base)
                destination[i * 2 + 1] = decodePackedInt24(src, byteOffset: base + 3)
            }
        } else {
            for i in 0..<frameCount {
                let sample = decodePackedInt24(src, byteOffset: i * 3)
                destination[i * 2] = sample
                destination[i * 2 + 1] = sample
            }
        }
    }

    @inline(__always)
    private static func convertNonInterleaved<Sample>(
        _ leftData: UnsafeMutableRawPointer,
        _ rightData: UnsafeMutableRawPointer,
        as type: Sample.Type,
        frameCount: Int,
        into destination: inout [Float],
        toFloat: (Sample) -> Float
    ) {
        let lSrc = leftData.assumingMemoryBound(to: Sample.self)
        let rSrc = rightData.assumingMemoryBound(to: Sample.self)
        for i in 0..<frameCount {
            destination[i * 2] = toFloat(lSrc[i])
            destination[i * 2 + 1] = toFloat(rSrc[i])
        }
    }

    @inline(__always)
    private static func convertInterleaved<Sample>(
        _ data: UnsafeMutableRawPointer,
        as type: Sample.Type,
        channels: Int,
        frameCount: Int,
        into destination: inout [Float],
        toFloat: (Sample) -> Float
    ) {
        let src = data.assumingMemoryBound(to: Sample.self)
        if channels >= 2 {
            for i in 0..<frameCount {
                destination[i * 2] = toFloat(src[i * channels])
                destination[i * 2 + 1] = toFloat(src[i * channels + 1])
            }
        } else {
            for i in 0..<frameCount {
                let sample = toFloat(src[i])
                destination[i * 2] = sample
                destination[i * 2 + 1] = sample
            }
        }
    }
}

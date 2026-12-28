import AVFoundation
import CoreMedia
import Foundation
import os
import VideoToolbox

extension ReplayBufferManager {
    // MARK: - Video Segment Writer (writerQueue only)

    private static let tenBitFormats: Set<OSType> = [
        kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
        kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
        kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
        kCVPixelFormatType_ARGB2101010LEPacked,
        kCVPixelFormatType_64RGBAHalf
    ]

    private static func sourceFormat(of pixelBuffer: CVPixelBuffer) -> SourceVideoFormat {
        // CoreVideo's color attachment values are the same strings AVVideoSettings expects.
        func attachment(_ key: CFString) -> String? {
            CVBufferCopyAttachment(pixelBuffer, key, nil) as? String
        }
        let primaries = attachment(kCVImageBufferColorPrimariesKey)
        let transfer = attachment(kCVImageBufferTransferFunctionKey)
        let matrix = attachment(kCVImageBufferYCbCrMatrixKey)
        var colorProperties: [String: String]?
        if let primaries, let transfer, let matrix {
            colorProperties = [
                AVVideoColorPrimariesKey: primaries,
                AVVideoTransferFunctionKey: transfer,
                AVVideoYCbCrMatrixKey: matrix
            ]
        }
        return SourceVideoFormat(
            width: CVPixelBufferGetWidth(pixelBuffer),
            height: CVPixelBufferGetHeight(pixelBuffer),
            colorProperties: colorProperties,
            isTenBit: tenBitFormats.contains(CVPixelBufferGetPixelFormatType(pixelBuffer))
        )
    }

    func handleVideoSampleLocked(_ sampleBuffer: CMSampleBuffer, state: WriterState) {
        dispatchPrecondition(condition: .onQueue(writerQueue))
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid else { return }

        if state.sourceFormat == nil, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
            state.sourceFormat = Self.sourceFormat(of: pixelBuffer)
        }

        // Rotate before appending, so this frame is the next segment's first frame and the old
        // segment ends exactly where the new one starts (segments stay contiguous).
        if let seg = state.activeSegment,
           seg.writer.status == .writing, seg.startPTS.isValid,
           CMTimeGetSeconds(CMTimeSubtract(pts, seg.startPTS)) >= segmentDurationSeconds {
            rotateActiveSegmentLocked(boundary: pts, completion: nil, state: state)
        }

        if state.activeSegment == nil {
            activateNextSegmentLocked(state: state)
        }
        guard let seg = state.activeSegment, let videoSink = seg.videoSink else {
            if state.isPreparingSpare {
                noteDrop(.sparePreparing)
            }
            return
        }
        guard startSessionIfNeededLocked(seg, at: pts, state: state) else { return }

        if seg.lastVideoPTS.isValid, pts <= seg.lastVideoPTS {
            noteDrop(.nonMonotonicPTS)
            return
        }

        do {
            if try videoSink.appendImmediately(sampleBuffer) {
                state.consecutiveSegmentFailures = 0
                seg.lastVideoPTS = pts
                let duration = CMSampleBufferGetDuration(sampleBuffer)
                if duration.isValid, duration.isNumeric, duration > .zero {
                    seg.lastVideoDuration = duration
                }
                prepareSpareIfJoinIsNearLocked(pts: pts, state: state)
            } else {
                noteDrop(.encoderBackpressure)
            }
        } catch {
            cancelSegmentLocked(seg, state: state)
            recordSegmentFailureLocked(state: state)
        }
    }

    func handleProcessedVideoSampleLocked(
        source: CVPixelBuffer,
        pts: CMTime,
        duration: CMTime,
        renderer: MetalRenderer,
        ingressGeneration: UInt64,
        state: WriterState
    ) -> Bool {
        dispatchPrecondition(condition: .onQueue(writerQueue))
        guard pts.isValid else { return false }

        if let seg = state.activeSegment,
           seg.writer.status == .writing, seg.startPTS.isValid,
           CMTimeGetSeconds(CMTimeSubtract(pts, seg.startPTS)) >= segmentDurationSeconds {
            rotateActiveSegmentLocked(boundary: pts, completion: nil, state: state)
        }

        if state.activeSegment == nil {
            activateNextSegmentLocked(state: state)
        }
        guard let seg = state.activeSegment, let pixelSink = seg.pixelSink else {
            if state.isPreparingSpare {
                noteDrop(.sparePreparing)
            }
            return false
        }
        guard ensureWriterStartedLocked(seg, state: state) else { return false }

        let latestPTS = seg.lastSubmittedPTS.isValid ? seg.lastSubmittedPTS : seg.lastVideoPTS
        if latestPTS.isValid, pts <= latestPTS {
            noteDrop(.nonMonotonicPTS)
            return false
        }

        guard pixelSink.isReadyForImmediateAppend,
              let dstPixelBuffer = pixelSink.makePixelBuffer() else {
            noteDrop(.sinkNotReady)
            return false
        }

        guard renderer.isReadyForFirstFrame(source: source, destination: dstPixelBuffer, outputKind: .replay) else {
            return false
        }

        let boxedRendered = UncheckedSendableBox(dstPixelBuffer)
        let boxedSegment = UncheckedSendableBox(seg)
        let submitted = renderer.encodeOffscreenPixelBuffer(
            source: source,
            destination: dstPixelBuffer,
            presentationTime: pts,
            outputKind: .replay
        ) { [weak self] success in
            guard let self else { return }
            self.writerState.async { [weak self] state in
                guard let self else { return }
                let targetSegment = boxedSegment.value
                defer {
                    self.fastState.withLock { fast in
                        if fast.ingressGeneration == ingressGeneration {
                            fast.pendingVideoFrames = max(0, fast.pendingVideoFrames - 1)
                        }
                    }
                    targetSegment.inFlightGPUFrames = max(0, targetSegment.inFlightGPUFrames - 1)
                    if targetSegment.inFlightGPUFrames == 0,
                       targetSegment.pendingFinalization != nil,
                       !targetSegment.isCancelled {
                        self.finalizeSegmentLocked(targetSegment, state: state)
                    }
                }
                guard success else {
                    if targetSegment.generation == state.sessionGeneration,
                       self.fastState.withLock({ $0.isArmed }) {
                        self.noteDrop(.gpuFailed)
                    }
                    return
                }
                guard targetSegment.generation == state.sessionGeneration,
                      !targetSegment.isCancelled,
                      self.fastState.withLock({ $0.isArmed }),
                      targetSegment.writer.status == .writing,
                      let pSink = targetSegment.pixelSink else {
                    if targetSegment.generation == state.sessionGeneration,
                       self.fastState.withLock({ $0.isArmed }) {
                        self.noteDrop(.writerMismatch)
                    }
                    return
                }
                if let fin = targetSegment.pendingFinalization, pts >= fin.boundary {
                    self.noteDrop(.writerMismatch)
                    return
                }
                if targetSegment.lastVideoPTS.isValid, pts <= targetSegment.lastVideoPTS {
                    self.noteDrop(.nonMonotonicPTS)
                    return
                }
                do {
                    if try pSink.appendImmediately(boxedRendered.value, with: pts) {
                        state.consecutiveSegmentFailures = 0
                        targetSegment.lastVideoPTS = pts
                        if duration.isValid, duration.isNumeric, duration > .zero {
                            targetSegment.lastVideoDuration = duration
                        }
                        if targetSegment === state.activeSegment {
                            self.prepareSpareIfJoinIsNearLocked(pts: pts, state: state)
                        }
                    } else {
                        self.noteDrop(.encoderBackpressure)
                    }
                } catch {
                    self.cancelSegmentLocked(targetSegment, state: state)
                    self.recordSegmentFailureLocked(state: state)
                }
            }
        }
        if submitted {
            if !seg.startPTS.isValid {
                seg.writer.startSession(atSourceTime: pts)
                seg.startPTS = pts
                seg.lastVideoPTS = .invalid
                seg.lastSubmittedPTS = .invalid
            }
            seg.inFlightGPUFrames += 1
            seg.lastSubmittedPTS = pts
            if duration.isValid, duration.isNumeric, duration > .zero {
                seg.lastSubmittedDuration = duration
            }
            prepareSpareIfJoinIsNearLocked(pts: pts, state: state)
        } else {
            noteDrop(.gpuFailed)
        }
        return submitted
    }

    /// Ensures the segment's underlying `AVAssetWriter` is in `.writing` state (populating pools)
    /// without opening the media session until a frame is actually ready to submit.
    private func ensureWriterStartedLocked(_ seg: ActiveSegment, state: WriterState) -> Bool {
        dispatchPrecondition(condition: .onQueue(writerQueue))
        if seg.writer.status == .unknown {
            do {
                try AssetWriterBridge.start(seg.writer, errorDomain: "Prism.ReplayBuffer")
            } catch {
                cancelSegmentLocked(seg, state: state)
                recordSegmentFailureLocked(state: state)
                return false
            }
        }
        guard seg.writer.status == .writing else {
            cancelSegmentLocked(seg, state: state)
            recordSegmentFailureLocked(state: state)
            return false
        }
        return true
    }

    /// Starts the active segment's session on its first frame. A segment opened on this queue is
    /// started here; a prepared spare is already writing. Returns false if the frame must be dropped.
    private func startSessionIfNeededLocked(_ seg: ActiveSegment, at pts: CMTime, state: WriterState) -> Bool {
        dispatchPrecondition(condition: .onQueue(writerQueue))
        guard ensureWriterStartedLocked(seg, state: state) else { return false }
        if seg.startPTS.isValid {
            return true
        }
        seg.writer.startSession(atSourceTime: pts)
        seg.startPTS = pts
        seg.lastVideoPTS = .invalid
        seg.lastSubmittedPTS = .invalid
        return true
    }

    /// Makes the next segment active: the prepared spare if it is ready, otherwise one opened here.
    /// While a spare is still being prepared this does nothing (the frame is dropped) rather than
    /// blocking this queue on a second encoder start.
    func activateNextSegmentLocked(state: WriterState) {
        dispatchPrecondition(condition: .onQueue(writerQueue))
        if let spare = state.spareSegment {
            state.spareSegment = nil
            installSegmentLocked(spare, state: state)
        } else if !state.isPreparingSpare {
            openNextSegmentLocked(state: state)
        }
    }

    /// Prepares the next segment's writer once the active segment is within `spareLeadSeconds` of
    /// its join, so the encoder is already running when the join happens.
    private func prepareSpareIfJoinIsNearLocked(pts: CMTime, state: WriterState) {
        dispatchPrecondition(condition: .onQueue(writerQueue))
        guard state.spareSegment == nil, !state.isPreparingSpare,
              let seg = state.activeSegment, seg.startPTS.isValid else { return }
        let age = CMTimeGetSeconds(CMTimeSubtract(pts, seg.startPTS))
        if age >= segmentDurationSeconds - Self.spareLeadSeconds {
            prepareSpareSegmentLocked(state: state)
        }
    }

    /// Builds and starts a spare segment writer on `segmentPrepQueue`, then hands it back here.
    func prepareSpareSegmentLocked(state: WriterState) {
        dispatchPrecondition(condition: .onQueue(writerQueue))
        guard state.spareSegment == nil, !state.isPreparingSpare,
              fastState.withLock({ $0.isArmed }),
              let spec = makeSegmentSpecLocked(state: state) else { return }
        state.isPreparingSpare = true
        segmentPrepQueue.async { [weak self] in
            let prepared = Self.buildSegment(spec, startWriting: true)
            guard let self else {
                if let prepared { Self.discardSegment(prepared) }
                return
            }
            self.writerState.async { state in
                guard spec.generation == state.sessionGeneration else {
                    // A teardown happened meanwhile; it already reset `isPreparingSpare`.
                    if let prepared { Self.discardSegment(prepared) }
                    return
                }
                state.isPreparingSpare = false
                guard let prepared else { return }
                if state.spareSegment == nil, self.fastState.withLock({ $0.isArmed }) {
                    state.spareSegment = prepared
                } else {
                    Self.discardSegment(prepared)
                }
            }
        }
    }

    /// Opens the next segment synchronously (used when no spare is ready or being prepared).
    private func openNextSegmentLocked(state: WriterState) {
        dispatchPrecondition(condition: .onQueue(writerQueue))
        guard let spec = makeSegmentSpecLocked(state: state) else { return }
        guard let segment = Self.buildSegment(spec, startWriting: false) else {
            recordSegmentFailureLocked(state: state)
            return
        }
        installSegmentLocked(segment, state: state)
    }

    private func recordSegmentFailureLocked(state: WriterState) {
        dispatchPrecondition(condition: .onQueue(writerQueue))
        state.consecutiveSegmentFailures += 1
        guard state.consecutiveSegmentFailures >= 5 else { return }
        PrismLog.replay.error("Instant Replay disarmed after \(state.consecutiveSegmentFailures) consecutive encoder failures")
        fastState.withLock {
            $0.isArmed = false
            $0.isSavePending = false
        }
        teardownLocked(removeDirectory: true, state: state)
        onReplayError?("Instant Replay stopped after repeated encoder failures.")
    }

    private func installSegmentLocked(_ segment: PreparedSegment, state: WriterState) {
        dispatchPrecondition(condition: .onQueue(writerQueue))
        state.activeSegment = ActiveSegment(from: segment)
    }

    /// Takes the next segment's file name and encoder settings from the current session state.
    private func makeSegmentSpecLocked(state: WriterState) -> SegmentSpec? {
        dispatchPrecondition(condition: .onQueue(writerQueue))
        guard let sessionDir = state.sessionDir else { return nil }
        if !state.includeEffects && state.sourceFormat == nil { return nil }
        try? FileManager.default.createDirectory(
            at: sessionDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        state.segmentIndex += 1
        let url = sessionDir.appendingPathComponent(String(format: "seg-%05d.mp4", state.segmentIndex))
        try? FileManager.default.removeItem(at: url)

        let isHDR = state.colorSpaceMode.isHDR
            || (state.colorSpaceMode == .auto && state.hdrSignalDetected)
        let isProcessedHDR = state.includeEffects && isHDR
        let useTenBit = state.includeEffects ? isProcessedHDR : (state.sourceFormat?.isTenBit ?? false)
        let effectiveCodec = RecordingManager.resolvedCodec(for: state.codec, isHDR: isHDR || useTenBit)
        let codecType: AVVideoCodecType = (effectiveCodec == .hevc) ? .hevc : .h264

        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: state.bitrateMbps * 1_000_000,
            AVVideoExpectedSourceFrameRateKey: 60,
            AVVideoMaxKeyFrameIntervalKey: 60,
            AVVideoAllowFrameReorderingKey: false
        ]
        if effectiveCodec == .hevc, useTenBit {
            compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel as String
        }

        let segWidth = state.includeEffects ? state.processedWidth : (state.sourceFormat?.width ?? state.processedWidth)
        let segHeight = state.includeEffects ? state.processedHeight : (state.sourceFormat?.height ?? state.processedHeight)
        var videoSettings: [String: Any] = [
            AVVideoCodecKey: codecType,
            AVVideoWidthKey: segWidth,
            AVVideoHeightKey: segHeight,
            AVVideoCompressionPropertiesKey: compression
        ]
        if state.includeEffects {
            videoSettings[AVVideoColorPropertiesKey] = isProcessedHDR
                ? RecordingManager.videoColorProperties(for: .hdr10PQ)
                : RecordingManager.videoColorProperties(
                    for: state.colorSpaceMode,
                    hdrSignalDetected: state.hdrSignalDetected,
                    detectedHDRMode: state.detectedHDRMode,
                    displayP3SignalDetected: state.displayP3SignalDetected
                )
        } else if let colorProperties = state.sourceFormat?.colorProperties {
            videoSettings[AVVideoColorPropertiesKey] = colorProperties
        }

        return SegmentSpec(
            url: url,
            generation: state.sessionGeneration,
            includeEffects: state.includeEffects,
            videoSettings: UncheckedSendableBox(videoSettings),
            pixelFormat: isProcessedHDR ? kCVPixelFormatType_64RGBAHalf : kCVPixelFormatType_32BGRA,
            width: segWidth,
            height: segHeight
        )
    }

    /// Creates a segment writer and its video input from `spec`. Touches no instance state, so it
    /// can run on `segmentPrepQueue`. With `startWriting`, the encoder is started too.
    private static func buildSegment(_ spec: SegmentSpec, startWriting: Bool) -> PreparedSegment? {
        guard let writer = try? AVAssetWriter(outputURL: spec.url, fileType: .mp4) else { return nil }
        writer.shouldOptimizeForNetworkUse = false
        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: spec.videoSettings.value)

        var videoSink: (any SampleBufferSink)?
        var pixelSink: (any PixelBufferSink)?
        if spec.includeEffects {
            pixelSink = AssetWriterBridge.makePixelBufferSink(
                writer: writer,
                input: vInput,
                pixelFormat: spec.pixelFormat,
                width: spec.width,
                height: spec.height
            )
            if pixelSink == nil { return nil }
        } else {
            videoSink = AssetWriterBridge.makeSampleBufferSink(writer: writer, input: vInput, expectsRealTime: true)
            if videoSink == nil { return nil }
        }

        let segment = PreparedSegment(
            writer: UncheckedSendableBox(writer),
            url: spec.url,
            generation: spec.generation,
            videoSink: UncheckedSendableBox(videoSink),
            pixelSink: UncheckedSendableBox(pixelSink)
        )
        if startWriting {
            do {
                try AssetWriterBridge.start(writer, errorDomain: "Prism.ReplayBuffer")
            } catch {
                discardSegment(segment)
                return nil
            }
        }
        return segment
    }

    static func discardSegment(_ segment: PreparedSegment) {
        if segment.writer.value.status == .writing {
            segment.writer.value.cancelWriting()
        }
        try? FileManager.default.removeItem(at: segment.url)
    }

    // MARK: - Rotation, GPU Drain & Teardown

    /// Ends the active segment exactly at `boundary`, opens the next one immediately, and calls
    /// `completion` once any in-flight GPU frames for the old segment have landed and its file is
    /// finalized on disk (or immediately if there was nothing to finish).
    func rotateActiveSegmentLocked(
        boundary: CMTime,
        isSaveRotation: Bool = false,
        completion: (@Sendable () -> Void)?,
        state: WriterState
    ) {
        dispatchPrecondition(condition: .onQueue(writerQueue))
        guard let seg = state.activeSegment,
              seg.writer.status == .writing,
              seg.startPTS.isValid,
              seg.lastVideoPTS.isValid || seg.inFlightGPUFrames > 0,
              boundary.isValid,
              CMTimeGetSeconds(CMTimeSubtract(boundary, seg.startPTS)) > 0.05 else {
            teardownActiveWriterOnlyLocked(state: state)
            if fastState.withLock({ $0.isArmed }) {
                activateNextSegmentLocked(state: state)
            }
            completion?()
            return
        }

        state.activeSegment = nil
        state.nextFinishID &+= 1
        let finishID = state.nextFinishID
        seg.finishID = finishID
        seg.isSaveRotation = isSaveRotation
        state.inFlightFinishingIDs.insert(finishID)
        let completions: [@Sendable () -> Void] = completion.map { [$0] } ?? []
        seg.pendingFinalization = (boundary: boundary, completions: completions)
        state.drainingSegments.append(seg)

        // Switch to the next segment now (normally the spare, already running) so incoming frames
        // keep buffering without a gap while any in-flight GPU frames finish for the old segment.
        if fastState.withLock({ $0.isArmed }) {
            activateNextSegmentLocked(state: state)
        }

        if seg.inFlightGPUFrames == 0 {
            finalizeSegmentLocked(seg, state: state)
        }
    }

    func waitForFinishingSegmentsLocked(
        _ targetIDs: Set<UInt64>,
        timeoutSeconds: Double,
        state: WriterState,
        completion: @escaping @Sendable (UInt64) -> Void
    ) {
        dispatchPrecondition(condition: .onQueue(writerQueue))
        guard !targetIDs.isDisjoint(with: state.inFlightFinishingIDs) else {
            completion(state.sessionGeneration)
            return
        }
        let waiterID = UUID()
        state.finishingWaiters.append(FinishingWaiter(id: waiterID, targetIDs: targetIDs, callback: completion))
        writerState.asyncAfter(deadline: .now() + timeoutSeconds) { [weak self] state in
            guard self != nil else { return }
            guard let idx = state.finishingWaiters.firstIndex(where: { $0.id == waiterID }) else { return }
            let waiter = state.finishingWaiters.remove(at: idx)
            let remaining = waiter.targetIDs.intersection(state.inFlightFinishingIDs).count
            PrismLog.replay.warning(
                "Instant Replay save timed out after \(timeoutSeconds, format: .fixed(precision: 1))s with \(remaining) segment(s) still finishing"
            )
            waiter.callback(state.sessionGeneration)
        }
    }

    private func markSegmentFinishedLocked(_ seg: ActiveSegment, state: WriterState) {
        dispatchPrecondition(condition: .onQueue(writerQueue))
        guard let finishID = seg.finishID else { return }
        seg.finishID = nil
        state.inFlightFinishingIDs.remove(finishID)
        var ready: [@Sendable (UInt64) -> Void] = []
        state.finishingWaiters.removeAll { waiter in
            if waiter.targetIDs.isDisjoint(with: state.inFlightFinishingIDs) {
                ready.append(waiter.callback)
                return true
            }
            return false
        }
        let currentGen = state.sessionGeneration
        for cb in ready { cb(currentGen) }
    }

    private func finalizeSegmentLocked(_ seg: ActiveSegment, state: WriterState) {
        dispatchPrecondition(condition: .onQueue(writerQueue))
        guard !seg.isCancelled, let fin = seg.pendingFinalization else { return }
        seg.pendingFinalization = nil
        state.drainingSegments.removeAll { $0 === seg }

        let boundary = fin.boundary
        let completions = fin.completions
        guard seg.writer.status == .writing,
              seg.startPTS.isValid,
              seg.lastVideoPTS.isValid,
              boundary.isValid,
              CMTimeGetSeconds(CMTimeSubtract(boundary, seg.startPTS)) > 0.05 else {
            cancelSegmentLocked(seg, state: state)
            for cb in completions { cb() }
            return
        }

        let startPTS = seg.startPTS
        let segURL = seg.url
        let segmentGen = seg.generation
        let duration = CMTimeSubtract(boundary, startPTS)
        let finishDelay = seg.isSaveRotation ? 0.0 : fastState.withLock { $0.testFinishDelaySeconds }
        seg.videoSink?.finish()
        seg.pixelSink?.finish()
        seg.writer.endSession(atSourceTime: boundary)
        let boxedWriter = UncheckedSendableBox(seg.writer)
        let boxedSegment = UncheckedSendableBox(seg)
        seg.writer.finishWriting { [weak self] in
            let succeeded = (boxedWriter.value.status == .completed)
            guard let self else {
                try? FileManager.default.removeItem(at: segURL)
                for cb in completions { cb() }
                return
            }
            let settle: @Sendable (inout WriterState) -> Void = { state in
                if succeeded && state.sessionGeneration == segmentGen {
                    let completed = CompletedSegment(url: segURL, startPTS: startPTS, duration: duration)
                    if let insertIdx = state.completedSegments.firstIndex(where: { $0.startPTS > startPTS }) {
                        state.completedSegments.insert(completed, at: insertIdx)
                    } else {
                        state.completedSegments.append(completed)
                    }
                    self.pruneOldSegmentsLocked(state: state)
                } else {
                    try? FileManager.default.removeItem(at: segURL)
                }
                self.markSegmentFinishedLocked(boxedSegment.value, state: state)
                for cb in completions { cb() }
            }
            if finishDelay > 0 {
                self.writerState.asyncAfter(deadline: .now() + finishDelay, settle)
            } else {
                self.writerState.async(settle)
            }
        }
    }

    private func pruneOldSegmentsLocked(state: WriterState) {
        dispatchPrecondition(condition: .onQueue(writerQueue))
        // Keep enough completed segments to cover targetDurationSeconds + 1 extra safety segment.
        let maxBuffered = Double(state.targetDurationSeconds) + segmentDurationSeconds
        var total = state.completedSegments.reduce(0.0) { $0 + $1.durationSeconds }
        while state.completedSegments.count > 1 && (total - state.completedSegments[0].durationSeconds) >= maxBuffered {
            let removed = state.completedSegments.removeFirst()
            total -= removed.durationSeconds
            try? FileManager.default.removeItem(at: removed.url)
        }
    }

    private func cancelSegmentLocked(_ seg: ActiveSegment, state: WriterState) {
        dispatchPrecondition(condition: .onQueue(writerQueue))
        guard !seg.isCancelled else { return }
        seg.isCancelled = true
        if seg.writer.status == .writing {
            seg.writer.cancelWriting()
        }
        try? FileManager.default.removeItem(at: seg.url)
        if state.activeSegment === seg {
            state.activeSegment = nil
        }
        state.drainingSegments.removeAll { $0 === seg }
        markSegmentFinishedLocked(seg, state: state)
        if let fin = seg.pendingFinalization {
            seg.pendingFinalization = nil
            for cb in fin.completions { cb() }
        }
    }

    private func teardownActiveWriterOnlyLocked(state: WriterState) {
        dispatchPrecondition(condition: .onQueue(writerQueue))
        if let seg = state.activeSegment {
            cancelSegmentLocked(seg, state: state)
        }
    }

    func teardownLocked(removeDirectory: Bool, state: WriterState) {
        dispatchPrecondition(condition: .onQueue(writerQueue))
        state.sessionGeneration &+= 1
        state.isSavingReplay = false
        teardownActiveWriterOnlyLocked(state: state)
        let draining = state.drainingSegments
        state.drainingSegments.removeAll()
        for seg in draining {
            cancelSegmentLocked(seg, state: state)
        }
        state.inFlightFinishingIDs.removeAll()
        let waiters = state.finishingWaiters
        state.finishingWaiters.removeAll()
        let currentGen = state.sessionGeneration
        for waiter in waiters {
            waiter.callback(currentGen)
        }
        if let spare = state.spareSegment {
            Self.discardSegment(spare)
            state.spareSegment = nil
        }
        state.isPreparingSpare = false
        for seg in state.completedSegments {
            try? FileManager.default.removeItem(at: seg.url)
        }
        state.completedSegments.removeAll()
        state.audioHistory.removeAll()
        if removeDirectory, let dir = state.sessionDir {
            try? FileManager.default.removeItem(at: dir)
            state.sessionDir = nil
        }
    }
}

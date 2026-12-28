import AppKit
import CoreImage
import CoreMedia
import CoreVideo
import ImageIO
import Metal
import os
import PrismShaderTypes
import Testing
@testable import Prism

extension PrismTests {

    @Test("MetalRenderer compiles Shaders.metal and accepts quality options")
    func metalRendererCompilesShaders() {
        let renderer = MetalRenderer()
        #expect(renderer != nil)
        renderer?.setScalingFilter(.bicubic)
        renderer?.setScalingFilter(.pixel)
        renderer?.setScalingFilter(.metalFX)
        renderer?.setColorRangeOverride(.limited)
        renderer?.setColorRangeOverride(.full)
        for mode in ColorSpaceMode.allCases {
            renderer?.setColorSpaceMode(mode)
        }
        renderer?.setEDRHeadroom(2.0)
        renderer?.setCompositeFilter(.mild)
        renderer?.setCompositeFilter(.strong)
        #expect(ScalingFilter.allCases.count == 4)
        #expect(ColorRangeOverride.allCases.count == 3)
        #expect(ColorSpaceMode.allCases.count == 7)
        #expect(CompositeFilterMode.allCases.count == 3)
    }

    /// Three looks whose pipelines nothing prepares at start-up.
    private static func looksNeedingNewPipelines() -> [DisplaySettings] {
        var bright = DisplaySettings()
        bright.effects.pictureEnabled = true
        bright.effects.pictureBrightness = 0.2
        var scanlines = bright
        scanlines.effects.crtScanlinesEnabled = true
        var everything = scanlines
        everything.effects.crtPhosphorEnabled = true
        everything.deinterlaceMode = .bob
        everything.compositeFilter = .strong
        return [bright, scanlines, everything]
    }

    @Test("Preview keeps the previous settings while new pipelines build, then shows the newest")
    func previewKeepsPreviousSettingsWhilePipelinesBuild() async throws {
        let renderer = try #require(MetalRenderer())
        let layer = CAMetalLayer()
        layer.drawableSize = CGSize(width: 64, height: 64)
        renderer.attach(metalLayer: layer)
        layer.displaySyncEnabled = false
        let pixelBuffer = try TestMediaFactories.makeBGRABuffer(width: 32, height: 32) { _ in (128, 128, 128) }
        func drawn() -> DisplaySettings? { renderer.previewPath.withLock { $0.lastDrawnConfig?.display } }

        let before = DisplaySettings()
        renderer.apply(before, edrHeadroom: 1)
        _ = renderer.render(pixelBuffer: pixelBuffer)
        #expect(drawn() == before)

        let gate = PipelineBuildGate(renderer)
        for look in Self.looksNeedingNewPipelines() {
            renderer.apply(look, edrHeadroom: 1)
            _ = renderer.render(pixelBuffer: pixelBuffer)
            #expect(drawn() == before)
        }
        gate.open()
        let newest = try #require(Self.looksNeedingNewPipelines().last)
        let boxed = UncheckedSendableBox(pixelBuffer)
        #expect(await waitUntil {
            _ = renderer.render(pixelBuffer: boxed.value)
            return renderer.previewPath.withLock { $0.lastDrawnConfig?.display == newest && $0.pipelineBuild == nil }
        })
    }

    @Test(
        "Recordings and replays keep the previous look while new pipelines build, then get the newest",
        arguments: [kCVPixelFormatType_32BGRA, kCVPixelFormatType_64RGBAHalf],
        [MetalRenderer.OffscreenOutputKind.recording, .replay]
    )
    func offscreenOutputKeepsPreviousLookWhilePipelinesBuild(
        format: OSType,
        kind: MetalRenderer.OffscreenOutputKind
    ) async throws {
        let isHDR = format == kCVPixelFormatType_64RGBAHalf
        let looks = Self.looksNeedingNewPipelines().map { look in
            var look = look
            look.colorSpaceMode = isHDR ? .hdr10PQ : .rec709
            return look
        }
        let source = try TestMediaFactories.makeBGRABuffer(width: 64, height: 64) { _ in (90, 120, 150) }
        func makeTarget() throws -> CVPixelBuffer {
            isHDR
                ? try TestMediaFactories.makeHalfBuffer(width: 64, height: 64) { _ in (0, 0, 0) }
                : try TestMediaFactories.makeBGRABuffer(width: 64, height: 64) { _ in (0, 0, 0) }
        }
        func bytes(_ buffer: CVPixelBuffer) throws -> Data {
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let base = try #require(CVPixelBufferGetBaseAddress(buffer))
            return Data(bytes: base, count: CVPixelBufferGetBytesPerRow(buffer) * 64)
        }

        let reference = try #require(MetalRenderer())
        let expected = try looks.map { look in
            reference.apply(look, edrHeadroom: 1)
            let target = try makeTarget()
            #expect(reference.renderOffscreenPixelBuffer(source: source, destination: target, outputKind: kind))
            return try bytes(target)
        }
        #expect(Set(expected).count == looks.count)

        let renderer = try #require(MetalRenderer())
        func draw() async throws -> Data {
            let target = try makeTarget()
            #expect(await withCheckedContinuation { continuation in
                let submitted = renderer.encodeOffscreenPixelBuffer(
                    source: source, destination: target, outputKind: kind
                ) { continuation.resume(returning: $0) }
                if !submitted { continuation.resume(returning: false) }
            })
            return try bytes(target)
        }

        // The first frame already has the right look, and isn't offered before it can be drawn.
        let target = try makeTarget()
        let firstGate = PipelineBuildGate(renderer)
        renderer.apply(looks[0], edrHeadroom: 1)
        #expect(!renderer.isReadyForFirstFrame(source: source, destination: target, outputKind: kind))
        firstGate.open()
        let boxed = UncheckedSendableBox((source: source, target: target))
        #expect(await waitUntil {
            renderer.isReadyForFirstFrame(source: boxed.value.source, destination: boxed.value.target, outputKind: kind)
        })
        #expect(try await draw() == expected[0])

        let gate = PipelineBuildGate(renderer)
        for look in looks[1...] {
            renderer.apply(look, edrHeadroom: 1)
            #expect(try await draw() == expected[0])
        }
        gate.open()
        let path = kind == .replay ? renderer.replayPath : renderer.recordingPath
        #expect(await waitUntil {
            path.withLock { $0.pipelineBuild?.group.wait(timeout: .now()) == .success }
        })
        #expect(try await draw() == expected[2])

        // A new recording never starts with the look of the one before.
        let laterGate = PipelineBuildGate(renderer)
        var other = looks[0]
        other.effects.monochromeEnabled = true
        other.effects.crtPhosphorEnabled = true
        renderer.apply(other, edrHeadroom: 1)
        if kind == .replay { renderer.resetReplayTemporalState() } else { renderer.resetRecordingTemporalState() }
        #expect(!renderer.isReadyForFirstFrame(source: source, destination: target, outputKind: kind))
        laterGate.open()
    }

    @Test("A failed pipeline build ends the wait for it and leaves the next settings usable")
    func failedPipelineBuildDoesNotKeepOldLook() async throws {
        let renderer = try #require(MetalRenderer())
        let looks = Self.looksNeedingNewPipelines()
        let source = UncheckedSendableBox(try TestMediaFactories.makeBGRABuffer(width: 64, height: 64) { _ in (90, 120, 150) })
        let target = UncheckedSendableBox(try TestMediaFactories.makeBGRABuffer(width: 64, height: 64) { _ in (0, 0, 0) })
        @Sendable func submit() -> Bool {
            renderer.encodeOffscreenPixelBuffer(source: source.value, destination: target.value) { _ in }
        }

        renderer.apply(looks[0], edrHeadroom: 1)
        #expect(submit())
        renderer.testPipelineBuildHook.withLock { $0 = { throw CancellationError() } }
        renderer.apply(looks[1], edrHeadroom: 1)
        #expect(await waitUntil { !submit() })
        #expect(!submit())
        #expect(renderer.recordingPath.withLock { $0.lastDrawnConfig?.display == looks[1] })

        renderer.apply(looks[0], edrHeadroom: 1)
        #expect(submit())
        renderer.testPipelineBuildHook.withLock { $0 = nil }
        renderer.apply(looks[1], edrHeadroom: 1)
        #expect(await waitUntil {
            submit() && renderer.recordingPath.withLock { $0.lastDrawnConfig?.display == looks[1] }
        })
    }

    @Test("KeyedSingleFlight compiles distinct keys concurrently and deduplicates identical keys")
    func keyedSingleFlightDeduplicatesPerKeyWithoutBlockingOthers() {
        let flight = MetalRenderer.KeyedSingleFlight<String, Int>()
        let keyAEntered = DispatchSemaphore(value: 0)
        let releaseKeyA = DispatchSemaphore(value: 0)
        let buildCountA = OSAllocatedUnfairLock(initialState: 0)
        let buildCountB = OSAllocatedUnfairLock(initialState: 0)
        let doneGroup = DispatchGroup()

        let resultA1 = OSAllocatedUnfairLock<Int?>(initialState: nil)
        let resultA2 = OSAllocatedUnfairLock<Int?>(initialState: nil)

        doneGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let v = flight.getOrBuild(for: "A") {
                buildCountA.withLock { $0 += 1 }
                keyAEntered.signal()
                releaseKeyA.wait()
                return 42
            }
            resultA1.withLock { $0 = v }
            doneGroup.leave()
        }

        #expect(keyAEntered.wait(timeout: .now() + 2) == .success)

        // Second request for "A" should wait for the first build and share result without rebuilding.
        doneGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let v = flight.getOrBuild(for: "A") {
                buildCountA.withLock { $0 += 1 }
                return 99
            }
            resultA2.withLock { $0 = v }
            doneGroup.leave()
        }

        // Distinct key "B" MUST complete immediately while "A" is blocked.
        let valueB = flight.getOrBuild(for: "B") {
            buildCountB.withLock { $0 += 1 }
            return 7
        }
        #expect(valueB == 7)
        #expect(buildCountB.withLock { $0 } == 1)

        releaseKeyA.signal()
        #expect(doneGroup.wait(timeout: .now() + 2) == .success)
        #expect(resultA1.withLock { $0 } == 42)
        #expect(resultA2.withLock { $0 } == 42)
        #expect(buildCountA.withLock { $0 } == 1)
    }

    @Test("Swift and C sizes match for RenderUniforms, CustomEffectUniforms, and CustomEffectHDRExtension")
    func shaderUniformTypesMatchCSizes() {
        #expect(MemoryLayout<RenderUniforms>.stride == Int(prism_render_uniforms_c_size()))
        #expect(MemoryLayout<CustomEffectUniforms>.stride == Int(prism_custom_effect_uniforms_c_size()))
        #expect(MemoryLayout<CustomEffectHDRExtension>.stride == Int(prism_custom_effect_hdr_extension_c_size()))
        #expect(MemoryLayout<RenderUniforms>.size == 176)
        #expect(MemoryLayout<CustomEffectUniforms>.size == 16)
        #expect(MemoryLayout<CustomEffectHDRExtension>.size == 16)
    }

    @Test("PipelineArchiveStore persists pipelines across reloads, recovers corrupt files, and keys by build")
    func pipelineArchiveStorePersistsAndRecovers() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("prism-archive-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        // 1. Key changes when buildVersion changes.
        let keyA = PipelineArchiveStore.computeArchiveKey(buildVersion: "19", deviceName: "GPU", registryID: 1, osVersion: "macOS 27")
        let keyB = PipelineArchiveStore.computeArchiveKey(buildVersion: "20", deviceName: "GPU", registryID: 1, osVersion: "macOS 27")
        #expect(keyA != keyB)

        // 2. Round-trip persist a real Metal pipeline and confirm `.failOnBinaryArchiveMiss` hits on reload.
        let store1 = try #require(PipelineArchiveStore(device: device, directory: tempDir, buildVersion: "19", osVersion: "test-os"))
        let renderer = try #require(MetalRenderer(archiveStore: store1))
        let displayKey = MetalRenderer.DisplayPipelineKey(
            pixelFormat: .bgr10a2Unorm,
            filterMode: ScalingFilter.bicubic.rawValue,
            hasColorConv: false,
            hasEffects: false,
            crtScanlines: false,
            crtPhosphor: false,
            hasTransform: false,
            hasSharpness: false,
            directYUV: false
        )
        #expect(renderer.displayPipeline(for: displayKey) != nil)
        store1.flushSync(timeout: 5.0)
        #expect(fm.fileExists(atPath: store1.archiveURL.path))

        let store2 = try #require(PipelineArchiveStore(device: device, directory: tempDir, buildVersion: "19", osVersion: "test-os"))
        let archive2 = try #require(store2.archive)
        let constants = MTLFunctionConstantValues()
        var zeroUint: UInt32 = 0
        var falseBool = false
        constants.setConstantValue(&zeroUint, type: .uint, index: Int(PRISM_FC_DEINTERLACE_MODE))
        constants.setConstantValue(&zeroUint, type: .uint, index: Int(PRISM_FC_COMPOSITE_MODE))
        constants.setConstantValue(&zeroUint, type: .uint, index: Int(PRISM_FC_FILTER_MODE))
        constants.setConstantValue(&falseBool, type: .bool, index: Int(PRISM_FC_HAS_COLOR_CONV))
        constants.setConstantValue(&falseBool, type: .bool, index: Int(PRISM_FC_HAS_EFFECTS))
        constants.setConstantValue(&falseBool, type: .bool, index: Int(PRISM_FC_CRT_SCANLINES))
        constants.setConstantValue(&falseBool, type: .bool, index: Int(PRISM_FC_CRT_PHOSPHOR))
        constants.setConstantValue(&falseBool, type: .bool, index: Int(PRISM_FC_HAS_TRANSFORM))
        constants.setConstantValue(&falseBool, type: .bool, index: Int(PRISM_FC_HAS_SHARPNESS))
        let fragFn = try renderer.shaderLibrary.makeFunction(name: "fragmentDisplayRGB", constantValues: constants)
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = renderer.vertexFunction
        desc.fragmentFunction = fragFn
        desc.colorAttachments[0].pixelFormat = .bgr10a2Unorm
        desc.binaryArchives = [archive2]
        let hitPSO = try device.makeRenderPipelineState(descriptor: desc, options: .failOnBinaryArchiveMiss, reflection: nil)
        #expect(hitPSO.device.registryID == device.registryID)

        // 3. Corrupt / zero-byte archive file is replaced cleanly with no error escaping.
        let corruptURL = tempDir.appendingPathComponent("pipelines-\(PipelineArchiveStore.computeArchiveKey(buildVersion: "99", deviceName: device.name, registryID: device.registryID, osVersion: "test-os")).metallib")
        try Data("not a valid metallib".utf8).write(to: corruptURL)
        let recoveredStore = try #require(PipelineArchiveStore(device: device, directory: tempDir, buildVersion: "99", osVersion: "test-os"))
        #expect(recoveredStore.archive != nil)
        #expect(!fm.fileExists(atPath: corruptURL.path))
    }

    @Test("Releasing a renderer while the GPU finishes its frames never crashes")
    func rendererReleasedWhileFramesFinish() async throws {
        // The picture doesn't matter here, so the buffers stay unfilled to keep the test fast.
        @Sendable func makeBuffer() -> CVPixelBuffer? {
            var buffer: CVPixelBuffer?
            let attributes = [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
            CVPixelBufferCreate(kCFAllocatorDefault, 640, 360, kCVPixelFormatType_32BGRA, attributes, &buffer)
            return buffer
        }
        let submitted = OSAllocatedUnfairLock(initialState: 0)
        let finished = OSAllocatedUnfairLock(initialState: 0)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<6 {
                group.addTask {
                    guard let source = makeBuffer() else { return }
                    for _ in 0..<100 {
                        autoreleasepool {
                            guard let renderer = MetalRenderer(useDefaultArchive: false) else { return }
                            for _ in 0..<3 {
                                guard let destination = makeBuffer() else { return }
                                let ok = renderer.encodeOffscreenPixelBuffer(source: source, destination: destination) { _ in
                                    finished.withLock { $0 += 1 }
                                }
                                if ok { submitted.withLock { $0 += 1 } }
                            }
                        } // The renderer is released here with frames still in flight.
                    }
                }
            }
        }
        let expected = submitted.withLock { $0 }
        #expect(expected == 1800)
        for _ in 0..<200 where finished.withLock({ $0 }) < expected {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(finished.withLock { $0 } == expected, "Every submitted frame must complete after its renderer is gone")
    }

    @Test("The PQ encode pipeline is kept alive for frames in flight")
    func pqEncodePipelineIsPinnedForFramesInFlight() throws {
        let renderer = try #require(MetalRenderer(useDefaultArchive: false))
        func makeTexture(_ usage: MTLTextureUsage) throws -> MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 16, height: 16, mipmapped: false)
            descriptor.usage = usage
            return try #require(renderer.device.makeTexture(descriptor: descriptor))
        }
        let input = try makeTexture(.shaderRead)
        let queue = try #require(renderer.device.makeCommandQueue())
        let commandBuffer = try #require(queue.makeCommandBufferWithUnretainedReferences())
        var frame = MetalRenderer.FrameEncoding(commandBuffer: commandBuffer, uniforms: RenderUniforms(), lut: input, pinnedObjects: [])
        let target = try makeTexture([.renderTarget, .shaderRead])
        renderer.encodePQStage(from: input, into: target, postPass: MTLRenderPassDescriptor(), frame: &frame)
        #expect(frame.pinnedObjects.contains { $0 === renderer.pqEncodePipeline })
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        #expect(commandBuffer.error == nil)
        withExtendedLifetime((input, target)) {}
    }

    @Test("PrewarmDisplayKeys matches makeFramePlan keys across formats, sharpness, and MetalFX")
    func prewarmDisplayKeysCoversActiveFramePlanVariants() throws {
        let renderer = try #require(MetalRenderer(useDefaultArchive: false))
        let sdr420v = try TestMediaFactories.make420vBuffer(width: 64, height: 32, luma: 128)

        var display = DisplaySettings()
        display.effects.vividEnabled = true
        renderer.apply(display, edrHeadroom: 1.0)
        let config = renderer.captureFrameConfig()

        let keys = Set(MetalRenderer.prewarmDisplayKeys(
            for: display,
            includeEffectsInRecordings: true,
            isMetalFXSupported: renderer.isMetalFXSupported
        ))

        let resolvedSDR: (matrix: UInt32, primaries: UInt32, transfer: UInt32, isHDR: Bool) = (0, 0, 0, false)
        for fmt in [MTLPixelFormat.bgr10a2Unorm, .bgra8Unorm] {
            let plan = renderer.makeFramePlan(
                source: .init(sdr420v),
                target: .init(pixelFormat: fmt, width: 64, height: 32) { nil },
                config: config,
                resolvedColor: resolvedSDR,
                options: .init()
            )
            #expect(plan.pipelines.display.hasColorConv == false)
            #expect(plan.pipelines.display.directYUV == true)
            #expect(keys.contains(plan.pipelines.display), "Missing prewarm key for \(fmt): \(plan.pipelines.display)")
        }

        let rgba16Keys = keys.filter { $0.pixelFormat == .rgba16Float }
        #expect(!rgba16Keys.isEmpty && rgba16Keys.allSatisfy { $0.hasColorConv })

        // Pixel + sharpness must have hasSharpness == false
        var pixelSharp = DisplaySettings()
        pixelSharp.scalingFilter = .pixel
        pixelSharp.sharpness = 0.8
        let pixelKeys = MetalRenderer.prewarmDisplayKeys(
            for: pixelSharp,
            includeEffectsInRecordings: false,
            isMetalFXSupported: renderer.isMetalFXSupported
        )
        #expect(!pixelKeys.isEmpty && pixelKeys.allSatisfy { !$0.hasSharpness })

        // 2x MetalFX upscale matches .smooth + directYUV == false
        if renderer.isMetalFXSupported {
            var mfxDisplay = DisplaySettings()
            mfxDisplay.scalingFilter = .metalFX
            renderer.apply(mfxDisplay, edrHeadroom: 1.0)
            let mfxConfig = renderer.captureFrameConfig()
            let mfxKeys = Set(MetalRenderer.prewarmDisplayKeys(
                for: mfxDisplay,
                includeEffectsInRecordings: false,
                isMetalFXSupported: true
            ))
            let mfxPlan = renderer.makeFramePlan(
                source: .init(sdr420v),
                target: .init(pixelFormat: .bgr10a2Unorm, width: 128, height: 64) { nil },
                config: mfxConfig,
                resolvedColor: resolvedSDR,
                options: .init()
            )
            #expect(mfxPlan.pipelines.display.directYUV == false)
            #expect(mfxKeys.contains(mfxPlan.pipelines.display), "Missing MetalFX prewarm key: \(mfxPlan.pipelines.display)")
        }
    }

    @Test("PipelineArchiveStore isolates test runs from the user's ShaderCache directory")
    func pipelineArchiveStoreIsolatesTestsFromUserShaderCache() throws {
        #expect(PipelineArchiveStore.isRunningUnderTests)
        let defaultDir = PipelineArchiveStore.defaultCacheDirectory().standardizedFileURL
        let beforeEntries = (try? FileManager.default.contentsOfDirectory(atPath: defaultDir.path)) ?? []

        let renderer = try #require(MetalRenderer())
        #expect(renderer.archiveStore == nil)

        let isolated = try #require(PipelineArchiveStore(device: renderer.device))
        #expect(!isolated.archiveURL.standardizedFileURL.path.hasPrefix(defaultDir.path),
                "Test PipelineArchiveStore must redirect away from user ShaderCache: \(isolated.archiveURL.path)")

        let afterEntries = (try? FileManager.default.contentsOfDirectory(atPath: defaultDir.path)) ?? []
        #expect(beforeEntries == afterEntries, "Test runs must not mutate user ShaderCache")
    }
}

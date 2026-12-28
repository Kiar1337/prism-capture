import CoreImage
import CoreVideo
import Foundation
import Metal
import MetalFX
import os
import PrismShaderTypes
import QuartzCore

/// Zero-copy Metal capture renderer supporting 10-bit HDR/EDR, multi-pass GPU effects,
/// offscreen processed snapshots, and hardware-encoded processed video output.
///
/// Synchronization:
/// - `configState` (`OSAllocatedUnfairLock<ConfigState>`): guards `metalLayer`, `display`, `edrHeadroom`,
///   custom LUT/shader state, reset generations, and detected HDR/P3 flags.
/// - `pipelineCache` (`MutexBox<PipelineCacheState>`): guards compiled unpack/display/halation PSOs
///   and deduplicated pipeline failure logs.
/// - `presentStateLock` (`OSAllocatedUnfairLock`): guards the VSync frame queue state, drawable size,
///   VSync skip count, render skip count, and active render path label.
/// - `previewPath`, `snapshotPath`, `recordingPath`, `replayPath` (`RenderPath`, each backed by `MutexBox`):
///   isolate per-output command queues, `CVMetalTextureCache`, render pass descriptors, scratch/history
///   textures, snapshot target, and preview color-attachment cache.
public final class MetalRenderer: Sendable {
    public enum OffscreenOutputKind: Sendable {
        case recording
        case replay
    }

    enum UnpackSourceKind: Hashable {
        case bgra
        case nv12
        case uyvy
        case yuy2

        var fragmentName: String {
            switch self {
            case .bgra: return "fragmentUnpackBGRA"
            case .nv12: return "fragmentUnpackNV12"
            case .uyvy: return "fragmentUnpackUYVY"
            case .yuy2: return "fragmentUnpackYUY2"
            }
        }
    }

    struct UnpackPipelineKey: Hashable {
        let sourceKind: UnpackSourceKind
        let pixelFormat: MTLPixelFormat
        let deinterlaceMode: UInt32
        let compositeMode: UInt32
        var filterMode: UInt32 = 0
    }

    struct DisplayPipelineKey: Hashable {
        let pixelFormat: MTLPixelFormat
        let filterMode: UInt32
        let hasColorConv: Bool
        let hasEffects: Bool
        let crtScanlines: Bool
        let crtPhosphor: Bool
        let hasTransform: Bool
        var hasSharpness: Bool = false
        /// Stage B samples bi-planar Y/CbCr planes directly (no Stage A RGB prepass).
        var directYUV: Bool = false
    }

    struct HalationPipelineKey: Hashable {
        let pixelFormat: MTLPixelFormat
        let hasColorConv: Bool
        let hasEffects: Bool
    }

    static let biPlanarYUVFormats: Set<OSType> = [
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
        kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
        kCVPixelFormatType_422YpCbCr10BiPlanarFullRange
    ]

    struct SharedMetalObjects {
        let device: MTLDevice
        /// Live preview only, so preview frames never queue behind offscreen work.
        let commandQueue: MTLCommandQueue
        /// Processed recording frames and snapshots (full-resolution offscreen renders).
        let offscreenCommandQueue: MTLCommandQueue
        let shaderLibrary: MTLLibrary
        let vertexFunction: MTLFunction
        let sdrGhostBlendPipeline: MTLRenderPipelineState
        let offscreenGhostBlendPipeline: MTLRenderPipelineState
        let hdrGhostBlendPipeline: MTLRenderPipelineState
        let pqEncodePipeline: MTLRenderPipelineState
        let dummyLUTTexture: MTLTexture
        let dummyHalationTexture: MTLTexture
        let snapshotCIContext: CIContext
    }

    /// Deduplicates concurrent work per key so unrelated keys compile in parallel while
    /// duplicate misses for the same key share a single compile and wait for its result.
    final class KeyedSingleFlight<Key: Hashable & Sendable, Value: Sendable>: Sendable {
        private struct State {
            var cache: [Key: Value] = [:]
            var inFlight: [Key: UncheckedSendableBox<DispatchGroup>] = [:]
        }

        private let state = MutexBox(State())

        func isBuilt(_ key: Key) -> Bool {
            state.withLock { $0.cache[key] != nil }
        }

        func getOrBuild(for key: Key, build: () -> Value?) -> Value? {
            while true {
                let decision: (cached: Value?, waitGroup: UncheckedSendableBox<DispatchGroup>?, ownerGroup: UncheckedSendableBox<DispatchGroup>?) =
                    state.withLock { st in
                        if let cached = st.cache[key] {
                            return (cached, nil, nil)
                        }
                        if let existing = st.inFlight[key] {
                            return (nil, existing, nil)
                        }
                        let group = UncheckedSendableBox(DispatchGroup())
                        group.value.enter()
                        st.inFlight[key] = group
                        return (nil, nil, group)
                    }

                if let cached = decision.cached {
                    return cached
                }
                if let waitGroup = decision.waitGroup {
                    waitGroup.value.wait()
                    // Re-check cache after owner finishes (if owner returned nil, we may retry).
                    if let cached = state.withLock({ $0.cache[key] }) {
                        return cached
                    }
                    return nil
                }
                if let ownerGroup = decision.ownerGroup {
                    let built = build()
                    state.withLock { st in
                        if let built {
                            st.cache[key] = built
                        }
                        st.inFlight.removeValue(forKey: key)
                    }
                    ownerGroup.value.leave()
                    return built
                }
            }
        }
    }

    private let unpackPipelines = KeyedSingleFlight<UnpackPipelineKey, UncheckedSendableBox<MTLRenderPipelineState>>()
    private let displayPipelines = KeyedSingleFlight<DisplayPipelineKey, UncheckedSendableBox<MTLRenderPipelineState>>()
    private let halationPipelines = KeyedSingleFlight<HalationPipelineKey, UncheckedSendableBox<MTLRenderPipelineState>>()
    private let loggedPipelineFailures = MutexBox(Set<String>())

    struct ColorDetectionCache {
        var renderedColorResetGeneration: UInt64 = 0
        var lastMatrixWidth = 0
        var lastMatrixHeight = 0
        var lastMatrixPixelFormat: OSType = 0
        var checkCounter: UInt64 = 0
        var lastObservedMatrixMode: UInt32?
        var lastObservedPrimariesMode: UInt32?
        var lastObservedTransferMode: UInt32?
        var lastObservedChromaOffset: SIMD2<Float>?
    }

    struct ConfigState: Sendable {
        var metalLayer = WeakBox<CAMetalLayer>()
        /// Everything the UI controls about the picture.
        var display = DisplaySettings()
        var edrHeadroom: Float = 1.0
        var detectedHDRSignal = false
        /// Transfer of the detected HDR signal (1 = PQ, 2 = HLG); 0 when SDR.
        var detectedHDRTransfer: UInt32 = 0
        var detectedDisplayP3Primaries = false
        var customLUTTexture: UncheckedSendableBox<MTLTexture>?
        var customLUTSize: Float = 0
        var customLUTDomainMin = SIMD3<Float>(0, 0, 0)
        var customLUTDomainInvRange = SIMD3<Float>(1, 1, 1)
        var customEffectPipeline: UncheckedSendableBox<MTLRenderPipelineState>?
        var customEffectOffscreenPipeline: UncheckedSendableBox<MTLRenderPipelineState>?
        var customEffectHDRPipeline: UncheckedSendableBox<MTLRenderPipelineState>?
        var ghostingResetGeneration: UInt64 = 0
        /// Leaves the filters out of the preview, but not out of recordings and replays.
        var showsOriginal = false
        var colorResetGeneration: UInt64 = 0
    }

    struct PostTargetKey: Equatable {
        let width: Int
        let height: Int
        let pixelFormat: MTLPixelFormat
        var deferredPQ: Bool = false
    }

    struct SpatialScalerKey: Equatable {
        let inputWidth: Int
        let inputHeight: Int
        let outputWidth: Int
        let outputHeight: Int
        let pixelFormat: MTLPixelFormat
        let isHDR: Bool
    }

    struct PassState {
        // Per-frame scratch targets are double-buffered: with two frames in flight, frame N+1 writes
        // the other slot instead of waiting (via Metal hazard tracking) for frame N to finish reading.
        var sourceRGB: [MTLTexture?] = [nil, nil]
        var upscaledRGB: [MTLTexture?] = [nil, nil]
        var halation: [MTLTexture?] = [nil, nil]
        var intermediate: [MTLTexture?] = [nil, nil]
        var postCustomIntermediate: [MTLTexture?] = [nil, nil]
        var spatialScaler: MTLFXSpatialScaler?
        var spatialScalerKey: SpatialScalerKey?
        var slot = 0
        /// Size/format of the post-processing targets; ghosting history resets only when this changes,
        /// not when the second slot is first allocated.
        var postTargetKey: PostTargetKey?
        // Temporal LCD ghosting history (ping-pong; must stay a single chain across frames).
        var previous: MTLTexture?
        var historyBack: MTLTexture?
        var hasPrevious = false
    }

    struct RenderPathState {
        let queue: MTLCommandQueue
        /// Dedicated CoreVideo texture cache per path (`CVMetalTextureCache` is not thread-safe).
        let textureCache: CVMetalTextureCache
        let unpackPass = MetalRenderer.makeDontCareRenderPassDescriptor()
        let halationPass = MetalRenderer.makeDontCareRenderPassDescriptor()
        let displayPass = MetalRenderer.makeClearRenderPassDescriptor()
        let postPass = MetalRenderer.makeDontCareRenderPassDescriptor()
        var passState = PassState()
        var ghostingGeneration: UInt64 = 0
        var snapshotTexture: MTLTexture?
        var colorCache = ColorDetectionCache()
        /// The settings of the last drawn frame, which stay in use while the pipelines for newer
        /// settings are being built, and that build. Snapshots use neither.
        var lastDrawnConfig: FrameConfig?
        var pipelineBuild: (keys: FramePipelineKeys, group: DispatchGroup)?

        /// Before the first frame of a recording or replay: nothing of an earlier one may show in it.
        mutating func startOver() {
            passState.hasPrevious = false
            lastDrawnConfig = nil
            pipelineBuild = nil
        }
    }

    /// Everything one output (preview, snapshot or recording) keeps between frames, guarded by its
    /// own `MutexBox` so concurrent outputs never race on `CVMetalTextureCache` or pass state.
    final class RenderPath: Sendable {
        private let state: MutexBox<RenderPathState>

        init(queue: MTLCommandQueue, textureCache: CVMetalTextureCache) {
            self.state = MutexBox(RenderPathState(queue: queue, textureCache: textureCache))
        }

        @discardableResult
        func withLock<R>(_ body: (inout RenderPathState) throws -> R) rethrows -> R {
            try state.withLock(body)
        }
    }

    private let metal: UncheckedSendableBox<SharedMetalObjects>
    var device: MTLDevice { metal.value.device }
    var shaderLibrary: MTLLibrary { metal.value.shaderLibrary }
    var vertexFunction: MTLFunction { metal.value.vertexFunction }
    var sdrGhostBlendPipeline: MTLRenderPipelineState { metal.value.sdrGhostBlendPipeline }
    var offscreenGhostBlendPipeline: MTLRenderPipelineState { metal.value.offscreenGhostBlendPipeline }
    var hdrGhostBlendPipeline: MTLRenderPipelineState { metal.value.hdrGhostBlendPipeline }
    var pqEncodePipeline: MTLRenderPipelineState { metal.value.pqEncodePipeline }
    var dummyLUTTexture: MTLTexture { metal.value.dummyLUTTexture }
    var dummyHalationTexture: MTLTexture { metal.value.dummyHalationTexture }
    var snapshotCIContext: CIContext { metal.value.snapshotCIContext }

    /// Whether this GPU supports Apple MetalFX spatial upscaling (`MTLFXSpatialScaler`).
    public let isMetalFXSupported: Bool
    let archiveStore: PipelineArchiveStore?
    /// One context per output: live preview, processed snapshots, processed recordings, and Instant Replay.
    let previewPath: RenderPath
    let snapshotPath: RenderPath
    let recordingPath: RenderPath
    let replayPath: RenderPath
    let previewInFlightSemaphore = DispatchSemaphore(value: 2)
    let presentStateLock = OSAllocatedUnfairLock(
        initialState: (queue: VSyncQueueGuard(), delayLog: DisplayDelayLog(), drawableSize: CGSize.zero, pixelFormat: MTLPixelFormat.invalid, vsyncSkips: 0, renderSkips: 0, pathLabel: "—", metalFXActive: false)
    )
    /// Shows macOS's current delay to `presentStateLock`'s queue guard; its layer is added by `MetalCaptureNSView`.
    let presentProbe: PresentProbe?
    let hasLoggedFirstPreviewFrame = OSAllocatedUnfairLock(initialState: false)
    let renderStartTime = CFAbsoluteTimeGetCurrent()
    let configState = OSAllocatedUnfairLock(initialState: ConfigState())
    /// Test hook: runs before every pipeline build, to make it slow or (by throwing) fail.
    let testPipelineBuildHook = OSAllocatedUnfairLock<(@Sendable () throws -> Void)?>(initialState: nil)

    public init?(
        archiveStore customArchiveStore: PipelineArchiveStore? = nil,
        useDefaultArchive: Bool = !PipelineArchiveStore.isRunningUnderTests
    ) {
        guard let device = MTLCreateSystemDefaultDevice(),
              let commandQueue = device.makeCommandQueue(),
              let offscreenCommandQueue = device.makeCommandQueue() else {
            return nil
        }
        commandQueue.label = "com.prism.metal.preview"
        offscreenCommandQueue.label = "com.prism.metal.offscreen"
        self.presentProbe = PresentProbe(device: device)
        self.isMetalFXSupported = MTLFXSpatialScalerDescriptor.supportsDevice(device)
        self.archiveStore = customArchiveStore ?? (useDefaultArchive ? PipelineArchiveStore(device: device) : nil)
        let snapshotCIContext = CIContext(mtlDevice: device, options: [.cacheIntermediates: false])

        func makeTextureCache() -> CVMetalTextureCache? {
            var cache: CVMetalTextureCache?
            guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess else {
                return nil
            }
            return cache
        }
        guard let previewCache = makeTextureCache(),
              let snapshotCache = makeTextureCache(),
              let recordingCache = makeTextureCache(),
              let replayCache = makeTextureCache() else {
            return nil
        }

        guard let library = Self.loadShaderLibrary(device: device),
              let vFunc = library.makeFunction(name: "vertexPassThrough") else {
            return nil
        }

        let sdrGhostBlendPipeline: MTLRenderPipelineState
        let offscreenGhostBlendPipeline: MTLRenderPipelineState
        let hdrGhostBlendPipeline: MTLRenderPipelineState
        let pqEncodePipeline: MTLRenderPipelineState
        do {
            sdrGhostBlendPipeline = try Self.makePipeline(
                device: device, library: library, vertexFunction: vFunc,
                fragmentName: "fragmentGhostBlend", pixelFormat: .bgr10a2Unorm, secondaryPixelFormat: .bgr10a2Unorm
            )
            offscreenGhostBlendPipeline = try Self.makePipeline(
                device: device, library: library, vertexFunction: vFunc,
                fragmentName: "fragmentGhostBlend", pixelFormat: .bgra8Unorm, secondaryPixelFormat: .bgra8Unorm
            )
            hdrGhostBlendPipeline = try Self.makePipeline(
                device: device, library: library, vertexFunction: vFunc,
                fragmentName: "fragmentGhostBlend", pixelFormat: .rgba16Float, secondaryPixelFormat: .rgba16Float
            )
            pqEncodePipeline = try Self.makePipeline(
                device: device, library: library, vertexFunction: vFunc,
                fragmentName: "fragmentEncodePQ", pixelFormat: .rgba16Float
            )
        } catch {
            return nil
        }

        let dummyDesc = MTLTextureDescriptor()
        dummyDesc.textureType = .type3D
        dummyDesc.pixelFormat = .rgba16Float
        dummyDesc.width = 1
        dummyDesc.height = 1
        dummyDesc.depth = 1
        dummyDesc.usage = [.shaderRead]
        guard let dummy = device.makeTexture(descriptor: dummyDesc) else {
            return nil
        }
        var whitePixel: [Float16] = [1, 1, 1, 1]
        dummy.replace(region: MTLRegionMake3D(0, 0, 0, 1, 1, 1), mipmapLevel: 0, slice: 0, withBytes: &whitePixel, bytesPerRow: 8, bytesPerImage: 8)

        let dummyHaloDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: 1, height: 1, mipmapped: false
        )
        dummyHaloDesc.usage = [.shaderRead]
        guard let dummyHalo = device.makeTexture(descriptor: dummyHaloDesc) else {
            return nil
        }
        var zeroHalo: [UInt16] = [0, 0, 0, 0]
        dummyHalo.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &zeroHalo, bytesPerRow: 8)

        self.metal = UncheckedSendableBox(SharedMetalObjects(
            device: device,
            commandQueue: commandQueue,
            offscreenCommandQueue: offscreenCommandQueue,
            shaderLibrary: library,
            vertexFunction: vFunc,
            sdrGhostBlendPipeline: sdrGhostBlendPipeline,
            offscreenGhostBlendPipeline: offscreenGhostBlendPipeline,
            hdrGhostBlendPipeline: hdrGhostBlendPipeline,
            pqEncodePipeline: pqEncodePipeline,
            dummyLUTTexture: dummy,
            dummyHalationTexture: dummyHalo,
            snapshotCIContext: snapshotCIContext
        ))

        // Preview frames never queue behind full-resolution offscreen work, and each path owns
        // its own CVMetalTextureCache so concurrent preview/snapshot/recording threads never race.
        self.previewPath = RenderPath(queue: commandQueue, textureCache: previewCache)
        self.snapshotPath = RenderPath(queue: offscreenCommandQueue, textureCache: snapshotCache)
        self.recordingPath = RenderPath(queue: offscreenCommandQueue, textureCache: recordingCache)
        self.replayPath = RenderPath(queue: offscreenCommandQueue, textureCache: replayCache)

        // Pre-warm common SDR/HDR pipelines off the main thread so startup stays snappy
        // and first-use transitions (Sharpness, P3/HDR color conversion, Smooth/Pixel NV12)
        // avoid render-thread compile hitches.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            for kind in [UnpackSourceKind.yuy2, .uyvy, .nv12] {
                _ = self.unpackPipeline(for: UnpackPipelineKey(
                    sourceKind: kind, pixelFormat: .bgr10a2Unorm, deinterlaceMode: 0, compositeMode: 0, filterMode: 0
                ))
            }
            for filter in [ScalingFilter.smooth.rawValue, ScalingFilter.pixel.rawValue] {
                _ = self.unpackPipeline(for: UnpackPipelineKey(
                    sourceKind: .nv12, pixelFormat: .bgr10a2Unorm, deinterlaceMode: 0, compositeMode: 0, filterMode: filter
                ))
            }
            for filter in [ScalingFilter.bicubic.rawValue, ScalingFilter.smooth.rawValue, ScalingFilter.pixel.rawValue] {
                for direct in [false, true] {
                    _ = self.displayPipeline(for: DisplayPipelineKey(
                        pixelFormat: .bgr10a2Unorm, filterMode: filter,
                        hasColorConv: false, hasEffects: false,
                        crtScanlines: false, crtPhosphor: false, hasTransform: false,
                        directYUV: direct
                    ))
                }
            }
            // Pre-warm sharpened Bicubic/Smooth pipelines so dragging Sharpness from 0% has zero hitch.
            for filter in [ScalingFilter.bicubic.rawValue, ScalingFilter.smooth.rawValue] {
                for direct in [false, true] {
                    _ = self.displayPipeline(for: DisplayPipelineKey(
                        pixelFormat: .bgr10a2Unorm, filterMode: filter,
                        hasColorConv: false, hasEffects: false,
                        crtScanlines: false, crtPhosphor: false, hasTransform: false,
                        hasSharpness: true, directYUV: direct
                    ))
                }
            }
            // Pre-warm color-converted SDR (Display P3) and HDR/EDR (rgba16Float) Bicubic pipelines.
            for pixelFormat in [MTLPixelFormat.bgr10a2Unorm, .rgba16Float] {
                for direct in [false, true] {
                    for sharp in [false, true] {
                        _ = self.displayPipeline(for: DisplayPipelineKey(
                            pixelFormat: pixelFormat, filterMode: ScalingFilter.bicubic.rawValue,
                            hasColorConv: true, hasEffects: false,
                            crtScanlines: false, crtPhosphor: false, hasTransform: false,
                            hasSharpness: sharp, directYUV: direct
                        ))
                    }
                }
            }
        }
    }

    fileprivate static func makeClearRenderPassDescriptor() -> MTLRenderPassDescriptor {
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        return rpd
    }

    fileprivate static func makeDontCareRenderPassDescriptor() -> MTLRenderPassDescriptor {
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].loadAction = .dontCare
        rpd.colorAttachments[0].storeAction = .store
        return rpd
    }

    private static func loadShaderLibrary(device: MTLDevice) -> MTLLibrary? {
        // 1. Prefer precompiled Shaders.metallib (fastest startup, zero runtime Metal compile).
        for bundle in [Bundle.main, Bundle.module] {
            if let metallibURL = bundle.url(forResource: "Shaders", withExtension: "metallib"),
               let lib = try? device.makeLibrary(URL: metallibURL) {
                return lib
            }
        }
        if let lib = try? device.makeDefaultLibrary(bundle: Bundle.module) {
            return lib
        }
        // 2. Fallback: compile Shaders.metal from bundle resources at runtime, inlining PrismShaderTypes.h
        //    so `swift test` and `swift run` resolve the shared header without needing `-I` flags.
        if let url = Bundle.module.url(forResource: "Shaders", withExtension: "metal"),
           var source = try? String(contentsOf: url, encoding: .utf8) {
            var headerCandidates: [URL?] = [
                Bundle.main.url(forResource: "PrismShaderTypes", withExtension: "h"),
                Bundle.module.url(forResource: "PrismShaderTypes", withExtension: "h")
            ]
            #if DEBUG
            headerCandidates.append(
                URL(fileURLWithPath: #filePath)
                    .deletingLastPathComponent()
                    .deletingLastPathComponent()
                    .deletingLastPathComponent()
                    .appendingPathComponent("PrismShaderTypes/include/PrismShaderTypes.h")
            )
            #endif
            if let headerURL = headerCandidates.compactMap({ $0 }).first(where: { FileManager.default.fileExists(atPath: $0.path) }),
               let headerText = try? String(contentsOf: headerURL, encoding: .utf8) {
                source = source.replacingOccurrences(of: "#include \"PrismShaderTypes.h\"", with: headerText)
            }
            if let lib = try? device.makeLibrary(source: source, options: nil) {
                return lib
            }
        }
        return device.makeDefaultLibrary()
    }

    private func logPipelineFailureOnce(key: String, stage: String, name: String, error: Error) {
        let isFirst = loggedPipelineFailures.withLock { $0.insert(key).inserted }
        guard isFirst else { return }
        PrismLog.render.error(
            "\(stage, privacy: .public) failed (\(name, privacy: .public)): \(error.localizedDescription, privacy: .private)"
        )
    }

    func unpackPipeline(for key: UnpackPipelineKey) -> MTLRenderPipelineState? {
        unpackPipelines.getOrBuild(for: key) {
            let constants = MTLFunctionConstantValues()
            var deinterlace = key.deinterlaceMode
            var composite = key.compositeMode
            var filter = key.filterMode
            var falseBool = false
            constants.setConstantValue(&deinterlace, type: .uint, index: Int(PRISM_FC_DEINTERLACE_MODE))
            constants.setConstantValue(&composite, type: .uint, index: Int(PRISM_FC_COMPOSITE_MODE))
            constants.setConstantValue(&filter, type: .uint, index: Int(PRISM_FC_FILTER_MODE))
            constants.setConstantValue(&falseBool, type: .bool, index: Int(PRISM_FC_HAS_COLOR_CONV))
            constants.setConstantValue(&falseBool, type: .bool, index: Int(PRISM_FC_HAS_EFFECTS))
            constants.setConstantValue(&falseBool, type: .bool, index: Int(PRISM_FC_CRT_SCANLINES))
            constants.setConstantValue(&falseBool, type: .bool, index: Int(PRISM_FC_CRT_PHOSPHOR))
            constants.setConstantValue(&falseBool, type: .bool, index: Int(PRISM_FC_HAS_TRANSFORM))
            constants.setConstantValue(&falseBool, type: .bool, index: Int(PRISM_FC_HAS_SHARPNESS))

            let fragFn: MTLFunction
            do {
                fragFn = try shaderLibrary.makeFunction(name: key.sourceKind.fragmentName, constantValues: constants)
            } catch {
                logPipelineFailureOnce(
                    key: "unpack-fn:\(key)",
                    stage: "Unpack shader function build",
                    name: key.sourceKind.fragmentName,
                    error: error
                )
                return nil
            }
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vertexFunction
            desc.fragmentFunction = fragFn
            desc.colorAttachments[0].pixelFormat = key.pixelFormat
            do {
                let built = try compilePipeline(descriptor: desc)
                return UncheckedSendableBox(built)
            } catch {
                logPipelineFailureOnce(
                    key: "unpack-pso:\(key)",
                    stage: "Unpack pipeline compile",
                    name: key.sourceKind.fragmentName,
                    error: error
                )
                return nil
            }
        }?.value
    }

    func displayPipeline(for key: DisplayPipelineKey) -> MTLRenderPipelineState? {
        displayPipelines.getOrBuild(for: key) {
            let constants = MTLFunctionConstantValues()
            var zeroUint: UInt32 = 0
            var filter = key.filterMode
            var hasColorConv = key.hasColorConv
            var hasEffects = key.hasEffects
            var crtScanlines = key.crtScanlines
            var crtPhosphor = key.crtPhosphor
            var hasTransform = key.hasTransform
            var hasSharpness = key.hasSharpness
            constants.setConstantValue(&zeroUint, type: .uint, index: Int(PRISM_FC_DEINTERLACE_MODE))
            constants.setConstantValue(&zeroUint, type: .uint, index: Int(PRISM_FC_COMPOSITE_MODE))
            constants.setConstantValue(&filter, type: .uint, index: Int(PRISM_FC_FILTER_MODE))
            constants.setConstantValue(&hasColorConv, type: .bool, index: Int(PRISM_FC_HAS_COLOR_CONV))
            constants.setConstantValue(&hasEffects, type: .bool, index: Int(PRISM_FC_HAS_EFFECTS))
            constants.setConstantValue(&crtScanlines, type: .bool, index: Int(PRISM_FC_CRT_SCANLINES))
            constants.setConstantValue(&crtPhosphor, type: .bool, index: Int(PRISM_FC_CRT_PHOSPHOR))
            constants.setConstantValue(&hasTransform, type: .bool, index: Int(PRISM_FC_HAS_TRANSFORM))
            constants.setConstantValue(&hasSharpness, type: .bool, index: Int(PRISM_FC_HAS_SHARPNESS))

            let fragmentName = key.directYUV ? "fragmentDisplayNV12" : "fragmentDisplayRGB"
            let fragFn: MTLFunction
            do {
                fragFn = try shaderLibrary.makeFunction(name: fragmentName, constantValues: constants)
            } catch {
                logPipelineFailureOnce(
                    key: "display-fn:\(key)",
                    stage: "Display shader function build",
                    name: fragmentName,
                    error: error
                )
                return nil
            }
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vertexFunction
            desc.fragmentFunction = fragFn
            desc.colorAttachments[0].pixelFormat = key.pixelFormat
            do {
                let built = try compilePipeline(descriptor: desc)
                return UncheckedSendableBox(built)
            } catch {
                logPipelineFailureOnce(
                    key: "display-pso:\(key)",
                    stage: "Display pipeline compile",
                    name: fragmentName,
                    error: error
                )
                return nil
            }
        }?.value
    }

    func halationPipeline(for key: HalationPipelineKey) -> MTLRenderPipelineState? {
        halationPipelines.getOrBuild(for: key) {
            let constants = MTLFunctionConstantValues()
            var zeroUint: UInt32 = 0
            var hasColorConv = key.hasColorConv
            var hasEffects = key.hasEffects
            var falseBool = false
            constants.setConstantValue(&zeroUint, type: .uint, index: Int(PRISM_FC_DEINTERLACE_MODE))
            constants.setConstantValue(&zeroUint, type: .uint, index: Int(PRISM_FC_COMPOSITE_MODE))
            constants.setConstantValue(&zeroUint, type: .uint, index: Int(PRISM_FC_FILTER_MODE))
            constants.setConstantValue(&hasColorConv, type: .bool, index: Int(PRISM_FC_HAS_COLOR_CONV))
            constants.setConstantValue(&hasEffects, type: .bool, index: Int(PRISM_FC_HAS_EFFECTS))
            constants.setConstantValue(&falseBool, type: .bool, index: Int(PRISM_FC_CRT_SCANLINES))
            constants.setConstantValue(&falseBool, type: .bool, index: Int(PRISM_FC_CRT_PHOSPHOR))
            constants.setConstantValue(&falseBool, type: .bool, index: Int(PRISM_FC_HAS_TRANSFORM))
            constants.setConstantValue(&falseBool, type: .bool, index: Int(PRISM_FC_HAS_SHARPNESS))

            let fragFn: MTLFunction
            do {
                fragFn = try shaderLibrary.makeFunction(name: "fragmentCRTHalation", constantValues: constants)
            } catch {
                logPipelineFailureOnce(
                    key: "halation-fn:\(key)",
                    stage: "Halation shader function build",
                    name: "fragmentCRTHalation",
                    error: error
                )
                return nil
            }
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vertexFunction
            desc.fragmentFunction = fragFn
            desc.colorAttachments[0].pixelFormat = key.pixelFormat
            do {
                let built = try compilePipeline(descriptor: desc)
                return UncheckedSendableBox(built)
            } catch {
                logPipelineFailureOnce(
                    key: "halation-pso:\(key)",
                    stage: "Halation pipeline compile",
                    name: "fragmentCRTHalation",
                    error: error
                )
                return nil
            }
        }?.value
    }

    /// The pipelines one frame needs. Building one takes tens of milliseconds the first time.
    struct FramePipelineKeys: Hashable {
        let display: DisplayPipelineKey
        let halation: HalationPipelineKey?
        let unpack: UnpackPipelineKey?
    }

    /// True when a frame can be drawn without building a pipeline on the calling thread.
    func arePipelinesBuilt(_ keys: FramePipelineKeys) -> Bool {
        displayPipelines.isBuilt(keys.display)
            && (keys.halation.map(halationPipelines.isBuilt) ?? true)
            && (keys.unpack.map(unpackPipelines.isBuilt) ?? true)
    }

    /// Builds what `keys` lacks on background threads, one pipeline per thread. The group is done when
    /// every build has succeeded or failed.
    func buildPipelinesInBackground(_ keys: FramePipelineKeys) -> DispatchGroup {
        let group = DispatchGroup()
        let queue = DispatchQueue.global(qos: .userInitiated)
        queue.async(group: group) { [weak self] in _ = self?.displayPipeline(for: keys.display) }
        if let halation = keys.halation {
            queue.async(group: group) { [weak self] in _ = self?.halationPipeline(for: halation) }
        }
        if let unpack = keys.unpack {
            queue.async(group: group) { [weak self] in _ = self?.unpackPipeline(for: unpack) }
        }
        return group
    }

    func compilePipeline(descriptor: MTLRenderPipelineDescriptor) throws -> MTLRenderPipelineState {
        try testPipelineBuildHook.withLock { $0 }?()
        if let archiveStore {
            return try archiveStore.makeRenderPipelineState(device: device, descriptor: descriptor)
        }
        return try device.makeRenderPipelineState(descriptor: descriptor)
    }

    public func flushPipelineArchive(timeout: TimeInterval = 2.0) {
        archiveStore?.flushSync(timeout: timeout)
    }

    static func needsHalationPass(for effects: EffectSettings) -> Bool {
        let crtPhosphor = effects.crtPhosphorEnabled
            && (effects.phosphorIntensity > 0.001 || effects.phosphorGlow > 0.001)
        return crtPhosphor && effects.phosphorGlow > 0.001
    }

    /// Single source of truth for `DisplayPipelineKey`, shared by `makeFramePlan` and `prewarmDisplayKeys`.
    static func makeDisplayPipelineKey(
        for display: DisplaySettings,
        targetPixelFormat: MTLPixelFormat,
        hasColorConv: Bool,
        hasCustomLUT: Bool,
        useMetalFX: Bool,
        directYUV: Bool
    ) -> DisplayPipelineKey {
        let effects = display.effects
        let hasEffects = effects.pictureEnabled
            || (effects.customCubeEnabled && hasCustomLUT)
            || effects.vividEnabled
            || effects.monochromeEnabled
            || effects.lcdGridEnabled
        let crtScanlines = effects.crtScanlinesEnabled && effects.scanlineIntensity > 0.001
        let crtPhosphor = effects.crtPhosphorEnabled
            && (effects.phosphorIntensity > 0.001 || effects.phosphorGlow > 0.001)
        let stageBFilterMode: UInt32 = if useMetalFX {
            ScalingFilter.smooth.rawValue
        } else if display.scalingFilter == .metalFX {
            ScalingFilter.bicubic.rawValue
        } else {
            display.scalingFilter.rawValue
        }
        let hasSharpness = display.sharpness > 0.001 && stageBFilterMode != ScalingFilter.pixel.rawValue
        return DisplayPipelineKey(
            pixelFormat: targetPixelFormat,
            filterMode: stageBFilterMode,
            hasColorConv: hasColorConv,
            hasEffects: hasEffects,
            crtScanlines: crtScanlines,
            crtPhosphor: crtPhosphor,
            hasTransform: effects.transformFlags != 0,
            hasSharpness: hasSharpness,
            directYUV: directYUV
        )
    }

    static func prewarmColorConvVariants(
        for colorSpaceMode: ColorSpaceMode,
        targetPixelFormat: MTLPixelFormat
    ) -> [Bool] {
        if targetPixelFormat == .rgba16Float {
            return [true]
        }
        switch colorSpaceMode {
        case .auto:
            return [false, true]
        case .rec709, .rec601:
            return [false]
        case .displayP3, .rec2020, .hdr10PQ, .hlg:
            return [true]
        }
    }

    static func prewarmDisplayKeys(
        for display: DisplaySettings,
        includeEffectsInRecordings: Bool,
        isMetalFXSupported: Bool
    ) -> [DisplayPipelineKey] {
        var targetFormats: [MTLPixelFormat] = [.bgr10a2Unorm, .rgba16Float]
        if includeEffectsInRecordings {
            targetFormats.append(.bgra8Unorm)
        }
        let effects = display.effects
        let needsHalation = needsHalationPass(for: effects)
        let canUseDirectYUV = display.deinterlaceMode == .off
            && display.compositeFilter == .off
            && !needsHalation
        let metalFXModes: [Bool] = (display.scalingFilter == .metalFX && isMetalFXSupported)
            ? [true, false]
            : [false]

        var keys: [DisplayPipelineKey] = []
        var seen = Set<DisplayPipelineKey>()
        for format in targetFormats {
            let colorConvVariants = prewarmColorConvVariants(for: display.colorSpaceMode, targetPixelFormat: format)
            for useMetalFX in metalFXModes {
                let directVariants: [Bool] = (canUseDirectYUV && !useMetalFX) ? [false, true] : [false]
                for hasColorConv in colorConvVariants {
                    for direct in directVariants {
                        let key = makeDisplayPipelineKey(
                            for: display,
                            targetPixelFormat: format,
                            hasColorConv: hasColorConv,
                            hasCustomLUT: effects.customCubeEnabled,
                            useMetalFX: useMetalFX,
                            directYUV: direct
                        )
                        if seen.insert(key).inserted {
                            keys.append(key)
                        }
                    }
                }
            }
        }
        return keys
    }

    /// Pre-warms pipelines matching the user's saved display and recording settings off the main thread.
    public func prewarm(for display: DisplaySettings, includeEffectsInRecordings: Bool) {
        let metalFXSupported = isMetalFXSupported
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let keys = Self.prewarmDisplayKeys(
                for: display,
                includeEffectsInRecordings: includeEffectsInRecordings,
                isMetalFXSupported: metalFXSupported
            )
            for key in keys {
                _ = self.displayPipeline(for: key)
            }
            if Self.needsHalationPass(for: display.effects) {
                let hasEffects = keys.first?.hasEffects ?? false
                for hasColorConv in Set(keys.map(\.hasColorConv)) {
                    _ = self.halationPipeline(for: HalationPipelineKey(
                        pixelFormat: .rgba16Float,
                        hasColorConv: hasColorConv,
                        hasEffects: hasEffects
                    ))
                }
            }
            if display.deinterlaceMode != .off || display.compositeFilter != .off {
                let unpackFilter = display.scalingFilter == .metalFX
                    ? ScalingFilter.bicubic.rawValue
                    : display.scalingFilter.rawValue
                for kind in [UnpackSourceKind.nv12, .yuy2, .uyvy] {
                    _ = self.unpackPipeline(for: UnpackPipelineKey(
                        sourceKind: kind,
                        pixelFormat: .bgr10a2Unorm,
                        deinterlaceMode: display.deinterlaceMode.rawValue,
                        compositeMode: display.compositeFilter.rawValue,
                        filterMode: (kind == .nv12 && display.compositeFilter == .off) ? unpackFilter : 0
                    ))
                }
            }
        }
    }

    private static func makePipeline(
        device: MTLDevice,
        library: MTLLibrary,
        vertexFunction: MTLFunction,
        fragmentName: String,
        pixelFormat: MTLPixelFormat,
        secondaryPixelFormat: MTLPixelFormat? = nil
    ) throws -> MTLRenderPipelineState {
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vertexFunction
        desc.fragmentFunction = library.makeFunction(name: fragmentName)
        desc.colorAttachments[0].pixelFormat = pixelFormat
        if let secondaryPixelFormat {
            desc.colorAttachments[1].pixelFormat = secondaryPixelFormat
        }
        return try device.makeRenderPipelineState(descriptor: desc)
    }
}

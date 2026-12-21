import CoreImage
import CoreVideo
import Foundation
import Metal
import MetalFX
import os
import QuartzCore

/// Zero-copy Metal capture renderer supporting 10-bit HDR/EDR, multi-pass GPU effects,
/// offscreen processed snapshots, and hardware-encoded processed video output.
///
/// Synchronization:
/// - `configState` (`OSAllocatedUnfairLock<ConfigState>`): guards `metalLayer`, `display`, `edrHeadroom`,
///   custom LUT/shader state, reset generations, and detected HDR/P3 flags.
/// - `pipelineCache` (`MutexBox<PipelineCacheState>`): guards compiled unpack/display/halation PSOs
///   and deduplicated pipeline failure logs.
/// - `presentStateLock` (`OSAllocatedUnfairLock`): guards pending-present count, last commit time,
///   VSync skip count, render skip count, and active render path label.
/// - `previewPath`, `snapshotPath`, `recordingPath`, `replayPath` (`RenderPath`, each backed by `MutexBox`):
///   isolate per-output command queues, `CVMetalTextureCache`, render pass descriptors, scratch/history
///   textures, snapshot target, and preview color-attachment cache.
public final class MetalRenderer: Sendable {
    public enum OffscreenOutputKind: Sendable {
        case recording
        case replay
    }
    struct RenderUniforms {
        var scale: SIMD2<Float>
        var uvOrigin: SIMD2<Float>
        var uvSize: SIMD2<Float>
        var chromaOffset: SIMD2<Float>
        var videoWidth: UInt32
        var videoHeight: UInt32
        var targetWidth: UInt32
        var targetHeight: UInt32
        var ycbcrRangeMode: UInt32
        var ycbcrMatrixMode: UInt32
        var effectFlags: UInt32
        var transformFlags: UInt32
        var colorPrimariesMode: UInt32
        var transferMode: UInt32
        var outputMode: UInt32
        var edrHeadroom: Float
        var scanlineIntensity: Float
        var scanlineWeight: Float
        var phosphorIntensity: Float
        var phosphorGlow: Float
        var lcdGridIntensity: Float
        var monochromeIntensity: Float
        var monochromeTint: Float
        var vividIntensity: Float
        var vividContrast: Float
        var cubeIntensity: Float
        var lutSize: Float
        var timeSeconds: Float
        var pictureBrightness: Float
        var pictureContrast: Float
        var pictureGamma: Float
        var pictureSaturation: Float
        var lutDomainMinR: Float
        var lutDomainMinG: Float
        var lutDomainMinB: Float
        var lutDomainInvRangeR: Float
        var lutDomainInvRangeG: Float
        var lutDomainInvRangeB: Float
        var sharpness: Float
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
        let dummyLUTTexture: MTLTexture
        let dummyHalationTexture: MTLTexture
        let snapshotCIContext: CIContext
    }

    struct PipelineCacheState {
        var unpack: [UnpackPipelineKey: MTLRenderPipelineState] = [:]
        var display: [DisplayPipelineKey: MTLRenderPipelineState] = [:]
        var halation: [HalationPipelineKey: MTLRenderPipelineState] = [:]
        var loggedFailures: Set<String> = []
    }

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
        var ghostingResetGeneration: UInt64 = 0
        var colorResetGeneration: UInt64 = 0
    }

    struct PostTargetKey: Equatable {
        let width: Int
        let height: Int
        let pixelFormat: MTLPixelFormat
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
    var dummyLUTTexture: MTLTexture { metal.value.dummyLUTTexture }
    var dummyHalationTexture: MTLTexture { metal.value.dummyHalationTexture }
    var snapshotCIContext: CIContext { metal.value.snapshotCIContext }

    /// Whether this GPU supports Apple MetalFX spatial upscaling (`MTLFXSpatialScaler`).
    public let isMetalFXSupported: Bool
    private let pipelineCache = MutexBox(PipelineCacheState())
    /// Serializes cold-start pipeline compilation on cache misses so background pre-warm and live
    /// rendering never compile the same specialization key concurrently. Cache hits stay fast.
    private let pipelineCompileLock = UncheckedSendableBox(NSLock())
    /// One context per output: live preview, processed snapshots, processed recordings, and Instant Replay.
    let previewPath: RenderPath
    let snapshotPath: RenderPath
    let recordingPath: RenderPath
    let replayPath: RenderPath
    let previewInFlightSemaphore = DispatchSemaphore(value: 2)
    let presentStateLock = OSAllocatedUnfairLock(
        initialState: (pending: 0, lastCommit: 0.0, vsyncSkips: 0, renderSkips: 0, pathLabel: "—", metalFXActive: false)
    )
    let renderStartTime = CFAbsoluteTimeGetCurrent()
    let configState = OSAllocatedUnfairLock(initialState: ConfigState())

    public init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let commandQueue = device.makeCommandQueue(),
              let offscreenCommandQueue = device.makeCommandQueue() else {
            return nil
        }
        commandQueue.label = "com.prism.metal.preview"
        offscreenCommandQueue.label = "com.prism.metal.offscreen"
        self.isMetalFXSupported = MTLFXSpatialScalerDescriptor.supportsDevice(device)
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
        } catch {
            return nil
        }

        let dummyDesc = MTLTextureDescriptor()
        dummyDesc.textureType = .type3D
        dummyDesc.pixelFormat = .rgba8Unorm
        dummyDesc.width = 1
        dummyDesc.height = 1
        dummyDesc.depth = 1
        dummyDesc.usage = [.shaderRead]
        guard let dummy = device.makeTexture(descriptor: dummyDesc) else {
            return nil
        }
        var whitePixel: [UInt8] = [255, 255, 255, 255]
        dummy.replace(region: MTLRegionMake3D(0, 0, 0, 1, 1, 1), mipmapLevel: 0, slice: 0, withBytes: &whitePixel, bytesPerRow: 4, bytesPerImage: 4)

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
        // 2. Fallback: compile Shaders.metal from bundle resources at runtime.
        if let url = Bundle.module.url(forResource: "Shaders", withExtension: "metal"),
           let source = try? String(contentsOf: url, encoding: .utf8),
           let lib = try? device.makeLibrary(source: source, options: nil) {
            return lib
        }
        return device.makeDefaultLibrary()
    }

    private func logPipelineFailureOnce(key: String, stage: String, name: String, error: Error) {
        let isFirst = pipelineCache.withLock { $0.loggedFailures.insert(key).inserted }
        guard isFirst else { return }
        PrismLog.render.error(
            "\(stage, privacy: .public) failed (\(name, privacy: .public)): \(error.localizedDescription, privacy: .private)"
        )
    }

    func unpackPipeline(for key: UnpackPipelineKey) -> MTLRenderPipelineState? {
        if let cached = pipelineCache.withLock({ $0.unpack[key] }) {
            return cached
        }
        pipelineCompileLock.value.lock()
        defer { pipelineCompileLock.value.unlock() }
        if let cached = pipelineCache.withLock({ $0.unpack[key] }) {
            return cached
        }

        let constants = MTLFunctionConstantValues()
        var deinterlace = key.deinterlaceMode
        var composite = key.compositeMode
        var filter = key.filterMode
        var falseBool = false
        constants.setConstantValue(&deinterlace, type: .uint, index: 0)
        constants.setConstantValue(&composite, type: .uint, index: 1)
        constants.setConstantValue(&filter, type: .uint, index: 2)
        constants.setConstantValue(&falseBool, type: .bool, index: 3)
        constants.setConstantValue(&falseBool, type: .bool, index: 4)
        constants.setConstantValue(&falseBool, type: .bool, index: 5)
        constants.setConstantValue(&falseBool, type: .bool, index: 6)
        constants.setConstantValue(&falseBool, type: .bool, index: 7)
        constants.setConstantValue(&falseBool, type: .bool, index: 8)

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
        let built: MTLRenderPipelineState
        do {
            built = try device.makeRenderPipelineState(descriptor: desc)
        } catch {
            logPipelineFailureOnce(
                key: "unpack-pso:\(key)",
                stage: "Unpack pipeline compile",
                name: key.sourceKind.fragmentName,
                error: error
            )
            return nil
        }

        pipelineCache.withLock { $0.unpack[key] = built }
        return built
    }

    func displayPipeline(for key: DisplayPipelineKey) -> MTLRenderPipelineState? {
        if let cached = pipelineCache.withLock({ $0.display[key] }) {
            return cached
        }
        pipelineCompileLock.value.lock()
        defer { pipelineCompileLock.value.unlock() }
        if let cached = pipelineCache.withLock({ $0.display[key] }) {
            return cached
        }

        let constants = MTLFunctionConstantValues()
        var zeroUint: UInt32 = 0
        var filter = key.filterMode
        var hasColorConv = key.hasColorConv
        var hasEffects = key.hasEffects
        var crtScanlines = key.crtScanlines
        var crtPhosphor = key.crtPhosphor
        var hasTransform = key.hasTransform
        var hasSharpness = key.hasSharpness
        constants.setConstantValue(&zeroUint, type: .uint, index: 0)
        constants.setConstantValue(&zeroUint, type: .uint, index: 1)
        constants.setConstantValue(&filter, type: .uint, index: 2)
        constants.setConstantValue(&hasColorConv, type: .bool, index: 3)
        constants.setConstantValue(&hasEffects, type: .bool, index: 4)
        constants.setConstantValue(&crtScanlines, type: .bool, index: 5)
        constants.setConstantValue(&crtPhosphor, type: .bool, index: 6)
        constants.setConstantValue(&hasTransform, type: .bool, index: 7)
        constants.setConstantValue(&hasSharpness, type: .bool, index: 8)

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
        let built: MTLRenderPipelineState
        do {
            built = try device.makeRenderPipelineState(descriptor: desc)
        } catch {
            logPipelineFailureOnce(
                key: "display-pso:\(key)",
                stage: "Display pipeline compile",
                name: fragmentName,
                error: error
            )
            return nil
        }

        pipelineCache.withLock { $0.display[key] = built }
        return built
    }

    func halationPipeline(for key: HalationPipelineKey) -> MTLRenderPipelineState? {
        if let cached = pipelineCache.withLock({ $0.halation[key] }) {
            return cached
        }
        pipelineCompileLock.value.lock()
        defer { pipelineCompileLock.value.unlock() }
        if let cached = pipelineCache.withLock({ $0.halation[key] }) {
            return cached
        }

        let constants = MTLFunctionConstantValues()
        var zeroUint: UInt32 = 0
        var hasColorConv = key.hasColorConv
        var hasEffects = key.hasEffects
        var falseBool = false
        constants.setConstantValue(&zeroUint, type: .uint, index: 0)
        constants.setConstantValue(&zeroUint, type: .uint, index: 1)
        constants.setConstantValue(&zeroUint, type: .uint, index: 2)
        constants.setConstantValue(&hasColorConv, type: .bool, index: 3)
        constants.setConstantValue(&hasEffects, type: .bool, index: 4)
        constants.setConstantValue(&falseBool, type: .bool, index: 5)
        constants.setConstantValue(&falseBool, type: .bool, index: 6)
        constants.setConstantValue(&falseBool, type: .bool, index: 7)
        constants.setConstantValue(&falseBool, type: .bool, index: 8)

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
        let built: MTLRenderPipelineState
        do {
            built = try device.makeRenderPipelineState(descriptor: desc)
        } catch {
            logPipelineFailureOnce(
                key: "halation-pso:\(key)",
                stage: "Halation pipeline compile",
                name: "fragmentCRTHalation",
                error: error
            )
            return nil
        }

        pipelineCache.withLock { $0.halation[key] = built }
        return built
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

import CoreImage
import CoreMedia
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
/// - `configLock` (`OSAllocatedUnfairLock`): guards `metalLayer`, `display`, `edrHeadroom`,
///   `customLUTTexture`, `customLUTSize`, `customLUTDomainMin`, `customLUTDomainInvRange`,
///   `customEffectPipeline`, `customEffectOffscreenPipeline`, `ghostingResetGeneration`,
///   `colorResetGeneration`, `_detectedHDRSignal`, `_detectedHDRTransfer`, `_detectedDisplayP3Primaries`.
/// - `pipelineCacheLock` (`OSAllocatedUnfairLock`): guards `unpackPipelineCache`,
///   `displayPipelineCache`, `halationPipelineCache`, `loggedPipelineFailures`.
/// - `presentStateLock` (`OSAllocatedUnfairLock`): guards pending-present count, last commit time,
///   VSync skip count, and active render path label.
/// - `snapshotPath.lock` (`NSLock`): guards `snapshotTexture` and `snapshotPath` mutable state.
/// - `recordingPath.lock` (`NSLock`): guards `recordingPath` mutable state.
/// - Preview render thread (`com.prism.metal.render`) only: `previewPath` mutable state,
///   `renderedColorResetGeneration`, `lastMatrixWidth`, `lastMatrixHeight`, `lastMatrixPixelFormat`,
///   `colorAttachmentCheckCounter`, `lastObservedMatrixMode`, `lastObservedPrimariesMode`,
///   `lastObservedTransferMode`.
public final class MetalRenderer: @unchecked Sendable {
    struct RenderUniforms {
        var scale: SIMD2<Float>
        var uvOrigin: SIMD2<Float>
        var uvSize: SIMD2<Float>
        var videoWidth: UInt32
        var videoHeight: UInt32
        var targetWidth: UInt32
        var targetHeight: UInt32
        var isFullRange: UInt32
        var deinterlaceMode: UInt32
        var ycbcrMatrixMode: UInt32
        var filterMode: UInt32
        var compositeMode: UInt32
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

    let device: MTLDevice
    /// Whether this GPU supports Apple MetalFX spatial upscaling (`MTLFXSpatialScaler`).
    public let isMetalFXSupported: Bool
    /// Live preview only, so preview frames never queue behind offscreen work.
    private let commandQueue: MTLCommandQueue
    /// Processed recording frames and snapshots (full-resolution offscreen renders).
    private let offscreenCommandQueue: MTLCommandQueue

    private let shaderLibrary: MTLLibrary
    let vertexFunction: MTLFunction
    private let pipelineCacheLock = OSAllocatedUnfairLock()
    private var unpackPipelineCache: [UnpackPipelineKey: MTLRenderPipelineState] = [:]
    private var displayPipelineCache: [DisplayPipelineKey: MTLRenderPipelineState] = [:]
    private var halationPipelineCache: [HalationPipelineKey: MTLRenderPipelineState] = [:]
    private var loggedPipelineFailures: Set<String> = []
    let sdrGhostBlendPipeline: MTLRenderPipelineState
    let offscreenGhostBlendPipeline: MTLRenderPipelineState
    let hdrGhostBlendPipeline: MTLRenderPipelineState

    let dummyLUTTexture: MTLTexture
    let dummyHalationTexture: MTLTexture
    /// Everything one output (preview, snapshot or recording) keeps between frames: its command
    /// queue, its render pass descriptors, its scratch/history textures, and its ghosting generation.
    ///
    /// Synchronization:
    /// - `snapshotPath` and `recordingPath`: `lock` (`NSLock`) guards `passState`, `ghostingGeneration`,
    ///   `textureCache`, and the reusable `MTLRenderPassDescriptor` instances.
    /// - `previewPath`: accessed exclusively from the serial `com.prism.metal.render` queue (no lock).
    final class RenderPath: @unchecked Sendable {
        let queue: MTLCommandQueue
        /// Dedicated CoreVideo texture cache per path (`CVMetalTextureCache` is not thread-safe).
        let textureCache: CVMetalTextureCache
        let unpackPass = MetalRenderer.makeDontCareRenderPassDescriptor()
        let halationPass = MetalRenderer.makeDontCareRenderPassDescriptor()
        let displayPass = MetalRenderer.makeClearRenderPassDescriptor()
        let postPass = MetalRenderer.makeDontCareRenderPassDescriptor()
        let lock = NSLock()
        var passState = PassState()
        var ghostingGeneration: UInt64 = 0

        init(queue: MTLCommandQueue, textureCache: CVMetalTextureCache) {
            self.queue = queue
            self.textureCache = textureCache
        }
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

    var customLUTTexture: MTLTexture?
    var customLUTSize: Float = 0
    var customLUTDomainMin = SIMD3<Float>(0, 0, 0)
    var customLUTDomainInvRange = SIMD3<Float>(1, 1, 1)
    var customEffectPipeline: MTLRenderPipelineState?
    var customEffectOffscreenPipeline: MTLRenderPipelineState?
    var snapshotTexture: MTLTexture?
    /// One context per output: the live preview, processed snapshots, and processed recording frames.
    let previewPath: RenderPath
    let snapshotPath: RenderPath
    let recordingPath: RenderPath
    let snapshotCIContext: CIContext
    private let previewInFlightSemaphore = DispatchSemaphore(value: 2)
    let presentStateLock = OSAllocatedUnfairLock(initialState: (pending: 0, lastCommit: 0.0, vsyncSkips: 0, pathLabel: "—"))
    private let renderStartTime = CFAbsoluteTimeGetCurrent()
    private var ghostingResetGeneration: UInt64 = 0
    private var colorResetGeneration: UInt64 = 0
    var renderedColorResetGeneration: UInt64 = 0
    var lastMatrixWidth = 0
    var lastMatrixHeight = 0
    var lastMatrixPixelFormat: OSType = 0
    var colorAttachmentCheckCounter: UInt64 = 0
    var lastObservedMatrixMode: UInt32?
    var lastObservedPrimariesMode: UInt32?
    var lastObservedTransferMode: UInt32?

    let configLock = OSAllocatedUnfairLock()
    private weak var metalLayer: CAMetalLayer?
    /// Everything the UI controls about the picture, guarded by `configLock`.
    var display = DisplaySettings()
    private var edrHeadroom: Float = 1.0
    private var _detectedHDRSignal = false
    /// Transfer of the detected HDR signal (1 = PQ, 2 = HLG); 0 when SDR.
    private var _detectedHDRTransfer: UInt32 = 0
    private var _detectedDisplayP3Primaries = false

    public init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let commandQueue = device.makeCommandQueue(),
              let offscreenCommandQueue = device.makeCommandQueue() else {
            return nil
        }
        commandQueue.label = "com.prism.metal.preview"
        offscreenCommandQueue.label = "com.prism.metal.offscreen"
        self.device = device
        self.isMetalFXSupported = MTLFXSpatialScalerDescriptor.supportsDevice(device)
        self.commandQueue = commandQueue
        self.offscreenCommandQueue = offscreenCommandQueue
        self.snapshotCIContext = CIContext(mtlDevice: device, options: [.cacheIntermediates: false])

        func makeTextureCache() -> CVMetalTextureCache? {
            var cache: CVMetalTextureCache?
            guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess else {
                return nil
            }
            return cache
        }
        guard let previewCache = makeTextureCache(),
              let snapshotCache = makeTextureCache(),
              let recordingCache = makeTextureCache() else {
            return nil
        }

        guard let library = Self.loadShaderLibrary(device: device),
              let vFunc = library.makeFunction(name: "vertexPassThrough") else {
            return nil
        }
        self.shaderLibrary = library
        self.vertexFunction = vFunc

        do {
            self.sdrGhostBlendPipeline = try Self.makePipeline(
                device: device, library: library, vertexFunction: vFunc,
                fragmentName: "fragmentGhostBlend", pixelFormat: .bgr10a2Unorm, secondaryPixelFormat: .bgr10a2Unorm
            )
            self.offscreenGhostBlendPipeline = try Self.makePipeline(
                device: device, library: library, vertexFunction: vFunc,
                fragmentName: "fragmentGhostBlend", pixelFormat: .bgra8Unorm, secondaryPixelFormat: .bgra8Unorm
            )
            self.hdrGhostBlendPipeline = try Self.makePipeline(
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
        self.dummyLUTTexture = dummy

        let dummyHaloDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: 1, height: 1, mipmapped: false
        )
        dummyHaloDesc.usage = [.shaderRead]
        guard let dummyHalo = device.makeTexture(descriptor: dummyHaloDesc) else {
            return nil
        }
        var zeroHalo: [UInt16] = [0, 0, 0, 0]
        dummyHalo.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &zeroHalo, bytesPerRow: 8)
        self.dummyHalationTexture = dummyHalo

        // Preview frames never queue behind full-resolution offscreen work, and each path owns
        // its own CVMetalTextureCache so concurrent preview/snapshot/recording threads never race.
        self.previewPath = RenderPath(queue: commandQueue, textureCache: previewCache)
        self.snapshotPath = RenderPath(queue: offscreenCommandQueue, textureCache: snapshotCache)
        self.recordingPath = RenderPath(queue: offscreenCommandQueue, textureCache: recordingCache)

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
        pipelineCacheLock.lock()
        let isFirst = loggedPipelineFailures.insert(key).inserted
        pipelineCacheLock.unlock()
        guard isFirst else { return }
        PrismLog.render.error(
            "\(stage, privacy: .public) failed (\(name, privacy: .public)): \(error.localizedDescription, privacy: .private)"
        )
    }

    func unpackPipeline(for key: UnpackPipelineKey) -> MTLRenderPipelineState? {
        pipelineCacheLock.lock()
        if let cached = unpackPipelineCache[key] {
            pipelineCacheLock.unlock()
            return cached
        }
        pipelineCacheLock.unlock()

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

        pipelineCacheLock.lock()
        unpackPipelineCache[key] = built
        pipelineCacheLock.unlock()
        return built
    }

    func displayPipeline(for key: DisplayPipelineKey) -> MTLRenderPipelineState? {
        pipelineCacheLock.lock()
        if let cached = displayPipelineCache[key] {
            pipelineCacheLock.unlock()
            return cached
        }
        pipelineCacheLock.unlock()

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

        pipelineCacheLock.lock()
        displayPipelineCache[key] = built
        pipelineCacheLock.unlock()
        return built
    }

    func halationPipeline(for key: HalationPipelineKey) -> MTLRenderPipelineState? {
        pipelineCacheLock.lock()
        if let cached = halationPipelineCache[key] {
            pipelineCacheLock.unlock()
            return cached
        }
        pipelineCacheLock.unlock()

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

        pipelineCacheLock.lock()
        halationPipelineCache[key] = built
        pipelineCacheLock.unlock()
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

    // MARK: - Layer & Configuration

    public func attach(metalLayer: CAMetalLayer) {
        metalLayer.device = device
        metalLayer.pixelFormat = .bgr10a2Unorm
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = true
        metalLayer.presentsWithTransaction = false
        // Triple-buffering (macOS default) is required in composited windows because WindowServer
        // holds 2 drawables simultaneously (1 scanning out + 1 latched for the next VSync).
        // Using 2 drawables starves nextDrawable(), stalling videoQueue by up to 16.7 ms per frame.
        metalLayer.maximumDrawableCount = 3
        presentStateLock.withLock { st in
            st.pending = 0
            st.lastCommit = 0
            st.vsyncSkips = 0
            st.pathLabel = "—"
        }
        configLock.lock()
        self.metalLayer = metalLayer
        configLock.unlock()
    }

    public func rendererDiagnostics() -> (vsyncSkips: Int, pathLabel: String) {
        presentStateLock.withLock { ($0.vsyncSkips, $0.pathLabel) }
    }

    public func resetVSyncSkipCount() {
        presentStateLock.withLock { $0.vsyncSkips = 0 }
    }

    /// Applies all display options in one step (what `MetalVideoView` calls on every update).
    public func apply(_ settings: DisplaySettings, edrHeadroom: Float) {
        updateDisplay { display in
            display = settings
        }
        configLock.lock()
        self.edrHeadroom = max(1.0, edrHeadroom)
        configLock.unlock()
    }

    public func setAspectRatioOverride(_ ratio: AspectRatioOverride) {
        updateDisplay { $0.aspectRatioOverride = ratio }
    }

    public func setOverscan(x: Float, y: Float) {
        updateDisplay {
            $0.overscanX = x
            $0.overscanY = y
        }
    }

    public func setScalingFilter(_ filter: ScalingFilter) {
        updateDisplay { $0.scalingFilter = filter }
    }

    public func setColorRangeOverride(_ range: ColorRangeOverride) {
        updateDisplay { $0.colorRangeOverride = range }
    }

    public func setColorSpaceMode(_ mode: ColorSpaceMode) {
        updateDisplay { $0.colorSpaceMode = mode }
    }

    public func setEDRHeadroom(_ headroom: Float) {
        configLock.lock()
        self.edrHeadroom = max(1.0, headroom)
        configLock.unlock()
    }

    public func setCompositeFilter(_ mode: CompositeFilterMode) {
        updateDisplay { $0.compositeFilter = mode }
    }

    public func setEffectSettings(_ settings: EffectSettings) {
        updateDisplay { $0.effects = settings }
    }

    /// Mutates the display settings under the lock, clamping overscan and noting when LCD ghosting
    /// is switched on (its history must restart rather than blend in a stale frame).
    private func updateDisplay(_ change: (inout DisplaySettings) -> Void) {
        configLock.lock()
        defer { configLock.unlock() }
        let wasGhosting = display.effects.lcdGhostingEnabled
        change(&display)
        display.overscanX = min(max(display.overscanX, 0), 0.15)
        display.overscanY = min(max(display.overscanY, 0), 0.15)
        if !wasGhosting && display.effects.lcdGhostingEnabled {
            ghostingResetGeneration &+= 1
        }
    }

    public var isHDRSignalDetected: Bool {
        configLock.lock()
        defer { configLock.unlock() }
        return _detectedHDRSignal || display.colorSpaceMode.isHDR
    }

    public var isDisplayP3SignalDetected: Bool {
        configLock.lock()
        defer { configLock.unlock() }
        return display.colorSpaceMode == .displayP3 || (display.colorSpaceMode == .auto && _detectedDisplayP3Primaries)
    }

    /// The HDR transfer of the live signal: the explicit Color Space choice if it is HDR, otherwise the
    /// detected one (`.hdr10PQ` or `.hlg`), or `nil` for SDR.
    public var activeHDRMode: ColorSpaceMode? {
        configLock.lock()
        defer { configLock.unlock() }
        if display.colorSpaceMode.isHDR { return display.colorSpaceMode }
        guard _detectedHDRSignal else { return nil }
        return _detectedHDRTransfer == 2 ? .hlg : .hdr10PQ
    }

    public func resetColorDetection() {
        configLock.lock()
        _detectedHDRSignal = false
        _detectedHDRTransfer = 0
        _detectedDisplayP3Primaries = false
        colorResetGeneration &+= 1
        configLock.unlock()
    }

    /// A consistent copy of everything a frame needs, taken under `configLock` once per frame.
    struct FrameConfig {
        let layer: CAMetalLayer?
        let display: DisplaySettings
        let edrHeadroom: Float
        let lutTexture: MTLTexture?
        let lutSize: Float
        let lutDomainMin: SIMD3<Float>
        let lutDomainInvRange: SIMD3<Float>
        let customPipeline: MTLRenderPipelineState?
        let customOffscreenPipeline: MTLRenderPipelineState?
        let ghostingGen: UInt64
        let colorResetGen: UInt64
        let prevDetectedHDR: Bool
        let prevDetectedTransfer: UInt32
        let prevDetectedDisplayP3: Bool
    }

    func captureFrameConfig() -> FrameConfig {
        configLock.lock()
        defer { configLock.unlock() }
        return FrameConfig(
            layer: metalLayer,
            display: display,
            edrHeadroom: edrHeadroom,
            lutTexture: customLUTTexture,
            lutSize: customLUTSize,
            lutDomainMin: customLUTDomainMin,
            lutDomainInvRange: customLUTDomainInvRange,
            customPipeline: customEffectPipeline,
            customOffscreenPipeline: customEffectOffscreenPipeline,
            ghostingGen: ghostingResetGeneration,
            colorResetGen: colorResetGeneration,
            prevDetectedHDR: _detectedHDRSignal,
            prevDetectedTransfer: _detectedHDRTransfer,
            prevDetectedDisplayP3: _detectedDisplayP3Primaries
        )
    }

    // MARK: - Frame Rendering

    /// Renders a CVPixelBuffer immediately to the attached CAMetalLayer with zero-copy texture wrapping.
    /// Returns the CPU encode/submit duration in seconds, or nil if no drawable was available.
    /// When `onGPUCompleted` is supplied, invokes it upon GPU completion with total render latency
    /// (`nextDrawable()` wait + CPU encode + GPU execution).
    @discardableResult
    public func render(
        pixelBuffer: CVPixelBuffer,
        onGPUCompleted: (@Sendable (Double) -> Void)? = nil
    ) -> Double? {
        // Non-blocking in-flight cap: if 2 GPU frames are still executing, drop this frame
        // immediately rather than piling up command buffers and building GPU latency.
        guard previewInFlightSemaphore.wait(timeout: .now()) == .success else {
            return nil
        }
        var semaphoreTransferred = false
        defer {
            if !semaphoreTransferred {
                previewInFlightSemaphore.signal()
            }
        }

        let startTime = CFAbsoluteTimeGetCurrent()
        let startMediaTime = CACurrentMediaTime()
        let config = captureFrameConfig()

        if config.colorResetGen != renderedColorResetGeneration {
            renderedColorResetGeneration = config.colorResetGen
            lastMatrixWidth = 0
            lastMatrixHeight = 0
            lastMatrixPixelFormat = 0
            colorAttachmentCheckCounter = 0
            lastObservedMatrixMode = nil
            lastObservedPrimariesMode = nil
            lastObservedTransferMode = nil
        }

        guard let layer = config.layer else {
            return nil
        }
        let textureCache = previewPath.textureCache

        // VSync anti-buildup guard: when capture clock drifts slightly faster than the display's
        // VSync (~80 ppm = 1 extra frame every ~3 minutes), a FIFO swapchain fills all 3 drawables
        // and blocks nextDrawable() for ~14-17 ms on every frame. Skipping that 1 excess drift frame
        // drains the swapchain immediately while preserving smooth 60 FPS output.
        let isVSyncActive = layer.displaySyncEnabled
        if isVSyncActive {
            let shouldSkipForVSyncBuildup = presentStateLock.withLock { st -> Bool in
                if st.pending >= 3 && (startMediaTime - st.lastCommit) > 0.25 {
                    st.pending = 0
                }
                if st.pending >= 3 {
                    st.vsyncSkips += 1
                    return true
                }
                return false
            }
            if shouldSkipForVSyncBuildup {
                return nil
            }
        }

        let drawableSize = layer.drawableSize
        guard drawableSize.width > 0, drawableSize.height > 0 else {
            return nil
        }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard width >= 2, height >= 2,
              PixelFormatClassifier.zeroCopySupportedFormats.contains(pixelFormat) else {
            return nil
        }

        let scale = Self.computeAspectScale(
            videoWidth: Float(width),
            videoHeight: Float(height),
            viewWidth: Float(drawableSize.width),
            viewHeight: Float(drawableSize.height),
            mode: config.display.scalingMode,
            aspectOverride: config.display.aspectRatioOverride,
            swapsAxes: config.display.effects.isQuarterTurnRotated
        )

        if width != lastMatrixWidth || height != lastMatrixHeight || pixelFormat != lastMatrixPixelFormat {
            lastMatrixWidth = width
            lastMatrixHeight = height
            lastMatrixPixelFormat = pixelFormat
            colorAttachmentCheckCounter = 0
            lastObservedMatrixMode = nil
            lastObservedPrimariesMode = nil
            lastObservedTransferMode = nil
            previewPath.passState.hasPrevious = false
        }

        let resolvedColor = resolveColorPipeline(
            pixelBuffer: pixelBuffer,
            width: width,
            height: height,
            mode: config.display.colorSpaceMode
        )

        let detectedP3 = (!resolvedColor.isHDR && resolvedColor.primaries == 1)
        if resolvedColor.isHDR != config.prevDetectedHDR
            || resolvedColor.transfer != config.prevDetectedTransfer
            || detectedP3 != config.prevDetectedDisplayP3 {
            configLock.lock()
            _detectedHDRSignal = resolvedColor.isHDR
            _detectedHDRTransfer = resolvedColor.transfer
            _detectedDisplayP3Primaries = detectedP3
            configLock.unlock()
        }

        // Acquire CAMetalDrawable as late as possible (after Stage A unpack + Stage A2 halation)
        // so the drawable is never held during setup or offscreen prepasses.
        var acquiredDrawable: CAMetalDrawable?
        guard let commandBuffer = encodeFrame(
            source: FrameSource(pixelBuffer),
            target: FrameTarget(
                pixelFormat: layer.pixelFormat,
                width: Int(drawableSize.width),
                height: Int(drawableSize.height),
                acquire: {
                    guard let drawable = layer.nextDrawable() else { return nil }
                    acquiredDrawable = drawable
                    return drawable.texture
                }
            ),
            scale: scale,
            timeSeconds: Float(max(0, startTime - renderStartTime)),
            config: config,
            resolvedColor: resolvedColor,
            textureCache: textureCache,
            path: previewPath,
            options: FrameOptions(allowGhosting: true)
        ), let drawable = acquiredDrawable else {
            return nil
        }

        let sem = previewInFlightSemaphore
        commandBuffer.addCompletedHandler { buffer in
            sem.signal()
            guard let onGPUCompleted else { return }
            let gpuEnd = buffer.gpuEndTime
            if gpuEnd > startMediaTime, (gpuEnd - startMediaTime) < 1.0 {
                onGPUCompleted(gpuEnd - startMediaTime)
            } else if buffer.gpuEndTime > buffer.gpuStartTime, (buffer.gpuEndTime - buffer.gpuStartTime) < 1.0 {
                onGPUCompleted(buffer.gpuEndTime - buffer.gpuStartTime)
            }
        }
        semaphoreTransferred = true

        if isVSyncActive {
            let presentLock = presentStateLock
            presentLock.withLock { st in
                st.pending += 1
                st.lastCommit = startMediaTime
            }
            drawable.addPresentedHandler { _ in
                presentLock.withLock { st in
                    st.pending = max(0, st.pending - 1)
                }
            }
        }

        commandBuffer.present(drawable)
        commandBuffer.commit()

        // Flush unused entries every frame so completed CVPixelBuffers return immediately
        // to AVCaptureVideoDataOutput's IOSurface pool (active frame stays pinned until GPU completes).
        CVMetalTextureCacheFlush(textureCache, 0)

        return CFAbsoluteTimeGetCurrent() - startTime
    }

}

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
    private struct RenderUniforms {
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

    private enum UnpackSourceKind: Hashable {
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

    private struct UnpackPipelineKey: Hashable {
        let sourceKind: UnpackSourceKind
        let pixelFormat: MTLPixelFormat
        let deinterlaceMode: UInt32
        let compositeMode: UInt32
        var filterMode: UInt32 = 0
    }

    private struct DisplayPipelineKey: Hashable {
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

    private struct HalationPipelineKey: Hashable {
        let pixelFormat: MTLPixelFormat
        let hasColorConv: Bool
        let hasEffects: Bool
    }

    private static let biPlanarYUVFormats: Set<OSType> = [
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
        kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
        kCVPixelFormatType_422YpCbCr10BiPlanarFullRange
    ]

    private let device: MTLDevice
    /// Whether this GPU supports Apple MetalFX spatial upscaling (`MTLFXSpatialScaler`).
    public let isMetalFXSupported: Bool
    /// Live preview only, so preview frames never queue behind offscreen work.
    private let commandQueue: MTLCommandQueue
    /// Processed recording frames and snapshots (full-resolution offscreen renders).
    private let offscreenCommandQueue: MTLCommandQueue

    private let shaderLibrary: MTLLibrary
    private let vertexFunction: MTLFunction
    private let pipelineCacheLock = OSAllocatedUnfairLock()
    private var unpackPipelineCache: [UnpackPipelineKey: MTLRenderPipelineState] = [:]
    private var displayPipelineCache: [DisplayPipelineKey: MTLRenderPipelineState] = [:]
    private var halationPipelineCache: [HalationPipelineKey: MTLRenderPipelineState] = [:]
    private var loggedPipelineFailures: Set<String> = []
    private let sdrGhostBlendPipeline: MTLRenderPipelineState
    private let offscreenGhostBlendPipeline: MTLRenderPipelineState
    private let hdrGhostBlendPipeline: MTLRenderPipelineState

    private let dummyLUTTexture: MTLTexture
    private let dummyHalationTexture: MTLTexture
    /// Everything one output (preview, snapshot or recording) keeps between frames: its command
    /// queue, its render pass descriptors, its scratch/history textures, and its ghosting generation.
    ///
    /// Synchronization:
    /// - `snapshotPath` and `recordingPath`: `lock` (`NSLock`) guards `passState`, `ghostingGeneration`,
    ///   `textureCache`, and the reusable `MTLRenderPassDescriptor` instances.
    /// - `previewPath`: accessed exclusively from the serial `com.prism.metal.render` queue (no lock).
    private final class RenderPath: @unchecked Sendable {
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

    private struct PostTargetKey: Equatable {
        let width: Int
        let height: Int
        let pixelFormat: MTLPixelFormat
    }

    private struct SpatialScalerKey: Equatable {
        let inputWidth: Int
        let inputHeight: Int
        let outputWidth: Int
        let outputHeight: Int
        let pixelFormat: MTLPixelFormat
        let isHDR: Bool
    }

    private struct PassState {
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

    private var customLUTTexture: MTLTexture?
    private var customLUTSize: Float = 0
    private var customLUTDomainMin = SIMD3<Float>(0, 0, 0)
    private var customLUTDomainInvRange = SIMD3<Float>(1, 1, 1)
    private var customEffectPipeline: MTLRenderPipelineState?
    private var customEffectOffscreenPipeline: MTLRenderPipelineState?
    private var snapshotTexture: MTLTexture?
    /// One context per output: the live preview, processed snapshots, and processed recording frames.
    private let previewPath: RenderPath
    private let snapshotPath: RenderPath
    private let recordingPath: RenderPath
    private let snapshotCIContext: CIContext
    private let previewInFlightSemaphore = DispatchSemaphore(value: 2)
    private let presentStateLock = OSAllocatedUnfairLock(initialState: (pending: 0, lastCommit: 0.0, vsyncSkips: 0, pathLabel: "—"))
    private let renderStartTime = CFAbsoluteTimeGetCurrent()
    private var ghostingResetGeneration: UInt64 = 0
    private var colorResetGeneration: UInt64 = 0
    private var renderedColorResetGeneration: UInt64 = 0
    private var lastMatrixWidth = 0
    private var lastMatrixHeight = 0
    private var lastMatrixPixelFormat: OSType = 0
    private var colorAttachmentCheckCounter: UInt64 = 0
    private var lastObservedMatrixMode: UInt32?
    private var lastObservedPrimariesMode: UInt32?
    private var lastObservedTransferMode: UInt32?

    private let configLock = OSAllocatedUnfairLock()
    private weak var metalLayer: CAMetalLayer?
    /// Everything the UI controls about the picture, guarded by `configLock`.
    private var display = DisplaySettings()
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

    private func unpackPipeline(for key: UnpackPipelineKey) -> MTLRenderPipelineState? {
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

    private func displayPipeline(for key: DisplayPipelineKey) -> MTLRenderPipelineState? {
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

    private func halationPipeline(for key: HalationPipelineKey) -> MTLRenderPipelineState? {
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

    public func loadCubeLUT(url: URL) throws {
        do {
            let parsed = try CubeLUTParser.parse(url: url)
            guard let texture = CubeLUTParser.makeTexture(from: parsed, device: device) else {
                throw CubeLUTError.unreadableFile
            }
            let span = parsed.domainMax - parsed.domainMin
            let invRange = SIMD3<Float>(
                span.x > 1e-6 ? 1.0 / span.x : 1.0,
                span.y > 1e-6 ? 1.0 / span.y : 1.0,
                span.z > 1e-6 ? 1.0 / span.z : 1.0
            )
            configLock.lock()
            self.customLUTTexture = texture
            self.customLUTSize = Float(parsed.size)
            self.customLUTDomainMin = parsed.domainMin
            self.customLUTDomainInvRange = invRange
            self.display.effects.customCubeEnabled = true
            configLock.unlock()
        } catch {
            PrismLog.render.error(
                "Custom .cube LUT load failed: error=\(error.localizedDescription, privacy: .private) path=\(url.path, privacy: .private)"
            )
            throw error
        }
    }

    public func clearCubeLUT() {
        configLock.lock()
        self.customLUTTexture = nil
        self.customLUTSize = 0
        self.customLUTDomainMin = SIMD3<Float>(0, 0, 0)
        self.customLUTDomainInvRange = SIMD3<Float>(1, 1, 1)
        self.display.effects.customCubeEnabled = false
        configLock.unlock()
    }

    public func loadCustomMetalShader(url: URL) throws {
        do {
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let size = (attrs[.size] as? NSNumber)?.int64Value,
               size > 4 * 1024 * 1024 {
                throw NSError(
                    domain: "com.prism.metal",
                    code: -3,
                    userInfo: [NSLocalizedDescriptionKey: "Custom .metal shader exceeds the 4 MB size limit."]
                )
            }
            let source = try String(contentsOf: url, encoding: .utf8)
            let lib = try device.makeLibrary(source: source, options: nil)
            guard let fragFn = lib.makeFunction(name: "fragmentCustomEffect") else {
                throw NSError(
                    domain: "com.prism.metal",
                    code: -2,
                    userInfo: [NSLocalizedDescriptionKey: "Custom .metal shader must define 'fragment float4 fragmentCustomEffect(...)'."]
                )
            }
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vertexFunction
            desc.fragmentFunction = fragFn
            desc.colorAttachments[0].pixelFormat = .bgr10a2Unorm
            let pipeline = try device.makeRenderPipelineState(descriptor: desc)

            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            let offscreenPipeline = try device.makeRenderPipelineState(descriptor: desc)

            configLock.lock()
            self.customEffectPipeline = pipeline
            self.customEffectOffscreenPipeline = offscreenPipeline
            self.display.effects.customMetalEnabled = true
            configLock.unlock()
        } catch {
            PrismLog.render.error(
                "Custom .metal shader load failed: error=\(error.localizedDescription, privacy: .private) path=\(url.path, privacy: .private)"
            )
            throw error
        }
    }

    public func clearCustomMetalShader() {
        configLock.lock()
        self.customEffectPipeline = nil
        self.customEffectOffscreenPipeline = nil
        self.display.effects.customMetalEnabled = false
        configLock.unlock()
    }

    /// A consistent copy of everything a frame needs, taken under `configLock` once per frame.
    private struct FrameConfig {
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

    private func captureFrameConfig() -> FrameConfig {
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

    /// Computes even-aligned output dimensions matching active aspect ratio override and rotation for processed exports.
    public func processedOutputSize(videoWidth: Int, videoHeight: Int) -> (width: Int, height: Int) {
        let config = captureFrameConfig()
        let outHeight = max(2, (videoHeight + 1) & ~1)
        let outWidth: Int
        if let ratio = config.display.aspectRatioOverride.numericRatio, ratio > 0 {
            let scaled = max(2, Int((Float(outHeight) * ratio).rounded()))
            outWidth = max(2, (scaled + 1) & ~1)
        } else {
            outWidth = max(2, (videoWidth + 1) & ~1)
        }
        if config.display.effects.isQuarterTurnRotated {
            return (outHeight, outWidth)
        }
        return (outWidth, outHeight)
    }

    public func resetRecordingTemporalState() {
        recordingPath.lock.lock()
        recordingPath.passState.hasPrevious = false
        recordingPath.lock.unlock()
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

    /// Renders a processed offscreen CGImage matching the active aspect override, color pipeline, and GPU filters/LUTs.
    public func renderSnapshotCGImage(pixelBuffer: CVPixelBuffer) -> CGImage? {
        snapshotPath.lock.lock()
        defer { snapshotPath.lock.unlock() }

        let textureCache = snapshotPath.textureCache
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard width >= 2, height >= 2,
              PixelFormatClassifier.zeroCopySupportedFormats.contains(pixelFormat) else {
            return nil
        }

        let config = captureFrameConfig()
        var outHeight = height
        var outWidth: Int
        if let ratio = config.display.aspectRatioOverride.numericRatio, ratio > 0 {
            outWidth = max(2, Int((Float(outHeight) * ratio).rounded()))
        } else {
            outWidth = width
        }
        if config.display.effects.isQuarterTurnRotated {
            swap(&outWidth, &outHeight)
        }

        let resolvedColor = resolveColorPipeline(
            pixelBuffer: pixelBuffer,
            width: width,
            height: height,
            mode: config.display.colorSpaceMode,
            updateObservedCache: false
        )
        let useHDR = config.display.colorSpaceMode.isHDR || (config.display.colorSpaceMode == .auto && resolvedColor.isHDR)
        let targetPixelFormat: MTLPixelFormat = useHDR ? .rgba16Float : .bgra8Unorm

        // Upscale 2x (capped at 4K) when pixel-grid filters are active so CRT scanlines, aperture grilles,
        // and LCD grids resolve crisply instead of aliasing at 1:1 native pixel centers.
        let needsPixelGridHeadroom = config.display.effects.crtScanlinesEnabled
            || config.display.effects.crtPhosphorEnabled
            || config.display.effects.lcdGridEnabled
        if needsPixelGridHeadroom && outWidth <= 1920 && outHeight <= 1080 {
            outWidth *= 2
            outHeight *= 2
        }

        guard let targetAllocation = ensureOffscreenTexture(
            &snapshotTexture,
            width: outWidth,
            height: outHeight,
            pixelFormat: targetPixelFormat,
            storageMode: .shared
        ) else {
            return nil
        }
        let targetTexture = targetAllocation.texture

        guard let commandBuffer = encodeFrame(
            source: FrameSource(pixelBuffer),
            target: FrameTarget(texture: targetTexture),
            scale: SIMD2<Float>(1, 1),
            timeSeconds: 0,
            config: config,
            resolvedColor: resolvedColor,
            textureCache: textureCache,
            path: snapshotPath,
            options: FrameOptions(allowGhosting: false)
        ) else {
            return nil
        }

        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        CVMetalTextureCacheFlush(textureCache, 0)

        let csName: CFString = if useHDR {
            CGColorSpace.extendedLinearDisplayP3
        } else if config.display.colorSpaceMode == .displayP3 || resolvedColor.primaries == 1 {
            CGColorSpace.displayP3
        } else {
            CGColorSpace.sRGB
        }
        let colorSpace = CGColorSpace(name: csName) ?? CGColorSpaceCreateDeviceRGB()

        guard let ciImage = CIImage(mtlTexture: targetTexture, options: [.colorSpace: colorSpace])?
            .oriented(.downMirrored) else {
            return nil
        }
        return snapshotCIContext.createCGImage(ciImage, from: ciImage.extent)
    }

    /// Describes the colour of a processed recording frame so the encoder doesn't have to guess:
    /// HDR frames hold BT.2020 PQ code values, Display P3 SDR frames hold P3-D65 primaries, and
    /// standard SDR frames hold Rec.709 primaries.
    private static func tagProcessedRecordingBuffer(_ buffer: CVPixelBuffer, isHDR: Bool, isDisplayP3: Bool = false) {
        if isHDR {
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
        } else if isDisplayP3 {
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_P3_D65, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        } else {
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        }
    }

    /// Renders a processed frame on GPU directly into a pooled `CVPixelBuffer` (`32BGRA` or `64RGBAHalf`)
    /// and blocks until the GPU finishes. Prefer `encodeOffscreenPixelBuffer` on hot paths.
    public func renderOffscreenPixelBuffer(
        source: CVPixelBuffer,
        destination: CVPixelBuffer,
        presentationTime: CMTime = .invalid
    ) -> Bool {
        let done = DispatchSemaphore(value: 0)
        let result = OSAllocatedUnfairLock(initialState: false)
        let submitted = encodeOffscreenPixelBuffer(
            source: source,
            destination: destination,
            presentationTime: presentationTime
        ) { success in
            result.withLock { $0 = success }
            done.signal()
        }
        guard submitted else { return false }
        done.wait()
        return result.withLock { $0 }
    }

    /// Encodes a processed frame into `destination` on the offscreen command queue without waiting.
    /// Returns `false` if nothing was submitted (and `completion` will not be called); otherwise
    /// `completion` runs on a Metal callback thread once the GPU has finished writing `destination`.
    public func encodeOffscreenPixelBuffer(
        source: CVPixelBuffer,
        destination: CVPixelBuffer,
        presentationTime: CMTime = .invalid,
        completion: @escaping @Sendable (Bool) -> Void
    ) -> Bool {
        recordingPath.lock.lock()
        defer { recordingPath.lock.unlock() }

        let textureCache = recordingPath.textureCache
        let srcWidth = CVPixelBufferGetWidth(source)
        let srcHeight = CVPixelBufferGetHeight(source)
        let srcFormat = CVPixelBufferGetPixelFormatType(source)
        let dstWidth = CVPixelBufferGetWidth(destination)
        let dstHeight = CVPixelBufferGetHeight(destination)
        let dstFormat = CVPixelBufferGetPixelFormatType(destination)

        guard srcWidth >= 2, srcHeight >= 2, dstWidth >= 2, dstHeight >= 2,
              PixelFormatClassifier.zeroCopySupportedFormats.contains(srcFormat) else {
            return false
        }

        let dstMTLPixelFormat: MTLPixelFormat
        switch dstFormat {
        case kCVPixelFormatType_32BGRA:
            dstMTLPixelFormat = .bgra8Unorm
        case kCVPixelFormatType_64RGBAHalf:
            dstMTLPixelFormat = .rgba16Float
        default:
            return false
        }

        var dstCVTex: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            textureCache,
            destination,
            nil,
            dstMTLPixelFormat,
            dstWidth,
            dstHeight,
            0,
            &dstCVTex
        )
        guard status == kCVReturnSuccess,
              let dstCVTex,
              let dstTexture = CVMetalTextureGetTexture(dstCVTex) else {
            return false
        }

        let config = captureFrameConfig()

        let resolvedColor = resolveColorPipeline(
            pixelBuffer: source,
            width: srcWidth,
            height: srcHeight,
            mode: config.display.colorSpaceMode,
            updateObservedCache: false
        )

        let baseTargetAspect = config.display.aspectRatioOverride.numericRatio ?? (Float(srcWidth) / Float(srcHeight))
        let targetAspect = config.display.effects.isQuarterTurnRotated ? (1.0 / baseTargetAspect) : baseTargetAspect
        let canvasAspect = Float(dstWidth) / Float(dstHeight)
        let recordingScale: SIMD2<Float> = abs(targetAspect - canvasAspect) < 0.01
            ? SIMD2<Float>(1, 1)
            : Self.computeAspectScale(
                videoWidth: Float(srcWidth),
                videoHeight: Float(srcHeight),
                viewWidth: Float(dstWidth),
                viewHeight: Float(dstHeight),
                mode: .fit,
                aspectOverride: config.display.aspectRatioOverride,
                swapsAxes: config.display.effects.isQuarterTurnRotated
            )

        let timeSec: Float
        if presentationTime.isValid, presentationTime.isNumeric {
            let s = CMTimeGetSeconds(presentationTime)
            timeSec = (s.isFinite && s > 0) ? Float(s.truncatingRemainder(dividingBy: 3600)) : 0
        } else {
            timeSec = 0
        }

        guard let commandBuffer = encodeFrame(
            source: FrameSource(source),
            target: FrameTarget(texture: dstTexture),
            scale: recordingScale,
            timeSeconds: timeSec,
            config: config,
            resolvedColor: resolvedColor,
            textureCache: textureCache,
            path: recordingPath,
            options: FrameOptions(
                allowGhosting: true,
                encodePQForRecording: dstFormat == kCVPixelFormatType_64RGBAHalf
            )
        ) else {
            return false
        }

        let isHDRBuffer = (dstFormat == kCVPixelFormatType_64RGBAHalf)
        let isDisplayP3Buffer = !isHDRBuffer && (config.display.colorSpaceMode == .displayP3 || resolvedColor.primaries == 1)
        Self.tagProcessedRecordingBuffer(destination, isHDR: isHDRBuffer, isDisplayP3: isDisplayP3Buffer)

        nonisolated(unsafe) let pinnedDst = destination
        nonisolated(unsafe) let pinnedDstTex = dstCVTex
        commandBuffer.addCompletedHandler { buffer in
            _ = (pinnedDst, pinnedDstTex)
            completion(buffer.status == .completed)
        }
        commandBuffer.commit()
        CVMetalTextureCacheFlush(textureCache, 0)
        return true
    }

    // MARK: - Frame Encoding
    //
    // Every output (preview, snapshot, recording) encodes a frame as the same fixed sequence of
    // stages into one command buffer:
    //
    //   1. source    wrap the capture buffer; Stage A unpacks it to RGB at source resolution when
    //                needed, otherwise Stage B samples it directly (BGRA, or bi-planar YUV)
    //   2. halation  quarter-resolution CRT glow prepass (CRT Phosphor with glow only)
    //   3. display   Stage B: scaling, colour, effects, LUT and CRT optics, into the target or a scratch
    //   4. custom    the user's .metal shader (SDR only)
    //   5. ghosting  LCD persistence blend with the previous frame's history (+1 frame)
    //
    // `makeFramePlan` decides which stages run; the stage functions share a `FrameEncoding`.

    /// The capture buffer being drawn.
    private struct FrameSource {
        let pixelBuffer: CVPixelBuffer
        let width: Int
        let height: Int
        let pixelFormat: OSType

        init(_ pixelBuffer: CVPixelBuffer) {
            self.pixelBuffer = pixelBuffer
            self.width = CVPixelBufferGetWidth(pixelBuffer)
            self.height = CVPixelBufferGetHeight(pixelBuffer)
            self.pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        }
    }

    /// Where a frame is drawn. `acquire` runs as late as possible (just before Stage B), so a
    /// drawable is never held while the prepasses are encoded.
    private struct FrameTarget {
        let pixelFormat: MTLPixelFormat
        let width: Int
        let height: Int
        let acquire: () -> MTLTexture?

        init(pixelFormat: MTLPixelFormat, width: Int, height: Int, acquire: @escaping () -> MTLTexture?) {
            self.pixelFormat = pixelFormat
            self.width = width
            self.height = height
            self.acquire = acquire
        }

        init(texture: MTLTexture) {
            self.init(pixelFormat: texture.pixelFormat, width: texture.width, height: texture.height) { texture }
        }
    }

    private struct FrameOptions {
        /// LCD ghosting needs frame-to-frame history; still snapshots turn it off.
        var allowGhosting = true
        /// HDR recordings store BT.2020 PQ code values instead of extended-linear Display P3.
        var encodePQForRecording = false
    }

    /// Which stages run and with which pipelines, decided once per frame.
    private struct FramePlan {
        let isLinearHDROutput: Bool
        let encodesPQ: Bool
        let outputMode: UInt32
        let isFullRange: UInt32
        let effectFlags: UInt32
        let hasColorConv: Bool
        let hasEffects: Bool
        let useDirectYUV: Bool
        let needsSourcePrepass: Bool
        let useMetalFX: Bool
        let metalFXOutputWidth: Int
        let metalFXOutputHeight: Int
        let needsHalationPass: Bool
        /// Non-nil only when the custom-shader stage runs.
        let customPipeline: MTLRenderPipelineState?
        let useGhosting: Bool
        let displayPipeline: MTLRenderPipelineState
        let ghostBlendPipeline: MTLRenderPipelineState

        var needsTwoPass: Bool { customPipeline != nil || useGhosting }
    }

    /// What the stages of one frame share.
    private struct FrameEncoding {
        let commandBuffer: MTLCommandBuffer
        var uniforms: RenderUniforms
        let lut: MTLTexture
        /// Objects the unretained command buffer uses; kept alive until the GPU finishes.
        var pinnedObjects: [AnyObject]
        var retainedTextures: [CVMetalTexture] = []

        /// The uniforms for a pass that covers its whole target with no crop, scale or rotation.
        var fullFrameUniforms: RenderUniforms {
            var u = uniforms
            u.scale = SIMD2<Float>(1, 1)
            u.uvOrigin = SIMD2<Float>(0, 0)
            u.uvSize = SIMD2<Float>(1, 1)
            u.transformFlags = 0
            return u
        }
    }

    /// The texture(s) Stage B samples: RGB, or Y plus CbCr when sampling bi-planar YUV directly.
    private struct StageSource {
        let texture: MTLTexture
        let chroma: MTLTexture?
    }

    private func encodeFrame(
        source: FrameSource,
        target: FrameTarget,
        scale: SIMD2<Float>,
        timeSeconds: Float,
        config: FrameConfig,
        resolvedColor: (matrix: UInt32, primaries: UInt32, transfer: UInt32, isHDR: Bool),
        textureCache: CVMetalTextureCache,
        path: RenderPath,
        options: FrameOptions
    ) -> MTLCommandBuffer? {
        var passState = path.passState
        defer { path.passState = passState }
        passState.slot ^= 1
        let slot = passState.slot

        if config.ghostingGen != path.ghostingGeneration {
            path.ghostingGeneration = config.ghostingGen
            passState.hasPrevious = false
        }

        guard let plan = makeFramePlan(source: source, target: target, config: config,
                                       resolvedColor: resolvedColor, options: options),
              // Unretained references avoid per-draw retain/release traffic; everything the GPU
              // touches is pinned in the completion handler at the end.
              let commandBuffer = path.queue.makeCommandBufferWithUnretainedReferences() else {
            return nil
        }
        if path === previewPath {
            let label: String = if plan.useMetalFX {
                "MetalFX 2×"
            } else if plan.useDirectYUV {
                "Direct YUV"
            } else if plan.needsSourcePrepass {
                "2-Stage RGB"
            } else {
                "Direct RGB"
            }
            presentStateLock.withLock { $0.pathLabel = label }
        }
        let lut = config.lutTexture ?? dummyLUTTexture
        var frame = FrameEncoding(
            commandBuffer: commandBuffer,
            uniforms: makeUniforms(source: source, target: target, scale: scale, timeSeconds: timeSeconds,
                                   config: config, resolvedColor: resolvedColor, plan: plan),
            lut: lut,
            pinnedObjects: [lut, plan.displayPipeline]
        )

        // 1-2. Source, optional MetalFX spatial upscale, and halation prepasses run before the target is acquired.
        guard let rawStageSource = encodeSourceStage(source: source, plan: plan, config: config,
                                                     textureCache: textureCache, path: path, slot: slot,
                                                     passState: &passState, frame: &frame) else {
            return nil
        }
        let stageSource = encodeMetalFXStage(source: rawStageSource, plan: plan,
                                             slot: slot, passState: &passState, frame: &frame)
        let halation = encodeHalationStage(source: source, plan: plan, sourceTexture: stageSource.texture,
                                           path: path, slot: slot, passState: &passState, frame: &frame)

        guard let targetTexture = target.acquire(),
              targetTexture.pixelFormat == target.pixelFormat else {
            return nil
        }
        frame.pinnedObjects.append(targetTexture)
        frame.uniforms.targetWidth = UInt32(max(targetTexture.width, 2))
        frame.uniforms.targetHeight = UInt32(max(targetTexture.height, 2))

        // Ghosting history is only meaningful for one target size and format.
        let postKey = PostTargetKey(width: targetTexture.width, height: targetTexture.height,
                                    pixelFormat: target.pixelFormat)
        if passState.postTargetKey != postKey {
            passState.postTargetKey = postKey
            passState.hasPrevious = false
        }

        // 3. Display pass, straight into the target unless a later stage still has to run.
        let displayTarget: MTLTexture
        if plan.needsTwoPass {
            guard let scratch = ensureOffscreenTexture(&passState.intermediate[slot],
                                                       width: targetTexture.width, height: targetTexture.height,
                                                       pixelFormat: target.pixelFormat) else {
                return nil
            }
            displayTarget = scratch.texture
            frame.pinnedObjects.append(displayTarget)
        } else {
            displayTarget = targetTexture
        }
        guard encodeDisplayStage(into: displayTarget, source: stageSource, halation: halation,
                                 scale: scale, path: path, plan: plan, frame: &frame) else {
            return nil
        }

        // 4. Custom shader: into the target, or into a second scratch when ghosting follows.
        var latest = displayTarget
        if let customPipeline = plan.customPipeline {
            let customTarget: MTLTexture
            if plan.useGhosting {
                guard let scratch = ensureOffscreenTexture(&passState.postCustomIntermediate[slot],
                                                           width: targetTexture.width, height: targetTexture.height,
                                                           pixelFormat: target.pixelFormat) else {
                    return nil
                }
                customTarget = scratch.texture
                frame.pinnedObjects.append(customTarget)
            } else {
                customTarget = targetTexture
            }
            encodeCustomShaderStage(customPipeline, from: latest, into: customTarget,
                                    intensity: config.display.effects.customMetalIntensity, path: path, frame: &frame)
            latest = customTarget
        }

        // 5. Ghosting writes the final image and the next frame's history in one pass.
        if plan.useGhosting {
            encodeGhostingStage(from: latest, into: targetTexture, pixelFormat: target.pixelFormat,
                                intensity: config.display.effects.ghostingIntensity, plan: plan,
                                path: path, passState: &passState, frame: &frame)
        }

        // Pin the capture buffer, its Metal wrappers and every unretained resource until the GPU is done.
        nonisolated(unsafe) let gpuPixelBuffer = source.pixelBuffer
        nonisolated(unsafe) let gpuTextures = frame.retainedTextures
        nonisolated(unsafe) let gpuResources = frame.pinnedObjects
        commandBuffer.addCompletedHandler { _ in
            _ = (gpuPixelBuffer, gpuTextures, gpuResources)
        }
        return commandBuffer
    }

    private func makeFramePlan(
        source: FrameSource,
        target: FrameTarget,
        config: FrameConfig,
        resolvedColor: (matrix: UInt32, primaries: UInt32, transfer: UInt32, isHDR: Bool),
        options: FrameOptions
    ) -> FramePlan? {
        let display = config.display
        let effects = display.effects
        let isLinearHDROutput = (target.pixelFormat == .rgba16Float)
        let encodesPQ = options.encodePQForRecording && isLinearHDROutput
        let outputMode: UInt32 = if encodesPQ {
            3 // BT.2020 PQ (HDR10 recordings)
        } else if isLinearHDROutput {
            2 // Extended Linear Display P3 (EDR preview, HDR snapshots)
        } else if display.colorSpaceMode == .displayP3 || resolvedColor.primaries == 1 {
            1 // SDR Display P3
        } else {
            0 // SDR Rec.709 / sRGB
        }
        let isFullRange: UInt32 = switch display.colorRangeOverride {
        case .auto: PixelFormatClassifier.isFullRangeFormat(source.pixelFormat) ? 1 : 0
        case .limited: 0
        case .full: 1
        }

        var effectFlags: UInt32 = 0
        if effects.crtScanlinesEnabled { effectFlags |= 1 << 0 }
        if effects.crtPhosphorEnabled { effectFlags |= 1 << 1 }
        if effects.lcdGridEnabled { effectFlags |= 1 << 2 }
        if effects.monochromeEnabled { effectFlags |= 1 << 3 }
        if effects.vividEnabled { effectFlags |= 1 << 4 }
        if effects.customCubeEnabled && config.lutTexture != nil { effectFlags |= 1 << 5 }
        if effects.pictureEnabled { effectFlags |= 1 << 6 }

        let hasColorConv = !(resolvedColor.transfer == 0 && resolvedColor.primaries == 0 && outputMode == 0)
        let hasEffects = (effectFlags & (64 | 32 | 16 | 8 | 4)) != 0
        let crtScanlines = effects.crtScanlinesEnabled && effects.scanlineIntensity > 0.001
        let crtPhosphor = effects.crtPhosphorEnabled
            && (effects.phosphorIntensity > 0.001 || effects.phosphorGlow > 0.001)
        let needsHalationPass = crtPhosphor && effects.phosphorGlow > 0.001

        // Apple MetalFX spatial upscaling runs in the same command buffer (0 added frames) up to 2x
        // source resolution when the display target is larger than the incoming video frame.
        let maxMetalTextureDim = 16384
        let wantsMetalFX = display.scalingFilter == .metalFX
            && isMetalFXSupported
            && (target.width > source.width || target.height > source.height)
        let metalFXOutputWidth = wantsMetalFX ? max(source.width, min(target.width, min(source.width * 2, maxMetalTextureDim))) : 0
        let metalFXOutputHeight = wantsMetalFX ? max(source.height, min(target.height, min(source.height * 2, maxMetalTextureDim))) : 0
        let useMetalFX = wantsMetalFX && (metalFXOutputWidth > source.width || metalFXOutputHeight > source.height)

        // When MetalFX already upscaled the source, Stage B samples with hardware bilinear (.smooth)
        // for zero double-sharpening and minimal Retina fragment cost. If MetalFX is selected on a
        // 1:1 or downscaled target, fall back cleanly to Bicubic.
        let stageBFilterMode: UInt32 = if useMetalFX {
            ScalingFilter.smooth.rawValue
        } else if display.scalingFilter == .metalFX {
            ScalingFilter.bicubic.rawValue
        } else {
            display.scalingFilter.rawValue
        }

        let hasSharpness = display.sharpness > 0.001 && stageBFilterMode != ScalingFilter.pixel.rawValue

        // Bi-planar YUV is sampled straight from its planes unless deinterlacing, composite
        // sharpening, MetalFX upscaling, or the halation prepass need an RGB source texture.
        let useDirectYUV = Self.biPlanarYUVFormats.contains(source.pixelFormat)
            && display.deinterlaceMode == .off
            && display.compositeFilter == .off
            && !needsHalationPass
            && !useMetalFX
        let isDirectRGB = source.pixelFormat == kCVPixelFormatType_32BGRA
            || source.pixelFormat == kCVPixelFormatType_ARGB2101010LEPacked
            || source.pixelFormat == kCVPixelFormatType_64RGBAHalf
        let needsSourcePrepass = !useDirectYUV
            && (useMetalFX || !isDirectRGB || display.deinterlaceMode != .off || display.compositeFilter != .off)

        let customCandidate = (target.pixelFormat == .bgra8Unorm) ? config.customOffscreenPipeline : config.customPipeline
        let customPipeline = (effects.customMetalEnabled && !isLinearHDROutput) ? customCandidate : nil

        let ghostBlendPipeline: MTLRenderPipelineState = if isLinearHDROutput {
            hdrGhostBlendPipeline
        } else if target.pixelFormat == .bgra8Unorm {
            offscreenGhostBlendPipeline
        } else {
            sdrGhostBlendPipeline
        }

        guard let displayPipe = displayPipeline(for: DisplayPipelineKey(
            pixelFormat: target.pixelFormat,
            filterMode: stageBFilterMode,
            hasColorConv: hasColorConv,
            hasEffects: hasEffects,
            crtScanlines: crtScanlines,
            crtPhosphor: crtPhosphor,
            hasTransform: effects.transformFlags != 0,
            hasSharpness: hasSharpness,
            directYUV: useDirectYUV
        )) else {
            return nil
        }

        return FramePlan(
            isLinearHDROutput: isLinearHDROutput,
            encodesPQ: encodesPQ,
            outputMode: outputMode,
            isFullRange: isFullRange,
            effectFlags: effectFlags,
            hasColorConv: hasColorConv,
            hasEffects: hasEffects,
            useDirectYUV: useDirectYUV,
            needsSourcePrepass: needsSourcePrepass,
            useMetalFX: useMetalFX,
            metalFXOutputWidth: metalFXOutputWidth,
            metalFXOutputHeight: metalFXOutputHeight,
            needsHalationPass: needsHalationPass,
            customPipeline: customPipeline,
            useGhosting: options.allowGhosting && effects.lcdGhostingEnabled,
            displayPipeline: displayPipe,
            ghostBlendPipeline: ghostBlendPipeline
        )
    }

    private func makeUniforms(
        source: FrameSource,
        target: FrameTarget,
        scale: SIMD2<Float>,
        timeSeconds: Float,
        config: FrameConfig,
        resolvedColor: (matrix: UInt32, primaries: UInt32, transfer: UInt32, isHDR: Bool),
        plan: FramePlan
    ) -> RenderUniforms {
        let display = config.display
        let effects = display.effects
        let uvCrop = display.aspectRatioOverride.uvCrop(overscanX: display.overscanX, overscanY: display.overscanY)
        return RenderUniforms(
            scale: scale,
            uvOrigin: uvCrop.origin,
            uvSize: uvCrop.size,
            videoWidth: UInt32(source.width),
            videoHeight: UInt32(source.height),
            targetWidth: UInt32(max(target.width, 2)),
            targetHeight: UInt32(max(target.height, 2)),
            isFullRange: plan.isFullRange,
            deinterlaceMode: display.deinterlaceMode.rawValue,
            ycbcrMatrixMode: resolvedColor.matrix,
            filterMode: display.scalingFilter.rawValue,
            compositeMode: display.compositeFilter.rawValue,
            effectFlags: plan.effectFlags,
            transformFlags: effects.transformFlags,
            colorPrimariesMode: resolvedColor.primaries,
            transferMode: resolvedColor.transfer,
            outputMode: plan.outputMode,
            // PQ recordings target a 1000-nit mastering peak (SDR white = 203 nits) rather than the
            // headroom of whichever display the window happens to be on.
            edrHeadroom: plan.encodesPQ ? Float(1000.0 / 203.0) : config.edrHeadroom,
            scanlineIntensity: effects.scanlineIntensity,
            scanlineWeight: effects.scanlineWeight,
            phosphorIntensity: effects.phosphorIntensity,
            phosphorGlow: effects.phosphorGlow,
            lcdGridIntensity: effects.lcdGridIntensity,
            monochromeIntensity: effects.monochromeIntensity,
            monochromeTint: effects.monochromeTint,
            vividIntensity: effects.vividIntensity,
            vividContrast: effects.vividContrast,
            cubeIntensity: effects.customCubeIntensity,
            lutSize: config.lutSize,
            timeSeconds: timeSeconds,
            pictureBrightness: effects.pictureBrightness,
            pictureContrast: effects.pictureContrast,
            pictureGamma: effects.pictureGamma,
            pictureSaturation: effects.pictureSaturation,
            lutDomainMinR: config.lutDomainMin.x,
            lutDomainMinG: config.lutDomainMin.y,
            lutDomainMinB: config.lutDomainMin.z,
            lutDomainInvRangeR: config.lutDomainInvRange.x,
            lutDomainInvRangeG: config.lutDomainInvRange.y,
            lutDomainInvRangeB: config.lutDomainInvRange.z,
            sharpness: display.sharpness
        )
    }

    /// Stage 1: wraps the capture buffer without copying and, when needed, unpacks it to an RGB
    /// texture at source resolution (Stage A).
    private func encodeSourceStage(
        source: FrameSource,
        plan: FramePlan,
        config: FrameConfig,
        textureCache: CVMetalTextureCache,
        path: RenderPath,
        slot: Int,
        passState: inout PassState,
        frame: inout FrameEncoding
    ) -> StageSource? {
        let pixelBuffer = source.pixelBuffer
        let width = source.width
        let height = source.height
        let pixelFormat = source.pixelFormat

        if plan.useDirectYUV {
            let is422 = pixelFormat == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
                || pixelFormat == kCVPixelFormatType_422YpCbCr10BiPlanarFullRange
            guard let bound = wrapBiPlanarYUV(pixelBuffer: pixelBuffer, textureCache: textureCache,
                                              width: width, height: height,
                                              is10Bit: PixelFormatClassifier.is10BitFormat(pixelFormat),
                                              is422: is422),
                  let chroma = bound.tex1 else {
                return nil
            }
            frame.retainedTextures = bound.retained
            return StageSource(texture: bound.tex0, chroma: chroma)
        }

        guard plan.needsSourcePrepass else {
            let mtlFormat: MTLPixelFormat = switch pixelFormat {
            case kCVPixelFormatType_ARGB2101010LEPacked: .bgr10a2Unorm
            case kCVPixelFormatType_64RGBAHalf: .rgba16Float
            default: .bgra8Unorm
            }
            guard let bound = wrapSinglePlane(pixelBuffer: pixelBuffer, textureCache: textureCache,
                                              mtlPixelFormat: mtlFormat, width: width, height: height) else {
                return nil
            }
            frame.retainedTextures = bound.retained
            return StageSource(texture: bound.tex0, chroma: nil)
        }

        // Stage A outputs transfer-encoded [0, 1] RGB (Stage B performs HDR/EDR linearization),
        // so 10-bit .bgr10a2Unorm preserves full 8/10-bit YUV/HLG/PQ precision at half the bandwidth
        // of .rgba16Float. Only 64RGBAHalf extended-range float sources need .rgba16Float here.
        let sourceRGBFormat: MTLPixelFormat = (pixelFormat == kCVPixelFormatType_64RGBAHalf)
            ? .rgba16Float
            : .bgr10a2Unorm
        guard let sourceAlloc = ensureOffscreenTexture(&passState.sourceRGB[slot],
                                                       width: width, height: height,
                                                       pixelFormat: sourceRGBFormat) else {
            return nil
        }

        let sourceKind: UnpackSourceKind
        let boundTextures: (tex0: MTLTexture, tex1: MTLTexture?, retained: [CVMetalTexture])?
        switch pixelFormat {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            sourceKind = .nv12
            boundTextures = wrapBiPlanarYUV(pixelBuffer: pixelBuffer, textureCache: textureCache,
                                            width: width, height: height, is10Bit: false, is422: false)
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
            sourceKind = .nv12
            boundTextures = wrapBiPlanarYUV(pixelBuffer: pixelBuffer, textureCache: textureCache,
                                            width: width, height: height, is10Bit: true, is422: false)
        case kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarFullRange:
            sourceKind = .nv12
            boundTextures = wrapBiPlanarYUV(pixelBuffer: pixelBuffer, textureCache: textureCache,
                                            width: width, height: height, is10Bit: true, is422: true)
        case kCVPixelFormatType_422YpCbCr8: // '2vuy' (UYVY)
            sourceKind = .uyvy
            boundTextures = wrapSinglePlane(pixelBuffer: pixelBuffer, textureCache: textureCache,
                                            mtlPixelFormat: .rgba8Unorm, width: width / 2, height: height)
        case kCVPixelFormatType_422YpCbCr8_yuvs: // 'yuvs' (YUY2)
            sourceKind = .yuy2
            boundTextures = wrapSinglePlane(pixelBuffer: pixelBuffer, textureCache: textureCache,
                                            mtlPixelFormat: .rgba8Unorm, width: width / 2, height: height)
        case kCVPixelFormatType_ARGB2101010LEPacked:
            sourceKind = .bgra
            boundTextures = wrapSinglePlane(pixelBuffer: pixelBuffer, textureCache: textureCache,
                                            mtlPixelFormat: .bgr10a2Unorm, width: width, height: height)
        case kCVPixelFormatType_64RGBAHalf:
            sourceKind = .bgra
            boundTextures = wrapSinglePlane(pixelBuffer: pixelBuffer, textureCache: textureCache,
                                            mtlPixelFormat: .rgba16Float, width: width, height: height)
        case kCVPixelFormatType_32BGRA:
            sourceKind = .bgra
            boundTextures = wrapSinglePlane(pixelBuffer: pixelBuffer, textureCache: textureCache,
                                            mtlPixelFormat: .bgra8Unorm, width: width, height: height)
        default:
            return nil
        }

        let unpackFilterMode: UInt32 = (sourceKind == .nv12 && config.display.compositeFilter == .off)
            ? (config.display.scalingFilter == .metalFX ? ScalingFilter.bicubic.rawValue : config.display.scalingFilter.rawValue)
            : 0
        guard let boundTextures,
              let unpackPipe = unpackPipeline(for: UnpackPipelineKey(
                  sourceKind: sourceKind,
                  pixelFormat: sourceRGBFormat,
                  deinterlaceMode: config.display.deinterlaceMode.rawValue,
                  compositeMode: config.display.compositeFilter.rawValue,
                  filterMode: unpackFilterMode
              )) else {
            return nil
        }
        frame.retainedTextures = boundTextures.retained
        frame.pinnedObjects.append(unpackPipe)
        frame.pinnedObjects.append(sourceAlloc.texture)

        path.unpackPass.colorAttachments[0].texture = sourceAlloc.texture
        guard let encoder = frame.commandBuffer.makeRenderCommandEncoder(descriptor: path.unpackPass) else {
            return nil
        }
        var unpackUniforms = frame.fullFrameUniforms
        encoder.setRenderPipelineState(unpackPipe)
        encoder.setVertexBytes(&unpackUniforms, length: MemoryLayout<RenderUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&unpackUniforms, length: MemoryLayout<RenderUniforms>.stride, index: 0)
        encoder.setFragmentTexture(boundTextures.tex0, index: 0)
        if let tex1 = boundTextures.tex1 {
            encoder.setFragmentTexture(tex1, index: 1)
        }
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
        return StageSource(texture: sourceAlloc.texture, chroma: nil)
    }

    /// Stage 1b: Apple MetalFX spatial upscaling (`MTLFXSpatialScaler`) up to 2× source resolution
    /// inside the same command buffer (0 added frames). Falls back to the unmodified source texture
    /// if disabled or if scaler creation fails.
    private func encodeMetalFXStage(
        source: StageSource,
        plan: FramePlan,
        slot: Int,
        passState: inout PassState,
        frame: inout FrameEncoding
    ) -> StageSource {
        guard plan.useMetalFX, source.chroma == nil else {
            return source
        }
        let inTex = source.texture
        let outW = plan.metalFXOutputWidth
        let outH = plan.metalFXOutputHeight
        let format = inTex.pixelFormat
        guard let outAlloc = ensureOffscreenTexture(
            &passState.upscaledRGB[slot],
            width: outW,
            height: outH,
            pixelFormat: format,
            usage: [.renderTarget, .shaderRead, .shaderWrite]
        ) else {
            return source
        }

        let isFloatHDR = (format == .rgba16Float)
        let key = SpatialScalerKey(
            inputWidth: inTex.width,
            inputHeight: inTex.height,
            outputWidth: outW,
            outputHeight: outH,
            pixelFormat: format,
            isHDR: isFloatHDR
        )
        let scaler: MTLFXSpatialScaler
        if let existing = passState.spatialScaler, passState.spatialScalerKey == key {
            scaler = existing
        } else {
            let desc = MTLFXSpatialScalerDescriptor()
            desc.inputWidth = inTex.width
            desc.inputHeight = inTex.height
            desc.outputWidth = outW
            desc.outputHeight = outH
            desc.colorTextureFormat = format
            desc.outputTextureFormat = format
            desc.colorProcessingMode = isFloatHDR ? .hdr : .perceptual
            guard let created = desc.makeSpatialScaler(device: device) else {
                return source
            }
            passState.spatialScaler = created
            passState.spatialScalerKey = key
            scaler = created
        }

        scaler.colorTexture = inTex
        scaler.outputTexture = outAlloc.texture
        scaler.encode(commandBuffer: frame.commandBuffer)
        frame.pinnedObjects.append(scaler)
        frame.pinnedObjects.append(outAlloc.texture)
        return StageSource(texture: outAlloc.texture, chroma: nil)
    }

    /// Stage 2: quarter-resolution CRT faceplate halation (~0.04 ms on M1). Returns a 1x1 black
    /// texture when the stage doesn't run, so Stage B can always bind something.
    private func encodeHalationStage(
        source: FrameSource,
        plan: FramePlan,
        sourceTexture: MTLTexture,
        path: RenderPath,
        slot: Int,
        passState: inout PassState,
        frame: inout FrameEncoding
    ) -> MTLTexture {
        var halationTexture: MTLTexture = dummyHalationTexture
        if plan.needsHalationPass,
           let haloAlloc = ensureOffscreenTexture(&passState.halation[slot],
                                                  width: max(source.width / 4, 2),
                                                  height: max(source.height / 4, 2),
                                                  pixelFormat: .rgba16Float),
           let haloPipe = halationPipeline(for: HalationPipelineKey(
               pixelFormat: .rgba16Float,
               hasColorConv: plan.hasColorConv,
               hasEffects: plan.hasEffects
           )) {
            frame.pinnedObjects.append(haloPipe)
            frame.pinnedObjects.append(haloAlloc.texture)
            path.halationPass.colorAttachments[0].texture = haloAlloc.texture
            if let encoder = frame.commandBuffer.makeRenderCommandEncoder(descriptor: path.halationPass) {
                var haloUniforms = frame.fullFrameUniforms
                encoder.setRenderPipelineState(haloPipe)
                encoder.setVertexBytes(&haloUniforms, length: MemoryLayout<RenderUniforms>.stride, index: 0)
                encoder.setFragmentBytes(&haloUniforms, length: MemoryLayout<RenderUniforms>.stride, index: 0)
                encoder.setFragmentTexture(sourceTexture, index: 0)
                encoder.setFragmentTexture(frame.lut, index: 2)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                encoder.endEncoding()
            }
            halationTexture = haloAlloc.texture
        }
        frame.pinnedObjects.append(halationTexture)
        return halationTexture
    }

    /// Stage 3 (Stage B): display-resolution scaling, colour conversion, effects, LUT and CRT optics.
    private func encodeDisplayStage(
        into destination: MTLTexture,
        source: StageSource,
        halation: MTLTexture,
        scale: SIMD2<Float>,
        path: RenderPath,
        plan: FramePlan,
        frame: inout FrameEncoding
    ) -> Bool {
        // When the picture doesn't cover the whole target (letterbox/pillarbox), clear the bars.
        let coversFullTarget = (scale.x >= 0.9999 && scale.y >= 0.9999)
        path.displayPass.colorAttachments[0].loadAction = coversFullTarget ? .dontCare : .clear
        path.displayPass.colorAttachments[0].texture = destination
        guard let encoder = frame.commandBuffer.makeRenderCommandEncoder(descriptor: path.displayPass) else {
            return false
        }
        encoder.setRenderPipelineState(plan.displayPipeline)
        encoder.setVertexBytes(&frame.uniforms, length: MemoryLayout<RenderUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&frame.uniforms, length: MemoryLayout<RenderUniforms>.stride, index: 0)
        encoder.setFragmentTexture(source.texture, index: 0)
        encoder.setFragmentTexture(halation, index: 1)
        encoder.setFragmentTexture(frame.lut, index: 2)
        if let chroma = source.chroma {
            encoder.setFragmentTexture(chroma, index: 3)
        }
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
        return true
    }

    /// Stage 4: the user's `fragmentCustomEffect` shader over the finished display image.
    private func encodeCustomShaderStage(
        _ pipeline: MTLRenderPipelineState,
        from input: MTLTexture,
        into destination: MTLTexture,
        intensity: Float,
        path: RenderPath,
        frame: inout FrameEncoding
    ) {
        frame.pinnedObjects.append(pipeline)
        path.postPass.colorAttachments[0].loadAction = .dontCare
        path.postPass.colorAttachments[0].texture = destination
        path.postPass.colorAttachments[1].texture = nil
        guard let encoder = frame.commandBuffer.makeRenderCommandEncoder(descriptor: path.postPass) else {
            return
        }
        var uniforms = frame.fullFrameUniforms
        var intensity = intensity
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<RenderUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&intensity, length: MemoryLayout<Float>.stride, index: 0)
        encoder.setFragmentTexture(input, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
    }

    /// Stage 5: blends the current image with last frame's history, writing the visible result and
    /// the next history texture in one pass (ping-ponged between `previous` and `historyBack`).
    private func encodeGhostingStage(
        from input: MTLTexture,
        into destination: MTLTexture,
        pixelFormat: MTLPixelFormat,
        intensity: Float,
        plan: FramePlan,
        path: RenderPath,
        passState: inout PassState,
        frame: inout FrameEncoding
    ) {
        guard let prevAllocation = ensureOffscreenTexture(&passState.previous,
                                                          width: input.width, height: input.height,
                                                          pixelFormat: pixelFormat),
              let nextAllocation = ensureOffscreenTexture(&passState.historyBack,
                                                          width: input.width, height: input.height,
                                                          pixelFormat: pixelFormat) else {
            return
        }
        if prevAllocation.wasRecreated || nextAllocation.wasRecreated {
            passState.hasPrevious = false
        }
        let previous = passState.hasPrevious ? prevAllocation.texture : input
        let nextHistory = nextAllocation.texture
        frame.pinnedObjects.append(plan.ghostBlendPipeline)
        frame.pinnedObjects.append(previous)
        frame.pinnedObjects.append(nextHistory)

        path.postPass.colorAttachments[0].loadAction = .dontCare
        path.postPass.colorAttachments[0].texture = destination
        path.postPass.colorAttachments[1].texture = nextHistory
        path.postPass.colorAttachments[1].loadAction = .dontCare
        path.postPass.colorAttachments[1].storeAction = .store
        if let encoder = frame.commandBuffer.makeRenderCommandEncoder(descriptor: path.postPass) {
            var uniforms = frame.fullFrameUniforms
            var intensity = intensity
            encoder.setRenderPipelineState(plan.ghostBlendPipeline)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<RenderUniforms>.stride, index: 0)
            encoder.setFragmentBytes(&intensity, length: MemoryLayout<Float>.stride, index: 0)
            encoder.setFragmentTexture(input, index: 0)
            encoder.setFragmentTexture(previous, index: 1)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            encoder.endEncoding()
        }
        path.postPass.colorAttachments[1].texture = nil
        swap(&passState.previous, &passState.historyBack)
        passState.hasPrevious = true
    }

    // MARK: - Texture & Pass Encoding Helpers

    private func resolveColorPipeline(
        pixelBuffer: CVPixelBuffer,
        width: Int,
        height: Int,
        mode: ColorSpaceMode,
        updateObservedCache: Bool = true
    ) -> (matrix: UInt32, primaries: UInt32, transfer: UInt32, isHDR: Bool) {
        switch mode {
        case .rec709:
            return (0, 0, 0, false)
        case .rec601:
            return (1, 0, 0, false)
        case .displayP3:
            return (0, 1, 0, false)
        case .rec2020:
            return (2, 2, 0, false)
        case .hdr10PQ:
            return (2, 2, 1, true)
        case .hlg:
            return (2, 2, 2, true)
        case .auto:
            // Avoid 180 CoreFoundation CVBufferCopyAttachment lookups/sec on the hot loop:
            // inspect attachments on the first frame, on any resolution/format/reset change,
            // and re-verify periodically every 30 frames (~0.5 s) for dynamic HDR switches.
            if updateObservedCache {
                let shouldInspect = (colorAttachmentCheckCounter % 30) == 0
                    || lastObservedMatrixMode == nil
                colorAttachmentCheckCounter &+= 1
                if !shouldInspect,
                   let m = lastObservedMatrixMode,
                   let p = lastObservedPrimariesMode,
                   let t = lastObservedTransferMode {
                    return (m, p, t, t != 0)
                }
            }

            let matrix: UInt32 = {
                if let m = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, nil) {
                    let val: UInt32
                    if CFEqual(m, kCVImageBufferYCbCrMatrix_ITU_R_601_4) {
                        val = 1
                    } else if CFEqual(m, kCVImageBufferYCbCrMatrix_ITU_R_2020) {
                        val = 2
                    } else {
                        val = 0
                    }
                    if updateObservedCache { lastObservedMatrixMode = val }
                    return val
                }
                let fallback: UInt32 = (updateObservedCache ? lastObservedMatrixMode : nil) ?? (height <= 576 ? 1 : 0)
                if updateObservedCache { lastObservedMatrixMode = fallback }
                return fallback
            }()

            let primaries: UInt32 = {
                if let p = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, nil) {
                    let val: UInt32
                    if CFEqual(p, kCVImageBufferColorPrimaries_P3_D65) {
                        val = 1
                    } else if CFEqual(p, kCVImageBufferColorPrimaries_ITU_R_2020) {
                        val = 2
                    } else {
                        val = 0
                    }
                    if updateObservedCache { lastObservedPrimariesMode = val }
                    return val
                }
                let fallback: UInt32 = (updateObservedCache ? lastObservedPrimariesMode : nil) ?? (matrix == 2 ? 2 : 0)
                if updateObservedCache { lastObservedPrimariesMode = fallback }
                return fallback
            }()

            let transfer: UInt32 = {
                if let tf = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, nil) {
                    let val: UInt32
                    if CFEqual(tf, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ) {
                        val = 1
                    } else if CFEqual(tf, kCVImageBufferTransferFunction_ITU_R_2100_HLG) {
                        val = 2
                    } else {
                        val = 0
                    }
                    if updateObservedCache { lastObservedTransferMode = val }
                    return val
                }
                let fallback: UInt32 = (updateObservedCache ? lastObservedTransferMode : nil) ?? 0
                if updateObservedCache { lastObservedTransferMode = fallback }
                return fallback
            }()

            return (matrix, primaries, transfer, transfer != 0)
        }
    }

    private func ensureOffscreenTexture(
        _ storage: inout MTLTexture?,
        width: Int,
        height: Int,
        pixelFormat: MTLPixelFormat,
        storageMode: MTLStorageMode = .private,
        usage: MTLTextureUsage = [.renderTarget, .shaderRead]
    ) -> (texture: MTLTexture, wasRecreated: Bool)? {
        if let existing = storage,
           existing.width == width,
           existing.height == height,
           existing.pixelFormat == pixelFormat,
           existing.storageMode == storageMode,
           existing.usage.isSuperset(of: usage) {
            return (existing, false)
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat,
            width: max(width, 1),
            height: max(height, 1),
            mipmapped: false
        )
        desc.usage = usage
        desc.storageMode = storageMode
        guard let created = device.makeTexture(descriptor: desc) else {
            storage = nil
            return nil
        }
        storage = created
        return (created, true)
    }

    private func wrapBiPlanarYUV(
        pixelBuffer: CVPixelBuffer,
        textureCache: CVMetalTextureCache,
        width: Int,
        height: Int,
        is10Bit: Bool,
        is422: Bool
    ) -> (tex0: MTLTexture, tex1: MTLTexture?, retained: [CVMetalTexture])? {
        var yCVTex: CVMetalTexture?
        var uvCVTex: CVMetalTexture?

        let yFmt: MTLPixelFormat = is10Bit ? .r16Unorm : .r8Unorm
        let uvFmt: MTLPixelFormat = is10Bit ? .rg16Unorm : .rg8Unorm
        let uvHeight = is422 ? height : (height / 2)

        let yStatus = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, textureCache, pixelBuffer, nil,
            yFmt, width, height, 0, &yCVTex
        )
        let uvStatus = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, textureCache, pixelBuffer, nil,
            uvFmt, width / 2, uvHeight, 1, &uvCVTex
        )

        guard yStatus == kCVReturnSuccess, uvStatus == kCVReturnSuccess,
              let yCVTex, let uvCVTex,
              let yTex = CVMetalTextureGetTexture(yCVTex),
              let uvTex = CVMetalTextureGetTexture(uvCVTex) else {
            return nil
        }
        return (yTex, uvTex, [yCVTex, uvCVTex])
    }

    private func wrapSinglePlane(
        pixelBuffer: CVPixelBuffer,
        textureCache: CVMetalTextureCache,
        mtlPixelFormat: MTLPixelFormat,
        width: Int,
        height: Int
    ) -> (tex0: MTLTexture, tex1: MTLTexture?, retained: [CVMetalTexture])? {
        var cvTex: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, textureCache, pixelBuffer, nil,
            mtlPixelFormat, width, height, 0, &cvTex
        )

        guard status == kCVReturnSuccess,
              let cvTex,
              let tex = CVMetalTextureGetTexture(cvTex) else {
            return nil
        }
        return (tex, nil, [cvTex])
    }

    public static func computeAspectScale(
        videoWidth: Float,
        videoHeight: Float,
        viewWidth: Float,
        viewHeight: Float,
        mode: ScalingMode,
        aspectOverride: AspectRatioOverride = .auto,
        swapsAxes: Bool = false
    ) -> SIMD2<Float> {
        guard videoWidth > 0, videoHeight > 0, viewWidth > 0, viewHeight > 0 else {
            return SIMD2<Float>(1, 1)
        }
        let baseAspect = aspectOverride.numericRatio ?? (videoWidth / videoHeight)
        let videoAspect = swapsAxes ? (1.0 / baseAspect) : baseAspect
        let viewAspect = viewWidth / viewHeight

        switch mode {
        case .fit:
            if videoAspect > viewAspect {
                return SIMD2<Float>(1.0, viewAspect / videoAspect)
            } else {
                return SIMD2<Float>(videoAspect / viewAspect, 1.0)
            }
        case .fill:
            if videoAspect > viewAspect {
                return SIMD2<Float>(videoAspect / viewAspect, 1.0)
            } else {
                return SIMD2<Float>(1.0, viewAspect / videoAspect)
            }
        case .integer:
            var srcW = videoWidth
            var srcH = videoHeight
            if let ratio = aspectOverride.numericRatio, ratio > 0 {
                srcW = (srcH * ratio).rounded()
            }
            if swapsAxes {
                swap(&srcW, &srcH)
            }
            let factor = floor(min(viewWidth / max(srcW, 1), viewHeight / max(srcH, 1)))
            if factor >= 1.0 {
                return SIMD2<Float>((srcW * factor) / viewWidth, (srcH * factor) / viewHeight)
            }
            // Fall back cleanly to Fit when the window is smaller than 1x native resolution.
            if videoAspect > viewAspect {
                return SIMD2<Float>(1.0, viewAspect / videoAspect)
            } else {
                return SIMD2<Float>(videoAspect / viewAspect, 1.0)
            }
        }
    }
}

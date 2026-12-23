import Foundation
import Metal
import os

extension MetalRenderer {
    // MARK: - Custom LUT & Shader Assets

    public struct PreparedCubeLUT: Sendable {
        let texture: UncheckedSendableBox<MTLTexture>
        let size: Float
        let domainMin: SIMD3<Float>
        let domainInvRange: SIMD3<Float>
    }

    public struct PreparedCustomMetalShader: Sendable {
        let pipeline: UncheckedSendableBox<MTLRenderPipelineState>
        let offscreenPipeline: UncheckedSendableBox<MTLRenderPipelineState>
        let hdrPipeline: UncheckedSendableBox<MTLRenderPipelineState>
    }

    public func prepareCubeLUT(url: URL) throws -> PreparedCubeLUT {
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
            return PreparedCubeLUT(
                texture: UncheckedSendableBox(texture),
                size: Float(parsed.size),
                domainMin: parsed.domainMin,
                domainInvRange: invRange
            )
        } catch {
            PrismLog.render.error(
                "Custom .cube LUT load failed: error=\(error.localizedDescription, privacy: .private) path=\(url.path, privacy: .private)"
            )
            throw error
        }
    }

    public func installCubeLUT(_ prepared: PreparedCubeLUT) {
        configState.withLock { state in
            state.customLUTTexture = prepared.texture
            state.customLUTSize = prepared.size
            state.customLUTDomainMin = prepared.domainMin
            state.customLUTDomainInvRange = prepared.domainInvRange
            state.display.effects.customCubeEnabled = true
        }
    }

    public func loadCubeLUT(url: URL) throws {
        installCubeLUT(try prepareCubeLUT(url: url))
    }

    public func clearCubeLUT() {
        configState.withLock { state in
            state.customLUTTexture = nil
            state.customLUTSize = 0
            state.customLUTDomainMin = SIMD3<Float>(0, 0, 0)
            state.customLUTDomainInvRange = SIMD3<Float>(1, 1, 1)
            state.display.effects.customCubeEnabled = false
        }
    }

    public func prepareCustomMetalShader(url: URL) throws -> PreparedCustomMetalShader {
        do {
            let resolvedURL = url.resolvingSymlinksInPath()
            guard let values = try? resolvedURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true else {
                throw NSError(
                    domain: "com.prism.metal",
                    code: -4,
                    userInfo: [NSLocalizedDescriptionKey: "Custom .metal shader must be a regular readable file."]
                )
            }
            if let fileSize = values.fileSize, Int64(fileSize) > 4 * 1024 * 1024 {
                throw NSError(
                    domain: "com.prism.metal",
                    code: -3,
                    userInfo: [NSLocalizedDescriptionKey: "Custom .metal shader exceeds the 4 MB size limit."]
                )
            }
            let source = try String(contentsOf: resolvedURL, encoding: .utf8)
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
            let pipeline = try compilePipeline(descriptor: desc)

            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            let offscreenPipeline = try compilePipeline(descriptor: desc)

            desc.colorAttachments[0].pixelFormat = .rgba16Float
            let hdrPipeline = try compilePipeline(descriptor: desc)

            return PreparedCustomMetalShader(
                pipeline: UncheckedSendableBox(pipeline),
                offscreenPipeline: UncheckedSendableBox(offscreenPipeline),
                hdrPipeline: UncheckedSendableBox(hdrPipeline)
            )
        } catch {
            PrismLog.render.error(
                "Custom .metal shader load failed: error=\(error.localizedDescription, privacy: .private) path=\(url.path, privacy: .private)"
            )
            throw error
        }
    }

    public func installCustomMetalShader(_ prepared: PreparedCustomMetalShader) {
        configState.withLock { state in
            state.customEffectPipeline = prepared.pipeline
            state.customEffectOffscreenPipeline = prepared.offscreenPipeline
            state.customEffectHDRPipeline = prepared.hdrPipeline
            state.display.effects.customMetalEnabled = true
        }
    }

    public func loadCustomMetalShader(url: URL) throws {
        installCustomMetalShader(try prepareCustomMetalShader(url: url))
    }

    public func clearCustomMetalShader() {
        configState.withLock { state in
            state.customEffectPipeline = nil
            state.customEffectOffscreenPipeline = nil
            state.customEffectHDRPipeline = nil
            state.display.effects.customMetalEnabled = false
        }
    }
}

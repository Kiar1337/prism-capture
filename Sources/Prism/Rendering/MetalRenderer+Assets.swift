import Foundation
import Metal
import os

extension MetalRenderer {
    // MARK: - Custom LUT & Shader Assets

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
            let boxedTexture = UncheckedSendableBox(texture)
            let lutSize = Float(parsed.size)
            let domainMin = parsed.domainMin
            configState.withLock { state in
                state.customLUTTexture = boxedTexture
                state.customLUTSize = lutSize
                state.customLUTDomainMin = domainMin
                state.customLUTDomainInvRange = invRange
                state.display.effects.customCubeEnabled = true
            }
        } catch {
            PrismLog.render.error(
                "Custom .cube LUT load failed: error=\(error.localizedDescription, privacy: .private) path=\(url.path, privacy: .private)"
            )
            throw error
        }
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

            let boxedPipeline = UncheckedSendableBox(pipeline)
            let boxedOffscreen = UncheckedSendableBox(offscreenPipeline)
            configState.withLock { state in
                state.customEffectPipeline = boxedPipeline
                state.customEffectOffscreenPipeline = boxedOffscreen
                state.display.effects.customMetalEnabled = true
            }
        } catch {
            PrismLog.render.error(
                "Custom .metal shader load failed: error=\(error.localizedDescription, privacy: .private) path=\(url.path, privacy: .private)"
            )
            throw error
        }
    }

    public func clearCustomMetalShader() {
        configState.withLock { state in
            state.customEffectPipeline = nil
            state.customEffectOffscreenPipeline = nil
            state.display.effects.customMetalEnabled = false
        }
    }
}

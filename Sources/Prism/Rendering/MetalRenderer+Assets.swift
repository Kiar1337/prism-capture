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
}

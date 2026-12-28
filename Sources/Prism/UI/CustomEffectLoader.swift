import Foundation

/// Shared off-main-thread loader for user-selected `.cube` LUTs and `.metal` shaders,
/// used by both the Effects popover and app-launch bookmark restoration in `ContentView`.
enum CustomEffectLoader {
    enum LoadedAsset: @unchecked Sendable {
        case lut(MetalRenderer.PreparedCubeLUT)
        case shader(MetalRenderer.PreparedCustomMetalShader)
    }

    struct SingleOutcome: @unchecked Sendable {
        let asset: LoadedAsset
        let bookmark: Data?
    }

    struct SavedReloadOutcome: @unchecked Sendable {
        var preparedLUT: MetalRenderer.PreparedCubeLUT?
        var lutError: String?
        var lutResolvedPath: String?
        var lutRefreshedBookmark: Data?
        var preparedShader: MetalRenderer.PreparedCustomMetalShader?
        var shaderError: String?
        var shaderResolvedPath: String?
        var shaderRefreshedBookmark: Data?
    }

    static func prepare(
        url: URL,
        kind: EffectKind,
        renderer: MetalRenderer
    ) async -> Result<SingleOutcome, Error> {
        await Task.detached(priority: .userInitiated) {
            Result {
                let asset: LoadedAsset = kind == .customCubeLUT
                    ? .lut(try renderer.prepareCubeLUT(url: url))
                    : .shader(try renderer.prepareCustomMetalShader(url: url))
                return SingleOutcome(asset: asset, bookmark: SecurityBookmark.create(for: url))
            }
        }.value
    }

    @MainActor
    static func install(_ asset: LoadedAsset, renderer: MetalRenderer) {
        switch asset {
        case .lut(let lut):
            renderer.installCubeLUT(lut)
        case .shader(let shader):
            renderer.installCustomMetalShader(shader)
        }
    }

    static func reloadSaved(
        lutPath: String?,
        lutBookmark: Data?,
        shaderPath: String?,
        shaderBookmark: Data?,
        renderer: MetalRenderer?
    ) async -> SavedReloadOutcome {
        await Task.detached(priority: .userInitiated) { () -> SavedReloadOutcome in
            var out = SavedReloadOutcome()
            if lutPath != nil || lutBookmark != nil {
                do {
                    if let resolved = try SecurityBookmark.withAccessedURL(
                        bookmark: lutBookmark,
                        fallbackPath: lutPath,
                        body: { url in try renderer?.prepareCubeLUT(url: url) }
                    ) {
                        out.preparedLUT = resolved.value
                        out.lutResolvedPath = resolved.resolvedPath
                        out.lutRefreshedBookmark = resolved.refreshedBookmark
                    }
                } catch {
                    out.lutError = error.localizedDescription
                }
            }
            if shaderPath != nil || shaderBookmark != nil {
                do {
                    if let resolved = try SecurityBookmark.withAccessedURL(
                        bookmark: shaderBookmark,
                        fallbackPath: shaderPath,
                        body: { url in try renderer?.prepareCustomMetalShader(url: url) }
                    ) {
                        out.preparedShader = resolved.value
                        out.shaderResolvedPath = resolved.resolvedPath
                        out.shaderRefreshedBookmark = resolved.refreshedBookmark
                    }
                } catch {
                    out.shaderError = error.localizedDescription
                }
            }
            return out
        }.value
    }
}

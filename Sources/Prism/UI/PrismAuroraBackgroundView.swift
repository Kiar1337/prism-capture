import AppKit
import MetalKit
import SwiftUI

/// Subtle animated optical backdrop for the Home screen, tuned to Prism Capture's
/// soft sapphire, cyan, and muted violet palette.
///
/// Resource-conscious by design:
/// - Only mounted on the Home / Permission screens (`selectedVideoDeviceID == nil`) and torn
///   down completely once live capture starts (0% GPU/CPU cost while capturing).
/// - Renders at 0.75x logical resolution (capped at 960 px wide, cutting fragment work while
///   keeping smooth volumetric light crisp under WindowServer bilinear upscaling).
/// - Caches its compiled `MTLRenderPipelineState` once per app run so returning to Home
///   never recompiles the shader.
/// - Automatically pauses when macOS Reduce Motion is enabled or when the window is occluded.
struct PrismAuroraBackgroundView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("prism.animatedHomeBackdrop") private var animatedHomeBackdrop: Bool = true
    @State private var pipelineReady = PrismAuroraMetalRepresentable.Coordinator.isPipelineReady

    var body: some View {
        ZStack {
            fallbackGradient

            if animatedHomeBackdrop && pipelineReady {
                PrismAuroraMetalRepresentable(
                    isDark: colorScheme == .dark,
                    reduceMotion: reduceMotion
                )
                .allowsHitTesting(false)
            }
        }
        .task(id: animatedHomeBackdrop) {
            if animatedHomeBackdrop && !pipelineReady {
                pipelineReady = await PrismAuroraMetalRepresentable.Coordinator.preparePipelineAsync()
            }
        }
    }

    private var fallbackGradient: some View {
        let isDark = (colorScheme == .dark)
        return LinearGradient(
            colors: isDark
                ? [
                    Color(red: 0.025, green: 0.038, blue: 0.095),
                    Color(red: 0.042, green: 0.082, blue: 0.19),
                    Color(red: 0.032, green: 0.028, blue: 0.095)
                ]
                : [
                    Color(red: 0.90, green: 0.935, blue: 0.985),
                    Color(red: 0.84, green: 0.905, blue: 0.98),
                    Color(red: 0.92, green: 0.92, blue: 0.975)
                ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }
}

private struct PrismAuroraMetalRepresentable: NSViewRepresentable {
    let isDark: Bool
    let reduceMotion: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> AuroraMTKView {
        let view = AuroraMTKView()
        view.device = context.coordinator.device
        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = true
        view.clearColor = MTLClearColor(red: 0.025, green: 0.035, blue: 0.08, alpha: 1.0)
        view.preferredFramesPerSecond = 60
        view.autoResizeDrawable = false
        view.enableSetNeedsDisplay = false
        view.isPaused = reduceMotion
        view.delegate = context.coordinator
        view.onOcclusionChange = { [weak coordinator = context.coordinator, weak view] occluded in
            guard let coordinator, let view else { return }
            coordinator.setOccluded(occluded, view: view)
        }
        context.coordinator.configure(isDark: isDark, reduceMotion: reduceMotion, view: view)
        return view
    }

    func updateNSView(_ nsView: AuroraMTKView, context: Context) {
        context.coordinator.configure(isDark: isDark, reduceMotion: reduceMotion, view: nsView)
    }

    static func dismantleNSView(_ nsView: AuroraMTKView, coordinator: Coordinator) {
        nsView.isPaused = true
        nsView.delegate = nil
        nsView.onOcclusionChange = nil
        nsView.detachWindowObservers()
    }

    /// `MTKView` subclass that renders the smooth volumetric shader at 1x logical resolution
    /// (4x fewer fragments on Retina displays) and pauses automatically when occluded.
    final class AuroraMTKView: MTKView {
        var onOcclusionChange: ((Bool) -> Void)?
        private nonisolated(unsafe) var occlusionObserver: NSObjectProtocol?

        deinit {
            if let observer = occlusionObserver {
                NotificationCenter.default.removeObserver(observer)
            }
        }

        func detachWindowObservers() {
            if let observer = occlusionObserver {
                NotificationCenter.default.removeObserver(observer)
                occlusionObserver = nil
            }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if newWindow == nil {
                detachWindowObservers()
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            detachWindowObservers()
            updateDrawableSizeFor1xScale()
            guard let window else { return }
            let occluded = !window.occlusionState.contains(.visible)
            onOcclusionChange?(occluded)
            occlusionObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let win = self.window else { return }
                    self.onOcclusionChange?(!win.occlusionState.contains(.visible))
                }
            }
        }

        override func layout() {
            super.layout()
            updateDrawableSizeFor1xScale()
        }

        private func updateDrawableSizeFor1xScale() {
            // Render smooth volumetric mist at 0.75x logical points (capped at 960px wide) so
            // fragment work stays ~0.6 ms/frame on M1 while WindowServer bilinears seamlessly.
            let rawW = max(1.0, bounds.width * 0.75)
            let rawH = max(1.0, bounds.height * 0.75)
            let capScale = min(1.0, 960.0 / max(rawW, 1.0))
            let target = CGSize(
                width: max(1, Int((rawW * capScale).rounded())),
                height: max(1, Int((rawH * capScale).rounded()))
            )
            if drawableSize != target {
                drawableSize = target
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, MTKViewDelegate {
        struct Uniforms {
            var resolution: SIMD2<Float>
            var time: Float
            var isDark: Float
        }

        private static var cachedDevice: MTLDevice?
        private static var cachedCommandQueue: MTLCommandQueue?
        private static var cachedPipeline: (deviceID: UInt64, pipeline: MTLRenderPipelineState)?
        private static var compilationFailed = false

        static var isPipelineReady: Bool {
            cachedPipeline != nil && cachedCommandQueue != nil
        }

        /// Compiles the Aurora Metal pipeline once on a background thread so the first Home screen
        /// appearance never blocks the main thread, and falls back to the gradient if compilation fails.
        static func preparePipelineAsync() async -> Bool {
            if isPipelineReady { return true }
            if compilationFailed { return false }

            let dev: MTLDevice
            if let existing = cachedDevice {
                dev = existing
            } else if let created = MTLCreateSystemDefaultDevice() {
                cachedDevice = created
                dev = created
            } else {
                compilationFailed = true
                return false
            }

            if cachedCommandQueue == nil {
                cachedCommandQueue = dev.makeCommandQueue()
            }
            guard cachedCommandQueue != nil else {
                compilationFailed = true
                return false
            }

            let source = Self.shaderSource
            let boxedDevice = UncheckedSendableBox(dev)
            let compiled: UncheckedSendableBox<MTLRenderPipelineState>? = await Task.detached(priority: .userInitiated) {
                let device = boxedDevice.value
                guard let library = try? device.makeLibrary(source: source, options: nil),
                      let vert = library.makeFunction(name: "auroraVertex"),
                      let frag = library.makeFunction(name: "auroraFragment") else {
                    return nil
                }
                let desc = MTLRenderPipelineDescriptor()
                desc.vertexFunction = vert
                desc.fragmentFunction = frag
                desc.colorAttachments[0].pixelFormat = .bgra8Unorm
                guard let pso = try? device.makeRenderPipelineState(descriptor: desc) else {
                    return nil
                }
                return UncheckedSendableBox(pso)
            }.value

            if let compiled {
                cachedPipeline = (dev.registryID, compiled.value)
                return true
            } else {
                compilationFailed = true
                PrismLog.render.warning("Aurora background shader compilation failed; using gradient fallback")
                return false
            }
        }

        let device: MTLDevice?
        private let commandQueue: MTLCommandQueue?
        private let pipelineState: MTLRenderPipelineState?
        private let startTime = CACurrentMediaTime()
        private var isDark: Bool = true
        private var reduceMotion: Bool = false
        private var isOccluded: Bool = false

        override init() {
            if let dev = Self.cachedDevice,
               let queue = Self.cachedCommandQueue,
               let cached = Self.cachedPipeline,
               cached.deviceID == dev.registryID {
                self.device = dev
                self.commandQueue = queue
                self.pipelineState = cached.pipeline
            } else {
                self.device = nil
                self.commandQueue = nil
                self.pipelineState = nil
            }
            super.init()
        }

        func configure(isDark: Bool, reduceMotion: Bool, view: MTKView) {
            let changed = (self.isDark != isDark || self.reduceMotion != reduceMotion)
            self.isDark = isDark
            self.reduceMotion = reduceMotion
            syncPauseState(view: view, forceRedraw: changed)
        }

        func setOccluded(_ occluded: Bool, view: MTKView) {
            guard isOccluded != occluded else { return }
            isOccluded = occluded
            syncPauseState(view: view, forceRedraw: !occluded)
        }

        private func syncPauseState(view: MTKView, forceRedraw: Bool) {
            let shouldPause = reduceMotion || isOccluded
            view.isPaused = shouldPause
            if reduceMotion {
                view.enableSetNeedsDisplay = true
                if forceRedraw {
                    view.setNeedsDisplay(view.bounds)
                }
            } else {
                view.enableSetNeedsDisplay = false
            }
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            if reduceMotion {
                view.setNeedsDisplay(view.bounds)
            }
        }

        func draw(in view: MTKView) {
            guard let pipelineState,
                  let commandQueue,
                  let renderPass = view.currentRenderPassDescriptor,
                  let drawable = view.currentDrawable,
                  let commandBuffer = commandQueue.makeCommandBuffer(),
                  let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPass) else {
                return
            }

            let elapsed: Float = reduceMotion ? 6.4 : Float(CACurrentMediaTime() - startTime)
            var uniforms = Uniforms(
                resolution: SIMD2<Float>(
                    max(Float(view.drawableSize.width), 1),
                    max(Float(view.drawableSize.height), 1)
                ),
                time: elapsed,
                isDark: isDark ? 1.0 : 0.0
            )

            encoder.setRenderPipelineState(pipelineState)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()

            commandBuffer.present(drawable)
            commandBuffer.commit()
        }

        // Subtle animated optical backdrop shader.
        private static let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;

        struct AuroraUniforms {
            float2 resolution;
            float time;
            float isDark;
        };

        struct VertexOut {
            float4 position [[position]];
            float2 uv;
        };

        vertex VertexOut auroraVertex(uint vid [[vertex_id]]) {
            float2 pos = float2((vid << 1) & 2, vid & 2);
            VertexOut out;
            out.position = float4(pos * 2.0 - 1.0, 0.0, 1.0);
            out.uv = float2(pos.x, 1.0 - pos.y);
            return out;
        }

        // Fast smooth 2D value noise for soft volumetric light scattering along silk curtains.
        inline float hash21(float2 p) {
            p = fract(p * float2(123.34, 456.21));
            p += dot(p, p + 45.32);
            return fract(p.x * p.y);
        }

        inline float noise2D(float2 p) {
            float2 i = floor(p);
            float2 f = fract(p);
            float2 u = f * f * (3.0 - 2.0 * f);
            float a = hash21(i);
            float b = hash21(i + float2(1.0, 0.0));
            float c = hash21(i + float2(0.0, 1.0));
            float d = hash21(i + float2(1.0, 1.0));
            return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
        }

        inline float fbm3(float2 p) {
            float v = 0.0;
            float a = 0.55;
            const float2x2 rot = float2x2(0.80, -0.60, 0.60, 0.80);
            for (int i = 0; i < 3; i++) {
                v += a * noise2D(p);
                p = rot * p * 2.03 + float2(1.7, 3.1);
                a *= 0.48;
            }
            return v;
        }

        fragment float4 auroraFragment(VertexOut in [[stage_in]],
                                       constant AuroraUniforms &u [[buffer(0)]]) {
            float2 uv = in.uv;
            float aspect = u.resolution.x / max(u.resolution.y, 1.0);

            // Centered coordinates tilted along an ascending diagonal (bottom-left -> top-right)
            float2 c = (uv - 0.5) * float2(min(aspect, 1.85), 1.0);
            const float angle = 0.32;
            float ca = cos(angle), sa = sin(angle);
            float2 p = float2(c.x * ca - c.y * sa, c.x * sa + c.y * ca);

            float t = u.time * 0.19;

            // Slow atmospheric mist field that modulates density so light pools like real glass/fog
            float mistA = fbm3(p * float2(1.45, 2.2) + float2(-t * 0.35, t * 0.14));
            float mistB = fbm3(p * float2(2.3, 1.6) + float2(t * 0.22, -t * 0.18) + 4.3);

            // Accumulate 7 perspective-layered translucent volumetric silk sheets receding in 3D depth.
            // Each slice has foreshortened parallax, an asymmetric backlit curtain volume, internal
            // sheen modulation, and a soft grazing-angle fold highlight (not thin flat lines).
            float3 volLight = float3(0.0);
            float3 volSheen = float3(0.0);

            for (int i = 0; i < 7; i++) {
                float fi = float(i);
                float depth = fi / 6.0;                 // 0 = deep background, 1 = foreground
                float persp = mix(0.68, 1.38, depth);   // 3D perspective scale
                float speed = mix(0.55, 1.15, depth);   // Parallax drift speed

                // Perspective-warped slice coordinates with subtle 3D bowing
                float2 sp = p * float2(persp * 0.92, persp);
                sp.y += (depth - 0.48) * 0.44;
                sp.x += sin(depth * 4.2 + t * 0.25) * 0.18;

                // Fluid 3D surface fold height (multi-harmonic organic cloth wave)
                float phase = fi * 1.47 + 0.6;
                float fold = sin(sp.x * (1.15 + depth * 0.55) + t * speed + phase) * (0.14 - depth * 0.03)
                           + sin(sp.x * 2.15 - t * speed * 0.68 + phase * 1.6) * 0.048
                           + (mistA - 0.5) * (0.11 * (1.15 - depth * 0.35));

                float dist = sp.y - fold;

                // Broad asymmetric volumetric light curtain fading smoothly upward/downward from the fold
                float tailDir = ((i & 1) == 0) ? 1.0 : -1.0;
                float signedD = dist * tailDir;
                float curtainWidth = mix(0.42, 0.22, depth);
                float bodyDecay = (signedD >= 0.0)
                    ? (signedD / curtainWidth)
                    : (-signedD / (curtainWidth * 0.34));
                float curtain = exp(-bodyDecay * bodyDecay * 1.15) * exp(-abs(dist) * 1.65);

                // Soft volumetric scatter shafts running across the curtain
                float shaft = 0.58 + 0.42 * sin(sp.x * 2.8 - t * 0.7 * speed + fi * 2.1 + mistB * 2.4);
                float density = curtain * mix(0.55, 1.15, mistA) * shaft;

                // Grazing-angle translucent glass fold crest (softer and broader than a laser line)
                float foldSigma = mix(0.055, 0.024, depth);
                float grazing = exp(-(dist * dist) / (foldSigma * foldSigma)) * mix(0.45, 1.0, shaft);

                // Optical prism depth palette:
                // Deep back slices = indigo/violet, mid slices = cobalt/sapphire, near slices = optical cyan
                float3 sliceTint;
                if (i == 0 || i == 1) {
                    sliceTint = float3(0.24, 0.14, 0.54); // deep prism violet-indigo
                } else if (i == 2 || i == 3) {
                    sliceTint = float3(0.07, 0.24, 0.66); // sapphire-cobalt
                } else if (i == 4 || i == 5) {
                    sliceTint = float3(0.06, 0.42, 0.78); // luminous prism cyan-blue
                } else {
                    sliceTint = float3(0.32, 0.16, 0.58); // subtle foreground magenta-violet refraction
                }

                float depthWeight = mix(0.52, 0.28, abs(depth - 0.55) * 1.4);
                volLight += sliceTint * density * depthWeight;
                volSheen += mix(sliceTint, float3(0.42, 0.78, 1.0), 0.45) * grazing * depthWeight * 0.46;
            }

            // Soft diagonal ambient wash
            float beamDist = abs(p.y + 0.04 + (mistB - 0.5) * 0.16);
            float beamWash = exp(-beamDist * beamDist * 3.8) * (0.65 + 0.35 * mistA);

            float3 col;
            if (u.isDark > 0.5) {
                // Restrained, moody obsidian-navy base (less bright so glass cards & live preview pop)
                float3 topBg = float3(0.020, 0.032, 0.082);
                float3 midBg = float3(0.028, 0.046, 0.118);
                float3 botBg = float3(0.022, 0.020, 0.068);
                col = mix(topBg, midBg, smoothstep(0.0, 0.52, uv.y));
                col = mix(col, botBg, smoothstep(0.48, 1.0, uv.y));

                // Volumetric beam + layered silk curtains + soft grazing sheen
                col += float3(0.042, 0.125, 0.32) * beamWash * 0.85;
                col += volLight * 0.78;
                col += volSheen * 0.58;

                // Gentle atmospheric vignette
                float2 v = (uv - 0.5) * float2(1.15, 1.25);
                col *= (1.0 - dot(v, v) * 0.32);

                // Soft shoulder keeps highlights gentle
                col = col / (1.0 + col * 0.50);
            } else {
                // Soft crystalline frosted-glass light mode
                float3 topBg = float3(0.90, 0.935, 0.985);
                float3 midBg = float3(0.855, 0.905, 0.975);
                float3 botBg = float3(0.915, 0.918, 0.975);
                col = mix(topBg, midBg, smoothstep(0.0, 0.52, uv.y));
                col = mix(col, botBg, smoothstep(0.48, 1.0, uv.y));

                float luma = clamp(dot(volLight, float3(0.35, 0.45, 0.55)), 0.0, 1.0);
                float sheenLuma = clamp(dot(volSheen, float3(0.3, 0.45, 0.5)), 0.0, 1.0);
                col = mix(col, float3(0.64, 0.78, 0.96), clamp(beamWash * 0.26, 0.0, 0.30));
                col = mix(col, float3(0.56, 0.74, 0.96), clamp(luma * 0.55, 0.0, 0.42));
                col += float3(0.14, 0.18, 0.22) * clamp(sheenLuma * 0.75, 0.0, 0.35);
                col = clamp(col, 0.0, 1.0);
            }

            // Micro dither to eliminate 8-bit gradient banding on dark monitors
            float2 px = in.position.xy;
            float dither = fract(sin(dot(px, float2(12.9898, 78.233))) * 43758.5453) - 0.5;
            col = clamp(col + dither * (1.0 / 255.0), 0.0, 1.0);

            return float4(col, 1.0);
        }
        """
    }
}

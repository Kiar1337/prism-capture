import AppKit
import MetalKit
import SwiftUI

/// Animated Home screen backdrop: drifting sheets of glass whose edges split light into colors,
/// like a prism. Near edges are sharp, far ones blurred. Dark and light mode have their own look.
///
/// Resource-conscious by design:
/// - Only mounted on the Home / Permission screens (`selectedVideoDeviceID == nil`) and torn
///   down completely once live capture starts (0% GPU/CPU cost while capturing).
/// - Renders at 0.75x logical resolution (capped at 960 px wide, cutting fragment work while
///   keeping the glass edges smooth under WindowServer bilinear upscaling).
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

    /// `MTKView` subclass that renders the glass shader at 0.75x logical resolution
    /// (capped at 960 px wide) and pauses automatically when occluded.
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
            // Render the soft glass sheets at 0.75x logical points (capped at 960px wide) so
            // fragment work stays around 1 ms/frame while WindowServer bilinears seamlessly.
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

        // Glass sheets with prism-colored edges.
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

        // Fast smooth 2D value noise for the soft mist that varies the glass.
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

        fragment float4 auroraFragment(VertexOut in [[stage_in]], constant AuroraUniforms &u [[buffer(0)]]) {
            float2 uv = in.uv;
            float aspect = u.resolution.x / max(u.resolution.y, 1.0);
            float2 c = (uv - 0.5) * float2(min(aspect, 1.85), 1.0);
            const float ca = cos(0.36), sa = sin(0.36);
            float2 p = float2(c.x * ca - c.y * sa, c.x * sa + c.y * ca);
            float t = u.time * 0.16;
            float mist = fbm3(p * float2(1.3, 2.0) + float2(-t * 0.3, t * 0.12));

            // Sheets of glass. Each one bends red, green and blue by a different amount, so its edge splits into colors.
            float3 light = 0.0, body = 0.0;
            for (int i = 0; i < 5; i++) {
                float fi = float(i), depth = fi / 4.0;
                float2 sp = p * mix(0.75, 1.25, depth);
                sp.y += (depth - 0.5) * 0.62;
                float phase = fi * 1.9 + 0.4, speed = mix(0.5, 1.0, depth);
                float fold = sin(sp.x * (1.25 + depth * 0.5) + t * speed + phase) * 0.15
                           + sin(sp.x * 2.6 - t * speed * 0.7 + phase * 1.7) * 0.040 + (mist - 0.5) * 0.10;
                // Where light runs along the edge right now.
                float glint = smoothstep(0.15, 1.0, 0.5 + 0.5 * sin(sp.x * 1.9 - t * 1.3 * speed + fi * 2.3));
                float focus = mix(0.060, 0.017, depth * depth);         // far sheets are out of focus, near ones sharp
                // Never further apart than the edge is wide, or it falls apart into three lines.
                float3 d = (sp.y - fold) + float3(0.72, 0.0, -0.72) * focus * (0.55 + 0.45 * mist);
                float3 edge = exp(-(d * d) / (focus * focus));
                float3 inside = smoothstep(-focus * 1.6, focus * 1.6, d) * exp(-max(d, 0.0) * mix(2.6, 4.6, depth));
                light += edge * (0.10 + 0.90 * glint) * mix(0.22, 0.52, depth);
                body += inside * mix(0.40, 0.28, depth) * (0.45 + 0.55 * glint) * mix(0.7, 1.25, mist);
            }

            float3 col;
            if (u.isDark > 0.5) {
                col = mix(float3(0.016, 0.022, 0.058), float3(0.020, 0.016, 0.050), uv.y);
                col += body * mix(float3(0.10, 0.34, 0.92), float3(0.34, 0.20, 0.86), smoothstep(-0.35, 0.45, p.y + (mist - 0.5) * 0.6));
                col += light * float3(0.60, 0.72, 0.95);
                float2 v = (uv - 0.5) * float2(1.1, 1.2);
                col *= 1.0 - dot(v, v) * 0.45;
                col = col / (1.0 + col * 0.45);
                // Hold back the brightest spots (crossing edges), so white text on top stays readable. Color is kept.
                float luma = dot(col, float3(0.2126, 0.7152, 0.0722));
                col *= min(1.0, (0.26 + 0.12 * (1.0 - exp(-max(luma - 0.26, 0.0) * 6.0))) / max(luma, 0.001));
            } else {
                col = mix(float3(0.925, 0.945, 0.985), float3(0.930, 0.915, 0.975), uv.y);
                // On white, glass has to take light away to be seen: blue at the top, violet further down.
                float3 absorb = mix(float3(1.25, 0.58, 0.06), float3(0.80, 0.98, 0.10), smoothstep(-0.35, 0.45, p.y + (mist - 0.5) * 0.6));
                col *= exp(-body * absorb * 0.95);
                // The split edge: blend toward a bright tint of each spot's color. Taking light away here would turn the warm side gray.
                float strongest = max(light.r, max(light.g, light.b));
                float3 tint = 1.0 - (1.0 - light / max(strongest, 0.001)) * float3(0.72, 0.42, 0.42);
                col = mix(col, tint, min(strongest * 1.75, 0.85));
                // Lift the darkest spots, so black text on top stays readable.
                float luma = dot(col, float3(0.2126, 0.7152, 0.0722));
                col = mix(col, float3(1.0), clamp((0.80 - luma) * 1.6, 0.0, 0.5));
            }
            float dither = fract(sin(dot(in.position.xy, float2(12.9898, 78.233))) * 43758.5453) - 0.5;
            return float4(clamp(col + dither / 255.0, 0.0, 1.0), 1.0);
        }
        """
    }
}

# Prism Capture (`Prism.app`)

Low-latency macOS 14+ USB-C / UVC video and audio capture viewer & recorder built with Swift 6 (`swift-tools-version: 6.0`), AVFoundation, CoreAudio (`AVAudioEngine`), IOKit, zero-copy Metal / MetalFX rendering, and adaptive macOS 26+ Liquid Glass chrome.

> **Requirements:** Runs on **macOS 14.0+**. Building from source requires **Xcode 26+ (macOS 26 SDK)** for Liquid Glass UI symbols (`#available(macOS 26.0, *)` with material fallbacks on macOS 14–15). Zero third-party packages — Apple system frameworks only.

---

## Project Structure

```text
Project Prism/
├── LICENSE                                     # MIT License
├── Package.swift                               # SwiftPM manifest (macOS 14+, Swift 6, bundles Shaders.metal)
├── Info.plist                                  # Bundle metadata + Camera & Microphone TCC usage descriptions
├── Resources/Help/                             # Apple Help Book HTML user guide opened via Help (⌘?)
├── build_app.sh                                # Builds release binary, precompiles shaders, packages & signs build/Prism.app
├── USER_GUIDE.md                               # End-user guide for setup, presets, color/HDR, effects & recording
├── Sources/Prism/
│   ├── PrismApp.swift                          # @main SwiftUI App, window defaults, menu bar shortcuts, termination guard
│   ├── Models/
│   │   ├── AppPreferences.swift                # Versioned UserDefaults JSON persistence for display, audio & recording prefs
│   │   ├── CaptureDeviceInfo.swift             # Device/format descriptors, PixelFormatClassifier, shader/effect enums
│   │   ├── CaptureNotice.swift                 # Typed, source-scoped subsystem notices (capture, recording, replay, audio, effects)
│   │   ├── CaptureProfileStore.swift           # Atomic JSON preset store in Application Support + USB port-relocation matching
│   │   ├── DisplaySettings.swift               # DisplaySettings (all picture options) + SettingsModel shared by window, menus & Settings
│   │   ├── LatencyStats.swift                  # Thread-safe LatencyTracker & LatencySnapshot (including Debug Telemetry)
│   │   └── SecurityBookmark.swift              # Security-scoped bookmark creation & resolution for custom .cube / .metal assets
│   ├── Capture/
│   │   ├── CaptureEngine.swift                 # Dual AVCaptureSession lifecycle, format/FPS lock, bottleneck fallback, App Nap guard
│   │   ├── FormatPolicy.swift                  # Format extraction, lowest-latency / fallback policy, audio matching, overscan detection
│   │   ├── VideoSampleDelegate.swift           # Hot-path video delegate + 1-slot latest-frame mailbox to Metal render thread
│   │   ├── AudioEngine.swift                   # AVCaptureAudioDataOutput -> AudioRingBuffer -> AVAudioEngine output routing
│   │   ├── RecordingManager.swift              # Async hardware-accelerated H.264/HEVC/ProRes MP4/MOV recording with bounded backlog
│   │   ├── ReplayBufferManager.swift           # Instant Replay rolling video segments + continuous PCM-to-AAC stitch on save
│   │   └── USBLinkInspector.swift              # IOKit IOUSBHostDevice link speed inspection (USB 1.0–USB4)
│   ├── Rendering/
│   │   ├── CubeLUTParser.swift                 # .cube 3D LUT parser (2..128^3, DOMAIN_MIN/MAX) & MTLTexture builder
│   │   ├── MetalRenderer.swift                 # Per-path CVMetalTextureCache zero-copy pipeline, HDR/EDR, MetalFX & multi-pass effects
│   │   ├── MetalVideoView.swift                # NSViewRepresentable hosting a CAMetalLayer-backed NSView
│   │   └── Shaders.metal                       # GPU YCbCr->RGB (BT.709/601/2020), Catmull-Rom, deinterlace & linear-light CRT optics
│   └── UI/
│       ├── ContentView.swift                   # Capture canvas host, Telemetry + Debug HUD, Frozen Frame banner & Saved toast
│       ├── HomeLauncherView.swift              # Launcher with Sources | Presets switcher, Format bar & Settings button
│       ├── PrismSettingsView.swift             # Tabbed Settings window (⌘, General & Recording) for theme, display sleep & defaults
│       ├── ControlBarView.swift                # Floating Liquid Glass control pill + isolated Source & Format popovers
│       ├── ControlBarPopovers.swift            # Modular Audio, Display & Latency, Filter Effects & Recording/Replay popovers
│       └── GlassUIHelpers.swift                # Adaptive Liquid Glass tokens, AnimatedSegmentedControl, Dropdowns & Scroll fades
└── Tests/PrismTests/
    └── PrismTests.swift                        # Swift Testing unit suite (capture, audio ring, Metal/MetalFX, LUTs, replay, presets)
```

---

## Architecture & Data Flow

### 1. Video Capture & Zero-Copy Rendering
1. **`CaptureEngine`** discovers `.external`, `.builtInWideAngleCamera`, and `.continuityCamera` devices, sorts external capture devices first, and inspects negotiated USB speed off the main thread via **`USBLinkInspector`**. Video and audio run in separate `AVCaptureSession`s so USB audio clock drift never slaves video pacing. Session recovery handles `NSWorkspace.didWakeNotification`, session interruptions, and runtime errors independently for video and audio.
2. **`FormatPolicy`** prioritizes the highest frame rate and uncompressed native pixel formats (`2vuy`, `yuvs`, `420v`, `420f`, 10-bit bi-planar `x420`/`xf20`/`x422`/`xf22`, `l10r`, `RGhA`, `BGRA`) while respecting USB link bandwidth budgets (`autoBandwidthAdaptation`). `activeVideoMinFrameDuration` and `activeVideoMaxFrameDuration` are locked both before and after `session.commitConfiguration()` / `startRunning()`.
3. **`VideoSampleDelegate`** receives buffers on a `.userInteractive` serial queue (`com.prism.capture.video`) with `alwaysDiscardsLateVideoFrames = true` and hands each frame to a 1-slot latest-frame mailbox drained on a dedicated Metal render queue (`com.prism.metal.render`). A monotonic `sessionGeneration` token discards stale async configuration callbacks when switching devices or formats rapidly.
4. **`MetalRenderer`** maintains one `RenderPath` per output (preview, snapshot, recording) — each with its own `CVMetalTextureCache`, pass descriptors, and double-buffered scratch textures — and uses separate preview and offscreen `MTLCommandQueue`s. It supports SDR (`.bgr10a2Unorm`, sRGB & Display P3) and EDR/HDR (`.rgba16Float` Extended Linear Display P3) swap-chain output (`maximumDrawableCount = 3`, `presentsWithTransaction = false`), direct bi-planar YUV sampling (`fragmentDisplayNV12`), optional **Apple MetalFX** 2× spatial upscaling, quarter-res CRT halation, linear-light CRT optics, `.cube` 3D LUTs (with `DOMAIN_MIN`/`DOMAIN_MAX`), custom `.metal` shaders, and multi-frame **LCD Ghosting**.

### 2. Low-Latency Audio Pipeline
1. **`CaptureEngine.matchAudioDevice`** automatically pairs an associated USB capture audio source (preferring matching USB `locationID`, including delayed UAC enumeration unless manually set to `None`) while excluding unrelated voice headsets and microphones.
2. **`AudioEngine`** retimes audio sample buffers onto the video session's synchronization clock for recording/replay, converts incoming `Float32`, `Int16`, `Int24` (packed/container), or `Int32` PCM buffers into stereo `Float` samples, and pushes them to **`AudioRingBuffer`** (an `os_unfair_lock`-guarded ring whose real-time reader uses non-blocking `trylock` and emits one silent cycle on contention; `capacityFrames: 32768`, `prebufferFrames: 512`, `maxBufferedFrames: 1920`, `targetClampFrames: 768`, plus `0–250 ms` sync delay and soft-knee limiting).
3. **`AVAudioSourceNode`** pulls audio on CoreAudio's real-time render thread (gain, mute, and peak use `withLockIfAvailable`), routes output to System Default or any selected `AudioDeviceID` (auto-rebuilding with exponential backoff on hardware/output changes), and measures live peak levels.

### 3. Hardware Recording, Instant Replay, Screenshots & Presets
- **`RecordingManager`** writes MP4 (`H.264`, `HEVC` including HDR Main10) or MOV (`ProRes 422` + 24-bit LPCM) asynchronously on a `.userInitiated` queue with bounded backpressure (at most 3 raw / 2 processed frames in flight, reporting **Rec Drops** in the HUD). Processed frames render asynchronously on the offscreen Metal queue; HDR recordings preserve source transfer (PQ/HLG) in raw mode or encode BT.2020 PQ (1000-nit peak, 203-nit SDR white) when filters are applied. Quitting waits for active recordings and replay exports to finalize cleanly.
- **`ReplayBufferManager`** (**Instant Replay**, `15s`/`30s`/`60s`) continuously rolls lightweight hardware-encoded video-only `.mp4` segments while buffering deep-copied PCM audio in memory. Saving (`⌘⇧L`) encodes the covered audio once as a single continuous AAC track and stitches video segments via lossless passthrough remuxing so segment joins have zero audio ticks.
- **Screenshots (`⌘S`) & Copy Frame (`⌘⇧C`)**: By default (`includeEffectsInScreenshots`), stills render through `MetalRenderer.renderSnapshotCGImage` to preserve GPU filters, LUTs, color space, and aspect overrides (including while paused with `⌘P`), or can be toggled off for raw signal frames.
- **`CaptureProfileStore`** persists presets atomically as versioned JSON in `~/Library/Application Support/Prism Capture/profiles.json` (with one-time migration from legacy `UserDefaults`), resolves moved USB capture cards by `localizedName` / VID+PID / nearest USB `locationID` prefix, preserves unreadable entries, and stores custom LUT/shader paths with **`SecurityBookmark`** support.
- **`AppPreferencesStore`** persists preferences with a `180 ms` debounce plus immediate flushes on window close, Settings close, and app termination.

### 4. UI State Isolation & Telemetry
- **`DisplaySettings`** is the single value type for every picture option. `SettingsModel` (owned by `PrismApp`) shares it across the main window, menu bar, and Settings window, handing it to the renderer via one `MetalRenderer.apply(_:edrHeadroom:)` call.
- **`CaptureNotice`** tracks independent, severity-ranked notices per subsystem so clearing one subsystem never drops another's warning or error.
- Telemetry (`engine.stats`, `audioPeakLevel`, `recordingDuration`) ticks at 10 Hz in isolated leaf views (`LatencyHUDView`, `AudioLevelMeterView`, `RecordingDurationLabel`). Optional **Debug Telemetry** adds frame interval deltas, 3-second latency peaks, active GPU render path, and mailbox/VSync skip counts.

---

## Customization Quick Reference

| Area | Where to edit |
| --- | --- |
| Audio prebuffer / drift clamp | `AudioRingBuffer.init` defaults in `Sources/Prism/Capture/AudioEngine.swift` |
| Color matrices, deinterlacing & GPU effects | `Shaders.metal` & `MetalRenderer.swift` in `Sources/Prism/Rendering/` |
| Default format priority & fallback policy | `pickLowestLatencyFormat` & `pickBottleneckFallbackFormat` in `Sources/Prism/Capture/FormatPolicy.swift` |
| Runtime bottleneck thresholds | `evaluateBandwidthBottleneck` in `Sources/Prism/Capture/CaptureEngine.swift` |
| Instant Replay segment length & durations | `ReplayBufferManager` in `Sources/Prism/Capture/ReplayBufferManager.swift` |
| Liquid Glass contrast tokens & shared widgets | `DesignSurfaceTokens`, `AnimatedSegmentedControl`, `AdaptiveScrollContainer` in `Sources/Prism/UI/GlassUIHelpers.swift` |
| Keyboard shortcuts & menu commands | `.commands` block in `Sources/Prism/PrismApp.swift` |

---

## Building & Testing

- **Run unit tests**:
  ```bash
  swift test
  ```
- **Build & package `build/Prism.app`**:
  ```bash
  ./build_app.sh
  open "build/Prism.app"
  ```
- **Open in Xcode**:
  ```bash
  open Package.swift
  ```

---

## License

Released under the [MIT License](LICENSE).

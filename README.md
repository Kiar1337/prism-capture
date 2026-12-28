<p align="center">
  <img src="Resources/prismcapture-giticon.png" width="128" height="128" alt="Prism Capture App Icon" />
</p>

<h1 align="center">Prism Capture</h1>

<p align="center">
  A native, low-latency USB-C / UVC video and audio capture viewer and recorder for macOS, built with Swift 6, AVFoundation, CoreAudio, and zero-copy Metal rendering. Zero third-party dependencies.
</p>

## Screenshots

| Live Capture, Telemetry HUD & Floating Control Bar | Capture & Recording Popover (Liquid Glass UI) |
| :---: | :---: |
| ![Live capture with Telemetry HUD and floating control bar](docs/Screenshots/prismcapture.png) | ![Capture and Recording popover](docs/Screenshots/prismcapture2.png) |

## Features

- **Zero-Copy Metal & HDR:** 4 isolated GPU `RenderPath`s (preview, snapshot, recording, Instant Replay) render native capture buffers directly in SDR, Display P3, direct linear BT.2020 HDR10 (PQ), or HLG EDR.
- **Scaling & Signal Controls:** Fit, Fill, and Integer scaling; extended-range Bicubic, Smooth, Pixel, and MetalFX (up to 2× on supported Apple GPUs, `1:1` fallback) filters; same-frame deinterlacing; Anamorphic 4:3 → 16:9 with Overscan Trim; optional VSync and Automatic Latency Compensator.
- **Composable GPU Effects:** CRT Scanlines & Phosphor, LCD Grid, LCD Ghosting (+1 frame), Monochrome, Vivid, Picture adjustments, 90° Rotation/Flip, `.cube` 3D LUTs, and custom `.metal` shaders. Click or hold **Show Original** (`⌥⌘O`) to compare without effects while keeping Rotate & Flip, recordings, and Instant Replay processed.
- **Low-Latency Audio:** Decoupled audio session with a wait-free stereo ring buffer, off-main-thread teardown, automatic USB capture pairing, selectable output device, `0–200%` gain with soft-knee limiter, and `0–250 ms` sync delay.
- **Recording, Replay & Stills:** Hardware H.264, HEVC (10-bit HDR), and ProRes 422 recording (`⌘⇧R`) with 2-second fragmented crash resilience; `15s`/`30s`/`60s` Instant Replay (`⌘⇧L`); PNG/JPEG/HEIC/AVIF screenshots (`⌘S`) and clipboard copy (`⌘⇧C`).
- **Presets, Telemetry & Diagnostics:** Per-device presets that follow capture cards across USB ports, USB link speed inspection (USB 1.0–USB4), a compact **Recording Badge** when controls fade away, an optional Telemetry HUD (`⌘I`) with interactive hover tooltips and live `MetalFX` status, built-in **Measure Latency…** (live internal delay and cable loopback test), and privacy-scrubbed **Copy Diagnostics…** reports.

## Requirements

- **Runtime:** macOS 14.0+ (Liquid Glass UI on macOS 26+, material fallback on macOS 14–15)
- **Architecture:** Prebuilt releases target Apple silicon (`arm64`); `./build_app.sh` builds for the host architecture. MetalFX spatial upscaling requires Apple silicon.
- **Building from source:** Xcode 26+ (tested on Xcode 26 & 27) and Swift 6
- **Hardware:** Any macOS-compatible USB-C / UVC capture card (USB 3.0+ recommended for uncompressed 1080p60+)

## Building & Running

Build and package `build/Prism Capture.app`:

```bash
./build_app.sh
open "build/Prism Capture.app"
```

Run tests or open in Xcode:

```bash
swift test
open Package.swift
```

> **Permissions:** Grant **Camera** and **Microphone** access when prompted (or in *System Settings → Privacy & Security*).
>
> **Downloaded builds:** Releases are ad-hoc signed rather than notarized. If macOS blocks launch, run:
> ```bash
> xattr -dr com.apple.quarantine "/Applications/Prism Capture.app"
> ```

## Measured Results & Known Limits

- **Soak test:** Repeated Apple silicon soak runs exercise live 1280×720 60 fps HEVC + AAC capture across overlapping recordings and 60-second Instant Replays (including saving a replay mid-recording) with automated weekly CI verification.
- **Latency scope:** `Frame Latency` (`0 frames` or `+1 frame`) counts only delay added by Prism Capture's GPU/VSync pipeline, not capture-card, USB, or display latency.
- **Preview priority:** Processed Instant Replay limits how many offscreen frames wait in flight so live preview stays smooth; under heavy GPU load, Replay may drop a frame instead of stalling preview.
- **Code signing:** Release builds are ad-hoc signed, not Apple Developer ID notarized (see quarantine command above).

## Documentation

- [USER_GUIDE.md](USER_GUIDE.md) — Setup, display/HDR, effects, recording, Instant Replay, and shortcuts
- [ARCHITECTURE.md](ARCHITECTURE.md) — Pipeline diagram, project map, and threading model
- [CHANGELOG.md](CHANGELOG.md) — Release history and versioning notes
- Built-in Help Book: press `⌘?` (*Help → Prism Capture Help*)

## Architecture

![Prism Capture System Architecture & Project Map](docs/architecture-map.svg)

See [ARCHITECTURE.md](ARCHITECTURE.md) for Mermaid diagrams and threading boundaries.

## Project Layout

```text
├── Sources/
│   ├── PrismAtomics/     # C11 acquire/release & seq_cst atomic primitives for AudioRingBuffer
│   ├── PrismShaderTypes/ # Single-source C header for RenderUniforms, CustomEffectUniforms & PRISM_FC_* constants
│   └── Prism/
│       ├── Capture/      # (21) CaptureEngine*, FormatPolicy, AudioEngine*, AudioRingBuffer, AdaptiveAudio, Recording/Replay, USB, DemoMode*
│       ├── Rendering/    # (14) MetalRenderer*, VSyncQueueGuard, DisplayLeadTime, PresentProbe, DisplayDelayLog, PipelineArchiveStore, Shaders.metal, MetalVideoView, CubeLUTParser
│       ├── Models/       # (14) Configs, CaptureProfileStore, AppPreferences, LatencyStats, LatencyMeasurement, DiagnosticsReport
│       └── UI/           # (27) ContentView*, HomeLauncher*, PrismSettings*, ControlBar, Popovers, HUD, StatusBadge, EffectPictures, CustomEffectLoader, NoticeCard, LatencyMeasurement, DiagnosticsSheet
├── Resources/            # Liquid Glass app icon, README hero icon, and Apple Help Book (HTML, SVG, JXL)
├── Tests/PrismTests/     # (21+1) Swift Testing unit, GPU, color reference, concurrency, fallback & security tests (255+4 demo tests)
├── scripts/           # Screenshot capture and developer tooling
├── docs/              # Architecture overview SVG and README screenshots
├── .github/workflows/ # Parallel CI (`guardrails` -> `test` + `build-bundle`) and weekly soak test
├── Package.swift      # SwiftPM manifest (zero third-party dependencies)
└── build_app.sh       # Release app bundler, metallib/Help Book compiler & signer
```

## Credits

Created by [@Kiar1337](https://github.com/Kiar1337) with AI assistance from Google Antigravity (Gemini), with earlier code review and contributions from Claude.

## License

Released under the [MIT License](LICENSE).

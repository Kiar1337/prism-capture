# Prism Capture

A native, low-latency USB-C / UVC video and audio capture viewer & recorder for macOS, built with Swift 6, AVFoundation, CoreAudio, and zero-copy Metal rendering.

Zero third-party dependencies — Apple system frameworks only.

## Screenshots

| Live Capture, Telemetry HUD & Floating Control Bar | Capture & Recording Popover (Liquid Glass UI) |
| :---: | :---: |
| ![Live capture with Telemetry HUD and floating control bar](docs/Screenshots/prismcapture.png) | ![Capture and Recording popover](docs/Screenshots/prismcapture2.png) |

## Features

- **Zero-Copy Metal & HDR Pipeline:** Wraps native capture buffers (`2vuy`, `yuvs`, `420v`/`420f`, 10-bit `x420`/`x422`, `l10r`, `RGhA`, `BGRA`) directly into Metal textures with SDR, Display P3, and HDR10 (PQ) / HLG EDR support.
- **Scaling & Signal Controls:** Fit, Fill, and Integer scaling; Bicubic (Catmull-Rom), Smooth, Pixel, and Apple MetalFX (up to 2×) filters; zero-delay Blend/Bob deinterlacing; Anamorphic 4:3 → 16:9 with automatic black-bar Overscan Trim; optional VSync and Automatic Latency Compensator.
- **Composable GPU Effects:** Linear-light CRT Scanlines & Phosphor optics, LCD Grid, LCD Ghosting (+1 frame), Monochrome, Vivid, Picture adjustments, 90° TATE Rotation/Flip, `.cube` 3D LUTs, and custom `.metal` shaders.
- **Low-Latency Audio Routing:** Dedicated audio capture session with a non-blocking real-time ring buffer, automatic USB capture audio matching, selectable output device, `0–200%` monitoring gain, and `0–250 ms` audio sync delay.
- **Recording, Instant Replay & Stills:** Hardware-accelerated H.264, HEVC (10-bit HDR), and ProRes 422 recording (`⌘⇧R`) with 2-second fragmented movie flushing for crash resilience; `15s`/`30s`/`60s` Instant Replay buffer (`⌘⇧L`) where pre-warmed segments are joined without re-encoding; PNG/JPEG/HEIC screenshots (`⌘S`) and clipboard copy (`⌘⇧C`), with optional baked-in filters.
- **Presets & Telemetry:** Saved per-device presets that follow capture cards across USB ports, IOKit USB link speed inspection (USB 1.0–USB4), and an optional Telemetry / Debug HUD (`⌘I`).

## Requirements

- **Runtime:** macOS 14.0 or later (adaptive Liquid Glass UI on macOS 26+, material fallback on macOS 14–15)
- **Building from source:** Xcode 26 or later (macOS 26 SDK) and Swift 6
- **Hardware:** Any macOS-compatible USB-C / UVC capture card (USB 3.0+ recommended for uncompressed 1080p60+)

## Building & Running

Build and package `build/Prism Capture.app` (release build, precompiled Metal shaders, Apple Help book, and ad-hoc code signing for Camera/Microphone permissions):

```bash
./build_app.sh
open "build/Prism Capture.app"
```

Run the unit test suite:

```bash
swift test
```

Or open the Swift package directly in Xcode:

```bash
open Package.swift
```

> **Note:** macOS treats UVC capture cards as camera and microphone devices. Grant **Camera** and **Microphone** access when prompted (or in *System Settings → Privacy & Security*).
>
> **Downloaded release builds:** Release archives are currently ad-hoc signed rather than notarized with an Apple Developer ID. If macOS reports that Prism Capture.app is damaged or from an unidentified developer, clear the quarantine attribute before opening:
> ```bash
> xattr -dr com.apple.quarantine "/Applications/Prism Capture.app"
> ```

## Documentation

- See [USER_GUIDE.md](USER_GUIDE.md) for setup, display/HDR options, filter effects, recording, Instant Replay, and keyboard shortcuts.
- See [ARCHITECTURE.md](ARCHITECTURE.md) for a visual map of the project structure, zero-copy Metal/audio pipeline, and threading model.
- Inside the app, press `⌘?` (*Help → Prism Capture Help*) to open the built-in Help Book.

## Architecture

![Prism Capture System Architecture & Project Map](docs/architecture-map.svg)

See [ARCHITECTURE.md](ARCHITECTURE.md) for the interactive Mermaid diagrams and threading/latency boundary breakdown.

## Project Layout

```text
├── Sources/Prism/
│   ├── Capture/      # CaptureEngine, FormatPolicy, AudioEngine, RecordingManager, ReplayBufferManager, USBLinkInspector
│   ├── Rendering/    # MetalRenderer, Shaders.metal, MetalVideoView, CubeLUTParser
│   ├── Models/       # DisplaySettings, CaptureDeviceInfo, CaptureProfileStore, AppPreferences, LatencyStats
│   └── UI/           # SwiftUI views, floating control bar, popovers, Settings & Liquid Glass helpers
├── Resources/        # App icon and Apple Help Book HTML pages
├── Tests/PrismTests/ # Swift Testing unit & Metal GPU test suite
├── Package.swift     # SwiftPM manifest
└── build_app.sh      # Release app bundler & ad-hoc signer
```

## Credits

Created by [@Kiar1337](https://github.com/Kiar1337) with AI assistance from Google Antigravity (Gemini), with earlier code review and contributions from Claude.

## License

Released under the [MIT License](LICENSE).

# Prism Capture — macOS User Guide

**Zero-Copy Low-Latency USB-C / UVC Capture Viewer & Recorder**

---

## Chapter 1: Getting Started & Hardware Setup
- **Connect via USB 3.0+ (5 Gbps or higher):** Plug your USB-C / UVC capture card into a high-speed port. Prism inspects the hardware link via IOKit and shows connection details (`USB 3.1 • 10 Gbps`, `USB 2.0 • 480 Mbps`, `Continuity Camera`, `Virtual Camera`, or `Built-in Camera`).
- **Permissions:** Grant **Camera** and **Microphone** access when prompted (or in *System Settings → Privacy & Security*).
- **Choosing a Source:** On the **Sources** home screen, pick your capture device, optionally choose a specific mode from **Format** (`Best available` selects the lowest-latency mode within your USB link budget), and click **Launch Capture**.

## Chapter 2: Saved Configurations (Presets)
- **Saving a Preset:** While capturing, open **Display** in the floating control bar and click **Save Configuration…** to store your device, format, audio input/output & gain, aspect ratio, scaling, filter, composite sharpness, color range/space, deinterlacing, GPU effects, and VSync state.
- **Presets Tab:** Switch to **Presets** on the Home screen to search, filter (`All` | `Ready`), launch, rename, or delete saved configurations. Even if you plug your capture card into a different USB-C port on your Mac, Prism matches it automatically so presets stay ready.

## Chapter 3: Display, Color & Latency
Open **Display** in the floating control bar:
- **Aspect Ratio:** `Auto`, `4:3`, `16:9`, or `16:10`.
- **Anamorphic 4:3 → 16:9 & Overscan Trim:** Enable **Anamorphic 4:3 → 16:9** (off by default) when capturing anamorphic widescreen signals letterboxed/pillarboxed inside a 4:3 frame. While active, Aspect Ratio locks to anamorphic stretch and **Overscan Trim** (`X` / `Y` percentage steppers, **Auto** black-bar edge detection, and **Reset**) trims black borders cleanly.
- **Scaling:** `Fit` (full image visible), `Fill` (edge-to-edge zoom), or `Integer` (exact 1×/2×/3×… pixel multiples for crisp retro scaling).
- **Filter** (`0 frames`): `Bicubic` (Catmull-Rom sharpness), `Smooth` (bilinear), `Pixel` (crisp nearest-neighbor for retro pixel art), or `MetalFX` (Apple GPU spatial upscaling up to 2× for cleaner edges at higher GPU cost).
- **Composite Sharpness** (`0 frames`): `Off`, `Mild`, or `Strong` clamped luma unsharp mask to sharpen soft S-Video/composite feeds without edge ringing.
- **Color Range:** `Auto`, `Limited` (`16–235`), or `Full` (`0–255`).
- **Color Space / HDR:** `Auto` (auto-detects BT.2020 PQ/HLG HDR with macOS EDR headroom), `Rec. 709`, `Rec. 601`, `Display P3`, `Rec. 2020`, `HDR10 (PQ)`, or `HLG (HDR)`.
- **Deinterlacing (Zero-Delay):** `Off`, `Blend`, or `Bob` for interlaced (`480i` / `1080i`) feeds.
- **VSync (Tear-Free, +1 Frame):** Off by default for minimum latency; toggle on to sync presentation to your Mac display refresh rate (with automatic clock-drift queue protection).
- **Automatic Latency Compensator:** Watches USB link speed and live frame drops, stepping down bandwidth automatically if bottlenecks cause stutter or added delay.
- **Appearance:** Switch UI theme between `Auto`, `Dark`, and `Light` inside **Settings (`⌘,`)** (accessible from the gear button on the Home screen or `Prism Capture → Settings…`).

## Chapter 4: Composable Filter Effects & Frame Latency
Open **Effects** in the floating control bar to combine multiple GPU filters while tracking exact latency (`Frame Latency: 0 frames` or `+1 frame`):
- **0-Frame GPU Filters:**
  - **Picture & Orientation:** Brightness, Contrast, Saturation, Gamma, 90° Rotation (including vertical/TATE arcade modes), and Horizontal / Vertical Flip.
  - **CRT Scanlines & CRT Phosphor:** Physical linear-light CRT simulation modeling intensity-bloomed Gaussian electron beams, cyclic RGB aperture grille + staggered slot mask, quarter-res optical halation scatter, P22 shadow/warmth curve, and energized raster beam timing.
  - **Other 0-Frame Filters:** `LCD Grid`, `Monochrome` (Neutral / Green / Amber tint), `Vivid`, `Custom .cube LUT`, and `Custom .metal Shader` (requires `fragmentCustomEffect(...)` in SDR modes).
- **+1 Frame Temporal Filter:** `LCD Ghosting` (blends the previous frame for handheld LCD persistence).

## Chapter 5: Low-Latency Audio Routing
- Click the **speaker icon** (or press `⌘M`) to mute/unmute live monitoring without affecting recordings.
- Click the **audio meter pill** to pick any **Input Device**, route monitoring to any **Output Device** (Speakers, Headphones, DAC, or System Default), set **Monitoring Gain** (`0%–200%`), and adjust **Audio Sync Delay** (`0–250 ms`) to align capture audio with display latency.

## Chapter 6: Screenshots & Hardware Recording
- **Screenshot (`⌘S`) & Copy Frame (`⌘⇧C`):** Click the **camera icon** to save an instant still image, or press `⌘⇧C` to copy the current frame straight to the macOS clipboard. By default, **Apply Filters & Color** renders active GPU shaders, LUTs, color range, and aspect overrides into the screenshot (or toggle it off for raw capture frames).
- **Record (`⌘⇧R`):** Click **Record (`●`)** to encode asynchronously on a dedicated offscreen GPU command queue without stalling preview latency. Prism bounds the recording backlog, reports any recording drops in the HUD, checks available disk space before starting, and finalizes automatically if destination disk space runs critically low or capture is interrupted.
- **Instant Replay (`⌘⇧L`):** Enable **Instant Replay Buffer** in the Capture & Recording popover (`⌄`) and choose `15s`, `30s`, or `60s`. Prism continuously rolls lightweight hardware-encoded temporary segments with zero preview latency impact; click the **Replay** pill (or press `⌘⇧L`) to save the last N seconds instantly via lossless passthrough remuxing.
- **Capture & Recording Options (`⌄`):** Configure **Screenshot Format** (`PNG`, `JPEG`, `HEIC`), **Apply Filters & Color** (independently for screenshots and recordings; burns active GPU effects/aspect into captures and encodes HDR recordings as BT.2020 PQ), **Video Codec** (`H.264`, `HEVC`, `ProRes 422`), **Bitrate** (`12`, `20`, `35`, `50`, or `Custom` `1–150 Mbps`), **Include Audio**, and **Save Folder** (`~/Movies/Prism Capture` default).

## Chapter 7: Telemetry HUD, Help & Keyboard Shortcuts
- `⌘I`: Toggle **Telemetry HUD** (live FPS vs. target FPS, resolution/FourCC, bandwidth, USB link tier, GPU render time, capture latency, dropped frames, `Rec Drops`, `VSync`, `MetalFX`, `Replay`, and `Auto Comp` indicators). Enable **Show Debug Telemetry** in *View* or *Settings (`⌘,`)* for frame intervals, 3-second latency peaks, active GPU render path, and mailbox/VSync skip counts.
- `⌥⌘F`: Cycle **Scaling Mode** (`Fit` → `Fill` → `Integer`).
- `⌥⌘K`: Toggle **Keep Display Awake** while capturing (enabled by default so your Mac will not dim or sleep during fullscreen or controller play).
- `⌘,`: Open **App Settings** (`Prism Capture → Settings…`, or via the Home screen gear button) for theme, display sleep, latency compensator, HUD, float on top, and screenshot/recording/folder defaults.
- `⌘?`: Open the built-in **Prism Capture Help** book (`Help → Prism Capture Help`).
- `⌘S` / `⌘⇧C`: **Save Screenshot** / **Copy Frame to Clipboard**.
- `⌘⇧R` / `⌘⇧L`: **Start/Stop Recording** / **Save Instant Replay**.
- `⌘P`: **Freeze / Resume Frame** for still inspection.
- `⌘T`: Toggle **Float on Top** (`Always on Top`).
- `⌘R`: **Refresh Capture Devices**.
- `⌥⌘E`: **Return to Home Screen**.
- `Esc`: Exit Full Screen when no popover is open.
- Double-clicking the video canvas toggles Full Screen; dragging anywhere moves the window; toolbar, traffic lights, and mouse cursor fade out automatically when idle.

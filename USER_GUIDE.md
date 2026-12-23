# Prism Capture — macOS User Guide

**Version 0.6.3 • Native macOS 14+ Zero-Copy Metal & CoreAudio Capture**

> **Quick Start:** Plug a USB-C / UVC capture card into a USB 3.0+ (5 Gbps+) port, select it under **Sources**, and click **Launch Capture**. Press `⌘I` for telemetry, `⌘S` for screenshots, `⌘⇧R` to record, or `⌘,` for Settings.

---

## Chapter 1: Getting Started & Hardware Setup

Prism Capture works driver-free with standard macOS UVC/UAC capture cards, Continuity Camera, virtual cameras, and built-in cameras.

- **USB 3.0+ Link Check:** Plug directly into a USB-C or Thunderbolt port with a 5 Gbps+ data cable. Prism displays the negotiated link speed (`USB 3.0 • 5 Gbps` through `USB4 • 40 Gbps`, or `USB 2.0 • 480 Mbps`). If a USB 3.0 card shows an orange `USB 2.0` badge, replace charging-only cables or unpowered hubs.
- **Permissions:** Approve **Camera** and **Microphone** access when prompted (or in *System Settings → Privacy & Security*). Video still works without Microphone access.
- **Source Ranking:** The **Sources** tab ranks wired capture cards first, built-in cameras next, virtual cameras third, and Continuity Camera iPhones last.
- **Home Live Preview:** Home never activates a camera automatically. Single-click the preview area to start a muted preview, click the eye icon to stop it, or double-click (or click **Launch Capture**) to start capturing. Active previews stop on source change or launch, and pause when the window is hidden.
- **Format Selection:** Leave **Format** on *Auto* for the lowest-latency 60 fps+ mode within your USB budget, or filter by goal (*All*, *Lowest Latency*, *Best Quality*, *Low Bandwidth*).
- **Live Switching & Reconnect:** Switch devices or formats from the left pills on the floating control bar. If a wired card briefly unplugs, Prism returns to Home and resumes automatically if it reconnects within 10 seconds (unless you dismiss the notice or start a Home preview).
- **Window Gestures:** Drag anywhere to move, double-click (or press `⌃⌘F`) for Full Screen, and press `Esc` to exit. Controls, traffic lights, and the cursor fade when idle.

---

## Chapter 2: Saved Configurations (Presets)

- **Save a Preset:** During capture, open **Display** → **Save Configuration…**, enter a name (e.g. `Console 1080p60`), and click **Save**.
- **What Is Saved:**
  - **Capture:** Video device, resolution, frame rate, and pixel format.
  - **Audio:** Input/output devices, mute state, gain, and Audio Sync Delay.
  - **Display:** Aspect ratio, Anamorphic mode, Overscan Trim, scaling mode/filter, sharpness, color range, color space/HDR, deinterlacing, and VSync.
  - **Effects:** Active GPU filters, slider values, Rotate/Flip, and custom `.cube` LUT / `.metal` shader paths.
- **Manage Presets:** Open **Presets** on Home to search, filter (*All* / *Ready*), launch, rename, or delete.
- **USB Port Matching:** Moving a card to another USB-C port automatically rematches it by name, vendor/product ID, and nearest USB branch. Presets are stored in `~/Library/Application Support/Prism Capture/profiles.json`.

---

## Chapter 3: Display, Color & Latency

Open **Display** in the floating control bar:

- **Aspect Ratio:** `Auto` (native), `4:3`, `16:9`, or `16:10`.
- **Anamorphic 4:3 → 16:9 (`0 frames`):** Crops 4:3-in-16:9 pillarbox bars, auto-scans black borders, and stretches to 16:9 in preview, screenshots, and processed recordings.
- **Overscan Trim X / Y (`0 frames`):** Independent edge trim (`0.0%–15.0%`, `0.1%` steps, off by default). Click **Auto** to detect black borders from the live feed.
- **Scaling (`⌥⌘F`):** `Fit` (full image), `Fill` (edge-to-edge), or `Integer` (exact `1×`/`2×`/`3×` multiples for pixel art).
- **Filter (`0 frames`):** `Bicubic` (sharp HD scaling), `Smooth` (bilinear), `Pixel` (nearest-neighbor), or `MetalFX` (Apple GPU 2× spatial upscaling; appears on supported Macs and falls back to Bicubic at 1:1 or downscale, shown as `MetalFX (1:1)` in the HUD).
- **Sharpness (`0 frames`):** `Off` or `1%–100%` contrast-adaptive sharpening without halos.
- **Composite Sharpness (`0 frames`):** `Off`, `Mild`, or `Strong` sharpening tuned for soft composite and S-Video feeds.
- **Deinterlacing (`0 frames`):** `Off`, `Blend` (3-tap vertical), or `Bob` (field line-doubling) for `480i`/`1080i` sources.
- **Color Range (`0 frames`):** `Auto`, `Limited (16–235)`, or `Full (0–255)`.
- **Color Space / HDR:** `Auto` (detects Rec. 709, Display P3, HDR10 PQ, and HLG with EDR headroom), or force `Rec. 709`, `Rec. 601`, `Display P3`, `Rec. 2020`, `HDR10 (PQ)`, or `HLG (HDR)`.
- **VSync (`+1 frame`):** Off by default for minimum latency; enable for tear-free sync with automatic clock-drift protection.
- **Automatic Latency Compensator:** On by default (`Auto Comp` in the HUD). Picks the best 60 fps+ format for your USB link and steps down bandwidth if sustained FPS drops or drop bursts occur. Manual format choices stay locked until you switch sources or relaunch.

---

## Chapter 4: Filter Effects & Frame Latency

Open **Effects** to stack GPU shaders. The header displays total added latency (`0 frames` = same-frame processing, excluding capture-card, USB, and display latency).

- **No Added Frame Latency (`0 frames`):**
  - **CRT Scanlines & CRT Phosphor:** Linear-light CRT simulation with aperture grille/slot mask, halation glow, and phosphor warmth.
  - **LCD Grid:** Subpixel grid overlay for handheld console feeds.
  - **Monochrome:** Adjustable grayscale, Green (P1), or Amber (P3) tint.
  - **Vivid:** Saturation and Contrast boost.
  - **Picture:** Brightness, Contrast, Gamma, and Saturation with one-click Reset.
  - **Rotate / Flip:** `0°` / `90°` / `180°` / `270°` rotation plus horizontal mirror and vertical flip.
  - **Custom `.cube` LUT:** Supports `2³–128³` 3D LUTs (`DOMAIN_MIN`/`DOMAIN_MAX`, UTF-8, Latin-1) with *LUT Mix*.
  - **Custom `.metal` Shader:** Runs custom `fragmentCustomEffect` shaders in both SDR and HDR modes with *Shader Mix* (with optional `[[buffer(1)]]` HDR metadata).
- **Temporal Effect (`+1 frame`):**
  - **LCD Ghosting:** Classic handheld persistence trails; stacks cleanly with other filters and custom shaders.

---

## Chapter 5: Low-Latency Audio Routing

Audio runs in its own capture session, decoupled from video so USB clock drift never stalls frame pacing.

- **Quick Mute (`⌘⇧M`):** Mutes live monitoring only; recordings and Instant Replays stay unmuted.
- **Input Device:** Click the audio meter pill to pick any input or *None*. Prism auto-pairs the matching USB capture audio interface (including delayed enumeration) while skipping mics and headsets.
- **Output Device:** Route monitoring to System Default, speakers, headphones, Bluetooth, or a USB DAC. Disconnected outputs fall back to System Default and restore automatically when reconnected.
- **Monitoring Gain (`0%–200%`):** Smooth gain control with a soft-knee peak limiter above `-0.7 dBFS` to prevent clipping.
- **Audio Sync Delay (`0–250 ms`):** Delay live monitoring in `1 ms` steps to align with external scalers or displays (saved per preset).
- **Engine:** Wait-free C11 SPSC stereo ring buffer supporting `Float32`, `Int16`, `Int24`, and `Int32` PCM with sample-rate conversion, drift clamping, rewind concealment, and video-clock retiming for recordings.

---

## Chapter 6: Screenshots, Recording & Instant Replay

Encoding runs asynchronously on dedicated queues so live preview stays responsive.

- **Screenshots (`⌘S`) & Copy Frame (`⌘⇧C`):** Save **PNG**, **JPEG**, or **HEIC** stills, or copy the current frame (including frozen frames via `⌘P`). HDR stills keep full range (16-bit BT.2100 PQ PNG, 10-bit HDR HEIC, or Display P3 + ISO HDR Gain Map JPEG on macOS 15+). **Copy Frame** automatically places a tone-mapped 8-bit SDR image on the clipboard so pasted images never look washed out (plus 16-bit HDR PNG data on `com.prism.capture.hdr-png` when capturing HDR). **Apply Filters & Color** (on by default) bakes in effects, LUTs, Rotate/Flip, and crop.
- **Hardware Recording (`⌘⇧R`):**
  - **H.264** (`.mp4`, AAC 320 kbps) — universal compatibility; auto-upgrades to 10-bit HEVC Main10 in HDR.
  - **HEVC** (`.mp4`, AAC 320 kbps) — high efficiency; automatic 10-bit Main10 in HDR.
  - **ProRes 422** (`.mov`, 24-bit LPCM) — edit-ready quality.
  - **Bitrate:** `12`, `20`, `35`, `50 Mbps`, or **Custom** (`1–150 Mbps`) for H.264/HEVC.
  - **Apply Filters & Color:** Independent toggle from screenshots to record processed or raw frames.
  - **Crash Resilience:** Movie fragments flush every 2 seconds so partial files stay playable after a crash or power loss. `Rec Drops` appears in the HUD if the encoder falls behind.
  - **Auto-Split on SDR → HDR:** Off by default. When on, finishes the open SDR clip and starts a new 10-bit HDR clip if HDR activates mid-recording.
- **Instant Replay (`⌘⇧L`):** Enable in the Capture popover (`⌄`), *Capture* menu, or Settings for `15s`, `30s`, or `60s`. Video segments join without re-encoding, paired with a seamless AAC audio track. Uses `6–50 Mbps` bitrate (capped at `50 Mbps`) and automatically records as HEVC when ProRes 422 is selected. Writes continuously while enabled (~9 GB/hr at 20 Mbps), keeping only your replay window plus one 5-second segment on disk.
- **Save Folder & Safety:** Defaults to `~/Movies/Prism Capture`. Monitors free disk space and cleanly stops active recordings below `128 MB`, on capture interruption, or on quit (`⌘Q`). Click **Show** on any save toast to reveal the file in Finder.

---

## Chapter 7: Telemetry HUD, Settings & Shortcuts

- **Telemetry HUD (`⌘I`):** Hover any metric for an explanatory tooltip. Shows FPS vs. target, resolution/FourCC, bandwidth, USB tier, HDR badge, GPU render time, capture delivery latency, **Screen** presentation latency (arrival → display), drops, `Rec Drops`, and status pills (`VSync`, `MetalFX` when upscaling or `MetalFX (1:1)` when idle, `Replay`, `Auto Comp`).
- **Debug Telemetry:** Toggle under *View* or Settings for frame interval deltas, 3-second peaks (including **Screen 3s Peak**), active GPU render path, mailbox skips, VSync trim, `Render Skips`, and `Not Shown` (`presentedTime == 0`).
- **Settings (`⌘,`):** Theme (*Auto / Dark / Light*), **Accent Color**, **Animated Home Backdrop**, **Keep Display Awake** (`⌥⌘K`), Automatic Latency Compensator, HUD/Debug/Float defaults, **Sources** visibility tab, Instant Replay, Screenshot/Recording defaults, and **Advanced** (**VSync DisplayLink Presenter** experimental toggle, **Adaptive Audio Ring Buffer** experimental toggle, **Measure Latency…** loopback test — flashes black/white at 2 Hz for ~10 s; press `Esc` anytime to stop — / slow-mo camera clock, and **Copy Diagnostics…**).

### Keyboard Shortcuts

| Shortcut | Action |
| :--- | :--- |
| `⌘S` | Save Screenshot (PNG / JPEG / HEIC) |
| `⌘⇧C` | Copy Frame to Clipboard |
| `⌘⇧R` | Start / Stop Hardware Recording |
| `⌘⇧L` | Save Instant Replay Clip |
| `⌘P` | Freeze / Resume Frame |
| `⌘⇧M` | Mute / Unmute Live Audio Monitoring |
| `⌘R` | Refresh Connected Capture Devices |
| `⌥⌘E` | Stop Capture & Return to Home Screen |
| `⌘I` | Show / Hide Telemetry HUD |
| `⌘T` | Toggle Float on Top |
| `⌥⌘F` | Cycle Scaling Mode (`Fit` → `Fill` → `Integer`) |
| `⌥⌘K` | Toggle Keep Display Awake |
| `⌃⌘F` / Double-Click | Toggle Full Screen (`Esc` exits Full Screen) |
| `⌘,` / `⌘?` | Open Settings / Open Prism Capture Help |

### Troubleshooting

- **Card not listed:** Check *System Settings → Privacy & Security → Camera*, reconnect USB, and press `⌘R`.
- **Orange `USB 2.0` badge or low FPS:** Plug directly into a USB-C / Thunderbolt port with a 5 Gbps+ data cable.
- **Washed-out grays or crushed blacks:** Switch **Color Range** between *Limited* and *Full* in **Display**.
- **Audio ahead of video:** Increase **Audio Sync Delay** (`0–250 ms`) in **Audio**.
- **No audio:** Check Microphone permission, verify **Input Device** isn't *None*, and unmute (`⌘⇧M`).

# Prism Capture — macOS User Guide

**Version 0.6.1 • Native macOS 14+ Zero-Copy Metal & CoreAudio Capture**

> **Quick Start:** Plug your USB-C / UVC capture card into a USB 3.0+ (5 Gbps or faster) port, pick it under **Sources**, and click **Launch Capture**. Press `⌘I` for live telemetry, `⌘S` for screenshots, `⌘⇧R` to record, or `⌘,` for Settings.

---

## Chapter 1: Getting Started & Hardware Setup

Prism Capture works with standard macOS UVC / UAC USB-C capture cards, Continuity Camera, virtual cameras, and built-in cameras with zero drivers required.

- **USB 3.0+ Link Inspection:** Plug your capture card directly into a USB-C or Thunderbolt port with a 5 Gbps+ data cable. Prism queries macOS IOKit on launch and displays the negotiated hardware link (`USB 3.0 • 5 Gbps`, `USB 3.1 • 10 Gbps`, `USB 3.2 • 20 Gbps`, `USB4 • 40 Gbps`, or `USB 2.0 • 480 Mbps`). If a USB 3.0 card shows an orange `USB 2.0` badge, swap out charging-only USB-C cables or unpowered hubs.
- **Permissions:** macOS classifies UVC video capture cards as cameras and UAC audio interfaces as microphones. Approve **Camera** and **Microphone** access when prompted (or in *System Settings → Privacy & Security*). Video still works normally if Microphone access is declined.
- **Choosing a Source, Live Home Preview & Format:** On the **Sources** Home screen, Prism automatically ranks wired USB capture cards first, followed by built-in cameras, virtual cameras, and Continuity Camera iPhones last (avoiding wireless iPhone wakeups when local hardware is available). Home never turns on any camera or capture card by itself: single-click the preview area on the right to start a muted live preview, click the eye button in the preview corner to stop it, or double-click the preview (or click **Launch Capture**) to enter full capture. Active previews stop when you select another source or launch capture, and pause automatically whenever the window is hidden or covered. Leave **Format** on *Auto* for the lowest-latency 60 fps+ mode within your USB link budget, or filter by capture goal (*All*, *Lowest Latency*, *Best Quality*, *Low Bandwidth*).
- **Live Switching & Gestures:** Use the source and format pills on the left of the floating control bar to switch devices or formats live. If a wired capture card is briefly unplugged, Prism returns to Home with a notice and automatically resumes capture (with your format and audio routing intact) if the same card reconnects within 10 seconds; dismissing the notice, starting a Home preview, or waiting past 10 seconds stays on Home. Drag anywhere to move the window, double-click (or press `⌃⌘F`) for Full Screen, and press `Esc` to exit. Controls, traffic lights, and the cursor fade out automatically when idle.

---

## Chapter 2: Saved Configurations (Presets)

- **Saving a Preset:** While capturing, open **Display** in the floating control bar and click **Save Configuration…**. Name your preset (for example, `Console 1080p60` or `Retro 480i`) and press Return or click **Save**.
- **What Is Saved:** Video device, resolution, frame rate, pixel format, audio input/output routing, mute state, monitoring gain, Audio Sync Delay, aspect ratio, Anamorphic mode, X/Y Overscan Trim, scaling mode, scaling filter, Sharpness, Composite Sharpness, color range, color space/HDR, deinterlacing mode, GPU effects (including custom `.cube` LUT and `.metal` shader references), and VSync state.
- **Managing & Launching Presets:** Switch to **Presets** on the Home screen to search by name, device, format, or effect tags, filter between *All* and *Ready* (connected) presets, launch, rename, or delete.
- **Automatic USB Port Matching:** Moving a capture card to a different USB-C port automatically rematches it by device name, USB vendor/product ID, and nearest USB port branch — even when multiple identical cards are plugged in. Presets are stored atomically in `~/Library/Application Support/Prism Capture/profiles.json`.

---

## Chapter 3: Display, Color & Latency

Open **Display** in the floating control bar:

- **Aspect Ratio:** `Auto` (native), `4:3`, `16:9`, or `16:10`.
- **Anamorphic 4:3 → 16:9 (`0 frames`):** Crops baked-in 4:3-in-16:9 pillarbox bars, auto-scans for black overscan borders, and stretches the active image cleanly to 16:9 across live preview, screenshots, and processed recordings.
- **Overscan Trim X / Y (`0 frames`):** Independent horizontal and vertical edge trim (`0.0%–15.0%`, off by default). Click **Auto** to measure black borders from the live feed, or adjust in `0.1%` steps. Scaling taps stay clamped inside the crop so black bars never bleed into edges.
- **Scaling (`⌥⌘F`):** `Fit` (full image visible), `Fill` (edge-to-edge zoom), or `Integer` (exact `1×`/`2×`/`3×` pixel multiples for crisp retro pixel art).
- **Filter (`0 frames`):** `Bicubic` (4×4 Catmull-Rom luma & chroma upsampling for sharp HD scaling and clean colored text/UI edges), `Smooth` (bilinear), `Pixel` (nearest-neighbor for pixel art), or `MetalFX` (Apple GPU 2× spatial upscaling on supported Macs).
- **Sharpness (`0 frames`):** `Off` or `1%–100%` contrast-adaptive luma sharpening that restores crispness on soft or compressed feeds without edge halos.
- **Composite Sharpness (`0 frames`):** `Off`, `Mild`, or `Strong` clamped luma unsharp mask for soft composite and S-Video feeds without edge ringing.
- **Deinterlacing (`0 frames`):** `Off`, `Blend` (3-tap vertical), or `Bob` (field line-doubling) for `480i` and `1080i` sources.
- **Color Range (`0 frames`):** `Auto`, `Limited (16–235)`, or `Full (0–255)`.
- **Color Space / HDR:** `Auto` (auto-detects Rec. 709, Display P3, and 10-bit HDR10 PQ / HLG using macOS EDR headroom), `Rec. 709`, `Rec. 601`, `Display P3`, `Rec. 2020`, `HDR10 (PQ)`, or `HLG (HDR)`.
- **VSync (Tear-Free, `+1 frame`):** Off by default for minimum latency; enable for tear-free display sync with automatic clock-drift swapchain protection.
- **Automatic Latency Compensator:** Enabled by default (`Auto Comp` in the HUD). Selects the best 60 fps+ format inside your USB link budget on launch and monitors live capture FPS and drop bursts, automatically stepping down bandwidth (e.g. uncompressed YUV → NV12 or MJPEG) if bottlenecks occur. Manual format selections are respected until you switch sources or relaunch from Home.

---

## Chapter 4: Filter Effects & Frame Latency

Open **Effects** in the floating control bar to combine multiple Metal GPU shaders while tracking exact combined latency (`Frame Latency: 0 frames` or `+1 frame`). Frame latency counts extra frames of delay an effect adds: `0 frames` means the effect is processed in the same frame as the live preview, and does not include capture-card, USB, or display latency.

- **No Added Frame Latency (`0 frames`):**
  - **CRT Scanlines & CRT Phosphor:** Linear-light CRT simulation with intensity-bloomed Gaussian electron beams, cyclic RGB aperture grille and staggered slot mask, quarter-resolution optical faceplate halation scatter, P22 phosphor warmth/shadow curve, and live raster beam timing.
  - **LCD Grid:** Subpixel matrix overlay for handheld console feeds.
  - **Monochrome:** Adjustable grayscale to Green (P1) and Amber (P3) phosphor tinting.
  - **Vivid:** Adjustable Saturation and Contrast enhancement.
  - **Picture:** Brightness, Contrast, Gamma (ideal for lifting dark analog-to-HDMI feeds), and Saturation with one-click Reset.
  - **Rotate / Flip:** `0°` / `90°` / `180°` / `270°` rotation for vertical TATE arcade modes plus Horizontal Mirror and Vertical Flip (automatically adapts aspect ratio, screenshots, and processed recordings).
  - **Custom `.cube` LUT:** Standard 3D LUTs (`2³–128³`, supporting `DOMAIN_MIN`/`DOMAIN_MAX`, UTF-8, and Latin-1 files) with adjustable *LUT Mix*.
  - **Custom `.metal` Shader:** Load custom Metal fragment shaders defining `fragment float4 fragmentCustomEffect(...)` in SDR modes with adjustable *Shader Mix*. (Automatically bypassed in HDR10/HLG modes to preserve linear HDR values.)
- **Temporal Effect (`+1 frame`):**
  - **LCD Ghosting:** Ping-pong exponential persistence decay emulating classic handheld LCD trails cleanly alongside all other filters and custom shaders.

---

## Chapter 5: Low-Latency Audio Routing

Prism captures audio in a dedicated session decoupled from video so USB audio crystal drift never stalls video frame pacing.

- **Quick Mute (`⌘⇧M`):** Mutes or unmutes live speaker monitoring without affecting video recordings or Instant Replays.
- **Input & Output Routing:** Click the audio meter pill to pick any **Input Device** (automatically pairs the matching USB capture audio interface while skipping microphones/headsets, including delayed enumeration) and route monitoring to any **Output Device** (Speakers, Headphones, Bluetooth, external USB DAC, or System Default; if your chosen output disconnects, Prism falls back to System Default and automatically restores it when reconnected).
- **Monitoring Gain (`0%–200%`):** Click-free gain de-zipping plus a transparent soft-knee peak limiter above `-0.7 dBFS` to prevent digital clipping.
- **Audio Sync Delay (`0–250 ms`):** Adjust live monitoring delay in `1 ms` steps to compensate for external scalers or display latency (saved per configuration).
- **Real-Time Engine:** Non-blocking stereo ring buffer supporting `Float32`, `Int16`, packed/container `Int24`, and `Int32` PCM, with crossfaded clock-drift clamping, non-finite sample sanitization, sample-rate conversion via CoreAudio, and video-clock retiming for recordings and Instant Replays.

---

## Chapter 6: Screenshots, Recording & Instant Replay

All capture encoding runs asynchronously on dedicated offscreen GPU and media writer queues so live preview latency stays unaffected.

- **Screenshots (`⌘S`) & Copy Frame (`⌘⇧C`):** Save instant **PNG**, **JPEG**, or **HEIC** stills, or copy the current frame straight to the clipboard (including while frozen with `⌘P`). When HDR is active, stills preserve full HDR dynamic range as 16-bit ITU-R BT.2100 PQ PNG, 10-bit HDR HEIC, or Display P3 + ISO HDR Gain Map JPEG (macOS 15+). **Apply Filters & Color** (on by default) bakes active shaders, LUTs, color corrections, Rotate/Flip, and Anamorphic/Overscan crop into stills.
- **Hardware Recording (`⌘⇧R`):**
  - **H.264** (`.mp4`, AAC 320 kbps) — fast universal compatibility (automatically upgrades to 10-bit HEVC Main10 when HDR is active).
  - **HEVC** (`.mp4`, AAC 320 kbps) — high efficiency, automatic 10-bit **Main10** for HDR.
  - **ProRes 422** (`.mov`, 24-bit LPCM) — edit-ready mezzanine quality.
  - **Target Bitrate:** `12`, `20`, `35`, `50 Mbps`, or **Custom** (`1–150 Mbps`) for H.264 and HEVC.
  - **Apply Filters & Color (Recordings):** Independent toggle from screenshots; renders GPU effects/aspect offscreen into recordings (encoding HDR as BT.2020 PQ) or records untouched raw frames. Bounded backlog with `Rec Drops` reported in the HUD, and movie fragments flushed every 2 seconds so partial recordings remain playable even after a sudden power loss or crash.
  - **Auto-Split on SDR → HDR:** Optional toggle (off by default) that finishes the open SDR clip and immediately starts a new 10-bit HDR clip when a console switches from SDR to HDR mid-recording. When off, the open SDR clip continues smoothly with HDR tone-mapped to SDR.
- **Instant Replay (`⌘⇧L`):** Enable **Instant Replay Buffer** in the Capture popover (`⌄`), *Capture* menu, or Settings (`⌘,`) for `15s`, `30s`, or `60s`. Press `⌘⇧L` to save: video segments are joined without re-encoding, alongside one seamless continuous AAC audio track with zero audible join clicks. While Instant Replay is enabled, Prism continuously writes temporary video (~9 GB per hour at the default 20 Mbps, scaling with bitrate), keeping only the chosen replay length plus one 5-second segment on disk at a time.
- **Save Folder & Safety Guards:** Defaults to `~/Movies/Prism Capture`. Prism checks free disk space before recording, monitors free space during recording, and cleanly finalizes active recordings if disk space drops below `128 MB`, capture is interrupted, or you quit (`⌘Q`). Click **Show** on any save toast to reveal the file in Finder.

---

## Chapter 7: Telemetry HUD, Settings & Shortcuts

- **Telemetry HUD (`⌘I`) & Debug Telemetry:** Displays live FPS vs. target FPS, resolution/FourCC, estimated bandwidth, USB link tier, HDR badge, GPU render time, delivery latency, dropped frames, `Rec Drops`, and `VSync` / `MetalFX` / `Replay` / `Auto Comp` pills. Enable **Show Debug Telemetry** (*View* menu or Settings) for frame interval deltas, 3-second peaks, active GPU render path, mailbox skips, VSync trim, and `Render Skips` counts.
- **Settings (`⌘,`):** Theme (*Auto / Dark / Light*), **Accent Color**, **Keep Display Awake** (`⌥⌘K`), Automatic Latency Compensator, HUD/Debug/Float defaults, **Sources** (show/hide individual video sources from Home and the control bar), Instant Replay, and Screenshot/Recording defaults.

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
- **Capture card does not appear:** Check *System Settings → Privacy & Security → Camera*, reconnect USB, and press `⌘R`.
- **Orange `USB 2.0` badge or lower FPS:** Plug directly into a USB-C / Thunderbolt port with a 5 Gbps+ data cable.
- **Washed-out grays or crushed blacks:** Switch **Color Range** between *Limited* and *Full* in **Display**.
- **Audio slightly ahead of video:** Increase **Audio Sync Delay** (`0–250 ms`) in **Audio**.
- **No audio:** Check Microphone permission, verify **Input Device** is not *None*, and confirm monitoring is unmuted (`⌘⇧M`).
- **Custom `.metal` shader not visible in HDR:** Custom `.metal` shaders are bypassed automatically in HDR10/HLG modes; switch Color Space to an SDR mode (e.g. *Rec. 709* or *Display P3*) to use them.

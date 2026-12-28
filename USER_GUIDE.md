# Prism Capture — macOS User Guide

**Version 0.6.4 • Native macOS 14+ Zero-Copy Metal & CoreAudio Capture**

> **Quick Start:** Plug a USB-C / UVC capture card into a USB 3.0+ (5 Gbps+) port, select it under **Sources**, and click **Launch Capture**. Press `⌘I` for telemetry, `⌘S` for screenshots, `⌘⇧R` to record, or `⌘,` for Settings.

---

## Chapter 1: Getting Started & Hardware Setup

Prism Capture works driver-free with standard macOS UVC/UAC capture cards, Continuity Camera, virtual cameras, and built-in cameras.

- **USB 3.0+ Link Check:** Plug directly into a USB-C or Thunderbolt port with a 5 Gbps+ data cable. Prism displays the negotiated link speed (`USB 3.0 • 5 Gbps` through `USB4 • 40 Gbps`, or `USB 2.0 • 480 Mbps`). If a USB 3.0 card is listed as `USB 2.0 • 480 Mbps • Slow`, replace charging-only cables or unpowered hubs.
- **Permissions:** Approve **Camera** and **Microphone** access when prompted (or in *System Settings → Privacy & Security*). Video still works without Microphone access.
- **Source Ranking:** The **Sources** tab ranks wired capture cards first, built-in cameras next, virtual cameras third, and Continuity Camera iPhones last.
- **Home Live Preview:** Home never activates a camera automatically. Single-click the preview area to start a muted preview, click the stop button to end it, or double-click (or click **Launch Capture**) to start capturing. Active previews stop on source change or launch, and pause when the window is hidden.
- **Format Selection:** Leave **Format** on *Auto* for the lowest-latency 60 fps+ mode within your USB budget, or filter by goal (*All*, *Lowest Latency*, *Best Quality*, *Low Bandwidth*).
- **Live Switching & Reconnect:** Switch devices or formats from the left pills on the floating control bar. If a wired card briefly unplugs, Prism returns to Home and resumes automatically if it reconnects within 10 seconds (unless you dismiss the notice or start a Home preview).
- **Window Gestures:** Drag anywhere to move, double-click (or press `⌃⌘F`) for Full Screen, and press `Esc` to exit. Turn on **Settings → General → Start Captures in Full Screen** to open every capture that way. Controls, traffic lights, and the cursor fade when idle.

---

## Chapter 2: Saved Configurations (Presets)

- **Save a Preset:** During capture, open **Display** → **Save Preset…**, enter a name (e.g. `Console 1080p60`), and click **Save**. It appears under **Presets** on Home.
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
- **VSync (`+1 frame`):** Prevents image tearing by showing each frame in step with your display, with automatic clock-drift protection. Adds about one frame of delay, so it is off by default.
- **Automatic Latency Compensator:** On by default. Picks the best 60 fps+ format for your USB link and steps down bandwidth if the frame rate stays low or frames keep dropping, and tells you when it does. A single hiccup is ignored. Manual format choices stay locked until you switch sources or relaunch.

---

## Chapter 4: Filter Effects & Frame Latency

Open **Effects** to see the effects in use. Click **Add Effect** to choose from pictures, drag a slider or click its number to type a value, and click **−** to remove an effect (its settings and file are kept). Choose **View → Remove All Effects** to turn them all off at once. Drag the handle at the top to resize the panel. The bottom line shows the added delay (`No frames added` = same-frame processing, excluding capture-card, USB, and display latency).

**Show Original** (`⌥⌘O`) shows the picture without effects: click to switch, or hold and let go. Rotate & Flip stays on, and recordings and Instant Replay keep the effects.

- **No Added Frame Latency (`0 frames`):**
  - **CRT Scanlines & CRT Phosphor:** Linear-light CRT simulation with aperture grille/slot mask, halation glow, and phosphor warmth.
  - **LCD Grid:** Subpixel grid overlay for handheld console feeds.
  - **Monochrome:** Adjustable grayscale, Green (P1), or Amber (P3) tint.
  - **Vivid:** Saturation and Contrast boost.
  - **Picture:** Brightness, Contrast, Gamma, and Saturation with one-click **Reset Picture**.
  - **Rotate & Flip:** `0°` / `90°` / `180°` / `270°` rotation plus horizontal mirror and vertical flip.
  - **Color LUT (`.cube`):** Supports `2³–128³` 3D LUTs (`DOMAIN_MIN`/`DOMAIN_MAX`, UTF-8, Latin-1) with *Amount*.
  - **Custom Shader (`.metal`):** Runs custom `fragmentCustomEffect` shaders in both SDR and HDR modes with *Amount* (with optional `[[buffer(1)]]` HDR metadata).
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
- **Engine:** Low-latency lock-free stereo audio buffer supporting `Float32`, `Int16`, `Int24`, and `Int32` PCM with sample-rate conversion, drift protection, smooth glitch concealment, and video-clock alignment for recordings. Uses small sound buffers for low delay.
- **Lowest Delay:** Turn on **Settings → Advanced → Low-Latency Audio Buffer (Experimental)** (off by default — keeps only about 11 ms of sound in reserve when the card delivers steadily, and returns to 32 ms for 5 minutes if the sound breaks up) and use speakers or wired headphones; Bluetooth adds its own delay (often 150 ms or more).

---

## Chapter 6: Screenshots, Recording & Instant Replay

Encoding runs asynchronously on dedicated queues so live preview stays responsive.

- **Screenshots (`⌘S`) & Copy Frame (`⌘⇧C`):** Save **PNG**, **JPEG**, **HEIC**, or **AVIF** stills, or copy the current frame (including frozen frames via `⌘P`). HDR stills keep full range (16-bit BT.2100 PQ PNG, 10-bit HDR HEIC or AVIF, or Display P3 + ISO HDR Gain Map JPEG on macOS 15+). **Copy Frame** automatically places a tone-mapped 8-bit SDR image on the clipboard so pasted images never look washed out (plus full 16-bit HDR PNG data for apps that support it when capturing HDR). **Apply Filters & Color** (on by default) bakes in effects, LUTs, Rotate/Flip, and crop.
- **Hardware Recording (`⌘⇧R`):**
  - **H.264** (`.mp4`, AAC 320 kbps) — universal compatibility; auto-upgrades to 10-bit HEVC Main10 in HDR.
  - **HEVC** (`.mp4`, AAC 320 kbps) — high efficiency; automatic 10-bit Main10 in HDR.
  - **ProRes 422** (`.mov`, 24-bit LPCM) — edit-ready quality.
  - **Bitrate:** `12`, `20`, `35`, `50 Mbps`, or **Custom** (`1–150 Mbps`) for H.264/HEVC.
  - **Apply Filters & Color:** Independent toggle from screenshots to record processed or raw frames.
  - **Crash Resilience:** Movie fragments flush every 2 seconds so partial files stay playable after a crash or power loss. The HUD counts frames left out of the recording under **Dropped**.
  - **Auto-Split on SDR → HDR:** Off by default. When on, finishes the open SDR clip and starts a new 10-bit HDR clip if HDR activates mid-recording.
- **Instant Replay (`⌘⇧L`):** Enable in the Capture popover (`⌄`), *Capture* menu, or Settings for `15s`, `30s`, or `60s`. Video segments join without re-encoding, paired with a seamless AAC audio track. Uses `6–50 Mbps` bitrate (capped at `50 Mbps`) and automatically records as HEVC when ProRes 422 is selected. Writes continuously while enabled (~9 GB/hr at 20 Mbps), keeping only your replay window plus one 5-second segment on disk.
- **Save Folder & Safety:** Defaults to `~/Movies/Prism Capture`. Monitors free disk space and cleanly stops active recordings below `128 MB`, on capture interruption, or on quit (`⌘Q`). Click **Show** on any save toast to reveal the file in Finder.

---

## Chapter 7: Telemetry HUD, Settings & Shortcuts

- **Telemetry HUD (`⌘I`):** Four numbers at a glance, updated once a second; hover any of them for an explanation.
  - **Frame Rate:** frames per second, and the rate the format promises.
  - **Picture Delay:** **Card** (until the frame reaches Prism) plus **Screen** (until it is on the display).
  - **Sound Delay:** **Prism** (card to sound output) plus **Output** (what macOS reports your speakers or headphones add; highest for Bluetooth).
  - **Dropped:** frames lost before reaching Prism, plus frames left out of the recording while one is running.
  - The line below shows the resolution and active modes: HDR, `MetalFX` (or `MetalFX (1:1)` when idle), VSync, Auto Comp, and Replay. Auto Comp is `paused` while you use a format you picked yourself, and orange after it switched to a lighter one. A USB connection too slow for uncompressed 1080p60 appears in red.
  - A number turns red only when it stays really bad for 5 seconds, and goes back to normal once it recovers.
- **Notifications:** Warnings, errors, saved files, and copied frames appear in the top-right corner and leave after 8.5 seconds. Point at one to keep it, or close it with **×**. If capture failed, the reason stays in place of the picture.
- **Status Badge:** While the controls are hidden, the top-right corner shows how many minutes have been recorded (move the pointer for the exact time), **Original** (while the picture is shown without effects), and **Muted** (for a moment after muting, or as long as a recording runs).
- **Debug Telemetry:** Toggle under *View* or Settings for 3-second peaks, skipped frames, the sound buffer and sample rate, and signal details. Counters appear only once they are above zero: `Mailbox Skips`, `VSync Trim`, `Render Skips`, `Not Shown` (frames macOS never displayed; counts up normally while the preview is covered), `Underruns`, `Overflows`, `Drift Trims`, and `Rewinds`.
- **Settings (`⌘,`):** Theme (*Auto / Dark / Light*), **Accent Color**, **Animated Home Backdrop**, **Keep Display Awake** (`⌥⌘K`), Automatic Latency Compensator, HUD/Debug/Float defaults, **Start Captures in Full Screen**, **Sources** visibility tab, Instant Replay, Screenshot/Recording defaults, and **Advanced** (**Low-Latency Audio Buffer (Experimental)** — off by default, keeps ~11 ms in reserve and falls back to 32 ms for 5 min on breakup; **Measure Latency…** — see below; and **Copy Diagnostics…**, which also lists when the VSync delay went up by about a refresh and what happened just before).
- **Measure Latency… (Settings → Advanced):**
  - **Prism's own delay:** shown live, no setup needed.
  - **Total delay with a cable:** connect your Mac's video output (usually through a USB-C to HDMI adapter) to the capture card's HDMI input, set that display to extend, and start the test. A gray square flashes twice a second for about 10 seconds; press `Esc` anytime to stop. The test stops early if the card doesn't see the display.
  - **Total delay with a console:** connect the card's HDMI passthrough to a TV, film the TV and Prism together at 240 fps with a phone, and count the frames between the same action on each (about 4.2 ms per frame).

### Keyboard Shortcuts

| Shortcut | Action |
| :--- | :--- |
| `⌘S` | Save Screenshot (PNG / JPEG / HEIC / AVIF) |
| `⌘⇧C` | Copy Frame to Clipboard |
| `⌘⇧R` | Start / Stop Hardware Recording |
| `⌘⇧L` | Save Instant Replay Clip |
| `⌘P` | Freeze / Resume Frame |
| `⌘⇧M` | Mute / Unmute Live Audio Monitoring |
| `⌘R` | Refresh Connected Capture Devices |
| `⌥⌘E` | Stop Capture & Return to Home Screen |
| `⌘I` | Show / Hide Telemetry HUD |
| `⌘T` | Toggle Float on Top |
| `⌥⌘O` | Show Original Picture (Without Effects) |
| `⌥⌘F` | Cycle Scaling Mode (`Fit` → `Fill` → `Integer`) |
| `⌥⌘K` | Toggle Keep Display Awake |
| `⌃⌘F` / Double-Click | Toggle Full Screen (`Esc` exits Full Screen) |
| `⌘,` / `⌘?` | Open Settings / Open Prism Capture Help |

### Troubleshooting

- **Card not listed:** Check *System Settings → Privacy & Security → Camera*, reconnect USB, and press `⌘R`.
- **Slow USB 2.0 connection or low FPS:** If Home shows `USB 2.0 • 480 Mbps • Slow` (or the HUD shows `USB 2.0` in red), plug directly into a USB-C / Thunderbolt port with a 5 Gbps+ data cable.
- **Washed-out grays or crushed blacks:** Switch **Color Range** between *Limited* and *Full* in **Display**.
- **Higher Screen delay in a window:** With VSync on, macOS sometimes shows every frame one refresh later (about 16 ms). Prism tries to end this by leaving out a single frame, which only works while nothing else on the screen is moving. If it lasts, pause other animations or videos, or go to full screen and back.
- **Audio ahead of video:** Increase **Audio Sync Delay** (`0–250 ms`) in **Audio**.
- **No audio:** Check Microphone permission, verify **Input Device** isn't *None*, and unmute (`⌘⇧M`).

# Changelog

All notable changes to **Prism Capture** are documented here.

## Versioning Note (`v0.5.11` Removed)

`v0.5.11` (`build 11`) was briefly released as a hotfix after `v0.5.1` (`build 10`), then removed—along with its git tag on `origin`—because the numbering convention became confusing once it was superseded by `v0.5.2` (`build 2`). Commit `f6a9819` remains in `main` history due to branch protection disallowing force-pushes.

---

## v0.6.1 (Build 17) — 2026-12-19 (QoL Hotfix)

- Balanced the Home screen layout by top-aligning the Sources and Presets lists, centering header controls, and refining the Home title and top spacing.
- Added an **Animated Home Backdrop** toggle in Settings → General → Appearance (turn off for a static gradient).
- Moved video source visibility into its own scrollable **Sources** tab in Settings with search, Refresh, and **Show All**.
- Fixed a rendering hiccup when switching between System and app accent colors.
- Made macOS menu pruning locale-safe, released capture-pool buffers if a freeze-frame copy fails, deduplicated concurrent Metal pipeline compiles, and improved notarization error logging in `build_app.sh`.

## v0.6.0 (Build 16) — 2026-12-19 (HDR Pipeline, Click-to-Preview Home, Hidden Sources & Audit Hardening)

- **Smooth HDR Tone-Map Shoulder:** Replaced the discontinuous tone-map knee at `peak == headroom` in `Shaders.metal` with a C1-continuous Reinhard shoulder for SDR/EDR display output, while keeping HDR10 PQ recordings (`outputMode = 3`) unclipped up to 10,000 nits.
- **Spec-Accurate HLG Luminance Scaling:** Normalized `hlgToLinearEDR` to ITU-R BT.2100 1000-nit reference HLG (`1000.0 / 203.0`), aligning HLG nominal white (`0.75`) to 203-nit EDR white (`1.0`, matching PQ) so HLG no longer renders ~4–5× too dim on SDR displays or HDR10 recordings.
- **Exact 10-Bit Video/Full-Range YCbCr Decoding:** Added dedicated 10-bit MSB-aligned range modes (`x420`/`x422` video `64..940 << 6` and `xf20`/`xf22` full `0..1023 << 6`) computed in `float` precision in `ycbcrToRGBHalf`.
- **H.264 HDR Guard & Mid-Session Transitions:** Automatically upgrades recordings and Instant Replay segments from 8-bit H.264 to 10-bit HEVC Main10 (`.mp4`) when HDR is active, auto-restarts Instant Replay when `Auto` mode detects an HDR signal change, clamps SDR recording/snapshot tone-mapping to `1.0` headroom on XDR displays (preventing hard highlight clipping if HDR starts mid-SDR-recording), shows an informational notice when HDR activates during an already-open SDR recording, and adds an opt-in **Auto-Split on SDR → HDR** setting (with clean cancellation on source/format changes and an active Record button during splits).
- **True HDR Screenshots (PNG, HEIC, JPEG):** Switched HDR snapshot rendering from 8-bit SDR-clamped CoreImage output to full-range 16-bit ITU-R BT.2100 PQ (`outputMode = 3` in processed mode, and 16-bit PQ/HLG in raw mode), preserving unclipped HDR highlights up to 10,000 nits across 16-bit HDR PNG, 10-bit HDR HEIC (`heif10`), and Display P3 + ISO 21496-1 HDR Gain Map JPEG (macOS 15+). Verified GPU command-buffer completion before saving snapshots, awaited in-flight screenshot writes on quit, and fixed frozen-frame screenshots to capture the exact frame on screen without pinning capture-pool buffers.
- **Click-to-Preview Home, Hidden Sources & Backdrop:** Expanded the Home launcher into an aligned two-column studio layout with an explicit click-to-preview muted `AVCaptureVideoPreviewLayer` stage (Home never activates cameras or capture cards on its own; single-click starts preview, the eye button stops it, double-click launches immediately, and window occlusion pauses/resumes only user-started previews). Added a **Sources** section in Settings → General to hide/show video sources from Home and the control bar (preserving unplugged hidden devices and active sessions/presets), added a subtle animated Home backdrop with a static gradient fallback, ranked wired capture cards ahead of Continuity Camera iPhones, added Accent Color overrides in Settings, and made the Settings window vertically resizable.
- **Condensed Popovers & Native Floating Menus:** Upgraded `RecessedDropdownMenu` to open macOS's native floating `NSMenu`, condensed multi-row controls into single-row dropdowns across Capture, Display, and Effects popovers, and committed Custom Bitrate slider drags on release (with debounced Replay restarts) so dragging the slider no longer wipes Instant Replay.
- **Shortcuts, Audio & Disconnect Handling:** Restored `⌘M` to standard macOS Window Minimize and moved Mute Audio to `⌘⇧M`. Gated `AudioEngine` input acceptance so late buffers after Stop/Home cannot restart audio, preserved unplugged preferred audio output devices and auto-restored them on reconnect, fell back to the card's matched audio input when a saved preset launches after the capture card moves to another USB port (while keeping explicit **None** silent), scaled ring-buffer limits automatically for >1920-frame high-sample-rate (192 kHz) output buffers, tightened USB audio auto-matching to avoid unrelated USB microphones, and added a 10-second awake-time (`SuspendingClock`) auto-reconnect window for brief wired disconnects (preserving auto-format and None-audio choices, surviving app activation / Settings permission checks when already authorized, cancelled on notice dismissal or Home preview, and never applied to Continuity Camera).
- **Recording, Replay & Shader Accuracy:** Fixed `RecordingManager.stopRecording` so stopping after an asynchronous writer failure preserves playable 2-second fragmented `.mp4` files and surfaces an error notice with a **Show** button; replaced `AVAssetExportSession` passthrough in Instant Replay export with `AVAssetWriter` (video passthrough + single AAC encode from a lossless LPCM intermediate) so saved replays preserve standard AAC priming (`elst` 2112 + `sgpd` roll) across Apple and non-Apple players and sample-accurately trim leading audio (`Y1`); padded late-start, mid-clip dropout, and skipped-format audio gaps (> 5 ms, avoiding audible ticks from small device-clock timestamp wobble) with bounded silence so later replay audio stays locked to capture time (`Y2`, `Z1`); deferred Instant Replay teardown across device/format/Home/sleep/memory-pressure transitions while a save is in flight; checked disk space on the active recording's volume; sent full 16-byte `CustomEffectUniforms` (`intensity`, `time`, `resolution`) to custom `.metal` shaders; fixed CRT dark-level monotonicity across the sRGB threshold; aligned packed and planar YUV chroma siting via `kCVImageBufferChromaLocationTopFieldKey`; computed CRT scanlines and LCD Grid in source coordinates so 90°/270° rotation and cropping stay aligned; and required bottleneck evidence before Latency Compensator low-FPS downgrades.
- **Privacy, Build & Tests:** Stripped debug map strings (`xcrun strip -S`) and remapped compile-time source paths (`-file-prefix-map`) in release builds so zero local home-folder paths ship in `Prism Capture.app`, added `check_hygiene.py` (with staged index inspection, asset EXIF/XMP/xattr scrubbing, and opt-in `.githooks/pre-commit`) plus stale-bundle warnings in `verify_build.sh`, added read-only protection for newer preset `schemaVersion` files, computed unbiased interval-based FPS with stale-frame zeroing, and expanded the Swift Testing suite to 112 tests.

## v0.5.3 (Build 3) — 2026-12-18

- **Instant Replay Reliability:** Drained in-flight GPU frames per segment before finalizing, added a finishing-segment barrier (1 s timeout) in `saveReplay`, and added per-reason `DropCounts` telemetry.
- **Fragmented Recording & Failure Recovery:** Enabled 2-second fragmented movie flushing (`movieFragmentInterval`) and preserved playable partial files on disk if a writer fails mid-recording.
- **App Naming & HUD:** Renamed the macOS app bundle to `Prism Capture.app`, added `Render Skips` to the Telemetry HUD, and clarified the `VSync Trim` tooltip.
- **Swift 6 Maintainability:** Migrated core capture, audio, recording, replay, and Metal rendering types to compiler-checked `Sendable` via `ConcurrencyPrimitives`, split oversized source files into focused modules, and updated architecture docs.

## v0.5.2 (Build 2) — 2026-12-14

- **GPU-Processed Instant Replay:** Added support for baking active filters, LUTs, rotation, and HDR tags into Instant Replay clips.
- **macOS 15–27 API Modernization:** Updated `AVAssetWriter` (via `AssetWriterBridge`), `AVAssetExportSession`, and `AVAudioEngine` while preserving macOS 14+ compatibility.
- **Audio & UI Polish:** Filtered stray startup PCM format mismatches (`-12737`), refined Liquid Glass popovers and notice banners, and modularized core renderer/engine files.

## v0.5.1 (Build 10) — 2026-12-03

- Added Liquid Glass icon, Apple Help Book, Audio Sync Delay, custom `.metal` shaders, and Instant Replay audio continuity improvements.

## v0.5 — 2026-11-27

- Initial public macOS release with zero-copy Metal rendering, SDR/P3/HDR (EDR) support, CRT/LCD shaders, low-latency CoreAudio routing, hardware recording, and Instant Replay.

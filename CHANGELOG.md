# Changelog

All notable changes to **Prism Capture** are documented here.

## Versioning Note (`v0.5.11` Removed)

`v0.5.11` (`build 11`) was briefly released as a hotfix after `v0.5.1` (`build 10`), then removed with its git tag on `origin` after being superseded by `v0.5.2` (`build 2`). Commit `f6a9819` remains in `main` history due to branch protection.

---

## v0.6.4 (Build 20) — Unreleased

- **Recordings Without Gaps:** Turning on an effect for the first time no longer costs frames in recordings and Instant Replay (before: 1 to 9 frames), and the preview pauses for less time (longest gap in tests 24 to 28 ms instead of 56 to 189 ms). The GPU pipelines for new settings are now built in the background, and each output keeps its previous look for the few frames until they are ready. A recording that starts with effects that were never used before begins a few frames later instead of having a gap.
- **New Home:** Sources or presets on the left and the preview on the right at every window size, with **Refresh**, **Format**, and **Launch Capture** always in view. A slow USB connection is named in the list, the arrow keys move through the sources, and the shown format sits next to Launch. Presets work as before. Cards use a standard material, and Liquid Glass is kept for the controls, as Apple recommends.
- **New Effects Panel:** Shows only the effects in use, each with a small picture of the game and its sliders. **Add Effect** shows all effects as pictures. Every value can be typed, and the panel can be resized. Removing an effect keeps its settings and its file; **Clear** used to unload the color LUT and shader while still showing their names.
- **Show Original:** Click or hold the button in the Effects panel, or press `⌥⌘O`, to compare with the picture without effects. Rotate & Flip stays on, and recordings and Instant Replay keep the effects.
- **Recording Badge:** While the controls are hidden, one badge in the look of the Telemetry HUD shows how many minutes have been recorded (the control bar has the exact time), **Original**, and for a moment after muting, **Muted**. Notifications go below it.
- **Fewer Late Frames With the HUD:** The Telemetry HUD's numbers now change together once a second instead of up to 10 times. Every change on the screen can hold back a game frame: with VSync off, 12 % of the frames came up to 10 ms late while the HUD was on.
- **AVIF Stills:** Added **AVIF** (`.avif`) as a native macOS screenshot format with zero external dependencies, saving compact 8-bit SDR and 10-bit HDR (BT.2100 PQ/HLG) stills at visually lossless quality `0.92`.

---

## v0.6.3 (Build 19) — 2026-12-22 (Soak/TSan CI, Per-Key Shaders, 16-Bit LUTs & Color Precision)

**User-Facing Changes**

- **Steadier VSync Delay:** Frames no longer pile up behind the display refresh (`VSyncQueueGuard`), cutting typical VSync delay by about 10 ms (full screen 41 → 31 ms, window 41 → 29 ms with a simulated 60.3 fps source) and clearing backlogs right away. A tiny transparent probe (`PresentProbe`) detects when macOS holds frames an extra refresh and trims a single frame only when that can empty the queue, recovering within ~20 seconds while backing off when other on-screen animations prevent it. Frames arriving too late to help are skipped immediately, and switching between SDR and HDR no longer leaves delay elevated.
- **Latency Measurement & Screen Delay Log:** Added always-on **Screen** presentation latency (arrival → `presentedTime`), 3-second peaks, and `Not Shown` (`presentedTime == 0`) counters in the Telemetry HUD and diagnostics report. Added **Settings → Advanced → Measure Latency…** with live internal delay plus an automatic 20-flash cable loopback test (offered when a second display is connected, stopping early after three missed flashes) and 240 fps TV-passthrough instructions. **Copy Diagnostics…** now records when VSync delay climbed by about a refresh and what happened just before.
- **Simpler Telemetry HUD:** Leads with four key numbers — Frame Rate, Picture Delay (Card + Screen), Sound Delay (Prism + Output), and Dropped — with a quiet mode line below. Metrics turn red only after staying severe for 5 seconds, and debug counters appear only once above zero.
- **Lower Sound Latency & High Sample Rates:** Requests smaller capture (256-frame) and output (128-frame) buffers, cutting ShadowCast 2 end-to-end audio delay from 55 → 22 ms (51 → 19 ms on built-in speakers) with the optional off-by-default **Adaptive Audio Ring Buffer** in **Settings → Advanced** (also adds a HUD `Audio XX.X ms` readout and `Audio Buf` debug counter; a `CAMetalDisplayLink` presenter was evaluated and rejected after measuring ~21 ms higher delay on a 60 Hz iMac). Sample rates of 88.2–384 kHz preserve equivalent buffer durations and full 250 ms **Audio Sync Delay** up to 192 kHz, and long sessions no longer shrink sync delay under clock drift.
- **HDR Effects, Custom Shaders & Color Precision:** Built-in Picture, Vivid, Monochrome, LCD Grid, and `.cube` LUT effects now run SDR-referred in HDR10/HLG with unclipped highlights above 203 nits while staying bit-exact in SDR. Custom `.metal` shaders now work in HDR via a 3rd `.rgba16Float` pipeline and optional 16-byte `CustomEffectHDRExtension` at `[[buffer(1)]]`, receiving extended-linear Display P3 in both preview and HDR10 recordings (converted to BT.2020 PQ afterwards). Upgraded `.cube` 3D LUT storage from `rgba8Unorm` to `rgba16Float`, fixed 8-bit full-range (`420f`) neutral chroma zero (`128.0 / 255.0`), and reduced 4K CRT GPU time by ~0.25 ms.
- **Clipboard HDR, Notifications & Startup Options:** **Copy Frame** (`⌘⇧C`) now always places a tone-mapped 8-bit SDR image on the clipboard alongside 16-bit HDR PNG data when capturing HDR. Notifications share a unified top-right style (auto-dismissing after 8.5 seconds; fatal capture errors persist over the canvas). Added an off-by-default **Start Captures in Full Screen** toggle (**Settings → General**) and a new prism-glass animated Home backdrop (with light mode support).
- **Source Switching, USB IDs & Automatic Latency Compensator:** Fixed late frames from a previous source leaking dimensions, blank-frame filtering, or colors into a new source or Instant Replay; Display P3 replays now switch automatically under **Auto**; re-selecting the active format no longer restarts capture. Capture cards with leading-zero USB location IDs are now recognized reliably, and USB fallback matching prefers VID/PID and exact names. Single macOS hiccups or healthy 60 fps feeds in 120 fps modes no longer trigger permanent downgrades, Auto Comp won't interrupt an HDR split save, prefers compressed 1080p60 over raw 480p on USB 2.0, preserves state across brief unplugs, and notifies on switches.

**Internal, Reliability & CI**

- **Pipeline Architecture & Safety:** Extracted single-source shader uniform structs and `PRISM_FC_*` constants into `Sources/PrismShaderTypes/include/PrismShaderTypes.h`, added persistent `MTLBinaryArchive` caching (`PipelineArchiveStore`, 64 MB cap, debounced atomic saves, pre-warming), replaced the global `pipelineCompileLock` with per-key `KeyedSingleFlight` deduplication, and kept frame texture caches and PQ encode pipelines alive until GPU completion. Moved custom `.cube`/`.metal` loading off the main thread with path/bookmark verification, added atomic `AudioRingBuffer` `overflows` tracking, reused `ReplayBufferManager.supportedDurations`, fixed `replayBufferSeconds` clamp-and-restart semantics, and added a privacy-scrubbed **Copy Diagnostics…** sheet (`DiagnosticsReport` / `DiagnosticsSheetView`).
- **CI, Soak & Tests:** Right-sized `.github/workflows/soak.yml` (`runs: 6`, `timeout-minutes: 60`, 900 s per-run timeout) with `$GITHUB_STEP_SUMMARY` tables, always-uploaded logs, and a cached weekly Thread Sanitizer sweep (`--sanitize=thread --scratch-path .build-tsan`, `TSAN_OPTIONS=halt_on_error=1`); ignored `.build-tsan/`; cached `.build-demo` in `ci.yml`. Expanded coverage with an independent `Double` color-pipeline reference (`ColorPipelineReferenceTests`) plus regressions across pipeline deduplication, `420f` chroma, 16-bit LUTs, ring-buffer overflows, uniform sizes, HDR clipboard tone-mapping, archive recovery, diagnostics scrubbing, source switching, latency measurement, mailbox behavior, adaptive audio simulation, and HDR shaders.

## v0.6.2 (Build 18) — 2026-12-20 (Wait-Free Audio, Replay Isolation, Hardening, CI & Visual Docs)

- **Audio & Concurrency:** Replaced lock-based ring-buffer synchronization with a wait-free C11 SPSC `AudioRingBuffer` backed by the new `Sources/PrismAtomics/` target (zero locks, zero spinning, zero allocations on CoreAudio's RT render thread, plus a wait-free Dekker guard against wrap-around races). Added contiguous-run fast-path reads, off-`@MainActor` `AudioEngine.stopAsync()`, and CoreAudio device-enumeration short-buffer guards.
- **Rendering & HDR:** Added an isolated 4th GPU `RenderPath` (`replayPath`) so Instant Replay never shares intermediate textures or temporal state with preview or recording. Added direct linear BT.2020 HDR10 PQ gamut conversion (removing a P3 round-trip) and extended-range bicubic sampling (`max(..., 0.0)`). Tracked live post-encoding `metalFXActive` status across the UI and HUD (`MetalFX` vs. `MetalFX (1:1)`), and released pinned capture-pool buffers when freezing frames.
- **Recording, Replay & Hardening:** Deferred `AVAssetWriter` session start until encoder readiness and GPU submission succeed, validated `isFileURL` on `RecordingConfig.customDirectory`, added cancellation and generation guards to async custom `.cube` LUT / `.metal` shader loading, and extended `check_hygiene.py` to detect and scrub JXL ISOBMFF `Exif`/`xml `/`jumb`/`brob` metadata boxes.
- **UI, Documentation & Demo Mode:** Made Telemetry HUD metrics interactive with hover tooltips, decomposed `HomeLauncherView` and `PrismSettingsView` into focused files, added `Resources/prismcapture-giticon.png` as the `README.md` hero icon, streamlined all docs and Apple Help Book pages with 8 scrubbed JXL screenshots and 8 revised SVG diagrams, updated `docs/architecture-map.svg`, and added compile-time gated Demo Mode (`#if PRISM_DEMO` via `./build_app.sh --demo`) with looping video playback and 0.2 s fade-in/out.
- **CI & Testing:** Sped up `swift test` by 44% (28.9 s → 16.2 s), upgraded `.github/workflows/ci.yml` to a cached 3-job parallel pipeline (`guardrails` → `test` + `build-bundle`), hardened weekly `PRISM_SOAK=1` runs, added `verify_build.sh` `--guardrails-only` / `--bundle-only` modes with `vtool` `minos 14.0` and zero-demo checks, and expanded coverage with `LegacyFallbackTests`, `SecurityHardeningTests`, and `DemoModeTests` (verified locally under Thread Sanitizer).

## v0.6.1 (Build 17) — 2026-12-19 (QoL Hotfix)

- Balanced the Home layout by top-aligning Sources and Presets, centering header controls, and refining title spacing.
- Added an **Animated Home Backdrop** toggle in Settings → General → Appearance.
- Moved video source visibility into a scrollable **Sources** tab in Settings with search, Refresh, and **Show All**.
- Fixed a rendering hiccup when toggling between System and app accent colors.
- Made menu pruning locale-safe, released capture-pool buffers on failed freeze-frame copies, deduplicated concurrent Metal pipeline compiles, and improved notarization error logging in `build_app.sh`.

## v0.6.0 (Build 16) — 2026-12-19 (HDR Pipeline, Click-to-Preview Home, Hidden Sources & Audit Hardening)

- **HDR Tone Mapping & HLG:** Switched SDR/EDR output to a smooth C1-continuous Reinhard shoulder while keeping HDR10 PQ recordings unclipped up to 10,000 nits. Normalized `hlgToLinearEDR` to BT.2100 1000-nit reference HLG so nominal white matches PQ (203 nits).
- **10-Bit YCbCr Precision:** Added float-precision MSB-aligned decoding for 10-bit video (`x420`/`x422`) and full-range (`xf20`/`xf22`) formats.
- **H.264 HDR Guard & Auto-Split:** Auto-upgrades HDR recordings and Instant Replays from H.264 to 10-bit HEVC Main10, restarts Replay on Auto HDR transitions, clamps SDR recording/snapshot tone-mapping to `1.0` headroom, notifies on mid-recording HDR switches, and adds opt-in **Auto-Split on SDR → HDR**.
- **True HDR Screenshots:** Switched HDR stills to full-range 16-bit BT.2100 PQ across 16-bit PNG, 10-bit HEIC (`heif10`), and Display P3 + ISO HDR Gain Map JPEG (macOS 15+). Verified GPU completion before saving, awaited in-flight writes on quit, and fixed frozen-frame captures.
- **Click-to-Preview Home & UI:** Redesigned Home into a two-column layout with explicit click-to-preview (never auto-activates cameras; pauses on occlusion). Added hidden **Sources**, animated Home backdrop, Accent Color overrides, wired-first source ranking, resizable Settings, native `NSMenu` popovers, and debounced Custom Bitrate slider commits.
- **Shortcuts, Audio & Disconnects:** Moved Mute Audio to `⌘⇧M` (restored `⌘M` to Minimize). Gated late audio buffers after Stop/Home, auto-restored unplugged output devices, improved USB audio auto-matching and preset fallback, scaled ring-buffer limits for 192 kHz buffers, and added a 10-second auto-reconnect window for brief wired disconnects.
- **Recording, Replay & Shaders:** Preserved playable 2 s fragmented `.mp4` files after async writer failures. Switched Instant Replay export to `AVAssetWriter` (video passthrough + single AAC encode) for proper priming and gap padding (> 5 ms), deferred Replay teardown during active saves, checked free space on the recording volume, sent full `CustomEffectUniforms` to `.metal` shaders, fixed CRT dark-level monotonicity and YUV chroma siting, aligned CRT/LCD grids under rotation/crop, and tightened Latency Compensator downgrade checks.
- **Privacy, Build & Tests:** Stripped debug symbols and remapped source paths in release builds, added `check_hygiene.py` and opt-in `.githooks/pre-commit`, added read-only protection for newer preset schemas, switched to interval-based FPS with stale-frame zeroing, and expanded the test suite to 112 tests.

## v0.5.3 (Build 3) — 2026-12-18

- **Instant Replay Reliability:** Drained in-flight GPU frames per segment, added a 1 s finishing-segment barrier in `saveReplay`, and added per-reason `DropCounts` telemetry.
- **Fragmented Recording:** Enabled 2-second movie fragment flushing (`movieFragmentInterval`) and preserved playable partial files on mid-recording writer failure.
- **App Naming & HUD:** Renamed the bundle to `Prism Capture.app`, added `Render Skips` to the HUD, and clarified the `VSync Trim` tooltip.
- **Swift 6 Concurrency:** Migrated core subsystems to compiler-checked `Sendable` via `ConcurrencyPrimitives`, split oversized source files, and updated architecture docs.

## v0.5.2 (Build 2) — 2026-12-14

- **GPU-Processed Instant Replay:** Added support for baking active filters, LUTs, rotation, and HDR tags into Instant Replay clips.
- **macOS 15–27 API Modernization:** Updated `AVAssetWriter` (via `AssetWriterBridge`), `AVAssetExportSession`, and `AVAudioEngine` while preserving macOS 14+ compatibility.
- **Audio & UI Polish:** Filtered stray startup PCM format mismatches (`-12737`), refined Liquid Glass popovers and notice banners, and modularized core renderer/engine files.

## v0.5.1 (Build 10) — 2026-12-03

- Added Liquid Glass icon, Apple Help Book, Audio Sync Delay, custom `.metal` shaders, and Instant Replay audio continuity improvements.

## v0.5 — 2026-11-27

- Initial public macOS release with zero-copy Metal rendering, SDR/P3/HDR (EDR) support, CRT/LCD shaders, low-latency CoreAudio routing, hardware recording, and Instant Replay.

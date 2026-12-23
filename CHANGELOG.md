# Changelog

All notable changes to **Prism Capture** are documented here.

## Versioning Note (`v0.5.11` Removed)

`v0.5.11` (`build 11`) was briefly released as a hotfix after `v0.5.1` (`build 10`), then removed with its git tag on `origin` after being superseded by `v0.5.2` (`build 2`). Commit `f6a9819` remains in `main` history due to branch protection.

---

## v0.6.3 (Build 19) — 2026-12-22 (Soak/TSan CI, Per-Key Shaders, 16-Bit LUTs & Color Precision)

- **CI & Test Soak:** Right-sized `.github/workflows/soak.yml` (`runs: 6`, `timeout-minutes: 60`, 900 s per-run alarm timeout), streamed per-run rows to `$GITHUB_STEP_SUMMARY`, uploaded `soak-run-*.log` / `tsan-output.log` artifacts (`if: always()`), added a cached weekly Thread Sanitizer sweep (`--sanitize=thread --scratch-path .build-tsan`, `TSAN_OPTIONS=halt_on_error=1`; `tsan_sweep.sh` retries only Xcode 27.3's own `__tsan::MetaMap` crash, never race reports or test failures), ignored `.build-tsan/`, and cached `.build-demo` in `.github/workflows/ci.yml`.
- **Metal Rendering & Color:** Replaced the global `pipelineCompileLock` with per-key `KeyedSingleFlight` deduplication so unrelated shader specializations compile concurrently. Fixed 8-bit full-range (`420f`) neutral chroma zero in `Shaders.metal` from `0.5` to `128.0 / 255.0`. Upgraded custom `.cube` 3D LUT storage from `rgba8Unorm` to `rgba16Float` to preserve 16-bit half-float precision. Fixed a crash that could happen when a renderer was released while the GPU was still finishing its frames, by keeping each frame's texture cache alive with its textures, and kept the PQ encode pipeline alive for frames in flight.
- **Audio, Reload & Reliability:** Updated `ContentView.reloadCustomEffectAssets` to call `prepareCubeLUT` / `prepareCustomMetalShader` off-main-thread and verify paths and bookmarks before installing. Added a lock-free atomic `overflows` counter to `AudioRingBuffer` and Debug HUD, reused `ReplayBufferManager.supportedDurations` in `AppPreferences`, fixed `CaptureEngine.replayBufferSeconds` clamp-and-restart semantics, and tightened `USBLinkInspector` fallback matching to prefer VID/PID and exact names over ambiguous substrings.
- **Source Switching & Instant Replay:** Switching source or format no longer lets late frames from the old source set the size of an Instant Replay with effects, use up the blank-startup-frame filter, or leave the old source's colors behind. Instant Replay with effects now switches to Display P3 when **Auto** detects a P3 source. Picking the format that is already running no longer restarts capture or discards the Instant Replay buffer. Stopping the experimental display-link presenter during startup can no longer be missed.
- **Phase A Improvements (P1, P5, P8, P9):** Added single-source `Sources/PrismShaderTypes/include/PrismShaderTypes.h` for `RenderUniforms`, `CustomEffectUniforms`, and `PRISM_FC_*` constants (inlined automatically during runtime compilation and verified by `verify_build.sh`). Added automatic SDR + HDR clipboard handling (`⌘⇧C` always copies tone-mapped 8-bit SDR for universal compatibility, plus 16-bit HDR PNG data on `com.prism.capture.hdr-png` when capturing HDR). Added persistent `MTLBinaryArchive` caching via `PipelineArchiveStore` (64 MB cap, debounced atomic saves, saved-settings pre-warming, and first-frame encode timing log). Added a privacy-scrubbed **Copy Diagnostics…** sheet (`DiagnosticsReport` / `DiagnosticsSheetView`) in the Help menu and Debug HUD.
- **Phase B Latency Measurement (P2):** Added an always-on **Screen** presentation latency metric (arrival → display `presentedTime`) plus **Screen 3s Peak** and `Not Shown` (`presentedTime == 0`) counters in the Telemetry HUD and `DiagnosticsReport`. Added **Settings → Advanced → Measure Latency…** with an automatic 20-toggle HDMI loopback test (`LatencyLoopbackProbe`, `LoopbackEdgeDetector`, `LatencyDistribution`, zero-allocation center luma sampler, `CAMetalLayer` flash window) and a 240 fps slow-mo camera millisecond clock fallback, plus scrubbed Markdown **Copy Results**.
- **Phase C Experimental Features (P3, P4):** Added off-by-default `CAMetalDisplayLink` VSync-locked presentation (`MetalDisplayLinkPresenter`, `PreviewDisplayLinkSource`, `useMetalDisplayLink` flat pref, `preacquiredDrawable` support) and off-by-default adaptive audio ring-buffer latency (`AdaptiveAudioLatencyController`, atomic `targetClampFrames` / `maxClampFrames` in `PrismAtomics.h`, aggressive floor `max(2× quantum, 512)` frames, 60 s clean step-down by 128 frames, immediate underrun restore + 5 min cooldown, HUD `Audio XX.X ms` pill & Debug `Audio Buf` readout). Both toggles live in **Settings → Advanced**.
- **Phase D Color Reference & HDR Effects (P7, P6 Option A):** Added `ColorPipelineReferenceTests.swift` with an independent `Double` CPU reference across all 11 zero-copy formats, all 7 `ColorSpaceMode`s, SD BT.601 fallback, range overrides, and chroma siting alignments. Upgraded HDR effects (`Picture`, highlight-ratio `.cube` LUTs, `Vivid`, `Monochrome`, `LCD Grid`) to run SDR-referred with unclipped highlights above 203 nits while keeping SDR bit-exact and `!FC_HAS_EFFECTS` untouched. Enabled custom `.metal` shaders in HDR with a 3rd `.rgba16Float` pipeline and optional 16-byte `CustomEffectHDRExtension` at `[[buffer(1)]]`. Custom shaders receive extended-linear Display P3 in both the HDR preview and HDR10 recordings (converted to BT.2020 PQ afterwards), including colors outside P3, so their colors match.
- **Docs & Tests:** Added regression tests for per-key pipeline deduplication, `420f` neutral grey, 16-bit float `.cube` LUT sampling, ring-buffer overflows, shader uniform C/Swift sizes, HDR→SDR clipboard tone-mapping, `PipelineArchiveStore` round-trip/corruption recovery, diagnostics scrubbing, renderer release with frames in flight, source switching, Display P3 replay, latency measurement, DisplayLink mailbox pacing, adaptive audio controller/drift simulations, color-pipeline reference tests, and HDR effects/custom shaders (`179+` tests across `14` test files).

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

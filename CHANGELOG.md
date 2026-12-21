# Changelog

All notable changes to **Prism Capture** are documented here.

## Versioning Note (`v0.5.11` Removed)

`v0.5.11` (`build 11`) was briefly released as a hotfix after `v0.5.1` (`build 10`), then removed with its git tag on `origin` after being superseded by `v0.5.2` (`build 2`). Commit `f6a9819` remains in `main` history due to branch protection.

---

## v0.6.2 (Build 18) — 2026-12-20 (Wait-Free Audio, Replay Isolation, Hardening, CI & Visual Docs)

- **Audio & Concurrency:** Replaced lock-based ring-buffer synchronization with a wait-free C11 SPSC `AudioRingBuffer` backed by the new `Sources/PrismAtomics/` target (zero locks, zero spinning, zero allocations on CoreAudio's RT render thread, plus a wait-free Dekker guard against wrap-around races). Added contiguous-run fast-path reads, off-`@MainActor` `AudioEngine.stopAsync()`, and CoreAudio device-enumeration short-buffer guards.
- **Rendering & HDR:** Added an isolated 4th GPU `RenderPath` (`replayPath`) so Instant Replay never shares intermediate textures or temporal state with preview or recording. Added direct linear BT.2020 HDR10 PQ gamut conversion (removing a P3 round-trip) and extended-range bicubic sampling (`max(..., 0.0)`). Tracked live post-encoding `metalFXActive` status across the UI and HUD (`MetalFX` vs. `MetalFX (1:1)`), and released pinned capture-pool buffers when freezing frames.
- **Recording, Replay & Hardening:** Deferred `AVAssetWriter` session start until encoder readiness and GPU submission succeed, validated `isFileURL` on `RecordingConfig.customDirectory`, added cancellation and generation guards to async custom `.cube` LUT / `.metal` shader loading, and extended `check_hygiene.py` to detect and scrub JXL ISOBMFF `Exif`/`xml `/`jumb`/`brob` metadata boxes.
- **UI, Documentation & Demo Mode:** Made Telemetry HUD metrics interactive with hover tooltips, decomposed `HomeLauncherView` and `PrismSettingsView` into focused files, added `Resources/prismcapture-giticon.png` as the `README.md` hero icon, streamlined all docs and Apple Help Book pages with 8 scrubbed JXL screenshots and 8 revised SVG diagrams, updated `docs/architecture-map.svg`, and added compile-time gated Demo Mode (`#if PRISM_DEMO` via `./build_app.sh --demo`) with looping video playback and 0.2 s fade-in/out.
- **CI & Testing:** Sped up `swift test` by 44% (28.9 s → 16.2 s), upgraded `.github/workflows/ci.yml` to a cached 3-job parallel pipeline (`guardrails` → `test` + `build-bundle`), hardened weekly `PRISM_SOAK=1` runs, added `verify_build.sh` `--guardrails-only` / `--bundle-only` modes with `vtool` `minos 14.0` and zero-demo checks, and expanded coverage with `LegacyFallbackTests`, `SecurityHardeningTests`, `DemoModeTests`, and Thread Sanitizer concurrency battle tests.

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

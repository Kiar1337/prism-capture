# Changelog

All notable changes to **Prism Capture** are documented here.

## Versioning Note (`v0.5.11` Removed)

An erroneous `v0.5.11` (`build 11`) tag was briefly created after `v0.5.1` (`build 10`) due to a version numbering mistake before `v0.5.2` (`build 2`). No `v0.5.11` release was ever published, and the `v0.5.11` tag was deleted from `origin` on 2026-12-18 (commit `f6a9819` remains in `main` history solely because branch protection disallows force-pushes; its version change was immediately superseded by `v0.5.2`).

---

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

# Project Prism — Workspace Rules & Guardrails

## Build, Test & Tooling Environment
- **Tests & App Build:** Run `swift test`, `./build_app.sh`, and `./.agents/skills/prism-workflow/scripts/verify_build.sh` with `BypassSandbox: true` (Swift/clang module cache, Metal GPU tests, `actool`, and `codesign` require host access).
- **Verify After Every Code/Shader/Resource Edit:** Always run `./.agents/skills/prism-workflow/scripts/verify_build.sh` (or `--build` when packaging/testing the `.app`) after your final edit before reporting success.
- **CLI Search:** `rg` is not installed on this machine; use `grep -rn --exclude-dir=.build --exclude-dir=build` for fast source searches.
- **GitHub CLI:** `gh` is installed via Homebrew at `/opt/homebrew/bin/gh` (not in default non-login shell `PATH`).

## Git, Versioning & Release Boundaries
- **Strict Git Boundary:** Never run `git commit`, `git push`, `git pull`, or `gh release create` unless the user explicitly asks you to.
- **Co-author Trailer:** When asked to commit AI-assisted work, include:
  `Co-authored-by: Gemini <176961590+gemini-code-assist[bot]@users.noreply.github.com>`
- **Versioning Policy:** Increment the patch version automatically for each new release (`0.5.1`, `0.5.2`, …). Only bump minor or major versions when the user explicitly states it. Always increment `CFBundleVersion` in `Info.plist` alongside `CFBundleShortVersionString` so Apple Help Viewer (`helpd`) invalidates its cache.
- **Clean Release Tree:** Never package or release with untracked `.DS_Store` files, temporary debug assets, or unverified `build/Prism Capture.app` bundles.

## Privacy & Asset Cleanliness
- Never commit or embed local filesystem paths (`/Users/...`), local usernames, emails, secrets, or personal EXIF/PNG/xattr metadata in tracked files, icons, screenshots, `docs/architecture-map.svg`, or release binaries.
- Automated enforcement runs via `./.agents/skills/prism-workflow/scripts/check_hygiene.py` (invoked by `verify_build.sh`, `--hygiene-only`, and the opt-in `.githooks/pre-commit` hook). Always run `python3 ./.agents/skills/prism-workflow/scripts/check_hygiene.py --scrub-assets <path>` on newly added screenshots or icons before committing.

## Real-Time Capture & Audio Hot-Path Guardrails
- **Zero-Allocation / Lock-Safe Real-Time Callbacks:** Never perform heap allocations, blocking mutex waits, synchronous disk I/O, or network calls inside CoreAudio IOProc / audio ring-buffer callbacks. On the non-realtime AVFoundation audio capture queue (`com.prism.capture.audio`), bounded per-buffer copies for recording retiming (`CMSampleBufferCreateCopyWithNewTiming`) and Instant Replay PCM buffering (`deepCopyPCM`) are permitted so AVFoundation capture pool buffers are released immediately; `CaptureEngine` monitors macOS memory pressure and temporarily suspends Instant Replay on `.critical` pressure (preserving the user's saved preference and auto-resuming after memory stays `.normal` for 15 s) to protect live monitoring.
- **Finite & Bounds-Checked Inputs:** Validate incoming audio samples (`NaN`/`±Inf`), PCM byte sizes (overflow-safe bounds checks before allocation), and timestamps (monotonic PTS guards) at subsystem boundaries.

## Metal, Settings & SwiftUI Conventions
- **Single-Source Shader Types:** `RenderUniforms`, `CustomEffectUniforms`, and `PRISM_FC_*` function-constant indices live once in `Sources/PrismShaderTypes/include/PrismShaderTypes.h`, shared by Swift (`import PrismShaderTypes`) and Metal (`#include "PrismShaderTypes.h"`). Never duplicate them in Swift or Metal.
- **Function Constants:** Whenever adding or removing a `PRISM_FC_*` constant in `PrismShaderTypes.h` / `Shaders.metal`, update **all** `MTLFunctionConstantValues` builders in `MetalRenderer.swift` (`unpackPipeline`, `displayPipeline`, `halationPipeline`), and pre-warm common interactive states in `MetalRenderer.init` / `prewarm(for:includeEffectsInRecordings:)` to prevent first-use GPU compile hitches.
- **Flat JSON Persistence:** `DisplaySettings`, `EffectSettings`, and `CaptureProfile` encode flat keys. Always use `decodeIfPresent` with safe defaults, `.isFinite` checks, and clamping for numeric fields so older/corrupt presets never fail to load.
- **Popover Sliders:** In macOS Liquid Glass popovers (`*PopoverView.swift`), avoid `.controlSize(.small)` on continuous `Slider`s; use `.frame(maxWidth: .infinity)`, `.transaction { $0.animation = nil }`, and fixed-width readouts so the thumb never detaches during fast drags.

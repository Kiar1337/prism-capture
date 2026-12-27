---
name: prism-workflow
description: >-
  Runbook and verification workflow for Project Prism (Prism Capture): running tests,
  building the macOS .app bundle, checking Metal shader/uniform parity, and verifying
  signatures and Help Book assets. Use when building, testing, adding Metal shader
  features, or preparing a release of Prism Capture.app.
---

# Prism Capture Build & Verification Workflow

## Quick Verification Script

Run [verify_build.sh](./scripts/verify_build.sh) (with `BypassSandbox: true`) to test and verify the app:

- **Tests + Bundle Verification (after edits):**
  `./.agents/skills/prism-workflow/scripts/verify_build.sh`
- **Full Release Build + Tests + Bundle Verification:**
  `./.agents/skills/prism-workflow/scripts/verify_build.sh --build`
- **Fast Repo & Bundle Hygiene Check Only:**
  `./.agents/skills/prism-workflow/scripts/verify_build.sh --hygiene-only`
- **Test the Hygiene Check Itself (part of the guardrails; add a case there for every new rule):**
  `python3 ./.agents/skills/prism-workflow/scripts/test_check_hygiene.py`
- **Clean New Screenshots / Icons Before Committing:**
  `python3 ./.agents/skills/prism-workflow/scripts/check_hygiene.py --scrub-assets docs/Screenshots Resources/prismcapture.icon`
- **Enable Local Pre-Commit Hygiene Hook (Opt-In):**
  `git config core.hooksPath .githooks`

## Checklist When Changing Metal Shaders (`Shaders.metal` / `MetalRenderer.swift`)

1. Verify `RenderUniforms` field order and types match between `MetalRenderer.swift` and `Shaders.metal`.
2. Verify every `[[function_constant(index)]]` in `Shaders.metal` is bound in:
   - `unpackPipeline(for:)`
   - `displayPipeline(for:)`
   - `halationPipeline(for:)`
3. Pre-warm any newly added common `DisplayPipelineKey` combinations in `MetalRenderer.init` to avoid first-frame compile hitches.
4. Add or update an offscreen rendering test in `Tests/PrismTests/RenderTests.swift` using `MetalRenderer.renderOffscreenPixelBuffer(source:destination:)`.

## Checklist When Bumping Version / Preparing a Release

1. Update `CFBundleShortVersionString` and increment `CFBundleVersion` in `Info.plist`.
2. Update the version string in `Resources/Help/index.html` (and `USER_GUIDE.md` if user-facing controls changed).
3. Run `./.agents/skills/prism-workflow/scripts/verify_build.sh --build` and confirm `130+` tests pass and `codesign --verify --deep --strict "build/Prism Capture.app"` succeeds.
4. Only commit, tag, push, or run `/opt/homebrew/bin/gh release create` when explicitly instructed by the user.

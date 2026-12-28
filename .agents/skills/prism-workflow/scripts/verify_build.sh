#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
cd "$ROOT_DIR"

DO_BUILD=0
HYGIENE_ONLY=0
GUARDRAILS_ONLY=0
BUNDLE_ONLY=0
for arg in "$@"; do
    case "$arg" in
        --build) DO_BUILD=1 ;;
        --hygiene-only) HYGIENE_ONLY=1 ;;
        --guardrails-only) GUARDRAILS_ONLY=1 ;;
        --bundle-only) BUNDLE_ONLY=1 ;;
        *)
            echo "Unknown option: $arg (expected --build, --hygiene-only, --guardrails-only, or --bundle-only)" >&2
            exit 2
            ;;
    esac
done

HYGIENE_SCRIPT="$ROOT_DIR/.agents/skills/prism-workflow/scripts/check_hygiene.py"
APP_BUNDLE="build/Prism Capture.app"

run_guardrails() {
    local start_s=$SECONDS
    echo "==> Running static guardrails (uniform parity, function constants, HTML, hygiene)..."
    python3 - <<'PY'
import pathlib, re, sys
from html.parser import HTMLParser

root = pathlib.Path(".")
errors = []

# 1. Single-source PrismShaderTypes.h header inclusion check
swift_src = (root / "Sources/Prism/Rendering/MetalRenderer.swift").read_text(encoding="utf-8")
metal_src = (root / "Sources/Prism/Rendering/Shaders.metal").read_text(encoding="utf-8")
header_path = root / "Sources/PrismShaderTypes/include/PrismShaderTypes.h"
if not header_path.is_file():
    errors.append("Missing Sources/PrismShaderTypes/include/PrismShaderTypes.h")
    header_src = ""
else:
    header_src = header_path.read_text(encoding="utf-8")

if '#include "PrismShaderTypes.h"' not in metal_src:
    errors.append('Shaders.metal must #include "PrismShaderTypes.h"')
if "struct RenderUniforms" in swift_src or "struct RenderUniforms" in metal_src:
    errors.append("RenderUniforms must only be defined in PrismShaderTypes.h (duplicate struct found)")

# 2. Named function constant coverage across Shaders.metal and all 3 pipeline builders
defined_fc = re.findall(r"#define\s+(PRISM_FC_[A-Z0-9_]+)\s+\d+", header_src)
if not defined_fc:
    errors.append("No PRISM_FC_* macros found in PrismShaderTypes.h")

raw_fc_tokens = re.findall(r"\[\[function_constant\(([^)]+)\)\]\]", metal_src)
for tok in raw_fc_tokens:
    tok_clean = tok.strip()
    if tok_clean not in defined_fc:
        errors.append(f"Shaders.metal function_constant({tok_clean}) must use a named PRISM_FC_* macro from PrismShaderTypes.h")

m_fc = re.search(r"(?:private )?(?:static )?func makeFunctionConstants\(.*?\n    \}", swift_src, re.S)
if not m_fc:
    errors.append("Missing shared function constant builder: makeFunctionConstants")
else:
    bound = set(re.findall(r"setConstantValue\([^)]*index:\s*Int\((PRISM_FC_[A-Z0-9_]+)\)\)", m_fc.group(0)))
    missing = [name for name in defined_fc if name not in bound]
    if missing:
        errors.append(f"makeFunctionConstants is missing MTLFunctionConstantValues bindings for: {missing}")

for fn_name in ("unpackPipeline", "displayPipeline", "halationPipeline"):
    m_fn = re.search(rf"(?:private )?func {fn_name}\(.*?\n    \}}", swift_src, re.S)
    if not m_fn:
        errors.append(f"Missing pipeline builder: {fn_name}")
    elif "makeFunctionConstants(" not in m_fn.group(0):
        errors.append(f"{fn_name} must build function constants via makeFunctionConstants(...)")

# 3. Help Book HTML tag balance check
class TagChecker(HTMLParser):
    VOID = {"meta", "link", "br", "hr", "img", "input"}
    def __init__(self):
        super().__init__()
        self.stack = []
        self.errs = []
    def handle_starttag(self, tag, attrs):
        if tag.lower() not in self.VOID:
            self.stack.append(tag.lower())
    def handle_endtag(self, tag):
        t = tag.lower()
        if t in self.VOID:
            return
        if not self.stack or self.stack[-1] != t:
            self.errs.append(f"mismatched </{t}> (expected </{self.stack[-1] if self.stack else 'EOF'}>)")
        else:
            self.stack.pop()

for html_file in sorted((root / "Resources/Help").glob("*.html")):
    chk = TagChecker()
    chk.feed(html_file.read_text(encoding="utf-8"))
    if chk.errs or chk.stack:
        errors.append(f"HTML error in {html_file}: errs={chk.errs} unclosed={chk.stack}")

if errors:
    for e in errors:
        print(f"GUARDRAIL ERROR: {e}", file=sys.stderr)
    sys.exit(1)
print("    Static guardrails passed (RenderUniforms parity, function constants, Help HTML).")
PY
    python3 "${HYGIENE_SCRIPT%/*}/test_check_hygiene.py"
    python3 "$HYGIENE_SCRIPT"
    echo "    (guardrails + repo hygiene completed in $((SECONDS - start_s))s)"
}

verify_bundle() {
    local check_staleness="${1:-0}"
    echo "==> Verifying $APP_BUNDLE signature, deployment target, hygiene & resources..."
    codesign --verify --deep --strict "$APP_BUNDLE"
    local bundle_name version build_num
    bundle_name="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleName' "$APP_BUNDLE/Contents/Info.plist")"
    version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_BUNDLE/Contents/Info.plist")"
    build_num="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP_BUNDLE/Contents/Info.plist")"
    echo "    Bundle: $bundle_name $version ($build_num)"
    for res in "Assets.car" "Shaders.metallib" "prismcapture.icns" "Prism.help" "Prism_Prism.bundle"; do
        if [[ ! -e "$APP_BUNDLE/Contents/Resources/$res" ]]; then
            echo "ERROR: Missing bundle resource: $res" >&2
            exit 1
        fi
    done

    # Standard release builds must keep macOS 14.0 deployment target and exclude all demo assets/code.
    if ! vtool -show-build "$APP_BUNDLE/Contents/MacOS/Prism" | grep -q "minos 14.0"; then
        echo "ERROR: Expected minos 14.0 in $APP_BUNDLE/Contents/MacOS/Prism" >&2
        vtool -show-build "$APP_BUNDLE/Contents/MacOS/Prism" >&2 || true
        exit 1
    fi
    if [[ -e "$APP_BUNDLE/Contents/Resources/demo-gen-example.mp4" ]]; then
        echo "ERROR: Demo video demo-gen-example.mp4 must not be present in a standard release bundle!" >&2
        exit 1
    fi
    if strings "$APP_BUNDLE/Contents/MacOS/Prism" | grep -q "PRISM_DEMO"; then
        echo "ERROR: PRISM_DEMO strings found in standard release binary!" >&2
        exit 1
    fi

    # Comprehensive binary-safe hygiene, Mach-O debug-symbol, metadata & xattr scan of the .app bundle
    python3 "$HYGIENE_SCRIPT" --bundle-only --bundle "$APP_BUNDLE"

    if [[ "$check_staleness" -eq 1 ]]; then
        local stale_check
        stale_check="$(python3 - "$APP_BUNDLE" <<'PY'
import pathlib, sys
bundle = pathlib.Path(sys.argv[1])
bin_path = bundle / "Contents/MacOS/Prism"
if not bin_path.exists():
    print("missing")
    sys.exit(0)
bin_mtime = bin_path.stat().st_mtime
root = pathlib.Path(".")
candidates = [
    *(root / "Sources").rglob("*"),
    *(root / "Resources").rglob("*"),
    root / "Info.plist",
    root / "build_app.sh",
]
stale = any(p.is_file() and p.stat().st_mtime > bin_mtime for p in candidates)
print("stale" if stale else "fresh")
PY
)"
        if [[ "$stale_check" != "fresh" ]]; then
            echo "WARNING: $APP_BUNDLE is older than current workspace files (not rebuilt in this run; pass --build to rebuild and verify fresh bundle)."
            echo "==> Tests, guardrails, and existing bundle checks passed (existing bundle is stale)."
            return
        fi
    fi
    echo "==> All checks passed."
}

if [[ "$HYGIENE_ONLY" -eq 1 ]]; then
    echo "==> Running repo & asset hygiene checks..."
    if [[ -d "$APP_BUNDLE" ]]; then
        python3 "$HYGIENE_SCRIPT" --bundle "$APP_BUNDLE"
    else
        python3 "$HYGIENE_SCRIPT"
    fi
    exit 0
fi

if [[ "$GUARDRAILS_ONLY" -eq 1 ]]; then
    run_guardrails
    exit 0
fi

if [[ "$BUNDLE_ONLY" -eq 1 ]]; then
    bundle_start=$SECONDS
    echo "==> Building Prism Capture.app..."
    ./build_app.sh
    verify_bundle 0
    echo "    (bundle build & verify completed in $((SECONDS - bundle_start))s)"
    exit 0
fi

run_guardrails

test_start=$SECONDS
echo "==> Running Swift test suite..."
swift test
echo "    (swift test completed in $((SECONDS - test_start))s)"

if [[ "$DO_BUILD" -eq 1 ]]; then
    bundle_start=$SECONDS
    echo "==> Building Prism Capture.app..."
    ./build_app.sh
    verify_bundle 0
    echo "    (bundle build & verify completed in $((SECONDS - bundle_start))s)"
elif [[ -d "$APP_BUNDLE" ]]; then
    verify_bundle 1
else
    echo "==> Tests and guardrails passed ($APP_BUNDLE not present; pass --build to build it)."
fi

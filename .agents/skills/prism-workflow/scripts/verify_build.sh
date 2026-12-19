#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
cd "$ROOT_DIR"

DO_BUILD=0
HYGIENE_ONLY=0
for arg in "$@"; do
    case "$arg" in
        --build) DO_BUILD=1 ;;
        --hygiene-only) HYGIENE_ONLY=1 ;;
        *)
            echo "Unknown option: $arg (expected --build or --hygiene-only)" >&2
            exit 2
            ;;
    esac
done

HYGIENE_SCRIPT="$ROOT_DIR/.agents/skills/prism-workflow/scripts/check_hygiene.py"
APP_BUNDLE="build/Prism Capture.app"

if [[ "$HYGIENE_ONLY" -eq 1 ]]; then
    echo "==> Running repo & asset hygiene checks..."
    if [[ -d "$APP_BUNDLE" ]]; then
        python3 "$HYGIENE_SCRIPT" --bundle "$APP_BUNDLE"
    else
        python3 "$HYGIENE_SCRIPT"
    fi
    exit 0
fi

echo "==> Running static guardrails (uniform parity, function constants, HTML, hygiene)..."
python3 - <<'PY'
import pathlib, re, sys
from html.parser import HTMLParser

root = pathlib.Path(".")
errors = []

# 1. RenderUniforms field + type parity between MetalRenderer.swift and Shaders.metal
swift_src = (root / "Sources/Prism/Rendering/MetalRenderer.swift").read_text(encoding="utf-8")
metal_src = (root / "Sources/Prism/Rendering/Shaders.metal").read_text(encoding="utf-8")

SWIFT_TO_METAL_TYPE = {
    "SIMD2<Float>": "float2",
    "SIMD3<Float>": "float3",
    "SIMD4<Float>": "float4",
    "UInt32": "uint32_t",
    "Int32": "int32_t",
    "Float": "float",
}

m_swift = re.search(r"(?:private )?struct RenderUniforms\s*\{(.*?)\n    \}", swift_src, re.S)
m_metal = re.search(r"struct RenderUniforms\s*\{(.*?)\n\};", metal_src, re.S)
if not m_swift or not m_metal:
    errors.append("Could not locate RenderUniforms in MetalRenderer.swift or Shaders.metal")
else:
    swift_body = re.sub(r"//.*", "", m_swift.group(1))
    metal_body = re.sub(r"//.*", "", m_metal.group(1))
    raw_swift = re.findall(r"var\s+([A-Za-z0-9_]+)\s*:\s*([A-Za-z0-9_<>]+)", swift_body)
    swift_fields = [(name, SWIFT_TO_METAL_TYPE.get(ty, f"UNMAPPED:{ty}")) for name, ty in raw_swift]
    metal_fields = [(name, ty) for ty, name in re.findall(r"([A-Za-z0-9_]+)\s+([A-Za-z0-9_]+)\s*;", metal_body)]
    if swift_fields != metal_fields:
        errors.append(f"RenderUniforms field/type mismatch!\n  Swift: {swift_fields}\n  Metal: {metal_fields}")

# 2. Function constant coverage across all 3 pipeline builders
fc_indices = sorted({int(x) for x in re.findall(r"\[\[function_constant\((\d+)\)\]\]", metal_src)})
for fn_name in ("unpackPipeline", "displayPipeline", "halationPipeline"):
    m_fn = re.search(rf"(?:private )?func {fn_name}\(.*?\n    \}}", swift_src, re.S)
    if not m_fn:
        errors.append(f"Missing pipeline builder: {fn_name}")
        continue
    bound = {int(x) for x in re.findall(r"setConstantValue\([^)]*index:\s*(\d+)\)", m_fn.group(0))}
    missing = [i for i in fc_indices if i not in bound]
    if missing:
        errors.append(f"{fn_name} is missing MTLFunctionConstantValues bindings for indices: {missing}")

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

python3 "$HYGIENE_SCRIPT"

echo "==> Running Swift test suite..."
swift test

if [[ "$DO_BUILD" -eq 1 ]]; then
    echo "==> Building Prism Capture.app..."
    ./build_app.sh
fi

if [[ -d "$APP_BUNDLE" ]]; then
    echo "==> Verifying $APP_BUNDLE signature, hygiene & resources..."
    codesign --verify --deep --strict "$APP_BUNDLE"
    BUNDLE_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleName' "$APP_BUNDLE/Contents/Info.plist")"
    VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_BUNDLE/Contents/Info.plist")"
    BUILD_NUM="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP_BUNDLE/Contents/Info.plist")"
    echo "    Bundle: $BUNDLE_NAME $VERSION ($BUILD_NUM)"
    for res in "Assets.car" "Shaders.metallib" "prismcapture.icns" "Prism.help" "Prism_Prism.bundle"; do
        if [[ ! -e "$APP_BUNDLE/Contents/Resources/$res" ]]; then
            echo "ERROR: Missing bundle resource: $res" >&2
            exit 1
        fi
    done
    # Comprehensive binary-safe hygiene, Mach-O debug-symbol, metadata & xattr scan of the .app bundle
    python3 "$HYGIENE_SCRIPT" --bundle-only --bundle "$APP_BUNDLE"
    if [[ "$DO_BUILD" -eq 0 ]]; then
        STALE_CHECK="$(python3 - "$APP_BUNDLE" <<'PY'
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
        if [[ "$STALE_CHECK" != "fresh" ]]; then
            echo "WARNING: $APP_BUNDLE is older than current workspace files (not rebuilt in this run; pass --build to rebuild and verify fresh bundle)."
            echo "==> Tests, guardrails, and existing bundle checks passed (existing bundle is stale)."
        else
            echo "==> All checks passed."
        fi
    else
        echo "==> All checks passed."
    fi
else
    echo "==> Tests and guardrails passed ($APP_BUNDLE not present; pass --build to build it)."
fi

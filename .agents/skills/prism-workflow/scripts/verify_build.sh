#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
cd "$ROOT_DIR"

DO_BUILD=0
if [[ "${1:-}" == "--build" ]]; then
    DO_BUILD=1
fi

echo "==> Running static guardrails (uniform parity, function constants, HTML, privacy)..."
python3 - <<'PY'
import pathlib, re, sys
from html.parser import HTMLParser

root = pathlib.Path(".")
errors = []

# 1. RenderUniforms field parity between MetalRenderer.swift and Shaders.metal
swift_src = (root / "Sources/Prism/Rendering/MetalRenderer.swift").read_text(encoding="utf-8")
metal_src = (root / "Sources/Prism/Rendering/Shaders.metal").read_text(encoding="utf-8")

m_swift = re.search(r"(?:private )?struct RenderUniforms\s*\{(.*?)\n    \}", swift_src, re.S)
m_metal = re.search(r"struct RenderUniforms\s*\{(.*?)\n\};", metal_src, re.S)
if not m_swift or not m_metal:
    errors.append("Could not locate RenderUniforms in MetalRenderer.swift or Shaders.metal")
else:
    swift_body = re.sub(r"//.*", "", m_swift.group(1))
    metal_body = re.sub(r"//.*", "", m_metal.group(1))
    swift_fields = re.findall(r"var\s+([A-Za-z0-9_]+)\s*:", swift_body)
    metal_fields = re.findall(r"[A-Za-z0-9_]+\s+([A-Za-z0-9_]+)\s*;", metal_body)
    if swift_fields != metal_fields:
        errors.append(f"RenderUniforms field mismatch!\n  Swift: {swift_fields}\n  Metal: {metal_fields}")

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

# 4. Privacy check: no /Users/<name> paths in Sources/, Resources/, docs/, Info.plist
for p in [*(root / "Sources").rglob("*.swift"), *(root / "Sources").rglob("*.metal"),
          *(root / "Resources/Help").glob("*.html"), root / "Info.plist",
          root / "docs/architecture-map.svg"]:
    if p.exists():
        txt = p.read_text(encoding="utf-8", errors="ignore")
        if "/Users/" in txt:
            errors.append(f"Local user path '/Users/' found in {p}")

if errors:
    for e in errors:
        print(f"GUARDRAIL ERROR: {e}", file=sys.stderr)
    sys.exit(1)
print("    Static guardrails passed (RenderUniforms parity, function constants, Help HTML, privacy).")
PY

echo "==> Running Swift test suite..."
swift test

APP_BUNDLE="build/Prism Capture.app"

if [[ "$DO_BUILD" -eq 1 ]]; then
    echo "==> Building Prism Capture.app..."
    ./build_app.sh
fi

if [[ -d "$APP_BUNDLE" ]]; then
    echo "==> Verifying $APP_BUNDLE signature & resources..."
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
    echo "==> All checks passed."
else
    echo "==> Tests and guardrails passed ($APP_BUNDLE not present; pass --build to build it)."
fi

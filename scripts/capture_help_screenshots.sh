#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

APP_BIN="build/Prism Capture.app/Contents/MacOS/Prism"
OUT_DIR="Resources/Help/images"
HYGIENE_SCRIPT=".agents/skills/prism-workflow/scripts/check_hygiene.py"

if command -v cjxl >/dev/null 2>&1; then
    CJXL_BIN="$(command -v cjxl)"
elif [[ -x /opt/homebrew/bin/cjxl ]]; then
    CJXL_BIN="/opt/homebrew/bin/cjxl"
else
    echo "ERROR: cjxl not found (install via: brew install jpeg-xl)." >&2
    exit 1
fi

DEMO_BUILT=0
STANDARD_RESTORED=0
TMP_DIR="$(mktemp -d -t prism-shots.XXXXXX)"

cleanup_on_exit() {
    local exit_code=$?
    rm -rf "$TMP_DIR"
    if [[ "$DEMO_BUILT" -eq 1 && "$STANDARD_RESTORED" -eq 0 ]]; then
        echo "" >&2
        echo "==> Restoring standard release Prism Capture.app (without PRISM_DEMO)..." >&2
        if ./build_app.sh; then
            STANDARD_RESTORED=1
        else
            echo "WARNING: Failed to restore standard build! Run ./build_app.sh manually before shipping." >&2
        fi
    fi
    exit "$exit_code"
}
trap cleanup_on_exit EXIT

echo "==> Building Prism Capture.app with PRISM_DEMO enabled..."
./build_app.sh --demo
DEMO_BUILT=1

mkdir -p "$OUT_DIR"

SCENES=(
    "live-overview:shot-overview.jxl"
    "home-sources:shot-home-sources.jxl"
    "home-presets:shot-home-presets.jxl"
    "display-popover:shot-display.jxl"
    "effects-crt:shot-effects-crt.jxl"
    "audio-popover:shot-audio.jxl"
    "recording-popover:shot-recording.jxl"
    "hud-debug:shot-hud-debug.jxl"
)

echo "==> Capturing 8 demo screenshots as JPEG XL into $OUT_DIR..."
for entry in "${SCENES[@]}"; do
    scene="${entry%%:*}"
    filename="${entry##*:}"
    raw_png="$TMP_DIR/${filename%.jxl}.png"
    out_path="$OUT_DIR/$filename"
    ready_file="$TMP_DIR/ready-${scene}.json"
    rm -f "$ready_file" "$raw_png"

    echo "  • $scene -> $out_path"
    "$APP_BIN" --demo "$scene" --demo-ready-file "$ready_file" >/dev/null 2>&1 &
    app_pid=$!

    cleanup_proc() {
        kill "$app_pid" >/dev/null 2>&1 || true
        wait "$app_pid" >/dev/null 2>&1 || true
        rm -f "$ready_file"
    }

    waited=0
    while [[ ! -f "$ready_file" && "$waited" -lt 120 ]]; do
        sleep 0.1
        waited=$((waited + 1))
    done

    if [[ ! -f "$ready_file" ]]; then
        echo "ERROR: Timed out waiting for demo scene '$scene'." >&2
        cleanup_proc
        exit 1
    fi

    rect="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["rect"])' "$ready_file")"
    sleep 0.25
    if ! screencapture -R "$rect" -x "$raw_png"; then
        cleanup_proc
        cat >&2 <<'EOF'

ERROR: screencapture failed.
Grant Screen Recording permission to your Terminal app in:
  System Settings -> Privacy & Security -> Screen & System Audio Recording
Then re-run:
  ./scripts/capture_help_screenshots.sh
EOF
        exit 1
    fi

    cleanup_proc

    width="$(sips -g pixelWidth "$raw_png" | awk '/pixelWidth/{print $2}')"
    if [[ -n "$width" && "$width" -gt 1400 ]]; then
        sips --resampleWidth 1400 "$raw_png" >/dev/null
    fi
    python3 "$HYGIENE_SCRIPT" --scrub-assets "$raw_png" >/dev/null

    "$CJXL_BIN" -d 1.0 -e 7 --quiet "$raw_png" "$out_path"
    rm -f "$raw_png"
done

echo "==> Removing legacy shot-*.png files and scrubbing xattrs..."
rm -f "$OUT_DIR"/shot-*.png
python3 "$HYGIENE_SCRIPT" --scrub-assets "$OUT_DIR"/shot-*.jxl

echo "==> Rebuilding standard release Prism Capture.app (without PRISM_DEMO)..."
./build_app.sh
STANDARD_RESTORED=1

echo "==> Done! Captured JPEG XL screenshots in $OUT_DIR:"
ls -lh "$OUT_DIR"/shot-*.jxl
du -sh "$OUT_DIR"

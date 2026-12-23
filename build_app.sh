#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
PRODUCT_NAME="Prism"
APP_NAME="Prism Capture"
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

DEMO_BUILD=0
for arg in "$@"; do
    case "$arg" in
        --demo) DEMO_BUILD=1 ;;
        *)
            echo "Unknown option: $arg (expected --demo)" >&2
            exit 2
            ;;
    esac
done

# SwiftPM with `.macOS(.v14)` stamps `LC_BUILD_VERSION` with `sdk 14.0`, which causes macOS 26+
# to run the app in legacy pre-Liquid Glass compatibility mode (blocky controls). Detect the active
# Xcode macOS SDK version dynamically so every Xcode 26+/27+ build gets native Liquid Glass while
# preserving the macOS 14.0 minimum deployment target.
SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version 2>/dev/null || echo 26.0)"
# Remap source-tree paths (`$ROOT_DIR/Sources=Sources`) at compile time without touching `.build/`
# (which breaks explicit precompiled SDK `.pcm` module lookup during linking); post-link
# `xcrun strip -S` then strips remaining DWARF/STABS debug map entries cleanly.
BUILD_FLAGS=(
    -Xswiftc -file-prefix-map -Xswiftc "$ROOT_DIR/Sources=Sources"
    -Xcc -ffile-prefix-map="$ROOT_DIR/Sources=Sources"
    -Xlinker -platform_version -Xlinker macos -Xlinker 14.0 -Xlinker "$SDK_VERSION"
)

if [ "$DEMO_BUILD" -eq 1 ]; then
    BUILD_FLAGS+=(-Xswiftc -DPRISM_DEMO)
    echo "Building $APP_NAME (release, macOS 14.0+, SDK $SDK_VERSION, PRISM_DEMO enabled)..."
else
    echo "Building $APP_NAME (release, macOS 14.0+, SDK $SDK_VERSION)..."
fi
swift build -c release --package-path "$ROOT_DIR" "${BUILD_FLAGS[@]}"

BIN_PATH="$(swift build -c release --show-bin-path --package-path "$ROOT_DIR")"

rm -rf "$APP_BUNDLE" "$BUILD_DIR/$PRODUCT_NAME.app"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$BIN_PATH/$PRODUCT_NAME" "$MACOS_DIR/$PRODUCT_NAME"
# Strip debug map / STABS symbols so local filesystem paths (/Users/...) never ship in release binaries.
xcrun strip -S "$MACOS_DIR/$PRODUCT_NAME"
cp "$ROOT_DIR/Info.plist" "$CONTENTS_DIR/Info.plist"

if [ -d "$ROOT_DIR/Resources/prismcapture.icon" ]; then
    echo "Compiling Liquid Glass app icon (prismcapture.icon -> Assets.car + prismcapture.icns)..."
    ACTOOL_PARTIAL_PLIST="$BUILD_DIR/assetcatalog_generated_info.plist"
    xcrun actool "$ROOT_DIR/Resources/prismcapture.icon" \
        --compile "$RESOURCES_DIR" \
        --output-format human-readable-text \
        --notices --warnings --errors \
        --output-partial-info-plist "$ACTOOL_PARTIAL_PLIST" \
        --app-icon prismcapture \
        --include-all-app-icons \
        --enable-on-demand-resources NO \
        --development-region en \
        --target-device mac \
        --minimum-deployment-target 14.0 \
        --platform macosx >/dev/null
    rm -f "$ACTOOL_PARTIAL_PLIST"
elif [ -f "$ROOT_DIR/Resources/prismcapture.icns" ]; then
    cp "$ROOT_DIR/Resources/prismcapture.icns" "$RESOURCES_DIR/prismcapture.icns"
fi

if [ -f "$ROOT_DIR/Sources/Prism/Rendering/Shaders.metal" ]; then
    if xcrun -sdk macosx metal --version >/dev/null 2>&1; then
        echo "Precompiling Shaders.metal -> Shaders.metallib..."
        METAL_AIR="$BUILD_DIR/Shaders.air"
        xcrun -sdk macosx metal -c -mmacosx-version-min=14.0 \
            -I "$ROOT_DIR/Sources/PrismShaderTypes/include" \
            -ffile-prefix-map="$ROOT_DIR=." \
            -fdebug-prefix-map="$ROOT_DIR=." \
            "$ROOT_DIR/Sources/Prism/Rendering/Shaders.metal" -o "$METAL_AIR"
        xcrun -sdk macosx metallib "$METAL_AIR" -o "$RESOURCES_DIR/Shaders.metallib"
        rm -f "$METAL_AIR"
    else
        echo "Note: Metal Toolchain not installed; bundling Shaders.metal and PrismShaderTypes.h for runtime compilation."
        if [ -f "$ROOT_DIR/Sources/PrismShaderTypes/include/PrismShaderTypes.h" ]; then
            cp "$ROOT_DIR/Sources/PrismShaderTypes/include/PrismShaderTypes.h" "$RESOURCES_DIR/PrismShaderTypes.h"
        fi
    fi
fi

if [ -d "$ROOT_DIR/Resources/Help" ]; then
    HELP_BUNDLE="$RESOURCES_DIR/Prism.help"
    HELP_CONTENTS="$HELP_BUNDLE/Contents"
    HELP_LPROJ="$HELP_CONTENTS/Resources/en.lproj"
    mkdir -p "$HELP_LPROJ"

    cp -R "$ROOT_DIR/Resources/Help/"* "$HELP_LPROJ/"
    if [ -f "$RESOURCES_DIR/prismcapture.icns" ]; then
        sips -s format png -z 64 64 "$RESOURCES_DIR/prismcapture.icns" --out "$HELP_LPROJ/icon.png" >/dev/null 2>&1 || true
    elif [ -f "$ROOT_DIR/Resources/prismcapture.icon/Assets/prismcapture-icon.png" ]; then
        sips -z 64 64 "$ROOT_DIR/Resources/prismcapture.icon/Assets/prismcapture-icon.png" --out "$HELP_LPROJ/icon.png" >/dev/null 2>&1 || cp "$ROOT_DIR/Resources/prismcapture.icon/Assets/prismcapture-icon.png" "$HELP_LPROJ/icon.png"
    fi

    printf "BNDLhbwr" > "$HELP_CONTENTS/PkgInfo"

    cat > "$HELP_LPROJ/InfoPlist.strings" <<'EOF'
"CFBundleName" = "Prism Capture Help";
"HPDBookTitle" = "Prism Capture Help";
EOF

    APP_SHORT_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT_DIR/Info.plist")"
    APP_BUILD_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$ROOT_DIR/Info.plist")"

    cat > "$HELP_CONTENTS/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleIdentifier</key>
    <string>com.prism.capture.help</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Prism Capture Help</string>
    <key>CFBundlePackageType</key>
    <string>BNDL</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_SHORT_VERSION}</string>
    <key>CFBundleSignature</key>
    <string>hbwr</string>
    <key>CFBundleVersion</key>
    <string>${APP_BUILD_VERSION}</string>
    <key>HPDBookAccessPath</key>
    <string>index.html</string>
    <key>HPDBookCSIndexPath</key>
    <string>search.cshelpindex</string>
    <key>HPDBookIconPath</key>
    <string>icon.png</string>
    <key>HPDBookIndexPath</key>
    <string>search.helpindex</string>
    <key>HPDBookTitle</key>
    <string>Prism Capture Help</string>
    <key>HPDBookType</key>
    <string>3</string>
</dict>
</plist>
EOF

    if command -v hiutil >/dev/null 2>&1; then
        echo "Indexing Apple Help Book (Prism.help)..."
        hiutil -I corespotlight -C -a -g -s en -l en -f "$HELP_LPROJ/search.cshelpindex" "$HELP_LPROJ"
        hiutil -I lsm -C -a -g -s en -l en -f "$HELP_LPROJ/search.helpindex" "$HELP_LPROJ"
    fi

    # Inject static chapter sidebar into each built HTML page (after hiutil indexing so search stays clean
    # and the sidebar renders in pure HTML/CSS even when Help Viewer restricts JavaScript).
    python3 - "$HELP_LPROJ" <<'PYEOF'
import os, re, sys

lproj = sys.argv[1]
chapters = [
    ("index.html", "Welcome"),
    ("chapter1-setup.html", "1. Setup &amp; Hardware"),
    ("chapter2-profiles.html", "2. Saved Profiles"),
    ("chapter3-display.html", "3. Display &amp; Latency"),
    ("chapter4-effects.html", "4. Filter Effects"),
    ("chapter5-audio.html", "5. Audio Routing"),
    ("chapter6-recording.html", "6. Capture &amp; Recording"),
    ("chapter7-hud-troubleshooting.html", "7. HUD &amp; Shortcuts"),
]

for filename, _ in chapters:
    path = os.path.join(lproj, filename)
    if not os.path.isfile(path):
        continue
    with open(path, "r", encoding="utf-8") as f:
        html = f.read()
    items = []
    for href, label in chapters:
        cls = ' class="active" aria-current="page"' if href == filename else ""
        items.append(f'            <li><a href="{href}"{cls}>{label}</a></li>')
    sidebar_html = (
        '<div class="help-layout">\n'
        '    <nav class="help-sidebar" role="navigation" aria-label="Chapters" aria-hidden="false">\n'
        '        <div class="sidebar-header">Prism Capture</div>\n'
        '        <ul class="sidebar-list">\n'
        + "\n".join(items) + "\n"
        '        </ul>\n'
        '    </nav>\n'
        '    <main class="help-main"><div class="help-content">\n'
    )
    html = re.sub(r"<body([^>]*)>", lambda m: f'<body{m.group(1)} class="has-sidebar">\n{sidebar_html}', html, count=1)
    html = html.replace('<script src="sidebar.js"></script>\n</body>', '    </div></main>\n</div>\n<script src="sidebar.js"></script>\n</body>')
    with open(path, "w", encoding="utf-8") as f:
        f.write(html)
PYEOF
fi

# Copy SwiftPM resource bundle (contains compiled Shaders.metal / default.metallib)
if [ -d "$BIN_PATH/${PRODUCT_NAME}_${PRODUCT_NAME}.bundle" ]; then
    cp -R "$BIN_PATH/${PRODUCT_NAME}_${PRODUCT_NAME}.bundle" "$RESOURCES_DIR/"
fi

# Bundle demo video only for intentional --demo builds (never shipped in normal release bundles).
if [ "$DEMO_BUILD" -eq 1 ] && [ -f "$ROOT_DIR/demo-assets/demo-gen-example.mp4" ]; then
    echo "Bundling demo-assets/demo-gen-example.mp4 for PRISM_DEMO build..."
    cp "$ROOT_DIR/demo-assets/demo-gen-example.mp4" "$RESOURCES_DIR/demo-gen-example.mp4"
fi

# Strip any .DS_Store files, PNG EXIF/XMP metadata (e.g. from sips), and macOS metadata xattrs before signing.
find "$APP_BUNDLE" -name '.DS_Store' -delete
if [ -f "$ROOT_DIR/.agents/skills/prism-workflow/scripts/check_hygiene.py" ]; then
    python3 "$ROOT_DIR/.agents/skills/prism-workflow/scripts/check_hygiene.py" --scrub-assets "$APP_BUNDLE" >/dev/null
fi

# Sign inside-out (nested resource bundle first, then app bundle) without deprecated --deep.
# When PRISM_SIGN_IDENTITY is set, sign with Hardened Runtime, secure timestamp, and entitlements;
# otherwise fall back to ad-hoc signing for local development and CI.
RESOURCE_BUNDLE="$RESOURCES_DIR/${PRODUCT_NAME}_${PRODUCT_NAME}.bundle"
ENTITLEMENTS_FILE="$ROOT_DIR/Prism.entitlements"

if [ -n "${PRISM_SIGN_IDENTITY:-}" ]; then
    echo "Signing $APP_BUNDLE with configured identity"
    if [ -d "$RESOURCE_BUNDLE" ]; then
        codesign --force --timestamp --sign "$PRISM_SIGN_IDENTITY" "$RESOURCE_BUNDLE"
    fi
    codesign --force --options runtime --timestamp \
        --entitlements "$ENTITLEMENTS_FILE" \
        --sign "$PRISM_SIGN_IDENTITY" \
        "$APP_BUNDLE"

    if [ -n "${PRISM_NOTARY_PROFILE:-}" ]; then
        NOTARY_ZIP="$BUILD_DIR/Prism-Capture-notary.zip"
        NOTARY_JSON="$BUILD_DIR/notary-result.json"
        rm -f "$NOTARY_ZIP" "$NOTARY_JSON"
        echo "Submitting $APP_BUNDLE for notarization (profile: $PRISM_NOTARY_PROFILE)..."
        ditto -c -k --norsrc --keepParent "$APP_BUNDLE" "$NOTARY_ZIP"
        if ! xcrun notarytool submit "$NOTARY_ZIP" --keychain-profile "$PRISM_NOTARY_PROFILE" --wait --output-format json >"$NOTARY_JSON"; then
            SUBMISSION_ID="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("id",""))' "$NOTARY_JSON" 2>/dev/null || true)"
            echo "ERROR: Notarization failed." >&2
            if [ -n "$SUBMISSION_ID" ]; then
                xcrun notarytool log "$SUBMISSION_ID" --keychain-profile "$PRISM_NOTARY_PROFILE" >&2 || true
            fi
            rm -f "$NOTARY_ZIP" "$NOTARY_JSON"
            exit 1
        fi
        rm -f "$NOTARY_ZIP" "$NOTARY_JSON"
        xcrun stapler staple "$APP_BUNDLE"
        xcrun stapler validate "$APP_BUNDLE"
    fi
else
    if [ -d "$RESOURCE_BUNDLE" ]; then
        codesign --force --sign - "$RESOURCE_BUNDLE"
    fi
    codesign --force --sign - "$APP_BUNDLE"
fi

echo "Built $APP_BUNDLE"

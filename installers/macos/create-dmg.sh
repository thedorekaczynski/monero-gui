#!/bin/bash
#
# create-dmg.sh — Create a macOS drag-to-install DMG for Monero GUI
#
# Produces a clean DMG with the standard macOS drag-to-Applications layout.
# Zero external dependencies — uses only native macOS tools.
#
# Usage:
#   ./installers/macos/create-dmg.sh [OPTIONS]
#
# Options:
#   --app PATH        Path to the built .app bundle
#   --version VER     Version string for the DMG filename
#   --output PATH     Output DMG path
#   --codesign ID     Codesign identity (optional)
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"

APP_NAME="monero-wallet-gui"
VOL_NAME="Monero GUI"
BUNDLE_PATH=""
VERSION=""
OUTPUT_DMG=""
CODESIGN_ID=""

WINDOW_W=660
WINDOW_H=400
APP_ICON_X=180
APP_ICON_Y=170
APPS_ICON_X=480
APPS_ICON_Y=170

while [[ $# -gt 0 ]]; do
    case $1 in
        --app)        BUNDLE_PATH="$2"; shift 2 ;;
        --version)    VERSION="$2"; shift 2 ;;
        --output)     OUTPUT_DMG="$2"; shift 2 ;;
        --codesign)   CODESIGN_ID="$2"; shift 2 ;;
        -h|--help)    head -16 "$0" | tail -12; exit 0 ;;
        *)            echo "Unknown option: $1"; exit 1 ;;
    esac
done

# --- Locate the .app bundle ---
if [[ -z "$BUNDLE_PATH" ]]; then
    for candidate in \
        "$PROJECT_DIR/build/bin/monero-wallet-gui.app" \
        "$PROJECT_DIR/build/release/bin/monero-wallet-gui.app" \
        "$PROJECT_DIR/build/Darwin/master/release/bin/monero-wallet-gui.app"
    do
        if [[ -d "$candidate" ]]; then
            BUNDLE_PATH="$candidate"
            break
        fi
    done
fi

if [[ -z "$BUNDLE_PATH" ]] || [[ ! -d "$BUNDLE_PATH" ]]; then
    echo "Error: App bundle not found."
    echo "Build first:  make release && cd build && make deploy"
    echo "Or specify:   $0 --app /path/to/monero-wallet-gui.app"
    exit 1
fi

echo "==> App bundle: $BUNDLE_PATH"

# --- Determine version ---
if [[ -z "$VERSION" ]]; then
    _major=$(grep 'set(VERSION_MAJOR' "$PROJECT_DIR/CMakeLists.txt" | sed 's/[^0-9]//g')
    _minor=$(grep 'set(VERSION_MINOR' "$PROJECT_DIR/CMakeLists.txt" | sed 's/[^0-9]//g')
    _rev=$(grep 'set(VERSION_REVISION' "$PROJECT_DIR/CMakeLists.txt" | sed 's/[^0-9]//g')
    if [[ -n "$_major" ]]; then
        VERSION="0.${_major}.${_minor}.${_rev}"
    fi
fi

ARCH=$(uname -m)
ARCH_LABEL=$([[ "$ARCH" == "arm64" ]] && echo "arm64" || echo "x64")

if [[ -z "$OUTPUT_DMG" ]]; then
    if [[ -n "$VERSION" ]]; then
        OUTPUT_DMG="monero-gui-v${VERSION}-macos-${ARCH_LABEL}.dmg"
    else
        OUTPUT_DMG="monero-gui-macos-${ARCH_LABEL}.dmg"
    fi
fi

echo "==> Output: $OUTPUT_DMG"

# --- Generate background image using native Cocoa (JXA + ObjC bridge) ---
generate_background() {
    local output_path="$1"
    local w="$2"
    local h="$3"
    # Chevron centered between icon positions
    local cx=$(( (APP_ICON_X + APPS_ICON_X) / 2 ))
    # CG coordinates are bottom-up, Finder coordinates are top-down
    local cy=$(( h - APP_ICON_Y ))

    osascript -l JavaScript <<JSEOF
ObjC.import('Cocoa');

var w = ${w}, h = ${h};
var size = \$.NSMakeSize(w, h);
var image = \$.NSImage.alloc.initWithSize(size);
image.lockFocus;

// White background
\$.NSColor.whiteColor.set;
\$.NSBezierPath.fillRect(\$.NSMakeRect(0, 0, w, h));

// Dark gray chevron (>) between icons
var chevron = \$.NSBezierPath.bezierPath;
chevron.setLineWidth(10);
chevron.setLineCapStyle(1);  // Round
chevron.setLineJoinStyle(1); // Round

var cx = ${cx};
var cy = ${cy};
var sz = 22;

chevron.moveToPoint(\$.NSMakePoint(cx - 8, cy + sz));
chevron.lineToPoint(\$.NSMakePoint(cx + 8, cy));
chevron.lineToPoint(\$.NSMakePoint(cx - 8, cy - sz));

var gray = \$.NSColor.colorWithCalibratedRedGreenBlueAlpha(0.22, 0.22, 0.22, 1.0);
gray.set;
chevron.stroke;

image.unlockFocus;

// Save as PNG
var tiff = image.TIFFRepresentation;
var rep = \$.NSBitmapImageRep.imageRepWithData(tiff);
var props = \$.NSDictionary.dictionary;
var png = rep.representationUsingTypeProperties(4, props);  // 4 = NSBitmapImageFileTypePNG
png.writeToFileAtomically("${output_path}", true);
JSEOF
}

# --- Staging ---
STAGING_DIR=$(mktemp -d -t monero-dmg-staging)
TEMP_DMG="${OUTPUT_DMG}.rw.dmg"
cleanup() { rm -rf "$STAGING_DIR" "$TEMP_DMG"; }
trap cleanup EXIT

echo "==> Copying app bundle..."
cp -R "$BUNDLE_PATH" "$STAGING_DIR/${APP_NAME}.app"
ln -s /Applications "$STAGING_DIR/Applications"

# Generate background
BG_PATH="$STAGING_DIR/.background/background.png"
mkdir -p "$STAGING_DIR/.background"
echo "==> Generating background..."
generate_background "$BG_PATH" "$WINDOW_W" "$WINDOW_H"

# --- Create read-write DMG ---
SIZE_KB=$(du -sk "$STAGING_DIR" | cut -f1)
SIZE_MB=$(( (SIZE_KB / 1024) + 30 ))

echo "==> Creating DMG..."
hdiutil create \
    -srcfolder "$STAGING_DIR" \
    -volname "$VOL_NAME" \
    -fs HFS+ \
    -fsargs "-c c=64,a=16,e=16" \
    -format UDRW \
    -size "${SIZE_MB}m" \
    "$TEMP_DMG"

# --- Mount and configure ---
echo "==> Configuring layout..."
hdiutil attach "$TEMP_DMG" -readwrite -noverify -noautoopen
MOUNT_POINT="/Volumes/${VOL_NAME}"

if [[ ! -d "$MOUNT_POINT" ]]; then
    echo "Error: Failed to mount DMG"
    exit 1
fi

# Layout configuration via Finder — may fail in headless CI, non-fatal
osascript <<EOF || echo "==> Warning: Finder layout failed (expected in headless CI)"
tell application "Finder"
    tell disk "${VOL_NAME}"
        open
        set current view of container window to icon view
        set toolbar visible of container window to false
        set statusbar visible of container window to false
        set the bounds of container window to {100, 100, $((100 + WINDOW_W)), $((100 + WINDOW_H))}
        set viewOptions to the icon view options of container window
        set arrangement of viewOptions to not arranged
        set icon size of viewOptions to 128
        set background picture of viewOptions to file ".background:background.png"
        set position of item "${APP_NAME}.app" of container window to {${APP_ICON_X}, ${APP_ICON_Y}}
        set position of item "Applications" of container window to {${APPS_ICON_X}, ${APPS_ICON_Y}}
        close
        open
        update without registering applications
        delay 3
        close
    end tell
end tell
EOF

SetFile -a V "$MOUNT_POINT/.background" 2>/dev/null || true

if [[ -n "$CODESIGN_ID" ]]; then
    echo "==> Codesigning..."
    codesign --force --deep --sign "$CODESIGN_ID" \
        --options runtime --timestamp \
        "$MOUNT_POINT/${APP_NAME}.app"
fi

sync
hdiutil detach "$MOUNT_POINT" -quiet

echo "==> Compressing..."
rm -f "$OUTPUT_DMG"
hdiutil convert "$TEMP_DMG" \
    -format UDZO \
    -imagekey zlib-level=9 \
    -o "$OUTPUT_DMG"

echo ""
echo "=============================================="
echo "  ${OUTPUT_DMG}"
echo "  $(du -h "$OUTPUT_DMG" | cut -f1) compressed"
echo "=============================================="

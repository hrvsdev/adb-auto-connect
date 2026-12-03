#!/usr/bin/env bash
set -euo pipefail

APP_SOURCE="${1:-}"
DMG_OUTPUT="${2:-}"
VOL_NAME="${3:-ADB Auto Connect}"

if [[ -z "$APP_SOURCE" || -z "$DMG_OUTPUT" ]]; then
  echo "Usage: $0 <path/to/App.app> <path/to/output.dmg> [Volume Name]" >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_BASENAME="$(basename "$APP_SOURCE")"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/adb-dmg-build.XXXXXX")"
STAGE_DIR="$TMP_DIR/stage"
RW_DMG="$TMP_DIR/rw.dmg"
MOUNT_DIR=""

cleanup() {
  if [[ -n "$MOUNT_DIR" && -d "$MOUNT_DIR" ]]; then
    hdiutil detach "$MOUNT_DIR" -quiet 2>/dev/null || hdiutil detach "$MOUNT_DIR" -force -quiet 2>/dev/null || true
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

mkdir -p "$STAGE_DIR/.background"
cp -R "$APP_SOURCE" "$STAGE_DIR/$APP_BASENAME"
ln -s /Applications "$STAGE_DIR/Applications"

echo "Generating Retina DMG background..."
swift "$SCRIPT_DIR/generate-dmg-bg.swift" "$STAGE_DIR/.background/background.png"

if [[ -f "$APP_SOURCE/Contents/Resources/AppIcon.icns" ]]; then
  cp "$APP_SOURCE/Contents/Resources/AppIcon.icns" "$STAGE_DIR/.VolumeIcon.icns"
fi

echo "Creating temporary read-write DMG..."
hdiutil create \
  -volname "$VOL_NAME" \
  -srcfolder "$STAGE_DIR" \
  -fs HFS+ \
  -format UDRW \
  -size 24m \
  "$RW_DMG" >/dev/null

echo "Mounting DMG to configure Finder window layout..."
ATTACH_OUT="$(hdiutil attach -readwrite -noverify -noautoopen "$RW_DMG")"
MOUNT_DIR="$(echo "$ATTACH_OUT" | awk -F'\t' '/\/Volumes\//{print $NF; exit}')"

if [[ -z "$MOUNT_DIR" ]]; then
  echo "Failed to determine DMG mount point." >&2
  exit 1
fi

# Mark custom volume icon attribute if SetFile is present
if command -v SetFile >/dev/null 2>&1 && [[ -f "$MOUNT_DIR/.VolumeIcon.icns" ]]; then
  SetFile -a C "$MOUNT_DIR" || true
fi

# Configure Finder window bounds, background image, and exact icon positions
osascript <<APPLESCRIPT
tell application "Finder"
  tell disk "$VOL_NAME"
    open
    delay 1
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    try
      set pathbar visible of container window to false
    end try
    set the bounds of container window to {260, 200, 800, 540}
    set viewOptions to the icon view options of container window
    set arrangement of viewOptions to not arranged
    set icon size of viewOptions to 112
    set text size of viewOptions to 13
    set background picture of viewOptions to file ".background:background.png"
    set extension hidden of item "$APP_BASENAME" of container window to true
    set position of item "$APP_BASENAME" of container window to {160, 144}
    set position of item "Applications" of container window to {380, 144}
    update without registering applications
    delay 2
    close
  end tell
end tell
APPLESCRIPT

# Hide background folder and ensure .DS_Store is flushed to disk
chflags hidden "$MOUNT_DIR/.background" 2>/dev/null || true
sync
sleep 1

echo "Detaching and compressing final DMG..."
hdiutil detach "$MOUNT_DIR" -quiet
MOUNT_DIR=""

rm -f "$DMG_OUTPUT"
hdiutil convert "$RW_DMG" -format UDZO -imagekey zlib-level=9 -o "$DMG_OUTPUT" >/dev/null
hdiutil verify "$DMG_OUTPUT" >/dev/null
echo "Built polished DMG: $DMG_OUTPUT"

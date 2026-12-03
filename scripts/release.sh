#!/usr/bin/env bash
set -euo pipefail

VERSION="${1:-}"
if [[ -z "$VERSION" ]]; then
  echo "Usage: $0 <version>  (e.g. 1.0.0)" >&2
  exit 1
fi
VERSION="${VERSION#v}"

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="ADB Auto Connect"
DIST_DIR="$SCRIPT_DIR/dist"
STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/adb-auto-connect-release.XXXXXX")"
STAGING_APP="$STAGE_DIR/$APP_NAME.app"
ZIP_PATH="$DIST_DIR/ADBAutoConnect-v${VERSION}.zip"
DMG_PATH="$DIST_DIR/ADBAutoConnect-v${VERSION}.dmg"

cleanup() {
  rm -rf "$STAGE_DIR"
}
trap cleanup EXIT

mkdir -p "$DIST_DIR"

SWIFT_SOURCES=(
  "$SCRIPT_DIR/Sources/ADBProtocol.swift"
  "$SCRIPT_DIR/Sources/AndroidIcon.swift"
  "$SCRIPT_DIR/Sources/QRPairingView.swift"
  "$SCRIPT_DIR/Sources/MenuController.swift"
  "$SCRIPT_DIR/Sources/App.swift"
)

FRAMEWORKS=(
  -framework SwiftUI
  -framework AppKit
  -framework CoreImage
  -framework ServiceManagement
  -framework Combine
)

echo "Compiling arm64 slice..."
swiftc -O -target arm64-apple-macos13.0 "${FRAMEWORKS[@]}" "${SWIFT_SOURCES[@]}" -o "$STAGE_DIR/ADBAutoConnect-arm64"

echo "Compiling x86_64 slice..."
swiftc -O -target x86_64-apple-macos13.0 "${FRAMEWORKS[@]}" "${SWIFT_SOURCES[@]}" -o "$STAGE_DIR/ADBAutoConnect-x86_64"

echo "Creating universal binary..."
lipo -create "$STAGE_DIR/ADBAutoConnect-arm64" "$STAGE_DIR/ADBAutoConnect-x86_64" -output "$STAGE_DIR/ADBAutoConnect"
lipo -info "$STAGE_DIR/ADBAutoConnect"

echo "Generating app icon..."
swift "$SCRIPT_DIR/scripts/generate-icon.swift" "$STAGE_DIR/AppIcon.iconset"
iconutil -c icns "$STAGE_DIR/AppIcon.iconset" -o "$STAGE_DIR/AppIcon.icns"

echo "Assembling $APP_NAME.app (v$VERSION)..."
mkdir -p "$STAGING_APP/Contents/MacOS" "$STAGING_APP/Contents/Resources"
cp "$STAGE_DIR/ADBAutoConnect" "$STAGING_APP/Contents/MacOS/ADBAutoConnect"
cp "$SCRIPT_DIR/Resources/Info.plist" "$STAGING_APP/Contents/Info.plist"
cp "$STAGE_DIR/AppIcon.icns" "$STAGING_APP/Contents/Resources/AppIcon.icns"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$STAGING_APP/Contents/Info.plist"

echo "Signing and verifying..."
codesign --force --deep --sign - --identifier "com.harshvyas.adb-auto-connect" "$STAGING_APP"
codesign --verify --deep --strict "$STAGING_APP"

echo "Archiving to $ZIP_PATH..."
rm -f "$ZIP_PATH"
ditto -c -k --keepParent "$STAGING_APP" "$ZIP_PATH"

echo "Creating DMG at $DMG_PATH..."
DMG_STAGE="$STAGE_DIR/dmg-root"
mkdir -p "$DMG_STAGE"
cp -R "$STAGING_APP" "$DMG_STAGE/"
ln -s /Applications "$DMG_STAGE/Applications"
rm -f "$DMG_PATH"
hdiutil create \
  -volname "$APP_NAME" \
  -srcfolder "$DMG_STAGE" \
  -ov \
  -format UDZO \
  "$DMG_PATH" >/dev/null

ZIP_SHA256="$(shasum -a 256 "$ZIP_PATH" | awk '{print $1}')"
DMG_SHA256="$(shasum -a 256 "$DMG_PATH" | awk '{print $1}')"
echo
echo "ZIP artifact: $ZIP_PATH"
echo "ZIP SHA-256:  $ZIP_SHA256"
echo "DMG artifact: $DMG_PATH"
echo "DMG SHA-256:  $DMG_SHA256"

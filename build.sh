#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="ADB Auto Connect"
INSTALL_DIR="$HOME/Applications"
APP_BUNDLE="$INSTALL_DIR/$APP_NAME.app"
BUILD_DIR="$SCRIPT_DIR/.build"
STAGING_APP="$BUILD_DIR/$APP_NAME.app"

rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR" "$INSTALL_DIR"

echo "Compiling Swift sources..."
swiftc \
  -O \
  -target arm64-apple-macos13.0 \
  -framework SwiftUI \
  -framework AppKit \
  -framework CoreImage \
  -framework ServiceManagement \
  -framework Combine \
  "$SCRIPT_DIR/Sources/ADBProtocol.swift" \
  "$SCRIPT_DIR/Sources/AndroidIcon.swift" \
  "$SCRIPT_DIR/Sources/QRPairingView.swift" \
  "$SCRIPT_DIR/Sources/MenuController.swift" \
  "$SCRIPT_DIR/Sources/App.swift" \
  -o "$BUILD_DIR/ADBAutoConnect"

echo "Generating app icon..."
swift "$SCRIPT_DIR/scripts/generate-icon.swift" "$BUILD_DIR/AppIcon.iconset"
iconutil -c icns "$BUILD_DIR/AppIcon.iconset" -o "$BUILD_DIR/AppIcon.icns"

echo "Assembling staging bundle..."
mkdir -p "$STAGING_APP/Contents/MacOS" "$STAGING_APP/Contents/Resources"
cp "$BUILD_DIR/ADBAutoConnect" "$STAGING_APP/Contents/MacOS/ADBAutoConnect"
cp "$SCRIPT_DIR/Resources/Info.plist" "$STAGING_APP/Contents/Info.plist"
cp "$BUILD_DIR/AppIcon.icns" "$STAGING_APP/Contents/Resources/AppIcon.icns"

echo "Ad-hoc code signing and verifying..."
codesign --force --deep --sign - --identifier "com.harshvyas.adb-auto-connect" "$STAGING_APP"
codesign --verify --deep --strict "$STAGING_APP"

echo "Installing to $APP_BUNDLE..."
BACKUP_APP="$INSTALL_DIR/.$APP_NAME.backup.$$.app"
restore_backup() {
  if [[ -d "$BACKUP_APP" && ! -d "$APP_BUNDLE" ]]; then
    mv "$BACKUP_APP" "$APP_BUNDLE"
  fi
}
trap restore_backup ERR

if [[ -d "$APP_BUNDLE" ]]; then
  mv "$APP_BUNDLE" "$BACKUP_APP"
fi
mv "$STAGING_APP" "$APP_BUNDLE"
rm -rf "$BACKUP_APP"
trap - ERR

echo "Installed: $APP_BUNDLE"

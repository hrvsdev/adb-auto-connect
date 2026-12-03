#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="ADB Auto Connect"
INSTALL_DIR="$HOME/Applications"
APP_BUNDLE="$INSTALL_DIR/$APP_NAME.app"
BUILD_DIR="$SCRIPT_DIR/.build"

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

echo "Assembling $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
cp "$BUILD_DIR/ADBAutoConnect" "$APP_BUNDLE/Contents/MacOS/ADBAutoConnect"
cp "$SCRIPT_DIR/Resources/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
cp "$BUILD_DIR/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"

echo "Ad-hoc code signing..."
codesign --force --deep --sign - --identifier "com.harshvyas.adb-auto-connect" "$APP_BUNDLE"

echo "Installed: $APP_BUNDLE"

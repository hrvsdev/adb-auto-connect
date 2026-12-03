#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="ADB Auto Connect"
INSTALL_DIR="$HOME/Applications"
APP_BUNDLE="$INSTALL_DIR/$APP_NAME.app"

mkdir -p "$INSTALL_DIR"
# Stage in a unique directory on the destination volume so concurrent builds cannot
# collide and the final bundle replacement is atomic on the same filesystem.
STAGE_DIR="$(mktemp -d "$INSTALL_DIR/.adb-auto-connect-stage.XXXXXX")"
STAGING_APP="$STAGE_DIR/$APP_NAME.app"

cleanup() {
  rm -rf "$STAGE_DIR"
}
trap cleanup EXIT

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
  -o "$STAGE_DIR/ADBAutoConnect"

echo "Generating app icon..."
swift "$SCRIPT_DIR/scripts/generate-icon.swift" "$STAGE_DIR/AppIcon.iconset"
iconutil -c icns "$STAGE_DIR/AppIcon.iconset" -o "$STAGE_DIR/AppIcon.icns"

echo "Assembling staging bundle..."
mkdir -p "$STAGING_APP/Contents/MacOS" "$STAGING_APP/Contents/Resources"
cp "$STAGE_DIR/ADBAutoConnect" "$STAGING_APP/Contents/MacOS/ADBAutoConnect"
cp "$SCRIPT_DIR/Resources/Info.plist" "$STAGING_APP/Contents/Info.plist"
cp "$STAGE_DIR/AppIcon.icns" "$STAGING_APP/Contents/Resources/AppIcon.icns"

echo "Ad-hoc code signing and verifying..."
codesign --force --deep --sign - --identifier "com.harshvyas.adb-auto-connect" "$STAGING_APP"
codesign --verify --deep --strict "$STAGING_APP"

echo "Installing atomically to $APP_BUNDLE..."
swift - "$APP_BUNDLE" "$STAGING_APP" <<'SWIFT'
import Foundation
import Darwin

let destPath = CommandLine.arguments[1]
let srcPath = CommandLine.arguments[2]
let destURL = URL(fileURLWithPath: destPath)
let srcURL = URL(fileURLWithPath: srcPath)

// Try atomic POSIX rename first; unlike `mv`, rename(2) never nests src inside an existing
// destination directory and fails with EEXIST/ENOTEMPTY if another installer won the race.
if Darwin.rename(srcPath, destPath) != 0 {
    let err = errno
    if err == EEXIST || err == ENOTEMPTY || err == EISDIR {
        _ = try FileManager.default.replaceItemAt(destURL, withItemAt: srcURL)
    } else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
    }
}
SWIFT

echo "Installed: $APP_BUNDLE"

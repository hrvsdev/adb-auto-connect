#!/usr/bin/env bash
set -euo pipefail

REPO="hrvsdev/adb-auto-connect"
APP_NAME="ADB Auto Connect.app"

VERSION="${1:-}"
if [[ -z "$VERSION" ]]; then
  LATEST_URL="$(curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/${REPO}/releases/latest")"
  TAG="${LATEST_URL##*/}"
else
  TAG="v${VERSION#v}"
fi

if [[ -z "$TAG" || "$TAG" == "latest" ]]; then
  echo "Failed to resolve latest release tag for ${REPO}." >&2
  exit 1
fi

ZIP_NAME="ADBAutoConnect-${TAG}.zip"
DOWNLOAD_URL="https://github.com/${REPO}/releases/download/${TAG}/${ZIP_NAME}"

if [[ -w "/Applications" ]]; then
  INSTALL_DIR="/Applications"
else
  INSTALL_DIR="$HOME/Applications"
  mkdir -p "$INSTALL_DIR"
fi
DEST_APP="$INSTALL_DIR/$APP_NAME"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/adb-auto-connect-install.XXXXXX")"
cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

echo "Downloading ADB Auto Connect (${TAG})..."
curl -fsSL "$DOWNLOAD_URL" -o "$TMP_DIR/$ZIP_NAME"

echo "Extracting..."
ditto -x -k "$TMP_DIR/$ZIP_NAME" "$TMP_DIR"

STAGED_APP="$TMP_DIR/$APP_NAME"
if [[ ! -d "$STAGED_APP" ]]; then
  echo "Archive did not contain ${APP_NAME}." >&2
  exit 1
fi

codesign --verify --deep --strict "$STAGED_APP"

pkill -x ADBAutoConnect 2>/dev/null || true

echo "Installing to $DEST_APP..."
rm -rf "$DEST_APP"
mv "$STAGED_APP" "$DEST_APP"

echo "Launching ADB Auto Connect..."
open "$DEST_APP"

echo "Installed: $DEST_APP"

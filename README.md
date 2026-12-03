# ADB Auto Connect

A lightweight native macOS menu bar app that keeps Android Wireless Debugging connected automatically — without keeping Android Studio open.

## Why

Modern `adb` already supports mDNS auto-connect (`_adb-tls-connect._tcp`) and QR code pairing, but on macOS it needs a persistent background daemon and a quick way to see connection state or re-pair when authorization expires. **ADB Auto Connect** wraps `adb` in a zero-bloat native AppKit menu bar app (~0% CPU, no Xcode project, no external dependencies).

## Features

- **Native macOS menu bar UI (`NSStatusItem` + `NSMenu`)** — custom monochrome Android head template icon (solid when connected, hollow outline when idle, badged on actionable errors) that updates live even while the menu is open.
- **Event-driven device tracking** — streams `host:track-devices-l` directly over `127.0.0.1:5037` with zero polling.
- **Friendly device names & endpoints** — resolves the phone's marketing name (`ro.product.marketname` / vendor props) and verified mDNS `IP:port` asynchronously in the background.
- **Native QR & 6-digit pairing window** — renders a crisp whole-module CoreImage QR code (`WIFI:T:ADB;S:...;P:...;;`) and auto-pairs via mDNS, with a validated 6-digit pairing code tab as fallback.
- **Certificate rejection detection** — watches `adb` stderr for `SSLV3_ALERT_CERTIFICATE_UNKNOWN` (e.g. after Android's 7-day ADB authorization timeout) and surfaces a clear re-pair hint.
- **Launch at Login** — native `SMAppService` integration.

## Requirements

- macOS 13.0+ (Apple Silicon; edit `-target` in `build.sh` for Intel)
- Xcode Command Line Tools (`xcode-select --install`)
- Android SDK Platform-Tools (`adb` at `~/Library/Android/sdk/platform-tools/adb`, `/opt/homebrew/bin/adb`, or `/usr/local/bin/adb`)
- Android 11+ device with **Developer options → Wireless debugging** enabled

> **Tip:** On your Android device, enable **Developer options → Disable adb authorization timeout** so Android doesn't revoke Wireless Debugging trust every 7 days.

## Build & Install

```bash
./build.sh
open ~/Applications/"ADB Auto Connect.app"
```

`build.sh` compiles the Swift sources directly with `swiftc`, generates `AppIcon.icns`, bundles `~/Applications/ADB Auto Connect.app`, and ad-hoc signs it.

On first launch, allow macOS **Local Network** permission if prompted (**System Settings → Privacy & Security → Local Network**) so `adb` can receive mDNS broadcasts.

## Project Layout

```text
Sources/
  App.swift             AppKit entry point, LoginItemManager, PairingWindowController
  ADBProtocol.swift     adb server supervisor, 127.0.0.1:5037 track-devices-l client, metadata resolver
  MenuController.swift  NSStatusItem & live-updating NSMenu controller
  QRPairingView.swift   Native 420pt QR & 6-digit code pairing window
  AndroidIcon.swift     Custom vector monochrome Android head template icons
Resources/
  Info.plist            LSUIElement bundle config & Local Network usage description
scripts/
  generate-icon.swift   CoreGraphics + iconutil AppIcon.icns generator
build.sh                Single-command compile, bundle, sign, and install script
```

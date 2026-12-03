# AGENTS.md

Guide for coding agents working on **ADB Auto Connect**.

## Architecture

- **Pure AppKit menu bar shell + SwiftUI pairing window:**
  - [Sources/App.swift](Sources/App.swift) — `@main` AppKit entry point (`NSApplication.shared` + `AppDelegate`, `LSUIElement = true`, standard Edit/Window menu items so `⌘C`/`⌘V`/`⌘A`/`⌘W` work in `NSTextField`).
  - [Sources/MenuController.swift](Sources/MenuController.swift) — `NSStatusItem` + native `NSMenu` (`NSMenuDelegate`). Uses `NSMenuItem.sectionHeader` on macOS 14+ with a disabled-item fallback for macOS 13.
  - [Sources/ADBProtocol.swift](Sources/ADBProtocol.swift) — Supervises `adb server nodaemon` (attaching peacefully if an `adb` server already listens on `127.0.0.1:5037`), streams `host:track-devices-l` over a raw TCP socket (zero polling), parses stderr for `SSLV3_ALERT_CERTIFICATE_UNKNOWN`, and asynchronously resolves friendly device names and mDNS endpoints off menu tracking.
  - [Sources/QRPairingView.swift](Sources/QRPairingView.swift) — Normal-level 420pt titled window (`NSHostingController`) with **QR Code | Pairing Code** segmented modes, crisp whole-module CoreImage QR rendering (≥4-module quiet zone), strict `host:port` + 6-ASCII-digit validation, and `sessionID`-guarded async lifecycle.
  - [Sources/AndroidIcon.swift](Sources/AndroidIcon.swift) — 18×18pt CoreGraphics vector template `NSImage` (solid connected, hollow idle, badged warning).
  - [scripts/generate-icon.swift](scripts/generate-icon.swift) — Generates `AppIcon.icns` matching the Android head motif.

## Hard Constraints & Gotchas

1. **Command Line Tools `swiftc` build — NO `@State` / SwiftUI macros:**
   - `./build.sh` compiles directly with CLT `swiftc` (no Xcode required). Command Line Tools on newer macOS SDKs do **not** ship `SwiftUIMacros`, so `@State` fails to compile.
   - Keep SwiftUI state in `@MainActor final class ...: ObservableObject` view models (`@ObservedObject`) — never introduce `@State` or `@FocusState`.
   - When adding or renaming Swift files under `Sources/`, update the explicit file list in `build.sh`.
   - Keep the `-target arm64-apple-macos13.0` deployment target and availability-gate macOS 14+ APIs.

2. **Live `NSMenu` updates require `DispatchQueue.main`, NOT `RunLoop.main`:**
   - AppKit switches the main run loop to `NSEventTrackingRunLoopMode` while an `NSMenu` is open, pausing Combine `.receive(on: RunLoop.main)`.
   - Always deliver UI-bound Combine publishers on `DispatchQueue.main`, and sync dynamic `Devices` items in place via `menuWillOpen`/`menuDidClose` so icon and menu update live while open.

3. **mDNS auto-connect & duplicate transport rules:**
   - Do **not** blindly run `adb connect <ip:port>` on an mDNS `_adb-tls-connect._tcp` service that is already connected — `adb` will create a second transport for the same phone and break CLI commands (`more than one device/emulator`).
   - Do **not** show **Disconnect** for mDNS auto-connected transports (`_adb-tls-connect._tcp`): `adb disconnect` only drops the socket temporarily until the next mDNS beacon triggers `ADB_MDNS_AUTO_CONNECT`. Keep **Disconnect** only for direct `host:port` transports (`ADBDevice.canStayDisconnected`).

4. **macOS Local Network privacy:**
   - Ad-hoc re-signing changes the app's CDHash; after rebuilding, macOS may prompt once for **Local Network** permission if `ADB Auto Connect` spawns a fresh `adb` server.

## Build & Verify

```bash
pkill -x ADBAutoConnect || true
./build.sh
open ~/Applications/"ADB Auto Connect.app"
```

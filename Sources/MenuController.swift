import AppKit
import Combine

@MainActor
final class MenuController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let menu: NSMenu
    private let adb: ADBManager
    private let loginItem: LoginItemManager
    private let onOpenPairing: () -> Void
    private let onQuit: () -> Void
    private var cancellables: Set<AnyCancellable> = []

    private var isMenuOpen = false
    private let devicesEndSeparator = NSMenuItem.separator()
    private var pairItem: NSMenuItem!
    private var reconnectItem: NSMenuItem!
    private var restartItem: NSMenuItem!
    private var loginMenuItem: NSMenuItem!

    init(
        adb: ADBManager,
        loginItem: LoginItemManager,
        onOpenPairing: @escaping () -> Void,
        onQuit: @escaping () -> Void
    ) {
        self.adb = adb
        self.loginItem = loginItem
        self.onOpenPairing = onOpenPairing
        self.onQuit = onQuit

        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.menu = NSMenu()
        super.init()

        self.menu.delegate = self
        self.menu.autoenablesItems = false
        setupStaticMenu()
        self.statusItem.menu = self.menu

        // Use DispatchQueue.main (not RunLoop.main) so updates fire even while
        // the NSMenu is open in NSEventTrackingRunLoopMode.
        adb.$devices
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.handleStateChange() }
            .store(in: &cancellables)

        adb.$daemonState
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.handleStateChange() }
            .store(in: &cancellables)

        adb.$certRejectedWarning
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.handleStateChange() }
            .store(in: &cancellables)

        handleStateChange()
    }

    private func handleStateChange() {
        updateStatusButton()
        if isMenuOpen {
            syncDynamicMenuItems()
        }
    }

    // MARK: - Static Menu Skeleton

    private func setupStaticMenu() {
        menu.removeAllItems()
        addSectionHeader("Devices", to: menu)
        menu.addItem(devicesEndSeparator)

        pairItem = NSMenuItem(
            title: "Pair Android Device…",
            action: #selector(handlePair(_:)),
            keyEquivalent: ""
        )
        pairItem.target = self
        menu.addItem(pairItem)

        reconnectItem = NSMenuItem(
            title: "Reconnect Devices",
            action: #selector(handleReconnect(_:)),
            keyEquivalent: ""
        )
        reconnectItem.target = self
        menu.addItem(reconnectItem)

        let troubleshootingItem = NSMenuItem(title: "Troubleshooting", action: nil, keyEquivalent: "")
        let troubleshootingMenu = NSMenu(title: "Troubleshooting")
        troubleshootingMenu.autoenablesItems = false

        restartItem = NSMenuItem(
            title: "Restart ADB Server",
            action: #selector(handleRestartServer(_:)),
            keyEquivalent: ""
        )
        restartItem.target = self
        troubleshootingMenu.addItem(restartItem)

        troubleshootingItem.submenu = troubleshootingMenu
        menu.addItem(troubleshootingItem)

        menu.addItem(.separator())

        loginMenuItem = NSMenuItem(
            title: "Launch at Login",
            action: #selector(handleToggleLoginItem(_:)),
            keyEquivalent: ""
        )
        loginMenuItem.target = self
        menu.addItem(loginMenuItem)

        let quitItem = NSMenuItem(
            title: "Quit ADB Auto Connect",
            action: #selector(handleQuit(_:)),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)
    }

    // MARK: - Status Bar Button

    private func updateStatusButton() {
        guard let button = statusItem.button else { return }

        let style: AndroidMenuIconStyle

        switch adb.daemonState {
        case .missingExecutable, .error:
            style = .warning
        case .starting:
            style = .idle
        case .running:
            if adb.certRejectedWarning {
                style = .warning
            } else if adb.connectedCount > 0 {
                style = .connected
            } else {
                style = .idle
            }
        }

        let image = AndroidIcon.menuBarImage(style: style)
        image.accessibilityDescription = "ADB Auto Connect"

        button.image = image
        button.imagePosition = .imageOnly
        button.appearsDisabled = false

        let description = statusAccessibilityDescription()
        button.toolTip = "ADB Auto Connect — \(description)"
        button.setAccessibilityLabel("ADB Auto Connect")
        button.setAccessibilityValue(description)
    }

    private func statusAccessibilityDescription() -> String {
        switch adb.daemonState {
        case .starting:
            return "Starting ADB"
        case .missingExecutable:
            return "ADB executable missing"
        case .error(let msg):
            return msg
        case .running:
            let total = adb.connectedCount
            if total == 0 {
                return adb.certRejectedWarning
                    ? "Pairing rejected, re-pair required"
                    : "No devices connected"
            }
            let wireless = adb.wirelessConnectedCount
            let deviceWord = total == 1 ? "device" : "devices"
            let base: String
            if wireless > 0 {
                base = "\(total) \(deviceWord) connected, \(wireless) wireless"
            } else {
                base = "\(total) \(deviceWord) connected"
            }
            if adb.certRejectedWarning {
                return "\(base); wireless pairing rejected"
            }
            return base
        }
    }

    // MARK: - NSMenuDelegate

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        isMenuOpen = true
        loginItem.refresh()
        syncDynamicMenuItems()
    }

    func menuDidClose(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        isMenuOpen = false
    }

    private func syncDynamicMenuItems() {
        pairItem.isEnabled = (adb.daemonState != .missingExecutable)
        reconnectItem.isEnabled = (adb.daemonState == .running)
        restartItem.isEnabled = (adb.daemonState != .missingExecutable)

        if loginItem.requiresApproval {
            loginMenuItem.title = "Launch at Login (Approval Required…)"
            loginMenuItem.state = .off
        } else {
            loginMenuItem.title = "Launch at Login"
            loginMenuItem.state = loginItem.isEnabled ? .on : .off
        }

        let endIdx = menu.index(of: devicesEndSeparator)
        guard endIdx >= 1 else { return }

        let existingDynamic: [NSMenuItem] = endIdx > 1
            ? Array(menu.items[1..<endIdx])
            : []

        let snapshot = adb.devices
        let showingPureDevicesList = isShowingDevicesList(snapshot) && !adb.certRejectedWarning

        // Fast path: same device serials in same order (and no cert warning appended) ->
        // update titles & submenus in place without disrupting hover/submenu tracking.
        if showingPureDevicesList {
            let existingSerials = existingDynamic.compactMap { $0.representedObject as? String }
            let newSerials = snapshot.map(\.serial)
            if existingSerials.count == existingDynamic.count && existingSerials == newSerials {
                for (item, device) in zip(existingDynamic, snapshot) {
                    if item.title != device.menuTitle {
                        item.title = device.menuTitle
                    }
                    if let sub = item.submenu {
                        populateDeviceSubmenu(sub, for: device)
                    }
                }
                return
            }
        }

        // Replace dynamic items between Devices header (index 0) and devicesEndSeparator.
        for idx in stride(from: endIdx - 1, through: 1, by: -1) {
            menu.removeItem(at: idx)
        }

        let newItems = buildDynamicDeviceItems(snapshot)
        for (offset, item) in newItems.enumerated() {
            menu.insertItem(item, at: 1 + offset)
        }
    }

    private func isShowingDevicesList(_ snapshot: [ADBDevice]) -> Bool {
        switch adb.daemonState {
        case .missingExecutable, .error:
            return false
        case .starting where snapshot.isEmpty:
            return false
        default:
            return !snapshot.isEmpty
        }
    }

    private func buildDynamicDeviceItems(_ snapshot: [ADBDevice]) -> [NSMenuItem] {
        switch adb.daemonState {
        case .missingExecutable:
            return [disabledInfoItem("ADB executable missing")]
        case .error(let msg):
            return [disabledInfoItem(msg)]
        case .starting where snapshot.isEmpty:
            return [disabledInfoItem("Starting ADB…")]
        default:
            var items: [NSMenuItem]
            if snapshot.isEmpty {
                items = [disabledInfoItem("No devices connected")]
            } else {
                items = snapshot.map(makeDeviceItem(_:))
            }
            if adb.certRejectedWarning {
                items.append(disabledInfoItem("Wireless pairing rejected — pair again below"))
            }
            return items
        }
    }

    private func addSectionHeader(_ title: String, to targetMenu: NSMenu) {
        if #available(macOS 14.0, *) {
            targetMenu.addItem(.sectionHeader(title: title))
        } else {
            targetMenu.addItem(disabledInfoItem(title))
        }
    }

    private func disabledInfoItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func makeDeviceItem(_ device: ADBDevice) -> NSMenuItem {
        let item = NSMenuItem(title: device.menuTitle, action: nil, keyEquivalent: "")
        item.representedObject = device.serial
        let submenu = NSMenu(title: device.displayName)
        submenu.autoenablesItems = false
        populateDeviceSubmenu(submenu, for: device)
        item.submenu = submenu
        return item
    }

    private func populateDeviceSubmenu(_ submenu: NSMenu, for device: ADBDevice) {
        submenu.removeAllItems()

        if let endpoint = device.resolvedEndpoint {
            submenu.addItem(disabledInfoItem(endpoint))
            submenu.addItem(.separator())

            let copyAddressItem = NSMenuItem(
                title: "Copy Address",
                action: #selector(handleCopyString(_:)),
                keyEquivalent: ""
            )
            copyAddressItem.target = self
            copyAddressItem.representedObject = endpoint
            submenu.addItem(copyAddressItem)
        }

        let copyIDItem = NSMenuItem(
            title: "Copy ADB Identifier",
            action: #selector(handleCopyString(_:)),
            keyEquivalent: ""
        )
        copyIDItem.target = self
        copyIDItem.representedObject = device.serial
        submenu.addItem(copyIDItem)

        if device.canStayDisconnected {
            submenu.addItem(.separator())
            let disconnectItem = NSMenuItem(
                title: "Disconnect",
                action: #selector(handleDisconnect(_:)),
                keyEquivalent: ""
            )
            disconnectItem.target = self
            disconnectItem.representedObject = device.serial
            submenu.addItem(disconnectItem)
        }
    }

    // MARK: - Actions

    @objc private func handlePair(_ sender: Any?) {
        onOpenPairing()
    }

    @objc private func handleReconnect(_ sender: Any?) {
        adb.reconnectDevices()
    }

    @objc private func handleRestartServer(_ sender: Any?) {
        adb.restartServer()
    }

    @objc private func handleToggleLoginItem(_ sender: Any?) {
        loginItem.toggleOrApprove()
    }

    @objc private func handleCopyString(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    @objc private func handleDisconnect(_ sender: NSMenuItem) {
        guard let serial = sender.representedObject as? String else { return }
        adb.disconnect(serial: serial)
    }

    @objc private func handleQuit(_ sender: Any?) {
        onQuit()
    }
}

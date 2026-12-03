import SwiftUI
import AppKit
import Darwin
import ServiceManagement
import Combine

@MainActor
final class LoginItemManager: ObservableObject {
    @Published var status: SMAppService.Status = .notRegistered

    var isEnabled: Bool {
        status == .enabled
    }

    var requiresApproval: Bool {
        status == .requiresApproval
    }

    init() {
        refresh()
    }

    func refresh() {
        status = SMAppService.mainApp.status
    }

    func toggleOrApprove() {
        refresh()
        if status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
            return
        }

        do {
            if status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            NSLog("ADB Auto Connect: SMAppService error: \(error.localizedDescription)")
        }

        refresh()
        if status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
        }
    }
}

@MainActor
final class PairingWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var viewModel: QRPairingViewModel?

    func show(adb: ADBManager) {
        if let existing = window {
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let vm = QRPairingViewModel(adb: adb)
        self.viewModel = vm

        let hosting = NSHostingController(rootView: QRPairingView(vm: vm, onClose: { [weak self] in
            self?.close()
        }))
        hosting.sizingOptions = [.preferredContentSize]

        let win = NSWindow(contentViewController: hosting)
        win.title = "Pair Android Device"
        win.styleMask = [.titled, .closable]
        win.isReleasedWhenClosed = false
        win.level = .normal
        win.center()
        win.delegate = self

        self.window = win
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    func close() {
        viewModel?.invalidateSession()
        window?.close()
        window = nil
        viewModel = nil
    }

    func windowWillClose(_ notification: Notification) {
        viewModel?.invalidateSession()
        window = nil
        viewModel = nil
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let adb = ADBManager()
    private let loginItem = LoginItemManager()
    private let pairingWindow = PairingWindowController()
    private var menuController: MenuController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Darwin.signal(SIGPIPE, SIG_IGN)
        NSApp.setActivationPolicy(.accessory)
        setupMainMenuForShortcuts()

        adb.start()

        menuController = MenuController(
            adb: adb,
            loginItem: loginItem,
            onOpenPairing: { [weak self] in
                guard let self else { return }
                self.pairingWindow.show(adb: self.adb)
            },
            onQuit: { [weak self] in
                self?.adb.shutdown()
                NSApp.terminate(nil)
            }
        )
    }

    func applicationWillTerminate(_ notification: Notification) {
        pairingWindow.close()
        adb.shutdown()
    }

    // Enables standard Cmd+C / Cmd+V / Cmd+A / Cmd+X / Cmd+W in the Pairing Code text fields.
    private func setupMainMenuForShortcuts() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit ADB Auto Connect", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
    }
}

@main
@MainActor
enum ADBAutoConnectMain {
    private static let delegate = AppDelegate()

    static func main() {
        let app = NSApplication.shared
        app.delegate = delegate
        app.run()
    }
}

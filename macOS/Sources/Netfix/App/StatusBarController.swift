import AppKit
import Combine
import SwiftUI

/// The Netfix icon in the menu bar, shown while "Keep running in the menu bar" is on.
///
/// Built with AppKit's `NSStatusItem` rather than SwiftUI's `MenuBarExtra`: the SwiftUI version made
/// the whole app re-evaluate continuously and pinned the CPU, which matters for an app meant to sit
/// in the background all day.
@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    static let shared = StatusBarController()

    private var item: NSStatusItem?
    private var cancellables: Set<AnyCancellable> = []
    /// Set by the app once its state exists.
    weak var state: AppState?

    /// Shows or hides the icon to match the setting, now and whenever it changes.
    func start() {
        Preferences.shared.$keepInMenuBar
            .removeDuplicates()
            .sink { [weak self] on in self?.setVisible(on) }
            .store(in: &cancellables)
    }

    /// Adds or removes the menu bar icon.
    private func setVisible(_ visible: Bool) {
        if visible, item == nil {
            // macOS adds new icons on the left, which on a full menu bar puts them behind the notch, where
            // they can't be seen. Until the user ⌘-drags it somewhere, start near the clock instead.
            let positionKey = "NSStatusItem Preferred Position Netfix"
            if UserDefaults.standard.object(forKey: positionKey) == nil {
                UserDefaults.standard.set(200.0, forKey: positionKey)
            }
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            // Keeps the spot the user ⌘-drags the icon to.
            item.autosaveName = "Netfix"
            item.button?.image = NSImage(systemSymbolName: "stethoscope", accessibilityDescription: "Netfix")
            let menu = NSMenu()
            menu.delegate = self
            item.menu = menu
            self.item = item
        } else if !visible, let item {
            NSStatusBar.system.removeStatusItem(item)
            self.item = nil
        }
    }

    /// Rebuilds the menu each time it opens, so the status line and switches are current.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let state else { return }

        let status = NSMenuItem(title: state.connectivity.description, action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        menu.addItem(.separator())
        menu.addItem(entry("Open Netfix", #selector(openNetfix)))
        let check = entry("Check My Device", #selector(checkDevice))
        check.isEnabled = !state.isCheckingUp
        menu.addItem(check)
        let notify = entry("Notify me when my connection becomes unstable", #selector(toggleNotifications))
        notify.state = state.watcher.enabled ? .on : .off
        menu.addItem(notify)
        let report = entry("Create a diagnostic report", #selector(createReport))
        report.isEnabled = !state.isMakingReport
        menu.addItem(report)
        let full = entry("Create a report with full Wi‑Fi diagnostics", #selector(createFullReport))
        full.isEnabled = !state.isMakingReport
        full.isAlternate = true
        full.keyEquivalentModifierMask = .option
        menu.addItem(full)
        menu.addItem(.separator())
        menu.addItem(entry("Settings…", #selector(openSettings)))
        menu.addItem(entry("Quit Netfix", #selector(quit), key: "q"))
    }

    /// A menu item that calls back into this controller.
    private func entry(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    /// Menu: Open Netfix.
    @objc private func openNetfix() { WindowPresence.showMainWindow() }

    /// Menu: Check My Device (runs the checkup and shows the window).
    @objc private func checkDevice() {
        state?.screen = .checkup
        state?.runCheckup()
        WindowPresence.showMainWindow()
    }

    /// Menu: turns unstable-connection notifications on or off.
    @objc private func toggleNotifications() { state?.watcher.enabled.toggle() }

    /// Menu: Create a diagnostic report.
    @objc private func createReport() { state?.createDiagnosticReport() }
    @objc private func createFullReport() { state?.createDiagnosticReport(full: true) }

    /// Menu: Settings… (opens the Settings tab).
    @objc private func openSettings() {
        state?.screen = .settings
        WindowPresence.showMainWindow()
    }

    /// Menu: Quit Netfix.
    @objc private func quit() { NSApp.terminate(nil) }
}

/// Remembers SwiftUI's "open window" action so AppKit code (the menu bar) can bring the window back
/// after it was closed.
struct WindowOpenerCapture: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Color.clear.onAppear { WindowPresence.opener = openWindow }
    }
}

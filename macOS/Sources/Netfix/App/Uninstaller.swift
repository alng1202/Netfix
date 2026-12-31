import AppKit
import ServiceManagement
import UserNotifications
import NetfixCLIKit

/// Settings → General → Uninstall Netfix: removes the app and everything it keeps on the Mac, since dragging an
/// app to the Trash leaves its settings and saved data behind. Diagnostic reports on the Desktop are the user's
/// own files and stay.
enum Uninstaller {
    /// Uninstalling needs the app bundle; a developer build has nothing installed to remove.
    static var isAvailable: Bool { Bundle.main.bundleIdentifier != nil }

    /// Everything Netfix (or macOS on its behalf) may keep in the user's Library, besides the settings file
    /// removed through `defaults delete`. Pure, unit-tested.
    static func leftovers(bundleID: String, library: URL) -> [URL] {
        ["Preferences/\(bundleID).plist",
         "Application Support/Netfix",
         "Application Support/\(bundleID)",
         "Caches/\(bundleID)",
         "HTTPStorages/\(bundleID)",
         "HTTPStorages/\(bundleID).binarycookies",
         "Saved Application State/\(bundleID).savedState",
         "WebKit/\(bundleID)"].map { library.appendingPathComponent($0) }
    }

    /// Where the installer puts the `netfix` command.
    static let commandPath = "/usr/local/bin/netfix"

    /// The `netfix` command line's reports (`~/Netfix/txt`, `~/Netfix/json`) are the user's, so uninstalling moves
    /// them to `~/Documents/Netfix Reports/` instead of deleting them, then removes `~/Netfix` if nothing else is in it.
    static func keepCommandLineReports(home: URL) {
        let fm = FileManager.default
        let source = home.appendingPathComponent("Netfix")
        let destination = home.appendingPathComponent("Documents/Netfix Reports")
        for folder in ["txt", "json"] {
            let from = source.appendingPathComponent(folder)
            guard let names = try? fm.contentsOfDirectory(atPath: from.path), !names.isEmpty else { continue }
            let to = destination.appendingPathComponent(folder)
            try? fm.createDirectory(at: to, withIntermediateDirectories: true)
            for name in names where !fm.fileExists(atPath: to.appendingPathComponent(name).path) {
                try? fm.moveItem(at: from.appendingPathComponent(name), to: to.appendingPathComponent(name))
            }
            // Remove the folder only once it's empty: a report that couldn't be moved stays where it was.
            if (try? fm.contentsOfDirectory(atPath: from.path))?.filter({ $0 != ".DS_Store" }).isEmpty ?? false {
                try? fm.removeItem(at: from)
            }
        }
        let left = (try? fm.contentsOfDirectory(atPath: source.path))?.filter { $0 != ".DS_Store" } ?? []
        if left.isEmpty { try? fm.removeItem(at: source) }
    }

    /// Asks first, then uninstalls and quits.
    @MainActor static func confirmAndUninstall() {
        guard isAvailable else { return }
        let alert = NSAlert()
        alert.messageText = "Uninstall Netfix?"
        alert.informativeText = "Netfix, its settings and the speeds it saved will be removed from this Mac, and it will stop opening at login. Diagnostic reports on your Desktop stay, and netfix reports move to Documents › Netfix Reports."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Uninstall")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        uninstall()
    }

    /// Stops opening at login, clears notifications, resets the permissions macOS gave Netfix, moves the app to
    /// the Trash, and quits. The settings file is deleted once Netfix has quit, because macOS writes window
    /// positions to it on the way out.
    @MainActor private static func uninstall() {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        try? SMAppService.mainApp.unregister()
        let center = UNUserNotificationCenter.current()
        center.removeAllDeliveredNotifications()
        center.removeAllPendingNotificationRequests()
        UserDefaults.standard.removePersistentDomain(forName: bundleID)

        let home = FileManager.default.homeDirectoryForCurrentUser
        keepCommandLineReports(home: home)
        // The `netfix` command (installed by the installer). /usr/local/bin usually belongs to the system, so this
        // can fail; the command left behind then just says Netfix isn't installed.
        if let wrapper = try? String(contentsOfFile: commandPath, encoding: .utf8), wrapper.contains("NETFIX_CLI=1") {
            try? FileManager.default.removeItem(atPath: commandPath)
        }

        // Password-free Wi‑Fi diagnostics (installer): its sudoers rule allows removing itself without a password.
        PasswordFreeWiFiDiagnostics.uninstall()

        let library = home.appendingPathComponent("Library")
        let paths = leftovers(bundleID: bundleID, library: library).map { "'\($0.path.replacingOccurrences(of: "'", with: "'\\''"))'" }
        let pid = ProcessInfo.processInfo.processIdentifier
        let script = """
            while kill -0 \(pid) 2>/dev/null; do sleep 0.2; done
            /usr/bin/defaults delete \(bundleID) 2>/dev/null
            /bin/rm -rf \(paths.joined(separator: " "))
            /usr/bin/tccutil reset All \(bundleID) >/dev/null 2>&1
            """
        let cleanup = Process()
        cleanup.executableURL = URL(fileURLWithPath: "/bin/sh")
        cleanup.arguments = ["-c", script]
        try? cleanup.run()

        NSWorkspace.shared.recycle([Bundle.main.bundleURL]) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }
}

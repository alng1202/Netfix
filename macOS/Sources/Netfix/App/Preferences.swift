import AppKit
import ServiceManagement
import SwiftUI

/// The user's settings: theme, accent color, opening at login, and running in the menu bar.
/// Saved in UserDefaults, except "open at login", which macOS itself keeps (`SMAppService`).
@MainActor
final class Preferences: ObservableObject {
    static let shared = Preferences()

    enum Appearance: String, CaseIterable, Identifiable {
        case system, light, dark
        var id: String { rawValue }
        var label: String {
            switch self {
            case .system: "Match my Mac"
            case .light: "Light"
            case .dark: "Dark"
            }
        }
        var nsAppearance: NSAppearance? {
            switch self {
            case .system: nil
            case .light: NSAppearance(named: .aqua)
            case .dark: NSAppearance(named: .darkAqua)
            }
        }
    }

    enum Accent: String, CaseIterable, Identifiable {
        case system, blue, purple, pink, red, orange, green, teal, graphite
        var id: String { rawValue }
        var label: String { self == .system ? "Match my Mac" : rawValue.capitalized }
        var color: Color {
            switch self {
            case .system: .accentColor
            case .blue: .blue
            case .purple: .purple
            case .pink: .pink
            case .red: .red
            case .orange: .orange
            case .green: .green
            case .teal: .teal
            case .graphite: .gray
            }
        }
    }

    private enum Key {
        static let appearance = "appearance", accent = "accent"
        static let menuBar = "keepInMenuBar", startHidden = "startHiddenInMenuBar"
        static let moreDetails = "showMoreDetails"
        static let extraChecks = "extraChecks"
        static let fixAutomatically = "fixAutomatically"
    }

    /// Checks that aren't in Check My Device unless the user adds them ("More options").
    enum ExtraCheck: String, CaseIterable, Identifiable {
        case clearBrowserData, connectionTest
        var id: String { rawValue }
        var title: String {
            switch self {
            case .clearBrowserData: "Clear cookies and cache in your browsers"
            case .connectionTest: "Connection test"
            }
        }
        /// Shown under the checkbox while it's ticked: what to do before running Check My Device.
        var beforeRunning: String? {
            switch self {
            case .clearBrowserData: "Save anything you're working on in your browser first, like a form or an email you're writing. When you click Clear cookies and cache (or Fix all), the browser closes and you're signed out of websites."
            case .connectionTest: nil
            }
        }
        var detail: String {
            switch self {
            case .clearBrowserData: "Websites load their newest version instead of an old copy. Signs you out of websites; saved passwords, bookmarks and history stay. The browser closes and reopens."
            case .connectionTest: "Watches your connection for a minute after the check to see if it stays smooth."
            }
        }
    }

    @Published var appearance: Appearance {
        didSet { UserDefaults.standard.set(appearance.rawValue, forKey: Key.appearance); applyAppearance() }
    }
    @Published var accent: Accent {
        didSet { UserDefaults.standard.set(accent.rawValue, forKey: Key.accent) }
    }
    /// Keep running with an icon in the menu bar when the window is closed, so unstable-connection
    /// notifications keep working in the background.
    @Published var keepInMenuBar: Bool {
        didSet {
            UserDefaults.standard.set(keepInMenuBar, forKey: Key.menuBar)
            if !keepInMenuBar { startHidden = false; WindowPresence.showDockIcon() }
        }
    }
    /// Start with no window, just the menu bar icon (useful with "Open at login").
    @Published var startHidden: Bool {
        didSet { UserDefaults.standard.set(startHidden, forKey: Key.startHidden) }
    }
    /// "More details": shows the hidden technical features (the Network Details button and the
    /// "Technical details" on each problem) for people who want them. Off by default.
    @Published var showMoreDetails: Bool {
        didSet { UserDefaults.standard.set(showMoreDetails, forKey: Key.moreDetails) }
    }
    /// Extra checks the user added to Check My Device (off by default).
    @Published var extraChecks: Set<ExtraCheck> {
        didSet { UserDefaults.standard.set(extraChecks.map(\.rawValue).sorted(), forKey: Key.extraChecks) }
    }
    /// "Fix problems automatically": scans run the safe fixes (`Fix.runsAutomatically`) without waiting for a
    /// click. Off by default; fixes that need a password or could lose work still wait for the user.
    @Published var fixAutomatically: Bool {
        didSet { UserDefaults.standard.set(fixAutomatically, forKey: Key.fixAutomatically) }
    }
    /// Whether macOS will open Netfix at login. Read back from macOS so it matches System Settings.
    @Published private(set) var launchAtLogin = false
    @Published private(set) var launchAtLoginNeedsApproval = false
    @Published private(set) var launchAtLoginError: String?

    /// Opening at login needs the app bundle; a bare `swift run` binary can't be registered.
    var canLaunchAtLogin: Bool { Bundle.main.bundleIdentifier != nil }

    /// Loads the saved settings; defaults are Match my Mac, keep in the menu bar on, start hidden off.
    private init() {
        let defaults = UserDefaults.standard
        appearance = Appearance(rawValue: defaults.string(forKey: Key.appearance) ?? "") ?? .system
        accent = Accent(rawValue: defaults.string(forKey: Key.accent) ?? "") ?? .system
        keepInMenuBar = defaults.object(forKey: Key.menuBar) as? Bool ?? true
        startHidden = defaults.bool(forKey: Key.startHidden)
        showMoreDetails = defaults.bool(forKey: Key.moreDetails)
        extraChecks = Set((defaults.stringArray(forKey: Key.extraChecks) ?? []).compactMap(ExtraCheck.init))
        fixAutomatically = defaults.bool(forKey: Key.fixAutomatically)
        refreshLaunchAtLogin()
    }

    /// Applies the theme to every window, menu and dialog.
    func applyAppearance() {
        NSApp?.appearance = appearance.nsAppearance
    }

    /// Adds or removes Netfix from the apps that open at login (System Settings → General → Login Items).
    func setLaunchAtLogin(_ on: Bool) {
        guard canLaunchAtLogin else { return }
        launchAtLoginError = nil
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            launchAtLoginError = "macOS didn't allow it: \(error.localizedDescription)"
        }
        refreshLaunchAtLogin()
    }

    /// Reads back from macOS whether Netfix opens at login, and whether it still needs approval.
    func refreshLaunchAtLogin() {
        guard canLaunchAtLogin else { return }
        let status = SMAppService.mainApp.status
        launchAtLogin = status == .enabled || status == .requiresApproval
        launchAtLoginNeedsApproval = status == .requiresApproval
    }

    /// Opens System Settings → General → Login Items, where the user approves or removes Netfix.
    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

/// Shows or hides the Dock icon: with "keep in menu bar" on, closing the window leaves only the menu bar icon.
@MainActor
enum WindowPresence {
    /// Shows Netfix in the Dock and the app switcher.
    static func showDockIcon() {
        NSApp?.setActivationPolicy(.regular)
    }

    /// Hides Netfix from the Dock, leaving only the menu bar icon.
    static func hideDockIcon() {
        NSApp?.setActivationPolicy(.accessory)
    }

    /// SwiftUI's "open window" action, captured from the main window when it first appears.
    static var opener: OpenWindowAction?

    /// Brings the main window back (or reopens it) and puts the Dock icon back.
    static func showMainWindow() {
        showDockIcon()
        if let window = NSApp.windows.first(where: { $0.canBecomeMain && $0.isVisible }) {
            window.makeKeyAndOrderFront(nil)
        } else {
            opener?(id: NetfixApp.mainWindowID)
        }
        NSApp.activate(ignoringOtherApps: true)
    }
}

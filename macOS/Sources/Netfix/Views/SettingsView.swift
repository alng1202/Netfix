import SwiftUI

/// Settings, in tabs: General (startup and the menu bar), Appearance, Notifications, and About.
/// Opened from the gear button and in the Settings window (⌘,).
struct SettingsView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case general = "General", appearance = "Appearance", notifications = "Notifications", about = "About"
        var id: String { rawValue }
        var symbol: String {
            switch self {
            case .general: "gearshape"
            case .appearance: "paintpalette"
            case .notifications: "bell.badge"
            case .about: "info.circle"
            }
        }
        var color: Color {
            switch self {
            case .general: .gray
            case .appearance: .pink
            case .notifications: .red
            case .about: .blue
            }
        }
    }

    @EnvironmentObject private var prefs: Preferences
    @EnvironmentObject private var state: AppState
    @Namespace private var tabHighlight

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                ForEach(Tab.allCases) { tab in
                    Button {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { state.settingsTab = tab }
                    } label: {
                        VStack(spacing: 6) {
                            IconBadge(symbol: tab.symbol, color: tab.color, size: 30)
                            Text(tab.rawValue).font(.callout.weight(state.settingsTab == tab ? .semibold : .regular))
                        }
                        .frame(width: 104, height: 70)
                        .background {
                            if state.settingsTab == tab {
                                RoundedRectangle(cornerRadius: 12).fill(.quaternary)
                                    .matchedGeometryEffect(id: "tab", in: tabHighlight)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PressableStyle())
                }
            }
            .padding(.vertical, 12)

            Group {
                switch state.settingsTab {
                case .general: GeneralSettings()
                case .appearance: AppearanceSettings()
                case .notifications: NotificationSettings(watcher: state.watcher)
                case .about: AboutSettings()
                }
            }
            .id(state.settingsTab)
            .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
        .frame(maxWidth: 680)
        .frame(maxWidth: .infinity)
        .navigationTitle("Settings")
        .onAppear { prefs.refreshLaunchAtLogin() }
    }
}

/// Opening at login, running in the menu bar, and showing the hidden technical features.
private struct GeneralSettings: View {
    @EnvironmentObject private var prefs: Preferences
    @EnvironmentObject private var state: AppState

    var body: some View {
        Form {
            Section {
                Toggle("Open Netfix when I log in", isOn: Binding(get: { prefs.launchAtLogin },
                                                                  set: { prefs.setLaunchAtLogin($0) }))
                    .disabled(!prefs.canLaunchAtLogin)
                if !prefs.canLaunchAtLogin {
                    Text("Only available in the Netfix app (build/Netfix.app), not a developer build.")
                        .font(.caption).foregroundStyle(.secondary)
                } else if prefs.launchAtLoginNeedsApproval {
                    HStack(spacing: 6) {
                        Text("macOS needs your OK in Login Items first.").font(.callout).foregroundStyle(.orange)
                        Button("Open Login Items settings") { prefs.openLoginItemsSettings() }.buttonStyle(.link)
                    }
                }
                if let error = prefs.launchAtLoginError {
                    Text(error).font(.callout).foregroundStyle(.orange)
                }
            } header: {
                Text("Startup")
            }

            Section {
                Toggle("Keep running in the menu bar when I close the window", isOn: $prefs.keepInMenuBar)
                Toggle("Start in the menu bar without opening the window", isOn: $prefs.startHidden)
                    .disabled(!prefs.keepInMenuBar)
            } header: {
                Text("Running in the background")
            } footer: {
                Text("In the menu bar, Netfix keeps watching your connection and can still notify you. Click the menu bar icon to open it again or to quit.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                Toggle("Fix problems automatically", isOn: $prefs.fixAutomatically)
            } header: {
                Text("Fixes")
            } footer: {
                Text("Netfix fixes these by itself as soon as it finds them: turning Wi‑Fi or Bluetooth on, restarting Wi‑Fi, waking screens, resuming a paused printer, and switching back to your speaker and microphone for calls. Nothing that interrupts sound or Wi‑Fi happens during a call. Fixes that need your password, close an app or could lose your work still wait for your click.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                Toggle("Show more details", isOn: Binding(get: { prefs.showMoreDetails }, set: { on in
                    prefs.showMoreDetails = on
                    if !on, state.screen == .dashboard { state.screen = .settings }
                }))
            } header: {
                Text("More details")
            } footer: {
                Text("Adds a Network Details button and a “Technical details” section to each problem.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                Button("Uninstall Netfix…") { Uninstaller.confirmAndUninstall() }
                    .disabled(!Uninstaller.isAvailable)
            } header: {
                Text("Saved data")
            } footer: {
                Text("Uninstall Netfix removes the app and everything it saved on this Mac.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

/// Theme (light/dark) and accent color.
private struct AppearanceSettings: View {
    @EnvironmentObject private var prefs: Preferences

    var body: some View {
        Form {
            Section("Theme") {
                Picker("Theme", selection: $prefs.appearance) {
                    ForEach(Preferences.Appearance.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            Section("Accent color") {
                HStack(spacing: 12) {
                    ForEach(Preferences.Accent.allCases) { accent in
                        AccentSwatch(accent: accent, selected: prefs.accent == accent) { prefs.accent = accent }
                    }
                }
                Text("Used for the main buttons and highlights. “Match my Mac” follows System Settings → Appearance.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

/// Unstable-connection alerts.
private struct NotificationSettings: View {
    @ObservedObject var watcher: ConnectionWatcher

    var body: some View {
        Form {
            Section {
                NotificationToggle(watcher: watcher)
                Toggle("Also tell me when it's stable again", isOn: $watcher.notifyRecovery)
                    .disabled(!watcher.enabled)
                Toggle("Play a sound", isOn: $watcher.playSound)
                    .disabled(!watcher.enabled)
                Button("Send a test notification") { watcher.sendTestNotification() }
            } header: {
                Text("Unstable connection alerts")
            } footer: {
                Text("While Netfix is open or in the menu bar, it checks your connection to the router every 5 seconds. If 3 checks fail within 2 minutes, it tells you. At most one alert every 15 minutes. It never changes anything.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Toggle("When my connection drops, find out why", isOn: $watcher.checkDrops)
                    .disabled(!watcher.enabled)
                Toggle("Restart Wi‑Fi by itself when that fixes it", isOn: $watcher.autoRestartWiFi)
                    .disabled(!watcher.enabled || !watcher.checkDrops)
            } header: {
                Text("Dropped connection")
            } footer: {
                Text("If your connection drops and doesn't come back within 20 seconds, Netfix checks your Wi‑Fi and router and tells you what's wrong. Click the button on the alert to fix it. Restarting Wi‑Fi by itself (also on with “Fix problems automatically”) never happens during a call. At most one alert every 10 minutes.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

/// What Netfix is, and what it does and doesn't do with the user's data.
private struct AboutSettings: View {
    private var version: String {
        let info = Bundle.main.infoDictionary
        return (info?["CFBundleShortVersionString"] as? String).map { "Version \($0)" } ?? "Developer build"
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 16) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .frame(width: 72, height: 72)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Netfix").font(.system(.title, design: .rounded).weight(.bold))
                        Text(version).foregroundStyle(.secondary)
                    }
                }
                Text("Finds out why your internet or your device isn't working properly, and fixes it.")
            }
            Section("Privacy") {
                Label("No AI model, and nothing about you is sent anywhere.", systemImage: "hand.raised")
                Label("Wi‑Fi, cable and router checks work offline.", systemImage: "wifi")
                Label("Nothing on your device changes until you click a fix.", systemImage: "checkmark.shield")
            }
        }
        .formStyle(.grouped)
    }
}

private struct AccentSwatch: View {
    let accent: Preferences.Accent
    let selected: Bool
    let choose: () -> Void

    var body: some View {
        Button(action: choose) {
            Circle()
                .fill(accent == .system
                      ? AnyShapeStyle(AngularGradient(colors: [.red, .orange, .yellow, .green, .blue, .purple, .red], center: .center))
                      : AnyShapeStyle(accent.color))
                .frame(width: 22, height: 22)
                .overlay(Circle().strokeBorder(.primary.opacity(selected ? 0.9 : 0), lineWidth: 2).padding(-4))
        }
        .buttonStyle(.plain)
        .help(accent.label)
        .accessibilityLabel(accent.label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The unstable-connection notification switch, with a way out when macOS has notifications turned off.
struct NotificationToggle: View {
    @ObservedObject var watcher: ConnectionWatcher

    var body: some View {
        Toggle("Notify me when my connection becomes unstable", isOn: $watcher.enabled)
        if watcher.enabled, watcher.notificationsDenied {
            HStack(spacing: 6) {
                Text("Notifications are turned off for Netfix.").font(.callout).foregroundStyle(.orange)
                Button("Open Notification settings") { watcher.openNotificationSettings() }.buttonStyle(.link)
            }
        }
    }
}

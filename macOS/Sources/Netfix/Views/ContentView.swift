import SwiftUI

enum Screen: String, CaseIterable, Identifiable {
    case checkup = "Check My Device"
    /// Quicker scans of just one thing, opened from the start screen (no toolbar button).
    case customScans = "Custom Scans"
    case dashboard = "Network Details"
    case settings = "Settings"

    var id: String { rawValue }

    /// Screens with a toolbar button (besides Check My Device). Network Details only appears with Settings → General → More details on.
    @MainActor
    static func visible(moreDetails: Bool) -> [Screen] {
        allCases.filter { $0 != .customScans && ($0 != .dashboard || moreDetails) }
    }

    /// Badge color (used in Settings).
    var color: Color {
        switch self {
        case .checkup, .customScans: .blue
        case .dashboard: .orange
        case .settings: .gray
        }
    }

    var symbol: String {
        switch self {
        case .checkup: "stethoscope"
        case .customScans: "slider.horizontal.3"
        case .dashboard: "square.grid.2x2"
        case .settings: "gearshape"
        }
    }
}

/// One window, no sidebar: Check My Device fills it. Settings (and, with More details on, Network Details)
/// open from toolbar buttons, with a back button to return.
struct ContentView: View {
    @EnvironmentObject private var state: AppState
    @EnvironmentObject private var prefs: Preferences

    private var screen: Screen { state.screen ?? .checkup }

    var body: some View {
        NavigationStack {
            Group {
                switch screen {
                case .checkup: CheckupView()
                case .customScans: CustomScansView()
                case .dashboard: DashboardView()
                case .settings: SettingsView()
                }
            }
            .toolbar {
                if screen != .checkup {
                    ToolbarItem(placement: .navigation) {
                        Button { state.screen = .checkup } label: {
                            Label("Check My Device", systemImage: "chevron.left")
                        }
                        .help("Back to Check My Device")
                        .keyboardShortcut("[", modifiers: .command)
                    }
                } else if state.showingCustomScan {
                    ToolbarItem(placement: .navigation) {
                        Button { state.screen = .customScans } label: {
                            Label("Custom Scans", systemImage: "chevron.left")
                        }
                        .help("Back to Custom Scans, to pick a different scan")
                        .keyboardShortcut("[", modifiers: .command)
                    }
                } else if state.showingCheckupResults {
                    ToolbarItem(placement: .navigation) {
                        Button { state.goHome() } label: {
                            Label("Back", systemImage: "chevron.left")
                        }
                        .help("Back to the start screen")
                        .keyboardShortcut("[", modifiers: .command)
                    }
                }
                ToolbarItem(placement: .navigation) {
                    Button { state.goHome() } label: { Label("Home", systemImage: "house") }
                        .help("Back to the start screen")
                        .keyboardShortcut("h", modifiers: [.command, .shift])
                        .disabled(state.isHome)
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    ConnectivityBadge()
                    ForEach(Screen.visible(moreDetails: prefs.showMoreDetails).filter { $0 != .checkup }) { item in
                        Button { state.screen = item } label: { Label(item.rawValue, systemImage: item.symbol) }
                            .help(item.rawValue)
                            .disabled(screen == item)
                    }
                }
            }
        }
        // First launch: Local Network and Location Services, asked back to back (`PermissionSetupView`).
        .sheet(isPresented: $state.showingPermissionSetup) {
            PermissionSetupView().interactiveDismissDisabled()
        }
    }
}

struct ConnectivityBadge: View {
    @EnvironmentObject private var connectivity: ConnectivityMonitor

    var body: some View {
        HStack(spacing: 6) {
            PulsingDot(color: connectivity.isOnline ? .green : .orange, pulsing: connectivity.isOnline)
            Text(connectivity.description)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 6)
        .accessibilityElement(children: .combine)
    }
}

extension CheckStatus {
    var color: Color {
        switch self {
        case .info: .blue
        case .skipped: .secondary
        case .pass: .green
        case .warning: .orange
        case .fail: .red
        }
    }
}

struct StatusIcon: View {
    let status: CheckStatus?
    var running = false

    var body: some View {
        if running {
            ProgressView().controlSize(.small)
        } else if let status {
            Image(systemName: status.symbol).foregroundStyle(status.color)
                .help(status.label)
        } else {
            Image(systemName: "circle.dashed").foregroundStyle(.tertiary)
                .help("Not run yet")
        }
    }
}

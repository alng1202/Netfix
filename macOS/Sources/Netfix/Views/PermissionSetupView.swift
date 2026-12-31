import SwiftUI

/// First launch only: the two permissions Netfix needs, asked back to back
/// (`AppState.finishPermissionSetup`), so scans run without stopping for macOS's questions later.
struct PermissionSetupView: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                IconBadge(symbol: "checkmark.shield", color: .blue, size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Before your first check").font(.title2.bold())
                    Text("macOS will ask you two questions. Click Allow for both, and Netfix won't need to ask again.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            row("network", "Local network", "To check your router and printers.")
            row("location", "Location Services", "Only to see your Wi‑Fi network's name and access point. Netfix never looks up where you are.")
            HStack {
                if state.isAskingPermissions {
                    ProgressView().controlSize(.small)
                    Text("Answer macOS's questions…").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Not now") { state.finishPermissionSetup(allow: false) }
                    .disabled(state.isAskingPermissions)
                Button("Continue") { state.finishPermissionSetup(allow: true) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(state.isAskingPermissions)
            }
        }
        .padding(24)
        .frame(width: 460)
    }

    private func row(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol).font(.title3).foregroundStyle(.blue).frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

import SwiftUI

/// The home screen: one big button, then plain-language results with one-click fixes.
struct CheckupView: View {
    @EnvironmentObject private var state: AppState
    @EnvironmentObject private var prefs: Preferences

    var body: some View {
        ScrollView {
            VStack(spacing: 28) {
                switch state.checkup {
                case .idle:
                    startHero
                    // Opened from an unstable-connection notification before any checkup.
                    if !state.networkTest.isIdle { ConnectionTestBox() }
                case .running(let step, let progress):
                    RunningHero(step: step, progress: progress, style: .radar)
                case .done(let result):
                    ResultsView(result: result, rerunLabel: "Check again", rerun: { state.runCheckup(result.scope) })
                }
            }
            .padding(32)
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
        }
        .background(GlowBackdrop())
        .navigationTitle(Screen.checkup.rawValue)
        .alert(state.permissionPrompt?.title ?? "",
               isPresented: Binding(get: { state.permissionPrompt != nil },
                                    set: { _ in })) {   // only the two buttons answer (Esc is Skip)
            Button("Open Settings") { state.answerPermissionPrompt(openSettings: true) }
            Button("Skip", role: .cancel) { state.answerPermissionPrompt(openSettings: false) }
        } message: {
            Text(state.permissionPrompt?.message ?? "")
        }
        .confirmationDialog("Fix all \(state.pendingFixAll.count) problems?",
                            isPresented: Binding(get: { !state.pendingFixAll.isEmpty },
                                                 set: { if !$0 { state.pendingFixAll = [] } }),
                            titleVisibility: .visible) {
            Button("Fix all") { state.confirmFixAll() }
            Button("Cancel", role: .cancel) { state.pendingFixAll = [] }
        } message: {
            Text(AppState.fixAllSummary(state.pendingFixAll))
        }
        .confirmationDialog(state.pendingFix?.label ?? "",
                            isPresented: Binding(get: { state.pendingFix != nil },
                                                 set: { if !$0 { state.pendingFix = nil } }),
                            titleVisibility: .visible) {
            Button(state.pendingFix?.label ?? "Continue") { state.confirmPendingFix() }
            Button("Cancel", role: .cancel) { state.pendingFix = nil }
        } message: {
            Text(state.pendingFix?.confirmation ?? "")
        }
    }

    /// The start screen: the question, the big button, and Custom scans (which includes Check sound & camera).
    private var startHero: some View {
        VStack(spacing: 24) {
            Spacer(minLength: 12)
            Text("Is your device or internet acting up?")
                .font(.system(size: 34, weight: .bold, design: .rounded))
                .multilineTextAlignment(.center)
                .appearAnimation()
            Text("Netfix checks your Wi‑Fi, your internet and your device, finds out what's wrong, and fixes it.")
                .font(.title3)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 520)
                .appearAnimation(delay: 0.08)
            HeroButton(title: "Check my device", symbol: "stethoscope", action: { state.runCheckup() })
                .padding(.vertical, -40) // the rings' room can overlap the text around it, so Custom scans fits above the fold
                .appearAnimation(delay: 0.15)
            Text("Checks everything. Takes about 15 seconds.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .appearAnimation(delay: 0.18)
            Button { state.screen = .customScans } label: {
                Label("Custom scans", systemImage: Screen.customScans.symbol)
            }
            .controlSize(.large)
            .help("Quicker scans of just one thing: performance, network, hardware, sound and camera")
            .appearAnimation(delay: 0.2)
            ExtraChecksPicker()
                .appearAnimation(delay: 0.22)
        }
    }
}

/// "More options" on the start screen: opens a list of checks that aren't in Check My Device by default.
/// Ticked ones run with every Check My Device (and Fix all fixes what they find). Custom scans still run them alone.
struct ExtraChecksPicker: View {
    @EnvironmentObject private var state: AppState
    @EnvironmentObject private var prefs: Preferences

    var body: some View {
        VStack(spacing: 10) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { state.showExtraChecks.toggle() }
            } label: {
                Label("More options" + (prefs.extraChecks.isEmpty ? "" : " (\(prefs.extraChecks.count) on)"),
                      systemImage: state.showExtraChecks ? "chevron.down" : "chevron.right")
            }
            .buttonStyle(.link)
            if state.showExtraChecks {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(Preferences.ExtraCheck.allCases) { check in
                        Toggle(isOn: Binding(get: { prefs.extraChecks.contains(check) },
                                             set: { on in if on { prefs.extraChecks.insert(check) } else { prefs.extraChecks.remove(check) } })) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(check.title).font(.headline)
                                Text(check.detail).font(.callout).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                if prefs.extraChecks.contains(check), let note = check.beforeRunning {
                                    Label(note, systemImage: "exclamationmark.triangle.fill")
                                        .font(.callout.weight(.medium))
                                        .foregroundStyle(.orange)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .padding(.top, 4)
                                }
                            }
                        }
                        .toggleStyle(.checkbox)
                    }
                    Text("Always included: Wi‑Fi, router, internet, VPN problems, your Mac, monitors, printers, sound and Bluetooth.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Divider()
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Device information").font(.headline)
                            Text("Your Mac's serial number, model, specs, and IP and MAC addresses.")
                                .font(.callout).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                        Button("Show device information") { state.showDeviceInfo() }
                    }
                }
                .padding(16)
                .frame(maxWidth: 520, alignment: .leading)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .sheet(isPresented: $state.showingDeviceInfo) { DeviceInfoView() }
    }
}

/// Device information: the facts about this Mac, selectable, with Copy all.
struct DeviceInfoView: View {
    @EnvironmentObject private var state: AppState
    @StateObject private var copied = CopiedFlag()
    /// False only for the debug snapshot: the offscreen renderer can't draw a ScrollView.
    var scrolls = true

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Device information").font(.title2.weight(.semibold))
            if let sections = state.deviceInfo {
                // One grid for every section, so the values line up.
                let list = Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 6) {
                    ForEach(sections) { section in
                        GridRow {
                            Text(section.title).font(.headline).padding(.top, section.id == sections.first?.id ? 0 : 12)
                                .gridCellColumns(2)
                        }
                        ForEach(section.rows) { row in
                            GridRow {
                                Text(row.label).foregroundStyle(.secondary)
                                Text(row.value).textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if scrolls { ScrollView { list } } else { list }
            } else {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Reading…").foregroundStyle(.secondary) }
                    .frame(maxWidth: .infinity, minHeight: 120)
            }
            HStack {
                Text("Read from this Mac only. Nothing is sent anywhere.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(copied.on ? "Copied" : "Copy all") {
                    guard let sections = state.deviceInfo else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(DeviceInfo.text(sections), forType: .string)
                    copied.on = true
                }
                .disabled(state.deviceInfo == nil)
                Button("Done") { state.showingDeviceInfo = false }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 520, height: 520)
    }
}

/// Whether Copy all was clicked (view state without `@State`, which the Command Line Tools SDK can't compile).
final class CopiedFlag: ObservableObject {
    @Published var on = false
}

/// Spinner, current step and progress bar while checks run.
struct RunningHero: View {
    let step: String
    let progress: Double
    var style: ScanningIndicator.Style = .radar

    var body: some View {
        VStack(spacing: 22) {
            Spacer(minLength: 60)
            ScanningIndicator(style: style)
            Text(step)
                .font(.system(.title2, design: .rounded).weight(.medium))
                .contentTransition(.opacity)
                .animation(.easeInOut, value: step)
            ProgressView(value: progress)
                .frame(maxWidth: 360)
                .animation(.easeInOut, value: progress)
        }
        .appearAnimation()
    }
}

/// Plain-language results: problems with fixes, then what looks good. Used by both main tabs.
struct ResultsView: View {
    @EnvironmentObject private var state: AppState
    @EnvironmentObject private var prefs: Preferences
    let result: CheckupResult
    let rerunLabel: String
    let rerun: () -> Void

    /// Problems that were on this screen and are gone now (a fix worked, or it sorted itself out).
    private var resolved: [Issue] { result.kind == .checkup ? state.resolvedIssues : [] }

    private var headline: String {
        result.issues.isEmpty && !resolved.isEmpty ? (resolved.count == 1 ? "Fixed" : "All fixed") : result.headline
    }

    private var headerColor: Color {
        if result.problemCount > 0 { return .red }
        return result.issues.isEmpty ? .green : .orange
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            HStack(spacing: 14) {
                Image(systemName: result.issues.isEmpty ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 38))
                    .foregroundStyle(headerColor)
                    .symbolEffect(.bounce, value: result.date)
                VStack(alignment: .leading, spacing: 2) {
                    Text(headline).font(.system(size: 30, weight: .bold, design: .rounded))
                        .contentTransition(.opacity)
                    Text(subtitle).foregroundStyle(.secondary)
                }
                Spacer()
                // Fix all: two or more problems with a one-click fix (one is its own card's button).
                if result.kind == .checkup, AppState.fixAllPlan(result.issues).count >= 2 {
                    Button { state.requestFixAll(result.issues) } label: {
                        Label(state.isFixingAll ? "Fixing…" : "Fix all", systemImage: "wand.and.stars")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(state.isFixingAll)
                    .help(AppState.fixAllSummary(AppState.fixAllPlan(result.issues)))
                }
                Button(action: rerun) {
                    Label(rerunLabel, systemImage: "arrow.clockwise")
                }
                .controlSize(.large)
            }

            .appearAnimation()

            ForEach(Array(result.issues.enumerated()), id: \.element.id) { index, issue in
                IssueCard(issue: issue)
                    .hoverLift()
                    .appearAnimation(delay: 0.1 + Double(index) * 0.08)
            }

            ForEach(resolved) { issue in
                ResolvedIssueRow(issue: issue)
                    .appearAnimation()
            }

            if !result.healthy.isEmpty || !result.blocked.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    if !result.issues.isEmpty {
                        Text("These look good").font(.title3.weight(.semibold))
                    }
                    ForEach(Array(groups.enumerated()), id: \.element.title) { index, group in
                        HealthGroupCard(group: group)
                            .appearAnimation(delay: 0.15 + Double(result.issues.count) * 0.08 + Double(index) * 0.06)
                    }
                }
            }

            if !result.printers.isEmpty {
                PrinterListCard(printers: result.printers)
                    .appearAnimation(delay: 0.2 + Double(result.issues.count) * 0.08)
            }

            if prefs.showMoreDetails {
                Button("Show technical details") { state.screen = .dashboard }
                    .buttonStyle(.link)
            }

            // A quick checkup can miss drops that come and go; offer the one-minute test when nothing is broken.
            // Only after checks that looked at the connection: it means nothing after a hardware scan.
            if (result.problemCount == 0 && result.scope.checksLocalNetwork) || !state.networkTest.isIdle {
                ConnectionTestBox()
            }

            // The full checkup already includes sound, camera and Bluetooth, so it ends with the diagnostic report.
            if result.scope == .full {
                DiagnosticReportBox()
            } else if !state.callCheck.isIdle {
                CallCheckBox()
            }
        }
    }

    /// What passed, in two short groups instead of one card per check.
    private var groups: [HealthGroup] {
        [HealthGroup(title: "This Mac", symbol: "laptopcomputer",
                     healthy: result.healthy.filter { $0.topic.isMac }, blocked: result.blocked.filter { $0.isMac }, reasons: result.skipped),
         HealthGroup(title: "Wi‑Fi & network", symbol: "wifi",
                     healthy: result.healthy.filter { !$0.topic.isMac }, blocked: result.blocked.filter { !$0.isMac }, reasons: result.skipped)]
            .filter { !$0.healthy.isEmpty || !$0.blocked.isEmpty }
    }

    private var subtitle: String {
        if result.issues.isEmpty && !resolved.isEmpty { return "Netfix checked again and it's working now." }
        if result.issues.isEmpty {
            switch result.scope {
            case .performance: return "Nothing is slowing your Mac down."
            case .network, .local: return "Your Wi‑Fi, router and internet look healthy."
            case .hardware: return "Your Mac's storage, temperature, monitors and restarts look fine."
            case .mac: return "Your Mac looks healthy."
            case .signIn: return "Your browsers have no old sign-ins for sign-in pages."
            case .full: return "Your Wi‑Fi, internet, and Mac all look healthy."
            }
        }
        if result.problemCount > 0 { return "Start with the first one — it's the most likely cause." }
        return "Nothing is broken, but these could be slowing you down."
    }
}

/// A problem Netfix found earlier that's gone now: checked again after a fix, or after something changed.
struct ResolvedIssueRow: View {
    let issue: Issue

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill")
                .font(.title2)
                .foregroundStyle(.green)
                .frame(width: 34, height: 34)
                .background(Color.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 2) {
                Text("Fixed").font(.headline).foregroundStyle(.green)
                Text(issue.title).foregroundStyle(.secondary).strikethrough()
            }
            Spacer()
        }
        .padding(14)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.green.opacity(0.4)))
    }
}

/// "Create a diagnostic report": device information, what Netfix found, and quick Wi‑Fi details, saved
/// on the Desktop and never sent anywhere. **Full Wi‑Fi diagnostics** beside it adds macOS's
/// 5–10-minute `wdutil diagnose` folder.
struct DiagnosticReportBox: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                IconBadge(symbol: "lifepreserver", color: .blue, size: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Still need help?").font(.headline)
                    Text("Save a report of your Mac and what Netfix found to your Desktop, to show to whoever helps you. It takes a few seconds and has no passwords or personal files.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 12) {
                Button {
                    state.createDiagnosticReport()
                } label: {
                    Label("Create a diagnostic report", systemImage: "doc.text")
                }
                .controlSize(.large)
                .disabled(state.isMakingReport)
                // macOS's full Wi‑Fi diagnostics (wdutil diagnose): 5–10 minutes and about 500 MB, for when asked.
                Button {
                    state.createDiagnosticReport(full: true)
                } label: {
                    Label("Full Wi‑Fi diagnostics", systemImage: "wifi")
                }
                .buttonStyle(.borderless)
                .help("Also saves macOS's full Wi‑Fi diagnostics to your Desktop: takes 5–10 minutes and about 500 MB.")
                .disabled(state.isMakingReport)
            }
            if let message = state.reportMessage {
                HStack(spacing: 6) {
                    if state.isMakingReport { ProgressView().controlSize(.small) }
                    Text(message).font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
    }
}

/// A plain-language problem with its one-click fixes and steps. Used by the checkup.
struct IssueCard: View {
    @EnvironmentObject private var state: AppState
    @EnvironmentObject private var prefs: Preferences
    let issue: Issue

    private var color: Color { issue.severity == .problem ? .red : .orange }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: issue.topic.symbol)
                    .font(.title2)
                    .foregroundStyle(color)
                    .frame(width: 34, height: 34)
                    .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 4) {
                    Text(issue.title).font(.title3.weight(.semibold))
                    Text(issue.explanation).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if !issue.fixes.isEmpty {
                HStack(spacing: 10) {
                    ForEach(Array(issue.fixes.enumerated()), id: \.element) { index, fix in
                        fixButton(fix, primary: index == 0)
                    }
                }
                .padding(.leading, 46)
            }

            if let message = state.fixMessages[issue.id] {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(message.hasPrefix("✓") ? Color.green : Color.orange)
                    .padding(.leading, 46)
                if message.hasPrefix("✓") && state.isRechecking {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Checking whether it worked…").font(.callout).foregroundStyle(.secondary)
                    }
                    .padding(.leading, 46)
                }
            }

            if !issue.steps.isEmpty {
                DisclosureGroup(issue.fixes.isEmpty ? "What to do" : "Other things to try") {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(issue.steps.enumerated()), id: \.offset) { index, step in
                            HStack(alignment: .top, spacing: 8) {
                                Text("\(index + 1).").monospacedDigit().foregroundStyle(.secondary)
                                Text(step).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .padding(.top, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .disclosureGroupStyle(WideDisclosureStyle())
                .padding(.leading, 46)
            }

            if prefs.showMoreDetails, let technical = issue.technical {
                DisclosureGroup("Technical details") {
                    Text(technical)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 4)
                }
                .disclosureGroupStyle(WideDisclosureStyle())
                .font(.caption)
                .padding(.leading, 46)
            }
        }
        .padding(18)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(color.opacity(0.4)))
    }

    @ViewBuilder
    private func fixButton(_ fix: Fix, primary: Bool) -> some View {
        let busy = state.fixesInProgress.contains(fix)
        let button = Button {
            state.requestFix(fix, for: issue)
        } label: {
            HStack(spacing: 6) {
                if busy { ProgressView().controlSize(.small) } else { Image(systemName: fix.symbol) }
                Text(fix.label)
                if fix.needsAdmin { Image(systemName: "lock.fill").font(.caption) }
            }
        }
        .controlSize(.large)
        .disabled(busy)
        .help(fix.needsAdmin ? "macOS will ask for your password." : "")

        if primary { button.buttonStyle(.borderedProminent) } else { button.buttonStyle(.bordered) }
    }
}

/// One group of results ("Wi‑Fi & network" or "This Mac").
private struct HealthGroup {
    let title: String
    let symbol: String
    let healthy: [HealthItem]
    let blocked: [Topic]
    /// Why a blocked check was skipped, when a permission said no (otherwise "Fix the problem above first").
    var reasons: [Topic: String] = [:]

    var summary: String {
        let total = healthy.count + blocked.count
        if blocked.isEmpty { return total == 1 ? "Working normally" : "Working normally · all \(total) checks passed" }
        return "\(healthy.count) of \(total) checks passed · the rest wait for the problem above"
    }
}

/// A group as one line, opened with "Details" to see each check.
private struct HealthGroupCard: View {
    @EnvironmentObject private var state: AppState
    let group: HealthGroup

    private var isOpen: Bool { state.openHealthGroups.contains(group.title) }
    private var status: CheckStatus { group.blocked.isEmpty ? .pass : .skipped }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: toggle) {
                HStack(spacing: 12) {
                    Image(systemName: status.symbol).foregroundStyle(status.color).font(.title2)
                    VStack(alignment: .leading, spacing: 2) {
                        Label(group.title, systemImage: group.symbol).font(.headline)
                        Text(group.summary).font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Text(isOpen ? "Hide details" : "Details").font(.callout).foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                }
                .padding(14)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isOpen {
                Divider().padding(.horizontal, 14)
                VStack(spacing: 8) {
                    ForEach(group.healthy) { item in
                        HealthRow(symbol: item.topic.symbol, title: item.topic.name, detail: item.detail, status: .pass)
                    }
                    ForEach(group.blocked) { topic in
                        HealthRow(symbol: topic.symbol, title: topic.name, detail: group.reasons[topic] ?? "Fix the problem above first", status: .skipped)
                    }
                }
                .padding(14)
            }
        }
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
    }

    /// Opens or closes this group, remembering it in AppState so it stays that way.
    private func toggle() {
        let change = {
            if isOpen { state.openHealthGroups.remove(group.title) } else { state.openHealthGroups.insert(group.title) }
        }
        if Motion.off { change() } else { withAnimation(.easeInOut(duration: 0.2)) { change() } }
    }
}

/// Every printer and whether it answers right now, so a printer that's down is known before printing.
/// Closed by default, like the "looks good" groups (it can list many printers).
private struct PrinterListCard: View {
    @EnvironmentObject private var state: AppState
    let printers: [Printers.Status]

    private let key = "Printers list"
    private var isOpen: Bool { state.openHealthGroups.contains(key) }

    private var summary: String {
        let ready = printers.filter { [.ready, .printing].contains($0.state) }.count
        let down = printers.filter { $0.state == .notAnswering(usual: true) || $0.state == .paused }.count
        let away = printers.filter { $0.state == .notAnswering(usual: false) }.count
        return ["\(ready) ready", down > 0 ? "\(down) not working" : nil, away > 0 ? "\(away) not on this network" : nil]
            .compactMap { $0 }.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                let change = { if isOpen { state.openHealthGroups.remove(key) } else { state.openHealthGroups.insert(key) } }
                if Motion.off { change() } else { withAnimation(.easeInOut(duration: 0.2)) { change() } }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "printer").font(.title2).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Printers").font(.headline)
                        Text(summary).font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Text(isOpen ? "Hide" : "Show all").font(.callout).foregroundStyle(.secondary)
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                }
                .padding(14)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isOpen {
                Divider().padding(.horizontal, 14)
                VStack(spacing: 8) {
                    ForEach(printers) { printer in
                        HStack(spacing: 10) {
                            Circle().fill(color(printer.state)).frame(width: 9, height: 9)
                            Text(printer.name).font(.callout).lineLimit(1)
                            Spacer(minLength: 12)
                            Text(label(printer.state)).font(.callout).foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(14)
            }
        }
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
    }

    private func label(_ state: Printers.Status.State) -> String {
        switch state {
        case .ready: "Ready"
        case .printing: "Printing"
        case .paused: "Paused"
        case .notAnswering(true): "Not answering"
        case .notAnswering(false): "Not on this network"
        case .notChecked: "Not checked"
        }
    }

    private func color(_ state: Printers.Status.State) -> Color {
        switch state {
        case .ready: .green
        case .printing: .blue
        case .paused: .orange
        case .notAnswering(true): .red
        case .notAnswering(false), .notChecked: .secondary
        }
    }
}

/// One check inside an open group: name on the left, result on the right.
private struct HealthRow: View {
    let symbol: String
    let title: String
    let detail: String
    let status: CheckStatus

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: status.symbol).foregroundStyle(status.color)
            Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 22)
            Text(title).font(.callout)
            Spacer(minLength: 12)
            Text(detail).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
        }
    }
}

/// "Still cutting out?": the one-minute connection test, inside Check My Device. A quick checkup can
/// miss a connection that drops now and then; this watches the link to the router (or hotspot) for a
/// minute and says if it keeps dropping (made for trains, ferries, phone hotspots and unstable Wi‑Fi).
struct ConnectionTestBox: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch state.networkTest {
            case .idle:
                offer
            case .running(let step, let progress):
                header(symbol: "waveform.path.ecg", color: .green, title: "Watching your connection",
                       subtitle: "Keep using your Mac as normal. Nothing is changed.")
                Text(step).font(.callout)
                ProgressView(value: progress).animation(Motion.off ? nil : .easeInOut, value: progress)
            case .done(let result):
                HStack(alignment: .top) {
                    header(symbol: result.issues.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                           color: result.issues.isEmpty ? .green : .orange,
                           title: result.issues.isEmpty ? "Your connection held up for a minute" : "Your connection dropped during the test",
                           subtitle: result.issues.isEmpty ? "Nothing dropped. If it keeps happening, create a diagnostic report."
                                                           : "Here's what went wrong and what to do.")
                    Spacer()
                    Button { state.runConnectionTest() } label: { Label("Test again", systemImage: "arrow.clockwise") }
                }
                ForEach(result.issues) { IssueCard(issue: $0) }
                if result.issues.isEmpty {
                    VStack(spacing: 8) {
                        ForEach(result.healthy) { item in
                            HealthRow(symbol: item.topic.symbol, title: item.topic.name, detail: item.detail, status: .pass)
                        }
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
    }

    private var offer: some View {
        VStack(alignment: .leading, spacing: 12) {
            header(symbol: "waveform.path.ecg", color: .green, title: "Still cutting out?",
                   subtitle: "A quick check can miss a connection that drops now and then. Netfix can watch your Wi‑Fi for one minute and tell you if it keeps dropping.")
            Button { state.runConnectionTest() } label: {
                Label("Watch my connection for 1 minute", systemImage: "waveform.path.ecg")
            }
            .controlSize(.large)
        }
    }

    /// The icon, title and one-line explanation at the top of the box.
    private func header(symbol: String, color: Color, title: String, subtitle: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            IconBadge(symbol: symbol, color: color, size: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(subtitle).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// "Trouble with sound, camera or Bluetooth?": checks what Teams, Zoom and other call apps need (speakers, microphone,
/// camera, and whether macOS blocked the app from them or from the screen), with one-click fixes.
struct CallCheckBox: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch state.callCheck {
            case .idle:
                header(symbol: "headphones", color: .blue, title: "Trouble with sound, camera or Bluetooth?",
                       subtitle: "No sound, the microphone doesn't pick you up, no camera, Bluetooth headphones acting up, or can't share your screen in Teams or Zoom? Netfix checks your Mac in a few seconds.")
                Button { state.runCallCheck() } label: { Label("Check sound & camera", systemImage: "headphones") }
                    .controlSize(.large)
            case .running(let step, _):
                header(symbol: "headphones", color: .blue, title: "Checking your sound, camera and Bluetooth",
                       subtitle: "Nothing is changed.")
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(step).font(.callout)
                }
            case .done(let result):
                HStack(alignment: .top) {
                    header(symbol: result.issues.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                           color: result.issues.isEmpty ? .green : .orange,
                           title: result.issues.isEmpty && !state.resolvedCallIssues.isEmpty ? "Fixed — your sound, camera and Bluetooth look fine now" : result.issues.isEmpty ? "Your sound, camera and Bluetooth look fine" : (result.issues.count == 1 ? "We found a problem with your sound or camera" : "We found \(result.issues.count) problems with your sound or camera"),
                           subtitle: (result.issues.isEmpty ? "Still having trouble? In the call app's settings, pick the right speaker, microphone and camera."
                                                            : "Here's what's wrong and how to fix it.")
                               + (result.healthy.contains { $0.topic == .callAudio } || result.issues.contains { $0.topic == .callAudio } ? ""
                                  : " Check again during a call to see which speaker and microphone your call app uses."))
                    Spacer()
                    Button { state.runCallCheck() } label: { Label("Check again", systemImage: "arrow.clockwise") }
                }
                ForEach(result.issues) { IssueCard(issue: $0) }
                ForEach(state.resolvedCallIssues) { ResolvedIssueRow(issue: $0) }
                VStack(spacing: 8) {
                    ForEach(result.healthy) { item in
                        HealthRow(symbol: item.topic.symbol, title: item.topic.name, detail: item.detail, status: .pass)
                    }
                }
                Divider()
                SoundDeviceList(tester: state.sound, onSwitch: state.runCallCheck)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
    }

    /// The icon, title and one-line explanation at the top of the box.
    private func header(symbol: String, color: Color, title: String, subtitle: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            IconBadge(symbol: symbol, color: color, size: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(subtitle).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Every speaker and microphone on the Mac, each with a test (Play sound / Test mic) and Use for
/// calls. The speaker and microphone are picked separately (headphones for sound, a desk mic for
/// your voice), remembered, and switched back to when something else connects.
struct SoundDeviceList: View {
    @ObservedObject var tester: SoundTester
    /// Runs after Use for calls, so the results above match the new speaker or microphone.
    var onSwitch: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Choose your speaker and microphone for calls").font(.headline)
            Text("They can be different, like wired earbuds for sound and a desk microphone for your voice. Not sure which works? Play a sound or test a mic first.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            section("Speakers and headphones", symbol: "speaker.wave.2", devices: tester.outputs, pick: tester.picks.speaker, input: false)
            section("Microphones", symbol: "mic", devices: tester.inputs, pick: tester.picks.microphone, input: true)
            if !tester.picks.isEmpty {
                Toggle("Switch back to my picks when something else connects", isOn: $tester.keepPicks)
                    .help("A monitor, dock or AirPods can take over your sound when they connect. Netfix moves it back.")
                Button("Forget my picks") { tester.forgetPicks() }
                    .buttonStyle(.link)
            }
            if let message = tester.message {
                Text(message).font(.callout).fixedSize(horizontal: false, vertical: true)
                if tester.micDenied {
                    Button("Open Privacy settings") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
                    }
                }
            }
        }
    }

    /// One list (speakers or microphones), or a line saying there are none.
    private func section(_ title: String, symbol: String, devices: [Calls.AudioDevice], pick: CallPicks.Pick?, input: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: symbol).font(.subheadline.weight(.semibold))
            if devices.isEmpty {
                Text(input ? "No microphones found. Plug in a headset, or open your MacBook's lid." : "No speakers found. Plug in headphones or speakers.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let pick, !devices.contains(where: { $0.uid == pick.uid }) {
                Text("Your pick, \(pick.name), isn't connected. Plug it in and Netfix switches to it.")
                    .font(.callout).foregroundStyle(.orange)
            }
            ForEach(devices, id: \.id) { device in row(device, isPick: device.uid == pick?.uid, input: input) }
        }
    }

    /// A device's name, how it's connected, whether it's the pick and in use, its test, and Use for calls.
    private func row(_ device: Calls.AudioDevice, isPick: Bool, input: Bool) -> some View {
        let inUse = device.id == (input ? tester.defaultInput : tester.defaultOutput)
        let listening = tester.listening == device.id
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(device.name).font(.body.weight(inUse || isPick ? .semibold : .regular))
                    Text([device.connection, isPick ? "Your pick" : "", inUse ? "In use" : ""].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(inUse ? Color.green : .secondary)
                }
                Spacer()
                if input {
                    Button { Task { await tester.testMicrophone(device) } } label: {
                        Label(listening ? "Listening…" : "Test mic", systemImage: "waveform")
                    }
                    .disabled(tester.listening != nil)
                } else {
                    Button { tester.play(device) } label: {
                        Label(tester.playing == device.id ? "Playing…" : "Play sound", systemImage: "play.fill")
                    }
                    .disabled(tester.playing != nil)
                }
                if !(isPick && inUse) {
                    Button("Use for calls") {
                        tester.use(device, input: input)
                        onSwitch()
                    }
                }
            }
            if listening {
                ProgressView(value: Double(tester.level)).tint(tester.level > SoundTester.meter(SoundTester.heardLevel) ? .green : .secondary)
                Text("Say something. The bar moves when the microphone hears you.").font(.caption).foregroundStyle(.secondary)
            } else if let heard = tester.heard[device.id] {
                Text(heard ? "✓ Heard you. This microphone works." : "Didn't hear anything. Check it's plugged in and not muted, or try another.")
                    .font(.caption).foregroundStyle(heard ? Color.green : .orange)
            }
        }
        .padding(10)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
    }
}

import AppKit
import Foundation

/// "Create a diagnostic report": a plain-text summary of what Netfix found, saved to the
/// Desktop, never sent anywhere. Starts with the device information (`DeviceInfo`) and ends with quick Wi‑Fi details
/// (seconds, no password). **Full Wi‑Fi diagnostics** also adds macOS's own `wdutil diagnose` folder (5–10 minutes;
/// a password unless the installer's helper is there; skipping it still saves the report). Contains
/// network details but no passwords or personal files.
@MainActor
enum DiagnosticReport {
    /// Reads the device information and the quick Wi‑Fi details (seconds, never asks for a password), then writes the
    /// report and shows it in Finder. With `full`, also collects macOS's full Wi‑Fi diagnostics into a Desktop folder
    /// (`wdutil diagnose`, 5–10 minutes; asks for the user's password unless the installer's helper is there); the
    /// report is saved even when those are skipped or fail. Returns a message for the user.
    static func create(from state: AppState, full: Bool = false) async -> String {
        if state.reports.isEmpty { await state.run(OSILayer.allCases) }
        let stamp = fileStamp(.now)
        // Wi‑Fi names and access points are location data on macOS (`LocationAccess`): asked once, left out if refused.
        _ = await LocationAccess.shared.request()
        async let device = DeviceInfo.read()
        async let details = quickWiFiDetails()
        var wifi: (folder: URL?, note: String?) = (nil, nil)
        if full {
            let collected = await collectWiFiDiagnostics(stamp: stamp)
            wifi = (collected.folder, collected.note)
        }
        let deviceInfo = await device
        let text = compose(state: state, date: .now, device: deviceInfo, wifiNote: wifi.note, wifiDetails: await details)
        let url = desktop().appendingPathComponent("Netfix report \(stamp).txt")
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            return "Couldn't save the report. Try again."
        }
        NSWorkspace.shared.activateFileViewerSelecting([url] + (wifi.folder.map { [$0] } ?? []))
        if wifi.folder != nil {
            return "Saved “\(url.lastPathComponent)” and the Wi‑Fi diagnostics folder to your Desktop. Include both with your support request."
        }
        return "Saved “\(url.lastPathComponent)” to your Desktop. Include it with your support request." + (wifi.note.map { " \($0)" } ?? "")
    }

    /// Runs `wdutil diagnose` (macOS's Wi‑Fi diagnostics) into a Desktop folder; a full sysdiagnose, usually 5–10 minutes. Uses the installer's
    /// password-free helper when it's there (`PasswordFreeWiFiDiagnostics`), otherwise asks for the user's password.
    /// Returns the folder (nil if skipped or failed) and a line for the report.
    private static func collectWiFiDiagnostics(stamp: String) async -> (folder: URL?, note: String) {
        let folder = desktop().appendingPathComponent("Netfix Wi-Fi diagnostics \(stamp)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let saved = (folder, "Wi‑Fi diagnostics: saved in the folder “\(folder.lastPathComponent)” on the Desktop.")
        switch await PasswordFreeWiFiDiagnostics.collect(into: folder) {
        case .done:
            return saved
        case .failed:
            try? FileManager.default.removeItem(at: folder)
            return (nil, "Couldn't add Wi‑Fi diagnostics: macOS's Wi‑Fi diagnostics stopped or took longer than 20 minutes.")
        case .unavailable:
            break
        }
        let path = folder.path.replacingOccurrences(of: "'", with: "'\\''")
        let outcome = await FixRunner.runAsAdmin("/usr/bin/wdutil diagnose -q -f '\(path)'",
                                                 reason: "Netfix needs your password to add Wi‑Fi diagnostics to the report.",
                                                 success: "")
        switch outcome {
        case .done:
            return saved
        case .cancelled:
            try? FileManager.default.removeItem(at: folder)
            return (nil, "Wi‑Fi diagnostics were skipped.")
        case .failed(let message):
            try? FileManager.default.removeItem(at: folder)
            return (nil, "Couldn't add Wi‑Fi diagnostics: \(message)")
        }
    }

    /// The quick Wi‑Fi details, trimmed to what helps (`ReportText`): Netfix's own `WiFiNetworkReport` (network,
    /// access point, nearby access points), then the radio's numbers and last hour's faults from `wdutil info`
    /// (through the installer's helper; skipped without it, never a password prompt) and the Wi‑Fi card and firmware
    /// from `system_profiler SPAirPortDataType`. A few seconds.
    private static func quickWiFiDetails() async -> [(title: String, text: String)] {
        async let network = WiFiNetworkReport.lines()
        async let info = PasswordFreeWiFiDiagnostics.info()
        async let profile = Shell.run("/usr/sbin/system_profiler", ["SPAirPortDataType"], timeout: 30)
        var sections: [(title: String, text: String)] = []
        if let lines = await network { sections.append(("WI‑FI NETWORK", lines.joined(separator: "\n"))) }
        var radio = await info.map { ReportText.radio(wdutil: $0) } ?? []
        let output = await profile
        if output.succeeded { radio += ReportText.card(systemProfiler: output.text) }
        if !radio.isEmpty { sections.append(("WI‑FI RADIO", radio.joined(separator: "\n"))) }
        return sections
    }

    // MARK: - Text (pure parts are unit-tested through `compose`)

    /// The report text: device information first (as in Show device information), then the connection, the Wi‑Fi
    /// diagnostics note, outside cause, latest results, every layer finding, then the quick Wi‑Fi details.
    static func compose(state: AppState, date: Date, device: [DeviceInfo.Section], wifiNote: String?,
                        wifiDetails: [(title: String, text: String)] = []) -> String {
        var lines: [String] = []
        lines.append("Netfix diagnostic report")
        lines.append("Created: \(date.formatted(date: .long, time: .standard))")
        lines.append("Netfix: \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "developer build")")
        lines.append("No passwords or personal files are included.")
        lines.append(ReportText.summary(state.reports))
        for section in device {
            lines += ["", "DEVICE INFORMATION · \(section.title.uppercased())"]
            lines += section.rows.map { "\($0.label): \($0.value)" }
        }
        lines += ["", "CONNECTION", "Status: \(state.connectivity.description)"]
        if let wifiNote { lines.append(wifiNote) }

        if let cause = state.watcher.outsideCause {
            let issue = OutsideCauseDetector.issue(for: cause)
            lines += ["", "OUTSIDE CAUSE", "- \(issue.title): \(issue.explanation)"]
        }
        if case .done(let result) = state.checkup {
            lines += ["", "CHECK MY DEVICE (\(result.date.formatted(date: .omitted, time: .shortened)))"]
            lines += section(result)
        }
        if case .done(let result) = state.networkTest {
            lines += ["", "ONE-MINUTE CONNECTION TEST (\(result.date.formatted(date: .omitted, time: .shortened)))"]
            lines += section(result)
        }

        lines += ["", "NETWORK DETAILS, LAYER BY LAYER"]
        for layer in OSILayer.allCases {
            guard let report = state.reports[layer] else { continue }
            lines.append("\(layer.title): \(report.status.label)")
            for finding in report.findings where ReportText.keep(finding) {
                lines.append("  [\(finding.status.label)] \(finding.title): \(finding.detail)")
            }
        }
        for section in wifiDetails {
            lines += ["", section.title]
            lines += section.text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                .reversed().drop { $0.trimmingCharacters(in: .whitespaces).isEmpty }.reversed()
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// One results section: each problem with its technical detail, then what looked fine.
    private static func section(_ result: CheckupResult) -> [String] {
        var lines: [String] = []
        if result.issues.isEmpty { lines.append("- No problems found") }
        for issue in result.issues {
            lines.append("- \(issue.severity == .problem ? "Problem" : "Worth a look"): \(issue.title)")
            if let technical = issue.technical { lines.append("    \(technical)") }
        }
        for item in result.healthy { lines.append("- OK: \(item.topic.name): \(item.detail)") }
        return lines
    }

    /// The user's Desktop folder.
    private static func desktop() -> URL {
        FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
    }

    /// "2026-10-27 at 09.41", safe for file names.
    private static func fileStamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm"
        return formatter.string(from: date)
    }
}

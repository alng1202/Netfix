import Foundation

/// Pure pieces of the diagnostic report's text (tested): the summary line, which layer findings are worth a reader's
/// time, and the useful lines of `wdutil info` and `system_profiler SPAirPortDataType`.
enum ReportText {
    /// One line at the top: the lowest layer with a failure (or else a warning), or that layers 1–4 all pass, which
    /// tells a network engineer the problem is past the router.
    static func summary(_ reports: [OSILayer: LayerReport]) -> String {
        for status in [CheckStatus.fail, .warning] {
            for layer in OSILayer.allCases {
                guard let found = reports[layer]?.findings.first(where: { $0.status == status }) else { continue }
                let word = status == .fail ? "Problem" : "Worth a look"
                return "Summary: \(word) at \(layer.title): \(found.title): \(found.detail)"
            }
        }
        guard !reports.isEmpty else { return "Summary: the network wasn't checked." }
        return "Summary: layers 1–4 pass (this Mac, its Wi‑Fi or cable, its address and the router). "
            + "Anything still wrong is past the router, outside what Netfix checks."
    }

    /// Leaves out findings that read the same on every working Mac: unplugged network ports ("No link" when another
    /// connection is in use), the loopback self-test, and the count of open connections.
    static func keep(_ finding: Finding) -> Bool {
        if finding.status == .info && finding.detail == "No link" { return false }
        if finding.status == .pass && finding.title == "Local TCP stack" { return false }
        if finding.title == "Open connections" { return false }
        return true
    }

    /// From `wdutil info`: the Wi‑Fi radio's numbers (signal, how busy the channel is, speed) and the Wi‑Fi faults,
    /// recoveries and link tests of the last hour. Skips what macOS redacts, what other sections already say
    /// (addresses, DNS), and other radios (Bluetooth, AWDL, power).
    static func radio(wdutil: String) -> [String] {
        let wanted: [(key: String, label: String)] = [
            ("RSSI", "Signal (RSSI)"), ("Noise", "Noise"), ("CCA", "Channel busy (CCA)"), ("Tx Rate", "Link rate"),
            ("PHY Mode", "Wi‑Fi standard"), ("MCS Index", "MCS index"), ("NSS", "Spatial streams (NSS)"),
            ("Channel", "Channel"), ("Security", "Security"),
        ]
        let logs = ["WIFI FAULTS LAST HOUR": "Wi‑Fi faults, last hour", "WIFI RECOVERIES LAST HOUR": "Wi‑Fi recoveries, last hour",
                    "WIFI LINK TESTS LAST HOUR": "Wi‑Fi link tests, last hour"]
        var section = ""
        var values: [String: String] = [:]
        var logLines: [String: [String]] = [:]
        for raw in wdutil.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("———") { continue }
            if !raw.hasPrefix(" ") { section = line; continue }
            if section == "WIFI", let colon = line.range(of: " : ") ?? line.range(of: ":") {
                let key = line[..<colon.lowerBound].trimmingCharacters(in: .whitespaces)
                let value = line[colon.upperBound...].trimmingCharacters(in: .whitespaces)
                if values[key] == nil, !value.isEmpty, !value.contains("<redacted>") { values[key] = value }
            } else if logs[section] != nil {
                logLines[section, default: []].append(line)
            }
        }
        var lines = wanted.compactMap { item in values[item.key].map { "\(item.label): \($0)" } }
        for key in ["WIFI FAULTS LAST HOUR", "WIFI RECOVERIES LAST HOUR", "WIFI LINK TESTS LAST HOUR"] {
            guard let label = logs[key], let found = logLines[key] else { continue }
            if found.count == 1 { lines.append("\(label): \(found[0])") }
            else { lines.append("\(label):"); lines += found.map { "  \($0)" } }
        }
        return lines
    }

    /// From `system_profiler SPAirPortDataType`: the Wi‑Fi card and its firmware (for driver bugs). Everything else
    /// there is in the report already, or hidden by macOS.
    static func card(systemProfiler: String) -> [String] {
        var lines: [String] = []
        for raw in systemProfiler.split(separator: "\n").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if raw.hasPrefix("Card Type:"), !lines.contains(where: { $0.hasPrefix("Wi‑Fi card") }) {
                lines.append("Wi‑Fi card: " + raw.dropFirst("Card Type:".count).trimmingCharacters(in: .whitespaces))
            } else if raw.hasPrefix("Firmware Version:"), !lines.contains(where: { $0.hasPrefix("Firmware") }) {
                lines.append("Firmware: " + raw.dropFirst("Firmware Version:".count).trimmingCharacters(in: .whitespaces))
            }
        }
        return lines
    }
}

import Foundation

/// One value in a report. The same value is written to the `.txt` file (for people and `cat`) and the `.json` file
/// (for programs), following the convention in `CLI/docs/CLI-Convention.md`:
/// - `unknown`: Netfix tried and couldn't read it (`unknown` in .txt, `null` in .json).
/// - `notApplicable`: it doesn't exist on this computer or OS (`n/a` in both).
/// Fields are never left out, so every report of a command has the same keys on every OS.
public enum ReportValue: Equatable {
    case text(String)
    case int(Int)
    case number(Double)
    case bool(Bool)
    case list([String])
    case unknown
    case notApplicable

    /// Text, or `unknown` when nil or empty.
    public static func of(_ s: String?) -> ReportValue {
        guard let s = s?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return .unknown }
        return .text(s)
    }
    public static func of(_ i: Int?) -> ReportValue { i.map { .int($0) } ?? .unknown }
    public static func of(_ d: Double?) -> ReportValue {
        guard let d, d.isFinite else { return .unknown }
        return .number((d * 100).rounded() / 100)
    }
    public static func of(_ b: Bool?) -> ReportValue { b.map { .bool($0) } ?? .unknown }
    public static func of(_ l: [String]?) -> ReportValue { l.map { .list($0) } ?? .unknown }
    public static func of(_ date: Date?) -> ReportValue { date.map { .text(ReportClock.iso($0)) } ?? .unknown }
}

/// A `[section]` of `key: value` fields, in the order they were added. `index` makes it one item of a list:
/// `[printers.2]` in .txt is the second item of `"printers": [...]` under `sections` in .json.
public struct ReportSection: Equatable {
    public var name: String
    public var index: Int?
    public var fields: [(key: String, value: ReportValue)] = []

    public init(_ name: String, index: Int? = nil) {
        self.name = name
        self.index = index
    }

    public subscript(key: String) -> ReportValue? {
        get { fields.first { $0.key == key }?.value }
        set {
            let value = newValue ?? .unknown
            if let i = fields.firstIndex(where: { $0.key == key }) { fields[i].value = value } else { fields.append((key, value)) }
        }
    }

    public var title: String { index.map { "\(name).\($0)" } ?? name }

    public static func == (a: ReportSection, b: ReportSection) -> Bool {
        a.name == b.name && a.index == b.index && a.fields.map(\.key) == b.fields.map(\.key) && a.fields.map(\.value) == b.fields.map(\.value)
    }
}

/// A problem Netfix found, in plain language, with what fixes it. Version 1 of the command line is look-only:
/// it lists fixes (`fix_ids`, `fixes`) and steps, and never runs them.
public struct ReportIssue: Equatable {
    /// Stable and namespaced: `<topic>.<problem>`, e.g. `connection.weak_signal`. Never renamed once released.
    public var code: String
    /// `problem` or `warning`.
    public var severity: String
    /// OSI layer 1–4 for network problems, nil (`n/a`) for problems with the computer itself.
    public var layer: Int?
    public var topic: String
    public var title: String
    public var explanation: String
    public var steps: [String]
    /// Stable fix IDs (`restart_wifi`), for a later `netfix fix run <id>`.
    public var fixIDs: [String]
    /// The fixes' button names in the app ("Restart Wi-Fi").
    public var fixes: [String]
    public var technical: String?

    public init(code: String, severity: String, layer: Int? = nil, topic: String, title: String, explanation: String,
                steps: [String] = [], fixIDs: [String] = [], fixes: [String] = [], technical: String? = nil) {
        self.code = code
        self.severity = severity
        self.layer = layer
        self.topic = topic
        self.title = title
        self.explanation = explanation
        self.steps = steps
        self.fixIDs = fixIDs
        self.fixes = fixes
        self.technical = technical
    }

    var section: ReportSection {
        var s = ReportSection("issues")
        s["code"] = .text(code)
        s["severity"] = .text(severity)
        s["layer"] = layer.map { .int($0) } ?? .notApplicable
        s["topic"] = .text(topic)
        s["title"] = .text(title)
        s["explanation"] = .text(explanation)
        s["steps"] = .list(steps)
        s["fix_ids"] = .list(fixIDs)
        s["fixes"] = .list(fixes)
        s["technical"] = technical.map { .text($0) } ?? .notApplicable
        return s
    }
}

/// Everything one `netfix` run found. Build it with `add(_:)`, `addList(_:)`, `issues`, `healthy`, `skip(_:_:)`.
public final class Report {
    public static let schema = "netfix/2"

    public let command: String
    public let args: [String]
    public let created: Date
    public var os: String
    public var osVersion: ReportValue = .unknown
    public var hostname: ReportValue = .unknown
    public var serial: ReportValue = .unknown
    /// Where `serial` came from: `hardware` (the maker's serial number) or `machine_id` (Windows, when the maker left the serial blank).
    public var serialSource: String = "hardware"
    public var netfixVersion: String
    public var durationMs = 0
    /// Header keys left out of the .txt report, which starts with the computer (the .json keeps them all).
    public var textHeaderOmits: Set<String> = ["schema", "command", "args", "created", "duration_ms"]

    public private(set) var sections: [ReportSection] = []
    public var issues: [ReportIssue] = []
    /// What looks fine: (topic, detail).
    public var healthy: [(topic: String, detail: String)] = []
    /// Checks that didn't run, and why (offline, permission said no, needs root…). Never counted as problems.
    public var skipped: [(check: String, reason: String)] = []
    /// Netfix itself failed to read something.
    public var errors: [String] = []

    public init(command: String, args: [String], os: String, netfixVersion: String, created: Date = Date()) {
        self.command = command
        self.args = args
        self.os = os
        self.netfixVersion = netfixVersion
        self.created = created
    }

    /// Adds (or returns to) the section `name` and lets `fill` set its fields.
    public func add(_ name: String, _ fill: (inout ReportSection) -> Void) {
        if let i = sections.firstIndex(where: { $0.name == name && $0.index == nil }) {
            fill(&sections[i])
        } else {
            var s = ReportSection(name)
            fill(&s)
            sections.append(s)
        }
    }

    /// Adds one section per item: `[name.1]`, `[name.2]`… An empty list still adds `[name]` with `count: 0`, so the
    /// agent can tell "none" from "not checked".
    public func addList<T>(_ name: String, _ items: [T], _ fill: (T, inout ReportSection) -> Void) {
        sections.removeAll { $0.name == name }
        if items.isEmpty {
            var s = ReportSection(name)
            s["count"] = .int(0)
            sections.append(s)
            return
        }
        for (i, item) in items.enumerated() {
            var s = ReportSection(name, index: i + 1)
            fill(item, &s)
            sections.append(s)
        }
    }

    public func skip(_ check: String, _ reason: String) {
        if !skipped.contains(where: { $0.check == check }) { skipped.append((check, reason)) }
    }

    public var problemCount: Int { issues.filter { $0.severity == "problem" }.count }
    public var warningCount: Int { issues.count - problemCount }

    /// `issues` (something to fix), `partial` (some checks were skipped or failed), `ok`.
    public var status: String {
        if !issues.isEmpty { return "issues" }
        if !skipped.isEmpty || !errors.isEmpty { return "partial" }
        return "ok"
    }

    /// One line for people: "2 problems found (1 problem, 1 warning) · 1 check skipped".
    public var summary: String {
        var parts: [String] = []
        switch issues.count {
        case 0: parts.append("nothing wrong found")
        default:
            let n = issues.count
            parts.append("\(n) \(n == 1 ? "thing" : "things") to look at (\(problemCount) \(problemCount == 1 ? "problem" : "problems"), \(warningCount) \(warningCount == 1 ? "warning" : "warnings"))")
        }
        if !skipped.isEmpty { parts.append("\(skipped.count) \(skipped.count == 1 ? "check" : "checks") skipped") }
        if !errors.isEmpty { parts.append("\(errors.count) \(errors.count == 1 ? "error" : "errors")") }
        return parts.joined(separator: " · ")
    }

    /// The header fields, in order, shared by .txt (`# key: value`) and .json (top-level keys).
    var header: [(key: String, value: ReportValue)] {
        [("schema", .text(Self.schema)),
         ("command", .text(command)),
         ("args", .list(args)),
         ("created", .text(ReportClock.iso(created))),
         ("os", .text(os)),
         ("os_version", osVersion),
         ("hostname", hostname),
         ("serial", serial),
         ("serial_source", .text(serialSource)),
         ("netfix_version", .text(netfixVersion)),
         ("duration_ms", .int(durationMs)),
         ("status", .text(status)),
         ("summary", .text(summary))]
    }

    /// Replaces identifying values with `redacted` (`--redact`): serial numbers, hardware IDs, MAC addresses,
    /// computer and network names. IP addresses stay: they're needed to troubleshoot and are local.
    public func redact() {
        if serial != .unknown { serial = .text("redacted") }
        if hostname != .unknown { hostname = .text("redacted") }
        for i in sections.indices {
            for j in sections[i].fields.indices where Self.sensitiveKeys.contains(sections[i].fields[j].key) {
                switch sections[i].fields[j].value {
                case .unknown, .notApplicable: break
                case .list: sections[i].fields[j].value = .list(["redacted"])
                default: sections[i].fields[j].value = .text("redacted")
                }
            }
        }
    }

    public static let sensitiveKeys: Set<String> = [
        "serial", "hardware_uuid", "machine_id", "mac_address", "private_mac_address", "router_mac_address",
        "computer_name", "hostname", "wifi_network", "address", "user",
    ]
}

/// Dates in reports: ISO 8601 in UTC ("2026-12-08T17:02:11Z").
public enum ReportClock {
    public static func iso(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = TimeZone(identifier: "UTC")
        return f.string(from: date)
    }
}

/// The `netfix` version, shared by every OS's build (the macOS app also has it in its Info.plist).
public enum NetfixVersion {
    public static let current = "1.0"
}

/// Issue codes and IDs: lowercase snake case, the same rule on every OS ("restartWiFi" → "restart_wifi",
/// "blocked-zoom.us" → "blocked_zoom_us").
public enum ReportCode {
    public static func snake(_ s: String) -> String {
        var out = ""
        var previous: Character?
        for c in s {
            if c.isUppercase, let p = previous, p.isLowercase || p.isNumber { out += "_" }
            if c.isLetter || c.isNumber { out += c.lowercased() } else if out.last != "_" { out += "_" }
            previous = c
        }
        return out.trimmingCharacters(in: CharacterSet(charactersIn: "_")).replacingOccurrences(of: "wi_fi", with: "wifi")
    }
}

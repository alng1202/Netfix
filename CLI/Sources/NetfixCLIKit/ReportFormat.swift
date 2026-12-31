import Foundation

/// Writes a `Report` as text (for `cat`) and as JSON (for programs). Both carry exactly the same fields; see
/// `CLI/docs/CLI-Convention.md`.
public enum ReportFormat {
    // MARK: - Text

    /// ```
    /// # Netfix report
    /// # schema: netfix/2
    /// # command: device-info
    /// ...
    ///
    /// [device]
    /// name: Pat's MacBook Pro
    /// memory_gb: 16
    /// dns_servers:
    ///   - 192.168.1.1
    /// ```
    public static func text(_ report: Report) -> String {
        var out = "# Netfix report\n"
        for (key, value) in report.header where !report.textHeaderOmits.contains(key) { out += "# " + line(key, value, indent: "# ") }
        for section in allSections(report) {
            out += "\n[\(section.title)]\n"
            for (key, value) in section.fields { out += line(key, value, indent: "") }
        }
        return out
    }

    /// Data sections, then `[issues.N]`, `[healthy.N]`, `[skipped.N]`, `[errors.N]` (always present, `count: 0` when empty).
    static func allSections(_ report: Report) -> [ReportSection] {
        report.sections + listSections(report)
    }

    static func listSections(_ report: Report) -> [ReportSection] {
        func list(_ name: String, _ items: [ReportSection]) -> [ReportSection] {
            if items.isEmpty {
                var s = ReportSection(name)
                s["count"] = .int(0)
                return [s]
            }
            return items.enumerated().map { i, item in
                var s = item
                s.name = name
                s.index = i + 1
                return s
            }
        }
        return list("issues", report.issues.map(\.section))
            + list("healthy", report.healthy.map { var s = ReportSection("healthy"); s["topic"] = .text($0.topic); s["detail"] = .text($0.detail); return s })
            + list("skipped", report.skipped.map { var s = ReportSection("skipped"); s["check"] = .text($0.check); s["reason"] = .text($0.reason); return s })
            + list("errors", report.errors.map { var s = ReportSection("errors"); s["message"] = .text($0); return s })
    }

    static func line(_ key: String, _ value: ReportValue, indent: String) -> String {
        switch value {
        case .list(let items) where items.isEmpty: return "\(key): none\n"
        case .list(let items): return "\(key):\n" + items.map { "\(indent)  - \(clean($0))\n" }.joined()
        default: return "\(key): \(textValue(value))\n"
        }
    }

    static func textValue(_ value: ReportValue) -> String {
        switch value {
        case .text(let s): clean(s)
        case .int(let i): String(i)
        case .number(let d): number(d)
        case .bool(let b): b ? "yes" : "no"
        case .list(let l): l.map(clean).joined(separator: ", ")
        case .unknown: "unknown"
        case .notApplicable: "n/a"
        }
    }

    /// One line, plain ASCII punctuation (the app's non-breaking hyphens and curly quotes), so `grep` and terminals
    /// get exactly what they expect.
    public static func clean(_ s: String) -> String {
        var t = s
        for (a, b) in [("\u{2011}", "-"), ("\u{2010}", "-"), ("\u{2013}", "-"), ("\u{2014}", "-"), ("\u{201C}", "\""), ("\u{201D}", "\""),
                       ("\u{2018}", "'"), ("\u{2019}", "'"), ("\u{2026}", "..."), ("\u{00A0}", " "), ("\u{202F}", " ")] {
            t = t.replacingOccurrences(of: a, with: b)
        }
        return t.replacingOccurrences(of: "\r\n", with: " ").replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ").trimmingCharacters(in: .whitespaces)
    }

    /// Up to two decimals, no exponent, no trailing zeros: 12.5, 3, 0.25.
    static func number(_ d: Double) -> String {
        if d == d.rounded(), abs(d) < 1e15 { return String(Int(d)) }
        var s = String(format: "%.2f", d)
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s
    }

    // MARK: - JSON

    /// ```json
    /// {"schema": "netfix/2", "command": "...", ...header...,
    ///  "sections": {"device": {...}, "printers": [{...}, {...}]},
    ///  "issues": [...], "healthy": [...], "skipped": [...], "errors": [...]}
    /// ```
    /// Keys keep their order (hand-written, since JSONEncoder doesn't promise one), so diffs between runs stay small.
    public static func json(_ report: Report) -> String {
        var out = "{\n"
        var top: [String] = report.header.map { "  \(quote($0.key)): \(jsonValue($0.value))" }

        // Sections: plain ones are objects, indexed ones (`name.N`) are arrays, in first-seen order.
        var order: [String] = []
        var groups: [String: [ReportSection]] = [:]
        for s in report.sections {
            if groups[s.name] == nil { order.append(s.name) }
            groups[s.name, default: []].append(s)
        }
        let sections = order.map { name -> String in
            let items = groups[name]!
            if items.count == 1, items[0].index == nil {
                return "    \(quote(name)): \(object(items[0], indent: "    "))"
            }
            let list = items.filter { $0.index != nil }.map { "      " + object($0, indent: "      ") }
            return "    \(quote(name)): [\n" + list.joined(separator: ",\n") + "\n    ]"
        }
        top.append("  \"sections\": {\n" + sections.joined(separator: ",\n") + (sections.isEmpty ? "}" : "\n  }"))

        for name in ["issues", "healthy", "skipped", "errors"] {
            let items = listSections(report).filter { $0.name == name && $0.index != nil }
            let body = items.map { "    " + object($0, indent: "    ") }
            top.append("  \(quote(name)): " + (body.isEmpty ? "[]" : "[\n" + body.joined(separator: ",\n") + "\n  ]"))
        }
        out += top.joined(separator: ",\n") + "\n}\n"
        return out
    }

    static func object(_ s: ReportSection, indent: String) -> String {
        let fields = s.fields.map { "\(indent)  \(quote($0.key)): \(jsonValue($0.value))" }
        return fields.isEmpty ? "{}" : "{\n" + fields.joined(separator: ",\n") + "\n\(indent)}"
    }

    static func jsonValue(_ value: ReportValue) -> String {
        switch value {
        case .text(let s): quote(clean(s))
        case .int(let i): String(i)
        case .number(let d): number(d)
        case .bool(let b): b ? "true" : "false"
        case .list(let l): "[" + l.map { quote(clean($0)) }.joined(separator: ", ") + "]"
        case .unknown: "null"
        case .notApplicable: "\"n/a\""
        }
    }

    static func quote(_ s: String) -> String {
        var out = "\""
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case _ where scalar.value < 0x20: out += String(format: "\\u%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }
}

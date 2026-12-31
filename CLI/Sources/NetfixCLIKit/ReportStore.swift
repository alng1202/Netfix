import Foundation

/// Where reports are saved: `~/Netfix/txt/` (read with `cat`) and `~/Netfix/json/` (for programs), one file each per
/// run, named `netfix_<serial>_<YYYY-MM-DD>_<HHMMSS>Z`. Reports older than 90 days are deleted on each run.
public struct ReportStore {
    public static let keepDays = 90

    public let folder: URL

    /// `--report_out <dir>`, else `NETFIX_REPORTS_DIR`, else `~/Netfix`.
    public init(folder: URL? = nil) {
        if let folder {
            self.folder = folder
        } else if let env = ProcessInfo.processInfo.environment["NETFIX_REPORTS_DIR"], !env.isEmpty {
            self.folder = URL(fileURLWithPath: (env as NSString).expandingTildeInPath)
        } else {
            self.folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Netfix")
        }
    }

    public var textFolder: URL { folder.appendingPathComponent("txt") }
    public var jsonFolder: URL { folder.appendingPathComponent("json") }

    /// "netfix_C02EXAMPLE01_2026-12-08_170211Z". The serial keeps letters, digits and dashes only.
    public static func baseName(serial: String, date: Date) -> String {
        let safe = String(serial.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "-" }
            .map(Character.init))
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd_HHmmss"
        return "netfix_\(safe.isEmpty ? "unknown" : safe)_\(f.string(from: date))Z"
    }

    /// The date in a report's file name, or nil when it isn't a Netfix report name.
    public static func date(inName name: String) -> Date? {
        let stem = (name as NSString).deletingPathExtension
        guard stem.hasPrefix("netfix_"), stem.hasSuffix("Z") else { return nil }
        let parts = stem.dropLast().split(separator: "_")
        guard parts.count >= 4 else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd_HHmmss"
        return f.date(from: "\(parts[parts.count - 2])_\(parts[parts.count - 1])")
    }

    /// Writes both files and returns their paths.
    public func save(_ report: Report) throws -> (text: URL, json: URL) {
        let fm = FileManager.default
        try fm.createDirectory(at: textFolder, withIntermediateDirectories: true)
        try fm.createDirectory(at: jsonFolder, withIntermediateDirectories: true)
        let serial: String = if case .text(let s) = report.serial { s } else { "unknown" }
        let base = Self.baseName(serial: serial, date: report.created)
        let text = textFolder.appendingPathComponent(base + ".txt")
        let json = jsonFolder.appendingPathComponent(base + ".json")
        try ReportFormat.text(report).write(to: text, atomically: true, encoding: .utf8)
        try ReportFormat.json(report).write(to: json, atomically: true, encoding: .utf8)
        return (text, json)
    }

    /// Deletes reports older than `keepDays` (by the date in their name) from both folders. Only files named like
    /// Netfix reports are touched. Returns how many were deleted.
    @discardableResult
    public func prune(now: Date = Date()) -> Int {
        let cutoff = now.addingTimeInterval(-Double(Self.keepDays) * 86_400)
        var removed = 0
        for dir in [textFolder, jsonFolder] {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
            for name in names where name.hasSuffix(".txt") || name.hasSuffix(".json") {
                guard let date = Self.date(inName: name), date < cutoff else { continue }
                if (try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))) != nil { removed += 1 }
            }
        }
        return removed
    }
}

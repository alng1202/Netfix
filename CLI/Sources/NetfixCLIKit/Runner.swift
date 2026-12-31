import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif os(Windows)
import ucrt
#endif

/// This computer's main connection, as each OS reads it.
public struct LocalNetwork: Equatable {
    public var interface: String
    public var ip: String?
    public var prefix: Int?
    public var gateway: String?
    /// A default route exists (macOS: the system says so; Windows: there's a 0.0.0.0/0 route). Reported in
    /// `network-info`; nothing past the router is contacted to find it out.
    public var online: Bool

    public init(interface: String, ip: String?, prefix: Int?, gateway: String?, online: Bool) {
        self.interface = interface
        self.ip = ip
        self.prefix = prefix
        self.gateway = gateway
        self.online = online
    }
}

/// What each OS provides to the shared `netfix` runner.
public protocol NetfixPlatform {
    /// "macos" or "windows".
    var os: String { get }
    var version: String { get }
    /// How to call `netfix` over SSH, e.g. "/usr/local/bin/netfix".
    var programPath: String { get }
    /// Fills the report header: OS version, hostname, serial.
    func identify(_ report: Report) async
    func localNetwork() async -> LocalNetwork?
    /// IP → MAC address from the neighbour (ARP) table.
    func neighbors() async -> [String: String]
    /// Runs one command into `report`. `progress` shows a line on the terminal while it works.
    func collect(_ inv: CLIInvocation, into report: Report, progress: @escaping (String) -> Void) async
}

public enum CLIExit {
    public static let ok: Int32 = 0
    public static let issues: Int32 = 1
    public static let usage: Int32 = 2
    public static let partial: Int32 = 3
    public static let failed: Int32 = 4
}

public enum CLIRunner {
    /// Parses, runs, saves and prints. Returns the exit code.
    public static func main(_ platform: NetfixPlatform, args: [String]) async -> Int32 {
        let inv: CLIInvocation
        do { inv = try CLIParser.parse(args) } catch let e as CLIUsageError {
            FileHandle.standardError.write(Data("netfix: \(e.message)\nRun 'netfix --help' for the list of commands.\n".utf8))
            return CLIExit.usage
        } catch { return CLIExit.usage }

        switch inv.command {
        case .help:
            print(CLIHelp.text(os: platform.os, version: platform.version, programPath: platform.programPath), terminator: "")
            return CLIExit.ok
        case .version:
            print("netfix \(platform.version) (\(platform.os), schema \(Report.schema))")
            return CLIExit.ok
        case .capabilities:
            print(CLIHelp.capabilities(os: platform.os, version: platform.version, programPath: platform.programPath), terminator: "")
            return CLIExit.ok
        default: break
        }

        let report = Report(command: inv.command.rawValue, args: inv.raw, os: platform.os, netfixVersion: platform.version)
        #if os(Windows)
        let showProgress = !inv.quiet && _isatty(2) != 0
        #else
        let showProgress = !inv.quiet && isatty(STDERR_FILENO) == 1
        #endif
        let progress: (String) -> Void = { line in
            guard showProgress else { return }
            FileHandle.standardError.write(Data("\u{1B}[2K\rnetfix: \(line)".utf8))
        }
        let start = Date()
        progress("starting…")
        await platform.identify(report)
        await platform.collect(inv, into: report, progress: progress)
        if showProgress { FileHandle.standardError.write(Data("\u{1B}[2K\r".utf8)) }
        report.durationMs = Int(Date().timeIntervalSince(start) * 1000)
        if inv.redact { report.redact() }

        var saved: (text: URL, json: URL)?
        if inv.save {
            let store = ReportStore(folder: inv.reportOut.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) })
            store.prune()
            do { saved = try store.save(report) } catch {
                FileHandle.standardError.write(Data("netfix: couldn't save the report in \(store.folder.path): \(error.localizedDescription)\n".utf8))
                print(inv.printFormat == "json" ? ReportFormat.json(report) : ReportFormat.text(report), terminator: "")
                return CLIExit.failed
            }
        }

        // Not saving (the default), or --print given: the report itself goes to stdout.
        if saved == nil || inv.printFormat != nil {
            print(inv.printFormat == "json" ? ReportFormat.json(report) : ReportFormat.text(report), terminator: "")
            if let saved { FileHandle.standardError.write(Data("netfix: saved \(saved.text.path) and \(saved.json.path)\n".utf8)) }
        } else {
            print("netfix: \(report.summary)")
            if let saved {
                print("txt:  \(saved.text.path)")
                print("json: \(saved.json.path)")
            }
        }
        return exitCode(report)
    }

    public static func exitCode(_ report: Report) -> Int32 {
        if !report.issues.isEmpty { return CLIExit.issues }
        if !report.skipped.isEmpty || !report.errors.isEmpty { return CLIExit.partial }
        return CLIExit.ok
    }
}

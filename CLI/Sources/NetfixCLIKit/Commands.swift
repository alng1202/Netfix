import Foundation

/// The `netfix` commands. Same names, options and report sections on every OS (see `CLI/docs/CLI-Convention.md`).
/// Look-only: nothing here changes the computer. Everything stays on this computer and its local
/// network; nothing contacts internet servers.
public enum CLICommand: String, CaseIterable {
    case deviceInfo = "device-info"
    case networkInfo = "network-info"
    case health
    case check
    case connectionTest = "connection-test"
    case scanLAN = "scan-lan"
    case hostInfo = "host-info"
    case printers
    case displays
    case bluetooth
    case audio
    case capabilities
    case help
    case version

    /// Other names people and agents may type. `--device_info`, `device_info` and `--device-info` all work too.
    static let aliases: [String: CLICommand] = [
        "info": .deviceInfo, "device": .deviceInfo, "network": .networkInfo, "scan": .check,
        "lan": .scanLAN, "host": .hostInfo, "sound": .audio,
        "monitors": .displays, "h": .help, "v": .version,
    ]

    public var summary: String {
        switch self {
        case .deviceInfo: "This computer: name, model, processor, memory, storage, OS, serial number, each connection's IP and MAC address"
        case .networkInfo: "Connections, router, DNS servers, Wi-Fi network and signal, VPNs, proxy"
        case .health: "Processor, memory, storage, temperature and battery, and the apps using the most"
        case .check: "Find problems: the computer, then the local network layer by layer (layers 1-4)"
        case .connectionTest: "Watch the connection to the router for a while (default 60 s)"
        case .scanLAN: "Devices on this computer's local network"
        case .hostInfo: "One device on this computer's network by IP address: does it answer, its name, MAC address and open services"
        case .printers: "Printers and whether they answer"
        case .displays: "Monitors and how they're connected"
        case .bluetooth: "Bluetooth on/off and devices, with battery levels"
        case .audio: "Speakers and microphones, which are in use, muted, volume"
        case .capabilities: "Every command, option and report section, as JSON (for agents)"
        case .help: "This help"
        case .version: "Netfix's version"
        }
    }

    /// Usage after the command name.
    public var usage: String {
        switch self {
        case .check: "[--scope all|network|performance|hardware|sound]"
        case .connectionTest: "[--seconds 60]"
        case .hostInfo: "<ip>"
        default: ""
        }
    }

    /// Commands that write a report (the rest print to the terminal only).
    public var writesReport: Bool { ![.capabilities, .help, .version].contains(self) }

    /// Report sections this command fills (besides issues/healthy/skipped/errors, which every report has).
    public var sections: [String] {
        switch self {
        case .deviceInfo: ["device", "interfaces"]
        case .networkInfo: ["network", "interfaces", "wifi", "vpns"]
        case .health: ["health", "top_cpu", "top_memory"]
        case .check: ["check", "layers", "layer_findings"]
        case .connectionTest: ["connection_test"]
        case .scanLAN: ["lan", "lan_devices"]
        case .hostInfo: ["host", "host_ports"]
        case .printers: ["printers"]
        case .displays: ["displays"]
        case .bluetooth: ["bluetooth", "bluetooth_devices"]
        case .audio: ["audio", "audio_outputs", "audio_inputs"]
        case .capabilities, .help, .version: []
        }
    }

    /// Finds a command from what was typed: `device-info`, `device_info`, `--device-info`.
    public static func find(_ typed: String) -> CLICommand? {
        var name = typed.lowercased()
        while name.hasPrefix("-") { name.removeFirst() }
        name = name.replacingOccurrences(of: "_", with: "-")
        return CLICommand(rawValue: name) ?? aliases[name]
    }
}

/// What `check --scope` looks at.
public enum CheckScopeOption: String, CaseIterable {
    /// The computer, network layers 1-4, sound and Bluetooth.
    case all
    /// Network layers 1-4: this computer's connection and its local network. `--scope local` means the same.
    case network
    /// Apps hogging the processor, memory or network.
    case performance
    /// Storage, temperature, monitors, dock, battery, printers.
    case hardware
    /// Speakers, microphone, camera and Bluetooth.
    case sound
}

/// A parsed command line.
public struct CLIInvocation: Equatable {
    public var command: CLICommand
    /// `host-info <ip>`.
    public var target: String?
    public var scope: CheckScopeOption = .all
    public var seconds = 60
    /// `--report_out <dir>`: where txt/ and json/ go (default ~/Netfix); implies `--save`.
    public var reportOut: String?
    /// `--print txt|json`: the format the report is printed in (text unless `--print json`).
    /// With `--save`, the report is printed only when `--print` is given.
    public var printFormat: String?
    /// `--save` (or `--report_out`): also save the report as .txt and .json files. Off by default.
    public var save = false
    public var redact = false
    /// `--quiet`: no progress messages.
    public var quiet = false
    /// The arguments as typed, recorded in the report's header.
    public var raw: [String] = []
}

public struct CLIUsageError: Error, Equatable {
    public let message: String
}

public enum CLIParser {
    /// Parses everything after the program name. Empty → help.
    public static func parse(_ args: [String]) throws -> CLIInvocation {
        var inv = CLIInvocation(command: .help)
        inv.raw = args
        var positional: [String] = []
        var command: CLICommand?
        var i = 0
        func value(_ flag: String) throws -> String {
            i += 1
            guard i < args.count, !args[i].hasPrefix("--") else { throw CLIUsageError(message: "\(flag) needs a value") }
            return args[i]
        }
        while i < args.count {
            let arg = args[i]
            var flag = arg
            var inline: String?
            if arg.hasPrefix("--"), let eq = arg.firstIndex(of: "=") {
                flag = String(arg[..<eq])
                inline = String(arg[arg.index(after: eq)...])
            }
            let next: () throws -> String = { if let inline { return inline }; return try value(flag) }
            switch flag.replacingOccurrences(of: "_", with: "-") {
            case "--scope":
                let s = try next().lowercased()
                guard let scope = CheckScopeOption(rawValue: s == "full" ? "all" : s == "local" ? "network" : s) else {
                    throw CLIUsageError(message: "--scope must be one of: " + CheckScopeOption.allCases.map(\.rawValue).joined(separator: ", "))
                }
                inv.scope = scope
            case "--seconds":
                guard let n = Int(try next()), (5...600).contains(n) else { throw CLIUsageError(message: "--seconds must be 5 to 600") }
                inv.seconds = n
            case "--report-out": inv.reportOut = try next(); inv.save = true
            case "--print", "--format":
                let f = try next().lowercased()
                guard ["txt", "text", "json"].contains(f) else { throw CLIUsageError(message: "--print must be txt or json") }
                inv.printFormat = f == "text" ? "txt" : f
            case "--save": inv.save = true
            case "--redact": inv.redact = true
            case "--quiet", "-q": inv.quiet = true
            case "--help", "-h": if command == nil { command = .help } else { positional.append("--help") }
            case "--version": command = command ?? .version
            default:
                if command == nil, let c = CLICommand.find(arg) {
                    command = c
                } else if arg.hasPrefix("-") && command != .hostInfo {
                    throw CLIUsageError(message: "unknown option \(arg)")
                } else {
                    positional.append(arg)
                }
            }
            i += 1
        }
        if command == nil, let first = positional.first {
            throw CLIUsageError(message: "unknown command \(first)")
        }
        inv.command = command ?? .help
        // `netfix check --help` shows help.
        if positional == ["--help"] { inv.command = .help; return inv }
        switch inv.command {
        case .hostInfo:
            guard let target = positional.first else {
                throw CLIUsageError(message: "\(inv.command.rawValue) needs \(inv.command.usage), e.g. netfix \(inv.command.rawValue) 192.168.1.20")
            }
            guard positional.count == 1 else { throw CLIUsageError(message: "too many arguments: \(positional.dropFirst().joined(separator: " "))") }
            inv.target = target
        default:
            if !positional.isEmpty { throw CLIUsageError(message: "unexpected argument \(positional[0])") }
        }
        return inv
    }
}

public enum CLIHelp {
    /// `netfix --help`.
    public static func text(os: String, version: String, programPath: String) -> String {
        let width = 30
        func row(_ c: CLICommand) -> String {
            let name = c.rawValue + (c.usage.isEmpty ? "" : " " + c.usage)
            if name.count > width { return "  \(name)\n  " + String(repeating: " ", count: width) + "  " + c.summary }
            return "  " + name.padding(toLength: width, withPad: " ", startingAt: 0) + "  " + c.summary
        }
        let info: [CLICommand] = [.deviceInfo, .networkInfo, .health, .printers, .displays, .bluetooth, .audio]
        let checks: [CLICommand] = [.check, .connectionTest, .scanLAN, .hostInfo]
        let other: [CLICommand] = [.capabilities, .help, .version]
        return """
        Netfix \(version) (\(os)): finds out why this computer or its local network isn't working properly.

        Usage: netfix <command> [options]

        Information
        \(info.map(row).joined(separator: "\n"))

        Checks
        \(checks.map(row).joined(separator: "\n"))

        Other
        \(other.map(row).joined(separator: "\n"))

        Options
          --print txt|json                Print the report as text (default) or JSON
          --save                          Also save the report (txt and json files) and print their paths
          --report_out <folder>           Save the report here instead of ~/Netfix (implies --save)
          --redact                        Hide serial numbers, hardware IDs, MAC addresses and names
          --quiet                         No progress messages

        Reports
          The report prints to the terminal; nothing is saved unless you ask.
          With --save, the same report is saved twice and both paths are printed:
            ~/Netfix/txt/netfix_<serial>_<date>_<time>Z.txt    read it:  cat <path>
            ~/Netfix/json/netfix_<serial>_<date>_<time>Z.json  for programs
          Saved reports older than \(ReportStore.keepDays) days are deleted automatically.
          Format: CLI/docs/CLI-Convention.md (schema \(Report.schema)).

        Exit codes
          0 nothing wrong   1 problems found   2 bad command or option   3 some checks skipped   4 Netfix failed

        Examples
          netfix device-info
          netfix check --scope network
          netfix host-info 192.168.1.20
          netfix check --print json
          ssh user@192.168.1.27 \(programPath) check

        """
    }

    /// `netfix capabilities`: everything an agent needs to drive `netfix`, as JSON.
    public static func capabilities(os: String, version: String, programPath: String) -> String {
        let commands = CLICommand.allCases.map { c in
            """
                {"name": \(ReportFormat.quote(c.rawValue)), "usage": \(ReportFormat.quote("netfix " + c.rawValue + (c.usage.isEmpty ? "" : " " + c.usage))), \
            "summary": \(ReportFormat.quote(c.summary)), "writes_report": \(c.writesReport), \
            "sections": [\(c.sections.map(ReportFormat.quote).joined(separator: ", "))]}
            """
        }
        let aliases = CLICommand.aliases.sorted { $0.key < $1.key }.map { "\(ReportFormat.quote($0.key)): \(ReportFormat.quote($0.value.rawValue))" }
        return """
        {
          "schema": \(ReportFormat.quote(Report.schema)),
          "netfix_version": \(ReportFormat.quote(version)),
          "os": \(ReportFormat.quote(os)),
          "program": \(ReportFormat.quote(programPath)),
          "look_only": true,
          "reports": {
            "folder": \(ReportFormat.quote(ReportStore().folder.path)),
            "txt": "<folder>/txt/netfix_<serial>_<YYYY-MM-DD>_<HHMMSS>Z.txt",
            "json": "<folder>/json/netfix_<serial>_<YYYY-MM-DD>_<HHMMSS>Z.json",
            "keep_days": \(ReportStore.keepDays),
            "stdout": "the report itself (text, or JSON with --print json). With --save: line 1 'netfix: <summary>', then 'txt:  <path>' and 'json: <path>'.",
            "saved_only_with": "--save or --report_out"
          },
          "values": {"unknown": "could not be read (json null)", "n/a": "does not exist on this computer or OS", \
        "lists": "txt: '  - item' lines, json: arrays", "times": "ISO 8601 UTC", "units": "in the key name (_ms, _mbps, _gb, _percent, _c)"},
          "exit_codes": {"0": "nothing wrong", "1": "problems found", "2": "bad command or option", "3": "some checks skipped", "4": "Netfix failed"},
          "options": ["--print txt|json", "--save", "--report_out <folder>", "--redact", "--quiet", "--scope all|network|performance|hardware|sound", "--seconds <5-600>"],
          "check_scopes": [\(CheckScopeOption.allCases.map { ReportFormat.quote($0.rawValue) }.joined(separator: ", "))],
          "aliases": {\(aliases.joined(separator: ", "))},
          "commands": [
        \(commands.joined(separator: ",\n"))
          ]
        }

        """
    }
}

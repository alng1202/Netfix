import Foundation

/// Where each printer is on the network, worked out fresh on every run, so an address that changed (say, after the
/// router restarted and handed out new ones) shows up as it is now, not as it was when the printer was added.
///
/// - `address_in_settings`: what this computer prints to: an IP address, a name, or the printer's announced
///   (Bonjour) name.
/// - `address_type`: `fixed_ip` (breaks if the printer's address changes), `name` or `bonjour` (follow it), `usb`.
/// - `ip_address`: where the printer is right now: the name looked up now, or the fixed address.
/// - `network_name`: the printer's own name on the network (`PRN00001.local`), which stays the same when its address
///   changes; found when the printer announces itself (Bonjour). `unknown` when it doesn't.
public enum PrinterAddress {
    public struct Details: Equatable {
        public var inSettings: ReportValue
        public var type: String
        public var ip: ReportValue
        public var networkName: ReportValue
        /// Fixed IP printers only: the printer was found by its network name at this other address, so printing to
        /// `inSettings` fails.
        public var movedTo: String?
    }

    /// A printer's network name (`PRN00001-2.local`) and the address it has now.
    public struct Announced: Equatable {
        public var instance: String
        public var host: String
        public var ip: String?
        public init(instance: String, host: String, ip: String? = nil) {
            self.instance = instance
            self.host = host
            self.ip = ip
        }
    }

    /// The device address from a printer URI: `ipp://10.0.0.5/ipp`, `lpd://printer.example`, `socket://10.0.0.5:9100`,
    /// `dnssd://Den%20-%20Laser._ipp._tcp.local./?uuid=…`, `usb://…`. (kind, host or Bonjour name).
    public static func classify(uri: String) -> (type: String, value: String?) {
        guard let url = URL(string: uri), let scheme = url.scheme?.lowercased() else { return ("other", nil) }
        switch scheme {
        case "usb", "file", "serial", "parallel": return ("usb", nil)
        case "dnssd", "mdns":
            // The host part is the announced name plus its service type; URL() leaves it percent-encoded.
            let rest = uri.dropFirst(scheme.count + 3).split(separator: "/", maxSplits: 1).first.map(String.init) ?? ""
            let decoded = rest.removingPercentEncoding ?? rest
            return ("bonjour", instanceName(decoded))
        default:
            guard let host = url.host, !host.isEmpty else { return ("other", nil) }
            return (Net.isIPv4(host) ? "fixed_ip" : "name", host)
        }
    }

    /// `Den - Laser - Brother._ipp._tcp.local.` → `Den - Laser - Brother`.
    static func instanceName(_ s: String) -> String {
        var t = s
        if t.hasSuffix(".") { t.removeLast() }
        if t.lowercased().hasSuffix(".local") { t.removeLast(6) }
        if let r = t.range(of: #"\._[A-Za-z0-9-]+\._(tcp|udp)$"#, options: .regularExpression) { t.removeSubrange(r) }
        return t
    }

    /// `lpstat -v`: "device for X: ipp://10.0.0.5/ipp" → queue X: its URI.
    public static func lpstatURIs(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) where line.hasPrefix("device for ") {
            let rest = line.dropFirst("device for ".count)
            guard let colon = rest.firstIndex(of: ":") else { continue }
            out[String(rest[..<colon])] = rest[rest.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return out
    }

    /// macOS `dns-sd -Z <type> local.`: one SRV line per printer, "Den\032-\032Copy._ipp._tcp SRV 0 0 631 PRN00001-2.local. ;…".
    public static func parseDNSSDZone(_ text: String) -> [Announced] {
        var out: [Announced] = []
        for line in text.split(whereSeparator: \.isNewline) where !line.hasPrefix(";") {
            let words = line.split(whereSeparator: \.isWhitespace)
            guard let srv = words.firstIndex(of: "SRV"), srv > 0, words.count > srv + 4 else { continue }
            let instance = instanceName(unescapeDNS(String(words[0])))
            var host = String(words[srv + 4])
            if host.hasSuffix(".") { host.removeLast() }
            if !out.contains(where: { $0.instance == instance }) { out.append(Announced(instance: instance, host: host)) }
        }
        return out
    }

    /// Linux `avahi-browse -rpt <type>`: "=;eth0;IPv4;Den\032-\032Copy;_ipp._tcp;local;PRN00001.local;10.0.0.5;631;…".
    public static func parseAvahi(_ text: String) -> [Announced] {
        var out: [Announced] = []
        for line in text.split(whereSeparator: \.isNewline) where line.hasPrefix("=") {
            let f = line.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
            guard f.count > 7, f[2] == "IPv4" else { continue }
            let a = Announced(instance: unescapeDNS(f[3]), host: f[6], ip: Net.isIPv4(f[7]) ? f[7] : nil)
            if !out.contains(where: { $0.instance == a.instance }) { out.append(a) }
        }
        return out
    }

    /// DNS-SD escapes: `\032` (decimal byte) and `\.`.
    static func unescapeDNS(_ s: String) -> String {
        var bytes: [UInt8] = []
        let u = Array(s.utf8)
        var i = 0
        while i < u.count {
            let isDigit = { (j: Int) in j < u.count && u[j] >= UInt8(ascii: "0") && u[j] <= UInt8(ascii: "9") }
            if u[i] == UInt8(ascii: "\\"), isDigit(i + 1), isDigit(i + 2), isDigit(i + 3),
               let n = Int(String(decoding: u[(i + 1)...(i + 3)], as: UTF8.self)), n < 256 {
                bytes.append(UInt8(n)); i += 4
            } else if u[i] == UInt8(ascii: "\\"), i + 1 < u.count {
                bytes.append(u[i + 1]); i += 2
            } else {
                bytes.append(u[i]); i += 1
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Printers announcing themselves on this network right now (about 3 seconds), with their current addresses.
    /// Empty when the OS has no tool for it (Windows, Linux without Avahi).
    public static func announced(timeout: TimeInterval = 3) async -> [Announced] {
        let types = ["_ipp._tcp", "_ipps._tcp", "_pdl-datastream._tcp", "_printer._tcp"]
        var found: [Announced] = []
        #if os(macOS)
        await withTaskGroup(of: [Announced].self) { group in
            for type in types {
                group.addTask { parseDNSSDZone(await Exec.run("/usr/bin/dns-sd", ["-Z", type, "local."], timeout: timeout).text) }
            }
            for await list in group { found += list.filter { a in !found.contains { $0.instance == a.instance } } }
        }
        #elseif os(Linux)
        guard Exec.resolve("avahi-browse") != nil else { return [] }
        for type in types {
            let list = parseAvahi(await Exec.run("avahi-browse", ["-rpt", type], timeout: timeout + 2).text)
            found += list.filter { a in !found.contains { $0.instance == a.instance } }
        }
        #endif
        // The current address of each network name, looked up now.
        return await withTaskGroup(of: Announced.self) { group in
            for a in found {
                group.addTask {
                    if a.ip != nil { return a }
                    var resolved = a
                    resolved.ip = await Net.resolve(a.host, timeout: 3).addresses.first
                    return resolved
                }
            }
            var out: [Announced] = []
            for await a in group { out.append(a) }
            return out.sorted { $0.instance < $1.instance }
        }
    }

    /// The four address fields for one printer, from its URI and what's announced on the network now.
    public static func details(uri: String?, announced: [Announced], resolve: (String) async -> String? = { await Net.resolve($0, timeout: 3).addresses.first }) async -> Details {
        guard let uri else { return Details(inSettings: .unknown, type: "other", ip: .unknown, networkName: .unknown) }
        let (type, value) = classify(uri: uri)
        switch type {
        case "usb":
            return Details(inSettings: .text("usb"), type: type, ip: .notApplicable, networkName: .notApplicable)
        case "bonjour":
            let match = value.flatMap { name in announced.first { $0.instance.caseInsensitiveCompare(name) == .orderedSame } }
            return Details(inSettings: .of(value), type: type, ip: .of(match?.ip), networkName: .of(match?.host))
        case "fixed_ip":
            let match = announced.first { $0.ip == value }
            return Details(inSettings: .of(value), type: type, ip: .of(value), networkName: .of(match?.host))
        case "name":
            let ip = await value.asyncFlatMap(resolve)
            let isLocal = value?.lowercased().hasSuffix(".local") == true
            let match = announced.first { ($0.ip != nil && $0.ip == ip) || $0.host.caseInsensitiveCompare(value ?? "") == .orderedSame }
            return Details(inSettings: .of(value), type: type, ip: .of(ip), networkName: .of(isLocal ? value : match?.host))
        default:
            return Details(inSettings: .of(value), type: type, ip: .unknown, networkName: .unknown)
        }
    }

    /// Every printer's address details, looked up now. Remembers each fixed-IP printer's network name while it's at
    /// its address, so when its address changes (say, after the router restarted) it's found again by name.
    public static func lookUp(queues: [String], uris: [String: String], defaults: UserDefaults = .standard,
                              announce: () async -> [Announced] = { await announced() }) async -> [String: Details] {
        let networked = queues.contains { uris[$0].map { classify(uri: $0).type != "usb" } ?? false }
        let found = networked ? await announce() : []
        var names = defaults.dictionary(forKey: memoryKey) as? [String: String] ?? [:]
        var out: [String: Details] = [:]
        for queue in queues {
            var d = await details(uri: uris[queue], announced: found)
            guard d.type == "fixed_ip", case .text(let ip) = d.inSettings else { out[queue] = d; continue }
            let atIP: String? = if case .text(let h) = d.networkName { h } else { nil }
            let remembered = names[queue]
            if let remembered, atIP.map({ $0.caseInsensitiveCompare(remembered) != .orderedSame }) ?? true {
                // Not at its address (or something else is): look for it by name among the printers announced now.
                if let now = found.first(where: { $0.host.caseInsensitiveCompare(remembered) == .orderedSame })?.ip, now != ip {
                    d.movedTo = now
                    d.ip = .text(now)
                    d.networkName = .text(remembered)
                }
            } else if let atIP {
                names[queue] = atIP
            }
            out[queue] = d
        }
        defaults.set(names, forKey: memoryKey)
        return out
    }

    /// Where `lookUp` remembers printers' network names (queue → name), in the app's settings.
    public static let memoryKey = "PrinterNetworkNames"

    /// The problem for a printer whose IP address moved: says from where to where, nothing more.
    public static func movedIssue(name: String, queue: String, _ d: Details) -> ReportIssue? {
        guard let to = d.movedTo, case .text(let from) = d.inSettings, case .text(let host) = d.networkName else { return nil }
        return ReportIssue(
            code: "printers.printer_moved_\(ReportCode.snake(queue))", severity: "problem", layer: 3, topic: "printers",
            title: "\(name)'s IP address moved",
            explanation: "It moved from \(from) to \(to).", technical: "network name: \(host)")
    }

    /// Writes the four fields into a `[printers.N]` section.
    public static func add(_ d: Details, to s: inout ReportSection) {
        s["address_in_settings"] = d.inSettings
        s["address_type"] = .text(d.type)
        s["ip_address"] = d.ip
        s["network_name"] = d.networkName
    }
}

extension Optional {
    func asyncFlatMap<U>(_ f: (Wrapped) async -> U?) async -> U? {
        guard let self else { return nil }
        return await f(self)
    }
}

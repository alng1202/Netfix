import Foundation
import NetfixCLIKit

/// Pure parsers for what Windows tools print: the JSON Netfix's PowerShell scripts write (`WindowsScripts`), and
/// `netsh wlan show interfaces` and `arp -a`. No Windows calls here, so they're tested on macOS with sample output
/// (`Windows/Tests/NetfixWindowsTests`).
public enum WindowsParse {
    // MARK: - JSON from PowerShell

    public static let beginMarker = "NETFIX-JSON-BEGIN"
    public static let endMarker = "NETFIX-JSON-END"

    /// The JSON between the markers (PowerShell can mix progress or error text into the output).
    public static func json(_ output: String) -> Any? {
        guard let start = output.range(of: beginMarker), let end = output.range(of: endMarker, range: start.upperBound..<output.endIndex)
        else { return nil }
        let body = output[start.upperBound..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, body != "null" else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(body.utf8), options: [.fragmentsAllowed])
    }

    static func dict(_ v: Any?) -> [String: Any] { v as? [String: Any] ?? [:] }
    /// PowerShell 5.1 writes a one-item list as the item itself, and an empty one as null.
    static func list(_ v: Any?) -> [[String: Any]] {
        if let a = v as? [Any] { return a.compactMap { $0 as? [String: Any] } }
        if let d = v as? [String: Any] { return [d] }
        return []
    }
    static func str(_ v: Any?) -> String? {
        if let s = v as? String { let t = s.trimmingCharacters(in: .whitespacesAndNewlines); return t.isEmpty ? nil : t }
        if let n = v as? NSNumber, !(v is Bool) { return n.stringValue }
        return nil
    }
    static func strings(_ v: Any?) -> [String] {
        if let a = v as? [Any] { return a.compactMap(str) }
        return str(v).map { [$0] } ?? []
    }
    static func num(_ v: Any?) -> Double? {
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String { return Double(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }
    static func int(_ v: Any?) -> Int? { num(v).map { Int($0) } }
    static func bool(_ v: Any?) -> Bool? {
        if let b = v as? Bool { return b }
        if let n = v as? NSNumber { return n.intValue != 0 }
        if let s = v as? String { return ["true", "1", "yes"].contains(s.lowercased()) ? true : ["false", "0", "no"].contains(s.lowercased()) ? false : nil }
        return nil
    }
    static func date(_ v: Any?) -> Date? {
        guard let s = str(v) else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        // .NET's "o" format has 7 decimal places; keep 3.
        if let dot = s.firstIndex(of: "."), let zone = s[dot...].firstIndex(where: { $0 == "Z" || $0 == "+" || $0 == "-" }) {
            let trimmed = String(s[..<dot]) + "." + String(s[s.index(after: dot)..<zone].prefix(3)) + String(s[zone...])
            if let d = f.date(from: trimmed) { return d }
        }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }

    // MARK: - This computer

    public struct System: Equatable {
        public var caption: String?
        public var version: String?
        public var build: String?
        public var displayVersion: String?
        public var architecture: String?
        public var lastBoot: Date?
        public var memoryTotalKB: Double?
        public var memoryFreeKB: Double?
        public var manufacturer: String?
        public var model: String?
        public var productVersion: String?
        public var computerName: String?
        public var hostname: String?
        public var user: String?
        public var serial: String?
        public var machineGuid: String?
        public var uuid: String?
        public var cpuName: String?
        public var cpuLoad: Double?
        public var diskSizeBytes: Double?
        public var diskFreeBytes: Double?
        public var drive: String?
        public var batteries: [(percent: Int?, status: Int?)] = []
        public var pageFileMB: Double?
        public var thermalTenthsKelvin: [Double] = []

        public static func == (a: System, b: System) -> Bool {
            a.caption == b.caption && a.serial == b.serial && a.model == b.model && a.lastBoot == b.lastBoot
        }

        /// "Windows 11 Pro" (without "Microsoft").
        public var osName: String? { caption.map { $0.replacingOccurrences(of: "Microsoft ", with: "") } }
        /// "23H2 (build 22631)".
        public var osVersion: String? {
            switch (displayVersion, build) {
            case let (d?, b?): "\(d) (build \(b))"
            case let (nil, b?): "build \(b)"
            case let (d?, nil): d
            default: nil
            }
        }
        /// Lenovo puts the machine type ("20XW00A1US") in Model and the name people know ("ThinkPad X1 Carbon Gen 9")
        /// in the product's Version.
        public var friendlyModel: String? {
            let maker = manufacturer.flatMap { isPlaceholder($0) ? nil : $0 }
            var name = model.flatMap { isPlaceholder($0) ? nil : $0 }
            if maker?.uppercased().contains("LENOVO") == true, let v = productVersion, !isPlaceholder(v) { name = v }
            guard let name else { return maker }
            guard let maker, !name.lowercased().hasPrefix(maker.lowercased().split(separator: " ").first.map(String.init) ?? maker.lowercased())
            else { return name }
            let shortMaker = maker.replacingOccurrences(of: " Inc.", with: "").replacingOccurrences(of: " Corporation", with: "")
                .replacingOccurrences(of: "LENOVO", with: "Lenovo")
            return "\(shortMaker) \(name)"
        }
        /// The maker's serial number, else the Windows machine ID (`serial_source: machine_id`).
        public var serialNumber: (value: String?, source: String) {
            if let s = serial, !isPlaceholder(s) { return (s, "hardware") }
            return (machineGuid, "machine_id")
        }
        /// Hottest ACPI thermal zone, °C (readable as administrator only, on some PCs).
        public var temperatureC: Double? {
            thermalTenthsKelvin.map { $0 / 10 - 273.15 }.filter { $0 > 0 && $0 < 150 }.max()
        }
        /// (percent, charging, power source) from Win32_Battery's BatteryStatus: 1 = on battery, 2 = on AC,
        /// 3 = fully charged, 6–9 = charging.
        public var battery: (present: Bool, percent: Int?, charging: Bool?, source: String) {
            guard let b = batteries.first else { return (false, nil, nil, "ac") }
            let onBattery = b.status.map { [1, 4, 5, 11].contains($0) }
            let charging = b.status.map { [2, 3, 6, 7, 8, 9].contains($0) }
            return (true, b.percent, charging, onBattery == true ? "battery" : "ac")
        }
    }

    /// "To be filled by O.E.M.", "Default string", "System Serial Number", "0" and the like.
    public static func isPlaceholder(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespaces).lowercased()
        return t.isEmpty || t.allSatisfy { $0 == "0" || $0 == " " || $0 == "-" } || t.contains("o.e.m") || t.contains("default string")
            || t.contains("system serial") || t.contains("system product") || t.contains("system manufacturer") || t == "none"
            || t == "not specified" || t == "not applicable" || t == "chassis serial number"
    }

    public static func system(_ json: Any?) -> System {
        let d = dict(json)
        var s = System()
        s.caption = str(d["caption"])
        s.version = str(d["version"])
        s.build = str(d["build"])
        s.displayVersion = str(d["displayVersion"])
        s.architecture = str(d["architecture"])
        s.lastBoot = date(d["lastBoot"])
        s.memoryTotalKB = num(d["memoryTotalKB"])
        s.memoryFreeKB = num(d["memoryFreeKB"])
        s.manufacturer = str(d["manufacturer"])
        s.model = str(d["model"])
        s.productVersion = str(d["productVersion"])
        s.computerName = str(d["computerName"])
        s.hostname = str(d["hostname"])
        s.user = str(d["user"])
        s.serial = str(d["serial"])
        s.machineGuid = str(d["machineGuid"])
        s.uuid = str(d["uuid"])
        s.cpuName = str(d["cpuName"])
        s.cpuLoad = num(d["cpuLoad"])
        s.diskSizeBytes = num(d["diskSize"])
        s.diskFreeBytes = num(d["diskFree"])
        s.drive = str(d["drive"])
        s.batteries = list(d["batteries"]).map { (int($0["percent"]), int($0["status"])) }
        s.pageFileMB = num(d["pageFileMB"])
        s.thermalTenthsKelvin = (d["thermalTenthsK"] as? [Any] ?? (d["thermalTenthsK"].map { [$0] } ?? [])).compactMap(num)
        return s
    }

    /// "AMD64" → "x86_64", "ARM64" → "arm64", like the other OSes.
    public static func architecture(_ a: String?) -> String? {
        switch a?.uppercased() {
        case "AMD64", "X64": "x86_64"
        case "ARM64": "arm64"
        case "X86": "x86"
        case let other: other?.lowercased()
        }
    }

    /// Two samples of every process's processor time, `seconds` apart → processor use (% of one core) and memory.
    public static func processes(_ json: Any?) -> [Net.ProcessUse] {
        let d = dict(json)
        let seconds = max(num(d["seconds"]) ?? 0.5, 0.1)
        return list(d["processes"]).compactMap { p in
            guard let pid = int(p["pid"]), let name = str(p["name"]), pid != 0 else { return nil }
            let before = num(p["cpu0"]), after = num(p["cpu1"])
            let cpu = (before != nil && after != nil) ? max(0, (after! - before!) / seconds * 100) : 0
            return Net.ProcessUse(pid: pid, cpuPercent: cpu, memoryMB: num(p["mb"]) ?? 0, name: name)
        }
    }

    // MARK: - Network

    public struct Adapter: Equatable {
        public var index: Int
        public var name: String
        public var description: String
        public var status: String
        public var mac: String?
        public var permanentMac: String?
        public var speedBps: Double?
        public var media: String?
        public var hardware: Bool
        public var virtual: Bool

        static let vpnWords = ["vpn", "tap-windows", "tap-", "wintun", "wireguard", "tunnel", "openvpn", "anyconnect", "globalprotect",
                               "pangp", "fortinet", "forticlient", "juniper", "pulse secure", "zscaler", "perimeter 81", "harmony sase",
                               "check point", "tailscale", "zerotier", "nordlynx", "cloudflare warp", "sonicwall", "f5 ", "netskope"]

        public var isVPN: Bool { let d = (description + " " + name).lowercased(); return Self.vpnWords.contains { d.contains($0) } }
        public var isWiFi: Bool {
            let m = media?.lowercased() ?? ""
            let d = description.lowercased()
            return m.contains("802.11") || m.contains("wireless") || d.contains("wi-fi") || d.contains("wireless") || d.contains("802.11")
                || d.contains("wlan") || name.lowercased().hasPrefix("wi-fi") || name.lowercased().hasPrefix("wlan")
        }
        /// Virtual switches, Bluetooth networking, debuggers and the like: not a way onto the network for a person.
        public var isOtherVirtual: Bool {
            let d = description.lowercased()
            return d.contains("hyper-v") || d.contains("virtualbox") || d.contains("vmware") || d.contains("loopback")
                || d.contains("bluetooth") || d.contains("kernel debug") || d.contains("wi-fi direct") || d.contains("teredo")
        }
        public var type: String {
            if isVPN { return "vpn" }
            if isWiFi { return "wifi" }
            if isOtherVirtual { return "other" }
            if hardware || (media?.contains("802.3") ?? false) { return "ethernet" }
            return "other"
        }
        public var isUp: Bool { status.lowercased() == "up" }
        public var isDisabled: Bool { status.lowercased() == "disabled" }
        /// A real Wi-Fi card or network port.
        public var isPhysical: Bool { (type == "wifi" || type == "ethernet") && !virtual && !isOtherVirtual }
    }

    public struct Route: Equatable {
        public var index: Int
        public var nextHop: String?
        public var metric: Int
    }

    public struct Network: Equatable {
        public var adapters: [Adapter] = []
        public var ipv4: [(index: Int, ip: String, prefix: Int?, origin: String?)] = []
        public var ipv6: [(index: Int, ip: String)] = []
        public var routes: [Route] = []
        public var dhcp: [Int: Bool] = [:]
        public var interfaceMetric: [Int: Int] = [:]
        public var dns: [Int: [String]] = [:]
        public var proxyEnabled = false
        public var proxyServer: String?
        public var proxyPAC: String?
        public var vpns: [(name: String, status: String, tunnel: String?, staysOn: Bool?)] = []
        public var conflictEvents = 0
        public var firewallOff: [String] = []

        public static func == (a: Network, b: Network) -> Bool {
            a.adapters == b.adapters && a.routes == b.routes && a.dns == b.dns && a.ipv4.map(\.ip) == b.ipv4.map(\.ip)
        }

        public func adapter(_ index: Int) -> Adapter? { adapters.first { $0.index == index } }
        public func addresses(_ index: Int) -> [(index: Int, ip: String, prefix: Int?, origin: String?)] {
            ipv4.filter { $0.index == index && !$0.ip.hasPrefix("127.") }
        }

        /// The default route Windows prefers: lowest route + interface metric, on an adapter that's up.
        public var primaryRoute: Route? {
            routes.filter { adapter($0.index)?.isUp ?? true }
                .min { $0.metric + (interfaceMetric[$0.index] ?? 0) < $1.metric + (interfaceMetric[$1.index] ?? 0) }
        }

        /// The main connection: where the preferred default route goes, else the first connected card.
        public var primary: LocalNetwork? {
            let route = primaryRoute
            let index = route?.index
                ?? adapters.first { $0.isPhysical && $0.isUp && !addresses($0.index).isEmpty }?.index
                ?? adapters.first { $0.isPhysical && $0.type == "wifi" }?.index
                ?? adapters.first { $0.isPhysical }?.index
            guard let index, let a = adapter(index) else { return nil }
            let address = addresses(index).first { !$0.ip.hasPrefix("169.254.") } ?? addresses(index).first
            let hop = route?.nextHop.flatMap { $0 == "0.0.0.0" || $0.isEmpty ? nil : $0 }
            return LocalNetwork(interface: a.name, ip: address?.ip, prefix: address?.prefix, gateway: hop, online: route != nil)
        }

        /// The DNS servers of the main connection, then any other connected adapter's (a VPN's come first when on).
        public var dnsServers: [String] {
            var out: [String] = []
            let order = (primaryRoute.map { [$0.index] } ?? []) + adapters.filter(\.isUp).map(\.index)
            for i in order { for s in dns[i] ?? [] where !out.contains(s) { out.append(s) } }
            return out
        }

        /// "http=proxy:8080;https=proxy:8443" or "proxy:8080" → ["HTTP proxy:8080", …].
        public var proxies: [String] {
            var out: [String] = []
            if proxyEnabled, let server = proxyServer {
                for part in server.split(separator: ";") {
                    let kv = part.split(separator: "=", maxSplits: 1).map(String.init)
                    out.append(kv.count == 2 ? "\(kv[0].uppercased()) \(kv[1])" : "ALL \(kv[0])")
                }
            }
            if let pac = proxyPAC { out.append("PAC \(pac)") }
            return out
        }

    }

    public static func network(_ json: Any?) -> Network {
        let d = dict(json)
        var n = Network()
        n.adapters = list(d["adapters"]).compactMap { a in
            guard let index = int(a["index"]), let name = str(a["name"]) else { return nil }
            return Adapter(index: index, name: name, description: str(a["description"]) ?? name, status: str(a["status"]) ?? "Unknown",
                           mac: str(a["mac"]).map(mac), permanentMac: str(a["permanent"]).map(mac), speedBps: num(a["speed"]),
                           media: str(a["media"]), hardware: bool(a["hardware"]) ?? false, virtual: bool(a["virtual"]) ?? false)
        }
        n.ipv4 = list(d["ipv4"]).compactMap { a in
            guard let index = int(a["index"]), let ip = str(a["ip"]) else { return nil }
            return (index, ip, int(a["prefix"]), str(a["origin"]))
        }
        n.ipv6 = list(d["ipv6"]).compactMap { a in
            guard let index = int(a["index"]), let ip = str(a["ip"]) else { return nil }
            return (index, ip)
        }
        n.routes = list(d["routes"]).compactMap { r in
            guard let index = int(r["index"]) else { return nil }
            return Route(index: index, nextHop: str(r["nextHop"]), metric: int(r["metric"]) ?? 0)
        }
        for i in list(d["interfaces"]) {
            guard let index = int(i["index"]) else { continue }
            if let dhcp = str(i["dhcp"]) { n.dhcp[index] = dhcp.lowercased() == "enabled" }
            if let m = int(i["metric"]) { n.interfaceMetric[index] = m }
        }
        for s in list(d["dns"]) {
            guard let index = int(s["index"]) else { continue }
            n.dns[index] = strings(s["servers"]).filter(Net.isIPv4)
        }
        let proxy = dict(d["proxy"])
        n.proxyEnabled = bool(proxy["enabled"]) ?? false
        n.proxyServer = str(proxy["server"])
        n.proxyPAC = str(proxy["pac"])
        n.vpns = list(d["vpns"]).compactMap { v in
            guard let name = str(v["name"]) else { return nil }
            return (name, vpnStatus(str(v["status"])), str(v["tunnel"]), bool(v["autoTrigger"]))
        }
        n.conflictEvents = int(d["conflicts"]) ?? 0
        n.firewallOff = list(d["firewall"]).filter { bool($0["enabled"]) == false }.compactMap { str($0["name"]) }
        return n
    }

    /// Get-VpnConnection's ConnectionStatus → the report's on/off/connecting.
    public static func vpnStatus(_ s: String?) -> String {
        switch s?.lowercased() {
        case "connected": "on"
        case "connecting": "connecting"
        case "disconnecting": "turning_off"
        default: "off"
        }
    }

    /// "A1-B2-C3-D4-E5-F6" or "A1B2C3D4E5F6" → "a1:b2:c3:d4:e5:f6".
    public static func mac(_ s: String) -> String {
        let hex = s.lowercased().filter { $0.isHexDigit }
        guard hex.count == 12 else { return s.lowercased() }
        var parts: [String] = []
        var i = hex.startIndex
        while i < hex.endIndex { let j = hex.index(i, offsetBy: 2); parts.append(String(hex[i..<j])); i = j }
        return parts.joined(separator: ":")
    }

    /// `arp -a`: IPv4 → MAC, leaving out broadcast and multicast entries. Only the layout is relied on (Windows
    /// translates the headings and the "dynamic"/"static" words).
    public static func arp(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let w = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard w.count >= 2, let v = Net.ipv4Value(w[0]) else { continue }
            let m = mac(w[1])
            guard m.count == 17, m != "ff:ff:ff:ff:ff:ff", m != "00:00:00:00:00:00", !m.hasPrefix("01:00:5e") else { continue }
            let first = v >> 24
            guard first < 224, w[0] != "255.255.255.255" else { continue }
            out[w[0]] = m
        }
        return out
    }

    // MARK: - Wi-Fi

    public struct WiFi: Equatable {
        public var name: String?
        public var description: String?
        public var mac: String?
        public var connected = false
        public var ssid: String?
        public var radioType: String?
        public var channel: Int?
        public var band: Double?
        public var receiveMbps: Double?
        public var signalPercent: Int?
        public var rssi: Int?
        /// Wi-Fi switched off (in Settings or with a key/switch).
        public var radioOff = false
        /// netsh needs the Location permission on newer Windows 11 builds.
        public var needsLocation = false

        /// dBm: the reported RSSI, else estimated from the signal % (Windows maps -100 dBm → 0 %, -50 dBm → 100 %).
        public var signalDBm: Int? { rssi ?? signalPercent.map { $0 / 2 - 100 } }
        /// 2.4 or 5 GHz from the channel when Windows doesn't say (6 GHz channels overlap, so "Band" is needed for those).
        public var bandGHz: Double? { band ?? channel.map { $0 <= 14 ? 2.4 : 5 } }
    }

    /// `netsh wlan show interfaces` (English labels; other languages leave values unknown). The first adapter only.
    ///
    ///     Name                   : Wi-Fi
    ///     State                  : connected
    ///     SSID                   : Home
    ///     Channel                : 36
    ///     Receive rate (Mbps)    : 866.7
    ///     Signal                 : 84%
    ///     Rssi                   : -58
    public static func netshWLAN(_ text: String) -> WiFi? {
        let lower = text.lowercased()
        if lower.contains("location permission") || lower.contains("location services") {
            var w = WiFi(); w.needsLocation = true; return w
        }
        var w = WiFi()
        var seen = false
        var lastKey = ""
        for raw in text.replacingOccurrences(of: "\r", with: "").split(separator: "\n") {
            let line = String(raw)
            guard let colon = line.firstIndex(of: ":") else { continue }
            var key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            // A continued value ("Radio status : Hardware On" then "     Software Off") has no key of its own.
            if key.isEmpty { key = lastKey }
            if key == "name", seen { break }   // the second adapter
            lastKey = key
            switch key {
            case "name": w.name = value; seen = true
            case "description": w.description = value
            case "physical address": w.mac = mac(value)
            case "state": w.connected = value.lowercased() == "connected"
            case "ssid": w.ssid = value.isEmpty ? nil : value
            case "radio type": w.radioType = value
            case "channel": w.channel = Int(value)
            case "band": w.band = Double(value.lowercased().replacingOccurrences(of: "ghz", with: "").trimmingCharacters(in: .whitespaces))
            case "receive rate (mbps)": w.receiveMbps = Double(value)
            case "signal": w.signalPercent = Int(value.replacingOccurrences(of: "%", with: "").trimmingCharacters(in: .whitespaces))
            case "rssi": w.rssi = Int(value)
            case "radio status":
                if value.lowercased().contains("software off") || value.lowercased().contains("hardware off") { w.radioOff = true }
            default: break
            }
        }
        // Lines that continue "Radio status" have no colon: "                             Software Off".
        if lower.contains("software off") || lower.contains("hardware off") { w.radioOff = true }
        return seen ? w : nil
    }

    // MARK: - Hardware

    public struct Printer: Equatable {
        public var name: String
        public var status: String
        public var port: String?
        public var host: String?
        public var portNumber: UInt16?

        /// Get-Printer's PrinterStatus → the report's state.
        public var state: String {
            switch status.lowercased() {
            case "normal", "idle", "printing", "warmup", "processing", "": "ready"
            case "paused": "paused"
            case "offline": "offline"
            default: ReportCode.snake(status)
            }
        }
    }

    public static func printers(_ json: Any?) -> [Printer] {
        list(json is [String: Any] && dict(json)["printers"] != nil ? dict(json)["printers"] : json).compactMap { p in
            guard let name = str(p["name"]) else { return nil }
            return Printer(name: name, status: str(p["status"]) ?? "Normal", port: str(p["port"]), host: str(p["host"]),
                           portNumber: int(p["portNumber"]).flatMap { UInt16(exactly: $0) })
        }
    }

    public struct Display: Equatable {
        public var name: String
        public var connection: String
        public var active: Bool
    }

    /// WmiMonitorConnectionParams' VideoOutputTechnology → built_in / dock (indirect display: DisplayLink) / direct.
    public static func displayConnection(_ tech: Int?) -> String {
        guard let tech else { return "direct" }
        switch tech {
        case 6, 11, 13, Int(Int32.min), 0x8000_0000: return "built_in"
        case 16: return "dock"
        default: return "direct"
        }
    }

    /// WmiMonitorID's UserFriendlyName arrives as character codes ending in zeros.
    public static func monitorName(_ v: Any?) -> String? {
        if let s = str(v) { return s }
        guard let codes = v as? [Any] else { return nil }
        let chars = codes.compactMap(int).filter { $0 > 0 }.compactMap(UnicodeScalar.init).map(Character.init)
        let name = String(chars).trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }

    public static func displays(_ json: Any?) -> (displays: [Display], controllers: [(width: Int?, height: Int?, hz: Int?)]) {
        let d = dict(json)
        let monitors = list(d["monitors"]).map { m -> Display in
            let tech = int(m["tech"])
            let builtIn = displayConnection(tech) == "built_in"
            return Display(name: monitorName(m["name"]) ?? (builtIn ? "Built-in display" : "Monitor"), connection: displayConnection(tech),
                           active: bool(m["active"]) ?? true)
        }
        let controllers = list(d["controllers"]).filter { int($0["width"]) != nil }.map { (int($0["width"]), int($0["height"]), int($0["hz"])) }
        return (monitors, controllers)
    }

    public struct BluetoothDevice: Equatable {
        public var name: String
        public var address: String?
        public var connected: Bool?
    }

    /// The Bluetooth address in a device's instance ID: "BTHENUM\\DEV_001A7DDA7113\\…" → "00:1a:7d:da:71:13".
    public static func bluetoothAddress(_ instanceID: String) -> String? {
        guard let r = instanceID.uppercased().range(of: "DEV_") else { return nil }
        let hex = instanceID[r.upperBound...].prefix { $0.isHexDigit }
        return hex.count == 12 ? mac(String(hex)) : nil
    }

    public static func bluetooth(_ json: Any?) -> (present: Bool, on: Bool?, devices: [BluetoothDevice]) {
        let d = dict(json)
        let radios = list(d["radios"])
        let running = bool(d["serviceRunning"])
        let ok = radios.contains { str($0["status"])?.uppercased() == "OK" }
        var devices: [BluetoothDevice] = []
        for dev in list(d["devices"]) {
            guard let name = str(dev["name"]), let id = str(dev["id"]) else { continue }
            let address = bluetoothAddress(id)
            if let i = devices.firstIndex(where: { $0.address != nil && $0.address == address }) {
                // Classic and Low Energy entries for one device: connected if either is.
                if bool(dev["connected"]) == true { devices[i].connected = true }
                continue
            }
            devices.append(BluetoothDevice(name: name, address: address, connected: bool(dev["connected"])))
        }
        guard !radios.isEmpty else { return (false, nil, []) }
        return (true, ok && running != false, devices)
    }

    public struct AudioDevice: Equatable {
        public var id: String
        public var name: String
        public var isDefault: Bool
    }

    public struct Audio: Equatable {
        public var outputs: [AudioDevice] = []
        public var inputs: [AudioDevice] = []
        public var outputVolume: Int?
        public var outputMuted: Bool?
        public var inputVolume: Int?
        public var inputMuted: Bool?
        public var error: String?

        public var output: AudioDevice? { outputs.first(where: \.isDefault) }
        public var input: AudioDevice? { inputs.first(where: \.isDefault) }
    }

    public static func audio(_ json: Any?) -> Audio {
        let d = dict(json)
        var a = Audio()
        let outID = str(d["defaultOutput"])?.lowercased()
        let inID = str(d["defaultInput"])?.lowercased()
        for e in list(d["endpoints"]) {
            guard let id = str(e["id"]), let name = str(e["name"]) else { continue }
            if let enabled = bool(e["enabled"]), !enabled { continue }
            let lower = id.lowercased()
            // Endpoint IDs: "{0.0.0.00000000}.{guid}" plays sound, "{0.0.1.00000000}.{guid}" records it.
            let device = AudioDevice(id: id, name: name, isDefault: lower.hasSuffix(outID ?? "\u{0}") || lower.hasSuffix(inID ?? "\u{0}"))
            if lower.contains("{0.0.1.") { a.inputs.append(device) } else { a.outputs.append(device) }
        }
        a.outputVolume = num(d["outputVolume"]).map { Int(($0 * 100).rounded()) }
        a.outputMuted = bool(d["outputMuted"])
        a.inputVolume = num(d["inputVolume"]).map { Int(($0 * 100).rounded()) }
        a.inputMuted = bool(d["inputMuted"])
        a.error = str(d["error"])
        return a
    }

    /// Built in / USB / Bluetooth from an endpoint's name ("Speakers (Realtek(R) Audio)", "Headset (WH-1000XM4 Hands-Free)").
    public static func audioConnection(_ name: String) -> String? {
        let n = name.lowercased()
        if n.contains("hands-free") || n.contains("bluetooth") || n.contains("airpods") || n.contains(" stereo)") { return "bluetooth" }
        if n.contains("usb") { return "usb" }
        if ["realtek", "high definition audio", "intel", "conexant", "cirrus", "smart sound", "synaptics", "array", "internal"].contains(where: n.contains) {
            return "built in"
        }
        if n.contains("displayport") || n.contains("hdmi") || n.contains("nvidia") || n.contains("amd high") { return "display" }
        return nil
    }
}

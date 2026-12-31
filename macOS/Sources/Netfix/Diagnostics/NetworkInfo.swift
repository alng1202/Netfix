import Foundation

/// A network interface as reported by `ifconfig`.
struct InterfaceInfo: Equatable {
    var name: String
    var flags: [String] = []
    var mac: String?
    var ipv4: [String] = []
    var ipv4Netmasks: [String] = []
    var ipv6: [String] = []
    var status: String?
    var media: String?

    var isUp: Bool { flags.contains("UP") }
    var isActive: Bool { isUp && (status == nil || status == "active") && flags.contains("RUNNING") }
    var isLoopback: Bool { flags.contains("LOOPBACK") }
    var isTunnel: Bool { ["utun", "ipsec", "ppp", "gif", "stf"].contains { name.hasPrefix($0) } }
    var globalIPv6: [String] { ipv6.filter { !$0.lowercased().hasPrefix("fe80") } }
}

/// What kind of connection a hardware port is.
enum LinkKind: Equatable {
    case wifi, ethernet, iPhone, bluetooth
}

/// Speed, duplex and error counters of a wired Ethernet link, used to spot a bad cable.
struct EthernetLink: Equatable {
    var speedMbps: Int?
    var fullDuplex: Bool?
    /// Fastest speed the adapter supports, if it lists its supported media.
    var maxMbps: Int?
    var counters: InterfaceCounters?
}

/// Packet and error totals since the interface came up, from `netstat -I`.
struct InterfaceCounters: Equatable {
    var inPackets: Int
    var inErrors: Int
    var outPackets: Int
    var outErrors: Int
    var collisions: Int

    var packets: Int { inPackets + outPackets }
    var errors: Int { inErrors + outErrors }
    var errorPercent: Double { packets == 0 ? 0 : Double(errors) / Double(packets) * 100 }
}

/// Who handed out this Mac's address (DHCP server) and the router it named.
struct DHCPLease: Equatable {
    var server: String?
    var routers: [String] = []
}

/// One row of the IPv4 routing table.
struct RouteEntry: Equatable {
    var network: UInt32
    var prefix: Int
    var gateway: String
    var interface: String

    /// "10.0.0.0/24".
    var cidr: String {
        "\(network >> 24).\(network >> 16 & 0xFF).\(network >> 8 & 0xFF).\(network & 0xFF)/\(prefix)"
    }
}

struct DefaultRoute: Equatable {
    var gateway: String?
    var interface: String
}

struct PingStats: Equatable {
    var transmitted: Int
    var received: Int
    var avgMs: Double?

    var lossPercent: Double {
        transmitted == 0 ? 100 : Double(transmitted - received) / Double(transmitted) * 100
    }
}

/// Collects facts about this Mac's network configuration. Everything here is local:
/// none of these calls send traffic beyond the local network.
enum NetworkInfo {
    static func interfaces() async -> [InterfaceInfo] {
        parseIfconfig(await Shell.run("/sbin/ifconfig", []).text)
    }

    /// Maps BSD device names (en0) to hardware port names (Wi-Fi).
    static func hardwarePorts() async -> [String: String] {
        parseHardwarePorts(await Shell.run("/usr/sbin/networksetup", ["-listallhardwareports"]).text)
    }

    static func defaultRoute() async -> DefaultRoute? {
        let out = await Shell.run("/sbin/route", ["-n", "get", "default"], timeout: 5)
        guard out.succeeded else { return nil }
        return parseRoute(out.text)
    }

    /// The Wi‑Fi or cable port carrying traffic right now. With both connected, macOS sends traffic through the
    /// one its `default` route uses. Under a VPN that route is the tunnel, so the first `default` route through a
    /// real port (netstat lists the preferred one first) is the one in use; `fallback` (Wi‑Fi) when there is none.
    static func inUseInterface(defaultRoute: DefaultRoute?, routes: [RouteEntry], fallback: String) -> String {
        if let r = defaultRoute, !InterfaceInfo(name: r.interface).isTunnel { return r.interface }
        return routes.first { $0.prefix == 0 && !InterfaceInfo(name: $0.interface).isTunnel }?.interface ?? fallback
    }

    static func dnsServers() async -> [String] {
        parseDNSServers(await Shell.run("/usr/sbin/scutil", ["--dns"]).text)
    }

    /// Pings `host` `count` times, `interval` seconds apart, giving up after `timeout` seconds.
    static func ping(_ host: String, count: Int = 4, interval: Double = 0.2, timeout: Int = 4) async -> PingStats? {
        let out = await Shell.run("/sbin/ping",
                                  ["-n", "-c", "\(count)", "-i", "\(interval)", "-t", "\(timeout)", host],
                                  timeout: TimeInterval(timeout + 2))
        return parsePing(out.text)
    }

    /// Returns the gateway's MAC address from the ARP cache, or nil if unresolved.
    static func arpEntry(for ip: String) async -> String? {
        parseARPEntry(await Shell.run("/usr/sbin/arp", ["-n", ip], timeout: 5).text)
    }

    static func arpNeighborCount(interface: String) async -> Int {
        let text = await Shell.run("/usr/sbin/arp", ["-an"], timeout: 5).text
        return text.split(separator: "\n").filter {
            $0.contains(" on \(interface)") && !$0.contains("incomplete") && $0.contains(" at ")
        }.count
    }

    /// Negotiated speed and duplex, supported speeds, and error counters of a wired interface.
    static func ethernetLink(interface: String) async -> EthernetLink {
        async let media = Shell.run("/sbin/ifconfig", ["-m", interface], timeout: 5)
        async let stats = Shell.run("/usr/sbin/netstat", ["-I", interface], timeout: 5)
        let (mediaText, statsText) = await (media.text, stats.text)
        let current = parseIfconfig(mediaText).first?.media.map(parseMedia)
        return EthernetLink(speedMbps: current?.mbps, fullDuplex: current?.fullDuplex,
                            maxMbps: parseSupportedMedia(mediaText).max(),
                            counters: parseInterfaceCounters(statsText, interface: interface))
    }

    static func establishedTCPCount() async -> Int {
        let text = await Shell.run("/usr/sbin/netstat", ["-an", "-p", "tcp"]).text
        return text.split(separator: "\n").filter { $0.contains("ESTABLISHED") }.count
    }

    // MARK: - Parsers (pure, unit-tested)

    static func parseIfconfig(_ text: String) -> [InterfaceInfo] {
        var result: [InterfaceInfo] = []
        var current: InterfaceInfo?

        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(rawLine)
            if let first = line.first, !first.isWhitespace {
                if let current { result.append(current) }
                let name = String(line.prefix { $0 != ":" })
                var info = InterfaceInfo(name: name)
                if let open = line.firstIndex(of: "<"), let close = line.firstIndex(of: ">"), open < close {
                    info.flags = line[line.index(after: open)..<close].split(separator: ",").map(String.init)
                }
                current = info
                continue
            }
            let parts = line.trimmingCharacters(in: .whitespaces).split(separator: " ").map(String.init)
            guard let key = parts.first, parts.count > 1 else { continue }
            switch key {
            case "ether": current?.mac = parts[1]
            case "inet":
                current?.ipv4.append(parts[1])
                if let i = parts.firstIndex(of: "netmask"), i + 1 < parts.count {
                    current?.ipv4Netmasks.append(parts[i + 1])
                }
            case "inet6": current?.ipv6.append(parts[1].components(separatedBy: "%")[0])
            case "status:": current?.status = parts[1]
            case "media:": current?.media = parts.dropFirst().joined(separator: " ")
            default: break
            }
        }
        if let current { result.append(current) }
        return result
    }

    static func parseHardwarePorts(_ text: String) -> [String: String] {
        var map: [String: String] = [:]
        var port: String?
        for line in text.split(separator: "\n") {
            if line.hasPrefix("Hardware Port: ") {
                port = String(line.dropFirst("Hardware Port: ".count))
            } else if line.hasPrefix("Device: "), let p = port {
                map[String(line.dropFirst("Device: ".count))] = p
            }
        }
        return map
    }

    /// Classifies a hardware port by its name from `networksetup` (docks often have their own names,
    /// so anything that isn't Wi‑Fi, an iPhone or Bluetooth counts as a cable).
    static func linkKind(port: String) -> LinkKind {
        if port == "Wi-Fi" || port == "AirPort" { return .wifi }
        if port.contains("iPhone") || port.contains("iPad") { return .iPhone }
        if port.hasPrefix("Bluetooth") { return .bluetooth }
        return .ethernet
    }

    /// Reads the speed and duplex from an ifconfig media line such as
    /// `autoselect (1000baseT <full-duplex,flow-control>)` or `100baseTX <half-duplex>`.
    static func parseMedia(_ media: String) -> (mbps: Int?, fullDuplex: Bool?) {
        // With autoselect, the negotiated media is in parentheses.
        var active = media
        if let open = media.firstIndex(of: "("), let close = media.lastIndex(of: ")"), open < close {
            active = String(media[media.index(after: open)..<close])
        }
        let duplex: Bool? = active.contains("full-duplex") ? true : active.contains("half-duplex") ? false : nil
        return (mediaSpeed(active), duplex)
    }

    /// Speeds (Mbps) from the `supported media:` list of `ifconfig -m`.
    static func parseSupportedMedia(_ text: String) -> [Int] {
        text.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("media ") }
            .compactMap { mediaSpeed(String($0.dropFirst("media ".count))) }
    }

    /// `10baseT/UTP` → 10, `1000baseT` → 1000, `2500Base-T` → 2500, `10Gbase-T` → 10000.
    static func mediaSpeed(_ media: String) -> Int? {
        let lower = media.lowercased()
        guard let base = lower.range(of: "base") else { return nil }
        var number = lower[..<base.lowerBound]
        var multiplier = 1
        if number.hasSuffix("g") { number = number.dropLast(); multiplier = 1000 }
        let digits = number.reversed().prefix { $0.isNumber }.reversed()
        return Int(String(digits)).map { $0 * multiplier }
    }

    /// Reads the `<Link#…>` row of `netstat -I <interface>`.
    static func parseInterfaceCounters(_ text: String, interface: String) -> InterfaceCounters? {
        guard let line = text.split(separator: "\n").first(where: {
            $0.hasPrefix(interface + " ") && $0.contains("<Link#")
        }) else { return nil }
        // The address column can be empty, so count from the right: Ipkts Ierrs Opkts Oerrs Coll.
        let values = line.split(separator: " ").suffix(5).compactMap { Int($0) }
        guard values.count == 5 else { return nil }
        return InterfaceCounters(inPackets: values[0], inErrors: values[1], outPackets: values[2],
                                 outErrors: values[3], collisions: values[4])
    }

    /// Maps devices to network service names from `networksetup -listnetworkserviceorder`:
    /// `(1) USB 10/100/1000 LAN` followed by `(Hardware Port: …, Device: en5)` → `["en5": "USB 10/100/1000 LAN"]`.
    static func parseServiceOrder(_ text: String) -> [String: String] {
        var map: [String: String] = [:]
        var service: String?
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("(Hardware Port:") {
                if let service, let range = line.range(of: "Device: ") {
                    let device = line[range.upperBound...].prefix { $0 != ")" }
                    if !device.isEmpty { map[String(device)] = service }
                }
                service = nil
            } else if line.hasPrefix("("), let close = line.firstIndex(of: ")") {
                // "(1) Name", or "(*) Name" for a disabled service.
                service = line[line.index(after: close)...].trimmingCharacters(in: .whitespaces)
            }
        }
        return map
    }

    /// "192.168.1.50, mask 255.255.255.0, router 192.168.1.1" from `networksetup -getinfo` when the
    /// settings were typed in by hand; nil when they come from DHCP.
    static func manualSettingsSummary(_ text: String) -> String? {
        guard text.hasPrefix("Manual") else { return nil }
        var parts: [String] = []
        for (label, key) in [("", "IP address: "), ("mask ", "Subnet mask: "), ("router ", "Router: ")] {
            if let line = text.split(separator: "\n").first(where: { $0.hasPrefix(key) }) {
                let value = line.dropFirst(key.count).trimmingCharacters(in: .whitespaces)
                if !value.isEmpty { parts.append(label + value) }
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    static func parseRoute(_ text: String) -> DefaultRoute? {
        var gateway: String?
        var interface: String?
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("gateway:") {
                gateway = trimmed.dropFirst("gateway:".count).trimmingCharacters(in: .whitespaces)
            } else if trimmed.hasPrefix("interface:") {
                interface = trimmed.dropFirst("interface:".count).trimmingCharacters(in: .whitespaces)
            }
        }
        guard let interface else { return nil }
        return DefaultRoute(gateway: gateway, interface: interface)
    }

    /// DNS servers typed in by hand for the network service behind `interface` (empty: automatic).
    static func manualDNSServers(interface: String) async -> [String] {
        guard let service = parseServiceOrder(await Shell.run("/usr/sbin/networksetup", ["-listnetworkserviceorder"], timeout: 5).text)[interface]
        else { return [] }
        return parseDNSList(await Shell.run("/usr/sbin/networksetup", ["-getdnsservers", service], timeout: 5).text)
    }

    /// `networksetup -getdnsservers` output: one address per line, or "There aren't any DNS Servers set on …".
    static func parseDNSList(_ text: String) -> [String] {
        text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { isIPv4($0) || ($0.contains(":") && !$0.contains(" ")) }
    }

    static func parseDNSServers(_ text: String) -> [String] {
        var servers: [String] = []
        for line in text.split(separator: "\n") where line.contains("nameserver[") {
            if let value = line.split(separator: ":", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces),
               !servers.contains(value) {
                servers.append(value)
            }
        }
        return servers
    }

    static func parsePing(_ text: String) -> PingStats? {
        guard let statsLine = text.split(separator: "\n").first(where: { $0.contains("packets transmitted") })
        else { return nil }
        let numbers = statsLine.split(separator: " ").compactMap { Int($0) }
        guard numbers.count >= 2 else { return nil }

        var avg: Double?
        if let rttLine = text.split(separator: "\n").first(where: { $0.contains("min/avg/max") }),
           let values = rttLine.split(separator: "=").last {
            let parts = values.trimmingCharacters(in: .whitespaces).split(separator: "/")
            if parts.count >= 2 { avg = Double(parts[1]) }
        }
        return PingStats(transmitted: numbers[0], received: numbers[1], avgMs: avg)
    }

    static func parseARPEntry(_ text: String) -> String? {
        guard let range = text.range(of: " at ") else { return nil }
        let mac = text[range.upperBound...].prefix { !$0.isWhitespace }
        return mac.contains(":") ? String(mac) : nil
    }

    /// True when the address was handed out by a DHCP server (the router), false when set manually.
    static func usesDHCP(interface: String) async -> Bool {
        await dhcpLease(interface: interface) != nil
    }

    /// The DHCP lease on `interface` (`ipconfig getpacket`), or nil when the address was set by hand.
    static func dhcpLease(interface: String) async -> DHCPLease? {
        let out = await Shell.run("/usr/sbin/ipconfig", ["getpacket", interface], timeout: 5)
        return out.succeeded ? parseDHCPLease(out.text) : nil
    }

    /// Reads which server handed out the address and which router it named, from `ipconfig getpacket`:
    /// `server_identifier (ip): 10.0.0.1` and `router (ip_mult): {10.0.0.1}`.
    static func parseDHCPLease(_ text: String) -> DHCPLease? {
        guard text.contains("BOOTREPLY") else { return nil }
        var lease = DHCPLease()
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard let colon = line.range(of: ": ") else { continue }
            let value = line[colon.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: "{} "))
            if line.hasPrefix("server_identifier") { lease.server = value }
            else if line.hasPrefix("router ") { lease.routers = value.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
        }
        return lease
    }

    /// The IPv4 routing table (`netstat -rn -f inet`). Read-only and local.
    static func routes() async -> [RouteEntry] {
        parseRoutes(await Shell.run("/usr/sbin/netstat", ["-rn", "-f", "inet"], timeout: 5).text)
    }

    /// Parses `netstat -rn -f inet`: Destination, Gateway, Flags, Netif columns.
    static func parseRoutes(_ text: String) -> [RouteEntry] {
        text.split(separator: "\n").compactMap { line in
            let cols = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard cols.count >= 4, let (network, prefix) = parseRouteDestination(cols[0]) else { return nil }
            return RouteEntry(network: network, prefix: prefix, gateway: cols[1], interface: cols[3])
        }
    }

    /// netstat's short destinations: `default` → 0.0.0.0/0, `10/24` → 10.0.0.0/24, `192.168.1` → /24
    /// (missing octets are zero; no "/" means one octet = 8 bits), `10.0.0.1` → /32.
    static func parseRouteDestination(_ s: String) -> (UInt32, Int)? {
        if s == "default" { return (0, 0) }
        let parts = s.split(separator: "/", maxSplits: 1)
        let octets = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(octets.count) else { return nil }
        var value: UInt32 = 0
        for i in 0..<4 {
            guard i < octets.count else { value <<= 8; continue }
            guard let o = UInt8(octets[i]) else { return nil }
            value = value << 8 | UInt32(o)
        }
        let prefix = parts.count == 2 ? Int(parts[1]) : octets.count * 8
        guard let prefix, (0...32).contains(prefix) else { return nil }
        return (value, prefix)
    }

    /// Routes a VPN left behind: very wide routes (like 0.0.0.0/1 and 128.0.0.0/1, which together cover the
    /// whole internet and beat the normal default route) that go through a real network port, not a VPN tunnel,
    /// to a gateway that isn't the router. Only meaningful when no VPN is on (see `NetworkCheck`).
    static func leftoverVPNRoutes(_ routes: [RouteEntry], router: String?) -> [RouteEntry] {
        routes.filter { route in
            (1...4).contains(route.prefix) && !InterfaceInfo(name: route.interface).isTunnel
                && isIPv4(route.gateway) && route.gateway != router
        }
    }

    /// Routes that send part or all of the local network `lanIP`/`lanMask` into a VPN tunnel: a tunnel
    /// route that covers the same addresses and is at least as specific as the network's own route,
    /// so it wins. Single-address routes (the VPN's own servers) are ignored.
    static func tunnelRoutesOverLAN(lanIP: String, lanMask: String, routes: [RouteEntry]) -> [RouteEntry] {
        guard let ip = ipv4Value(lanIP), let mask = lanMask.hasPrefix("0x") ? UInt32(lanMask.dropFirst(2), radix: 16) : ipv4Value(lanMask),
              mask != 0 else { return [] }
        let lanPrefix = mask.nonzeroBitCount
        return routes.filter { route in
            guard InterfaceInfo(name: route.interface).isTunnel, route.prefix >= lanPrefix, route.prefix < 32 else { return false }
            return route.network & mask == ip & mask
        }
    }

    // MARK: - IP address validation (pure, unit-tested)

    enum IPProblem: Equatable {
        case invalidFormat
        case unspecified        // 0.0.0.0
        case selfAssigned       // 169.254.x.x: DHCP never answered
        case loopback           // 127.x.x.x on a real interface
        case reserved           // multicast, 240.0.0.0/4, broadcast
        case invalidNetmask     // non-contiguous mask, /0, or /32
        case networkAddress     // e.g. 192.168.1.0 in a /24
        case broadcastAddress   // e.g. 192.168.1.255 in a /24
        case gatewayIsSelf
        case gatewayOutsideSubnet

        var explanation: String {
            switch self {
            case .invalidFormat: "isn't a valid IPv4 address"
            case .unspecified: "is 0.0.0.0, which means no address was assigned"
            case .selfAssigned: "is self-assigned (169.254.x.x) — the router never gave one out"
            case .loopback: "is a loopback address, which only works inside this Mac"
            case .reserved: "is a reserved address that can't be used on a network"
            case .invalidNetmask: "has an invalid subnet mask"
            case .networkAddress: "is the network's own address, which no device may use"
            case .broadcastAddress: "is the network's broadcast address, which no device may use"
            case .gatewayIsSelf: "is the same as the router address"
            case .gatewayOutsideSubnet: "is on a different network range than the router"
            }
        }
    }

    static func ipv4Value(_ s: String) -> UInt32? {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var value: UInt32 = 0
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy(\.isNumber), let octet = UInt8(part) else { return nil }
            value = value << 8 | UInt32(octet)
        }
        return value
    }

    /// Checks that an IPv4 address, its netmask (ifconfig hex like `0xffffff00` or dotted),
    /// and the router address form a working configuration. Returns every problem found.
    static func validateIPv4(address: String, netmask: String?, gateway: String?) -> [IPProblem] {
        guard let ip = ipv4Value(address) else { return [.invalidFormat] }
        if ip == 0 { return [.unspecified] }
        if ip >> 16 == 0xA9FE { return [.selfAssigned] }
        if ip >> 24 == 127 { return [.loopback] }
        if ip >> 28 >= 0xE { return [.reserved] }   // 224.0.0.0 and above: multicast, reserved, broadcast

        var problems: [IPProblem] = []
        let mask: UInt32? = netmask.flatMap { m in
            m.hasPrefix("0x") ? UInt32(m.dropFirst(2), radix: 16) : ipv4Value(m)
        }
        if let mask {
            let host = ~mask
            guard mask != 0, host != 0, host & (host &+ 1) == 0 else { return [.invalidNetmask] }
            // /31 point-to-point links have no network or broadcast address.
            if host > 1 {
                if ip & host == 0 { problems.append(.networkAddress) }
                if ip & host == host { problems.append(.broadcastAddress) }
            }
        }
        if let gateway, let gw = ipv4Value(gateway) {
            if gw == ip { problems.append(.gatewayIsSelf) }
            else if let mask, gw & mask != ip & mask { problems.append(.gatewayOutsideSubnet) }
        }
        return problems
    }

    // MARK: - DNS server validation (pure, unit-tested)

    /// Splits DNS server entries into usable addresses and ones that can't work.
    static func validateDNSServers(_ servers: [String]) -> (valid: [String], invalid: [String]) {
        var valid: [String] = []
        var invalid: [String] = []
        for server in servers {
            let address = server.components(separatedBy: "%")[0]   // drop IPv6 scope like %en0
            if let v4 = ipv4Value(address) {
                // 0.0.0.0, multicast and broadcast can never answer a DNS query.
                if v4 == 0 || v4 >> 28 >= 0xE { invalid.append(server) } else { valid.append(server) }
            } else if isIPv6(address) {
                valid.append(server)
            } else {
                invalid.append(server)
            }
        }
        return (valid, invalid)
    }

    static func isIPv6(_ s: String) -> Bool {
        var storage = in6_addr()
        return s.withCString { inet_pton(AF_INET6, $0, &storage) } == 1
    }

    // MARK: - Address helpers

    /// An address a hosts file uses to block a site: 0.0.0.0, 127.x, :: or ::1.
    static func isBlockingAddress(_ s: String) -> Bool {
        s == "0.0.0.0" || s.hasPrefix("127.") || s == "::" || s == "::1"
    }

    static func isIPv4(_ s: String) -> Bool {
        let parts = s.split(separator: ".")
        return parts.count == 4 && parts.allSatisfy { UInt8($0) != nil }
    }

    static func isLinkLocal(_ ip: String) -> Bool { ip.hasPrefix("169.254.") }

    /// True for addresses that live on the local network (RFC 1918, link-local, loopback, ULA).
    static func isLocalAddress(_ ip: String) -> Bool {
        let lower = ip.lowercased()
        if lower.hasPrefix("fe80") || lower.hasPrefix("fc") || lower.hasPrefix("fd") || lower == "::1" { return true }
        let octets = ip.split(separator: ".").compactMap { Int($0) }
        guard octets.count == 4 else { return false }
        switch (octets[0], octets[1]) {
        case (10, _), (127, _), (192, 168), (169, 254): return true
        case (172, 16...31): return true
        default: return false
        }
    }

    /// Converts ifconfig's hex netmask (0xffffff00) to a prefix length (24).
    static func prefixLength(hexNetmask: String) -> Int? {
        guard hexNetmask.hasPrefix("0x"), let value = UInt32(hexNetmask.dropFirst(2), radix: 16) else { return nil }
        return value.nonzeroBitCount
    }
}

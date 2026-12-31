import CoreWLAN
import Foundation

/// A diagnostic for one OSI layer.
///
/// Checks (layers 1–4) only talk to this Mac and the local network, so they work offline.
/// Never contact an internet host from a check.
protocol LayerCheck {
    var layer: OSILayer { get }
    func run() async -> [Finding]
}

/// Shared look-up of the interface that carries the default route.
private struct PrimaryLink {
    var route: DefaultRoute?
    var interface: InterfaceInfo?
    var all: [InterfaceInfo]

    static func current() async -> PrimaryLink {
        async let route = NetworkInfo.defaultRoute()
        async let interfaces = NetworkInfo.interfaces()
        let (r, all) = await (route, interfaces)
        let primary = all.first { $0.name == r?.interface }
            ?? all.first { $0.isActive && !$0.isLoopback && !$0.ipv4.isEmpty }
        return PrimaryLink(route: r, interface: primary, all: all)
    }

    var gatewayIP: String? {
        guard let gw = route?.gateway, NetworkInfo.isIPv4(gw) else { return nil }
        return gw
    }
}

// MARK: - Layer 1: Physical (offline)

struct PhysicalCheck: LayerCheck {
    let layer = OSILayer.physical

    func run() async -> [Finding] {
        async let primaryLink = PrimaryLink.current()
        async let ports = NetworkInfo.hardwarePorts()
        async let pathTraits = PathTraits.current()
        let (link, portNames, traits) = await (primaryLink, ports, pathTraits)

        // Physical ports only: skip Thunderbolt bridge members and virtual devices.
        let physical = link.all.filter { iface in
            guard let port = portNames[iface.name] else { return false }
            return !(port.hasPrefix("Thunderbolt") && !port.contains("Ethernet")) && !iface.name.hasPrefix("bridge")
        }
        func title(_ iface: InterfaceInfo) -> String {
            let port = portNames[iface.name] ?? iface.name
            return port.contains("(\(iface.name))") ? port : "\(port) (\(iface.name))"
        }
        func kind(_ iface: InterfaceInfo) -> LinkKind { NetworkInfo.linkKind(port: portNames[iface.name] ?? "") }

        var findings: [Finding] = []
        for iface in physical {
            if iface.isActive {
                findings.append(Finding(title(iface), .pass,
                                        "Link is active" + (iface.media.map { " · \($0)" } ?? "")))
            } else {
                findings.append(Finding(title(iface), .info, "No link"))
            }
        }

        // The port the Mac actually uses: the one carrying the default route, or, behind a VPN,
        // the active port that has an address.
        let active = physical.filter(\.isActive)
        let inUse = active.first { $0.name == link.interface?.name }
            ?? active.first { !$0.ipv4.isEmpty }
        let wifiPort = portNames.first { NetworkInfo.linkKind(port: $0.value) == .wifi }?.key
        let wifi = wifiPort.flatMap { CWWiFiClient.shared().interface(withName: $0) }

        if let inUse {
            var connection = connectionTypeFinding(kind: kind(inUse), port: title(inUse), wifiNetwork: wifi?.ssid(),
                                                  vpn: link.interface?.isTunnel == true ? link.interface?.name : nil,
                                                  otherActive: active.filter { $0 != inUse }.map(kind),
                                                  hotspot: NetworkInfo.isLikelyHotspot(kind: kind(inUse), expensive: traits.expensive,
                                                                                       gateway: link.gatewayIP))
            if kind(inUse) == .ethernet { connection.fixes = [.resetNetworkPort(interface: inUse.name)] }
            findings.append(connection)
        }

        if traits.constrained {
            findings.append(Finding("Low Data Mode", .info, "On for this network: macOS pauses background updates and syncing to save data."))
        }

        if let wifi {
            // Wi‑Fi signal doesn't matter while the Mac is using a cable.
            let wifiInUse = inUse.map { kind($0) == .wifi } ?? true
            findings += wifiInUse ? wifiFindings(wifi) : wifiFindings(wifi).map(notInUse)
        }

        if let wifi, let inUse, kind(inUse) == .ethernet,
           let backup = wifiBackupFinding(laptop: PowerSource.hasBattery(), wifiOn: wifi.powerOn(), wifiJoined: wifi.rssiValue() != 0) {
            findings.append(backup)
        }

        for iface in active where kind(iface) == .ethernet {
            findings += ethernetFindings(await NetworkInfo.ethernetLink(interface: iface.name), port: title(iface), interface: iface.name)
        }

        // Connections switched off in System Settings → Network (the Windows "adapter is disabled" check).
        let disabled = await SystemChecks.disabledServices().filter { portNames[$0.key] != nil }
        for (device, service) in disabled.sorted(by: { $0.key < $1.key }) {
            findings.append(active.isEmpty
                ? Finding("Connection turned off", .fail, "\(service) (\(device)) is turned off in Network settings.",
                          advice: "Turn it back on in System Settings → Network.", code: .serviceDisabled,
                          fixes: [.enableNetworkService(service: service)])
                : Finding("Connection turned off", .info, "\(service) (\(device)) is turned off in Network settings."))
        }

        if active.isEmpty {
            findings.append(Finding("Network link", .fail, "No Wi‑Fi or Ethernet link is active.",
                                    advice: "Turn Wi‑Fi on and join a network, or check that the Ethernet cable is firmly plugged in at both ends (try another cable or port).",
                                    code: .noLink))
        }
        return findings
    }

    /// Turns a Wi‑Fi finding into information only, for when the Mac is using a cable instead.
    private func notInUse(_ finding: Finding) -> Finding {
        guard finding.code != .wifiOff else { return finding }
        return Finding(finding.title, .info, finding.detail + " (not in use — this Mac is using a cable)")
    }

    private func wifiFindings(_ wifi: CWInterface) -> [Finding] {
        guard wifi.powerOn() else {
            return [Finding("Wi‑Fi radio", .info, "Wi‑Fi is turned off.",
                            advice: "Turn Wi‑Fi on from the menu bar or System Settings → Wi‑Fi.", code: .wifiOff)]
        }
        let rssi = wifi.rssiValue()
        let noise = wifi.noiseMeasurement()
        guard rssi != 0 else {
            return [Finding("Wi‑Fi radio", .info, "Wi‑Fi is on but not associated with a network.")]
        }

        var findings: [Finding] = []
        let snr = rssi - noise
        let signal = "RSSI \(rssi) dBm, noise \(noise) dBm, SNR \(snr) dB"
        switch rssi {
        // −67 dBm and up is enough for video calls; fair still works, so only Network Details mentions it.
        case (-67)...:
            findings.append(Finding("Wi‑Fi signal", .pass, "Strong · \(signal)"))
        case (-72)..<(-67):
            findings.append(Finding("Wi‑Fi signal", .warning, "Fair · \(signal)",
                                    advice: "Move closer to the router or remove obstructions (walls, metal, microwaves) to strengthen the signal.",
                                    code: .fairSignal))
        default:
            findings.append(Finding("Wi‑Fi signal", .fail, "Weak · \(signal)",
                                    advice: "The Wi‑Fi signal is weak. Move closer to the router, use Ethernet, or add a mesh node / access point.",
                                    code: .weakSignal))
        }
        if snr < 20 {
            findings.append(Finding("Wi‑Fi interference", .warning, "Signal-to-noise ratio is only \(snr) dB.",
                                    advice: "High interference: try switching the router to a less crowded channel or to the 5 GHz / 6 GHz band.",
                                    code: .interference))
        }
        if let channel = wifi.wlanChannel() {
            // Cached results from macOS's own scans: no new scan, so the connection isn't disturbed.
            let neighbors = (wifi.cachedScanResults() ?? []).compactMap { network -> WiFiNeighbor? in
                guard let c = network.wlanChannel else { return nil }
                return WiFiNeighbor(channel: c.channelNumber, band: WiFiBand(c.channelBand), rssi: network.rssiValue)
            }
            findings.append(channelFinding(channel: channel.channelNumber, band: WiFiBand(channel.channelBand),
                                           widthMHz: WiFiBand.widthMHz(channel.channelWidth), rssi: rssi, neighbors: neighbors))
        }
        let rate = wifi.transmitRate()
        if rate > 0 {
            findings.append(Finding("Wi‑Fi link rate", .info, String(format: "%.0f Mbps", rate)))
        }
        return findings
    }
}

/// A Wi‑Fi band.
enum WiFiBand: Equatable {
    case ghz2, ghz5, ghz6, unknown

    /// The band of a CoreWLAN channel.
    init(_ band: CWChannelBand) {
        switch band {
        case .band2GHz: self = .ghz2
        case .band5GHz: self = .ghz5
        case .band6GHz: self = .ghz6
        default: self = .unknown
        }
    }

    var label: String {
        switch self {
        case .ghz2: "2.4 GHz"
        case .ghz5: "5 GHz"
        case .ghz6: "6 GHz"
        case .unknown: "unknown band"
        }
    }

    /// Channel width in MHz, or nil when macOS doesn't say.
    static func widthMHz(_ width: CWChannelWidth) -> Int? {
        switch width {
        case .width20MHz: 20
        case .width40MHz: 40
        case .width80MHz: 80
        case .width160MHz: 160
        default: nil
        }
    }
}

/// Another Wi‑Fi network the Mac can hear.
struct WiFiNeighbor: Equatable {
    var channel: Int
    var band: WiFiBand
    var rssi: Int
}

extension PhysicalCheck {
    /// Other networks at least this strong compete for airtime.
    static let neighborRSSI = -75
    /// Competing networks on the Mac's channel before it counts as crowded: 2.4 GHz has only three
    /// channels that don't overlap, so it crowds sooner.
    static let crowdedLimit2GHz = 5
    static let crowdedLimit = 4

    /// Crowded channel: counts other Wi‑Fi networks strong enough to compete (−75 dBm or stronger) on
    /// the Mac's channel. On 2.4 GHz, channels fewer than 5 apart overlap; on 5 and 6 GHz only the
    /// same channel counts. The Mac's own access point (the one on its channel with the closest signal,
    /// within 6 dB) isn't counted.
    func channelFinding(channel: Int, band: WiFiBand, widthMHz: Int?, rssi: Int, neighbors: [WiFiNeighbor]) -> Finding {
        var competing = neighbors.filter { n in
            guard n.band == band, n.rssi >= Self.neighborRSSI else { return false }
            return band == .ghz2 ? abs(n.channel - channel) < 5 : n.channel == channel
        }
        if let own = competing.indices.filter({ competing[$0].channel == channel && abs(competing[$0].rssi - rssi) <= 6 })
            .min(by: { abs(competing[$0].rssi - rssi) < abs(competing[$1].rssi - rssi) }) {
            competing.remove(at: own)
        }
        let width = widthMHz.map { ", \($0) MHz" } ?? ""
        let detail = "Channel \(channel) (\(band.label)\(width)) · \(competing.count) other network(s) nearby on it"
        let limit = band == .ghz2 ? Self.crowdedLimit2GHz : Self.crowdedLimit
        guard competing.count >= limit else { return Finding("Wi‑Fi channel", .pass, detail) }
        return Finding("Wi‑Fi channel", .warning, "Crowded · " + detail,
                       advice: band == .ghz2
                           ? "Join the 5 GHz version of your network if it has one, or restart the router so it picks a quieter channel."
                           : "Restart the router so it picks a quieter channel.",
                       code: band == .ghz2 ? .crowdedChannel2GHz : .crowdedChannel)
    }

    /// Connection type: says whether the Mac is online by Wi‑Fi, a network cable, or an iPhone,
    /// whether that's a phone hotspot, and whether a VPN runs on top of it.
    func connectionTypeFinding(kind: LinkKind, port: String, wifiNetwork: String?, vpn: String?,
                               otherActive: [LinkKind], hotspot: Bool = false) -> Finding {
        var detail: String
        switch kind {
        case .wifi: detail = "Using Wi‑Fi" + (wifiNetwork.map { " · network “\($0)”" } ?? "")
        case .ethernet: detail = "Using a network cable (Ethernet) · \(port)"
        case .iPhone: detail = "Using an iPhone or iPad connection · \(port)"
        case .bluetooth: detail = "Using Bluetooth · \(port)"
        }
        if hotspot, kind != .iPhone { detail += " · through a phone hotspot or metered connection" }
        if let vpn { detail += " · through a VPN (\(vpn))" }
        if kind == .ethernet, otherActive.contains(.wifi) {
            detail += " · Wi‑Fi is also connected but the cable is used first"
        } else if kind == .wifi, otherActive.contains(.ethernet) {
            detail += " · a cable is also plugged in but Wi‑Fi is used first"
        }
        return Finding("Connection type", .info, detail)
    }

    /// Wi‑Fi as a backup for the cable: a laptop on a cable (often through a dock) only stays online
    /// after unplugging if Wi‑Fi is on and already joined to a network. Desktops aren't unplugged, so
    /// they're left alone. Call only while the Mac uses a cable.
    func wifiBackupFinding(laptop: Bool, wifiOn: Bool, wifiJoined: Bool) -> Finding? {
        guard laptop else { return nil }
        if !wifiOn {
            return Finding("Wi‑Fi backup", .warning, "Wi‑Fi is off while this Mac uses a cable; unplugging the cable or dock leaves it offline.",
                           advice: "Turn Wi‑Fi on and leave it on: the cable is still used first while it's plugged in.",
                           code: .wifiOffOnCable, fixes: [.turnWiFiOn])
        }
        if !wifiJoined {
            return Finding("Wi‑Fi backup", .warning, "Wi‑Fi is on but not joined to any network while this Mac uses a cable; unplugging the cable or dock leaves it offline.",
                           advice: "Join a Wi‑Fi network and set it to join automatically (System Settings → Wi‑Fi → Details… → Automatically join this network).",
                           code: .wifiNotJoinedOnCable, fixes: [.open(.wifiSettings)])
        }
        return nil
    }

    /// Cable check: a healthy cable negotiates the adapter's top speed in full duplex and
    /// passes data without errors. Reads only this Mac's counters, so it works offline.
    func ethernetFindings(_ link: EthernetLink, port: String, interface: String) -> [Finding] {
        var findings: [Finding] = []
        let reset = [Fix.resetNetworkPort(interface: interface)]
        let cableSteps = "Unplug the cable at both ends and plug it back in until it clicks, try a different cable (Cat 5e or newer), or try another port on the router."

        if let speed = link.speedMbps {
            let label = Self.speedLabel(speed)
            if let max = link.maxMbps, speed < max, speed <= 100 {
                findings.append(Finding("Cable speed", .warning,
                                        "\(port) connected at \(label), but the adapter supports \(Self.speedLabel(max)).",
                                        advice: "A damaged or old cable, a loose plug, or an older router port is limiting the speed. " + cableSteps,
                                        code: .cableSlow, fixes: reset))
            } else if link.maxMbps == nil, speed <= 10 {
                findings.append(Finding("Cable speed", .warning, "\(port) connected at only \(label).",
                                        advice: "10 Mbps usually means a damaged cable or a bad port. " + cableSteps,
                                        code: .cableSlow, fixes: reset))
            } else {
                findings.append(Finding("Cable speed", .pass,
                                        "\(port) connected at \(label)" + (speed == link.maxMbps ? " (the adapter's top speed)" : "")))
            }
        } else {
            findings.append(Finding("Cable speed", .info, "\(port) didn't report a link speed."))
        }

        if link.fullDuplex == false {
            findings.append(Finding("Cable duplex", .warning, "\(port) is running half duplex (can't send and receive at the same time).",
                                    advice: "Half duplex makes a wired connection slow and choppy. Set Network settings → Details → Hardware → Configure to Automatically. " + cableSteps,
                                    code: .cableHalfDuplex, fixes: reset))
        }

        if let c = link.counters {
            let detail = "\(c.errors) error(s) in \(c.packets) packets (\(String(format: "%.2f", c.errorPercent))%)" +
                (c.collisions > 0 ? " · \(c.collisions) collision(s)" : "")
            // A few errors from plugging the cable in are normal; a steady share of bad packets isn't.
            if c.errors >= 20, c.errorPercent >= 0.1 {
                findings.append(Finding("Cable errors", .warning, "\(port): \(detail)",
                                        advice: "Data is arriving damaged and has to be resent. This is almost always a bad cable, a loose plug, or a worn port. " + cableSteps,
                                        code: .cableErrors, fixes: reset))
            } else {
                findings.append(Finding("Cable errors", .pass, "\(port): \(detail)"))
            }
        }
        return findings
    }

    /// Formats a link speed: 100 → "100 Mbps", 1000 → "1 Gbps", 2500 → "2.5 Gbps".
    static func speedLabel(_ mbps: Int) -> String {
        mbps >= 1000 && mbps % 1000 == 0 ? "\(mbps / 1000) Gbps"
            : mbps >= 1000 ? String(format: "%.1f Gbps", Double(mbps) / 1000) : "\(mbps) Mbps"
    }
}

// MARK: - Layer 2: Data Link (offline)

struct DataLinkCheck: LayerCheck {
    let layer = OSILayer.dataLink

    func run() async -> [Finding] {
        let link = await PrimaryLink.current()
        guard let iface = link.interface else {
            return [Finding("Primary interface", .fail, "No active interface carries traffic.",
                            advice: "Fix Layer 1 first: connect to Wi‑Fi or plug in Ethernet.", code: .noLink)]
        }

        var findings: [Finding] = []
        if iface.isTunnel {
            findings.append(Finding("Primary interface", .info,
                                    "\(iface.name) is a VPN tunnel; it has no Layer 2 neighbors to check."))
            return findings
        }

        if let mac = iface.mac {
            findings.append(Finding("MAC address", .pass, "\(iface.name) · \(mac)"))
        } else {
            findings.append(Finding("MAC address", .warning, "\(iface.name) reports no hardware address."))
        }

        guard let gateway = link.gatewayIP else {
            findings.append(Finding("Router ARP", .skipped, "No IPv4 default gateway to look up."))
            return findings
        }

        // A single ping makes the kernel ARP for the router if it isn't cached yet.
        _ = await NetworkInfo.ping(gateway, count: 1, timeout: 1)
        if let mac = await NetworkInfo.arpEntry(for: gateway) {
            findings.append(Finding("Router ARP", .pass, "\(gateway) is at \(mac)"))
        } else {
            findings.append(Finding("Router ARP", .fail, "The router (\(gateway)) did not answer ARP.",
                                    advice: "Your Mac can't reach the router on the local link. Forget and rejoin the Wi‑Fi network, check the cable, or restart the router.",
                                    code: .routerUnreachable))
        }

        let neighbors = await NetworkInfo.arpNeighborCount(interface: iface.name)
        findings.append(Finding("Local neighbors", .info, "\(neighbors) device(s) in the ARP cache on \(iface.name)"))
        return findings
    }
}

// MARK: - Layer 3: Network (offline)

struct NetworkCheck: LayerCheck {
    let layer = OSILayer.network

    func run() async -> [Finding] {
        async let conflictLog = SystemChecks.recentAddressConflicts()
        let link = await PrimaryLink.current()
        var findings: [Finding] = []

        guard let iface = link.interface else {
            findings.append(Finding("IP address", .fail, "No interface has an IP address.",
                                    advice: "Connect to a network first (Layer 1).", code: .noLink))
            return findings
        }

        if let ip = iface.ipv4.first {
            findings += ipAddressFindings(ip: ip, netmask: iface.ipv4Netmasks.first, gateway: link.gatewayIP, interface: iface.name)
            let lease = await NetworkInfo.dhcpLease(interface: iface.name)
            findings.append(Finding("Address source", .info, lease != nil ? "Assigned by the router (DHCP)" : "Set manually",
                                    code: lease != nil ? nil : .manualAddress))
            if let lease {
                findings.append(dhcpServerFinding(lease, ip: ip, netmask: iface.ipv4Netmasks.first, gateway: link.gatewayIP))
            }
            findings.append(addressConflictFinding(await conflictLog, ip: ip, interface: iface.name))
        } else {
            findings.append(Finding("IP address", .fail, "\(iface.name) has no IPv4 address.",
                                    advice: "Renew the DHCP lease or check whether a manual IP is configured incorrectly.",
                                    code: .noIP))
        }
        if let v6 = iface.globalIPv6.first {
            findings.append(Finding("IPv6", .info, v6))
        }
        findings.append(dnsSettingsFinding(await NetworkInfo.dnsServers()))
        let vpn = await VPN.activeService()
        findings.append(vpnFinding(vpn, routedThroughTunnel: link.interface?.isTunnel == true ? link.interface?.name : nil))
        if let vpn, await VPN.staysOn(id: vpn.id) {
            findings.append(Finding("VPN stays on", .info, "\(vpn.name) is set to Connect On Demand, so macOS turns it back on by itself.",
                                    code: .vpnStaysOn))
        }
        // The local network behind the VPN: the active, non-tunnel port with a real address.
        if link.all.contains(where: { $0.isTunnel && $0.isActive && !$0.ipv4.isEmpty }),
           let lan = link.all.first(where: { $0.isActive && !$0.isTunnel && !$0.isLoopback && !$0.name.hasPrefix("bridge")
                                             && !$0.ipv4.isEmpty && !NetworkInfo.isLinkLocal($0.ipv4[0]) && !$0.ipv4Netmasks.isEmpty }),
           let overlap = vpnOverlapFinding(lanIP: lan.ipv4[0], lanMask: lan.ipv4Netmasks[0], lanInterface: lan.name,
                                           routes: await NetworkInfo.routes(),
                                           vpnFixes: vpn.map { [Fix.disconnectVPN(serviceID: $0.id, name: $0.name)] } ?? []) {
            findings.append(overlap)
        }

        // Routes a crashed or closed VPN left behind: they take all internet traffic away from the router.
        if vpn == nil, link.interface?.isTunnel != true {
            let leftovers = NetworkInfo.leftoverVPNRoutes(await NetworkInfo.routes(), router: link.gatewayIP)
            if !leftovers.isEmpty {
                let list = leftovers.map { "\($0.cidr) via \($0.gateway) (\($0.interface))" }.joined(separator: ", ")
                findings.append(Finding("Old VPN routes", .fail, "Routes left by a VPN that isn't on: \(list)",
                                        advice: "These send internet traffic away from the router. Delete them, or restart the Mac.",
                                        code: .vpnLeftoverRoutes, fixes: [.removeLeftoverRoutes(routes: leftovers.map(\.cidr))]))
            }
        }

        guard let route = link.route else {
            findings.append(Finding("Default gateway", .fail, "There is no default route.",
                                    advice: "Without a gateway nothing leaves your local network. Renew DHCP or set the router address manually.",
                                    code: .noGateway))
            return findings
        }
        guard let gateway = link.gatewayIP else {
            findings.append(Finding("Default gateway", .info, "Routed via \(route.interface) (no IPv4 gateway address, e.g. a VPN)."))
            return findings
        }
        findings.append(Finding("Default gateway", .pass, "\(gateway) via \(route.interface)"))

        guard let stats = await NetworkInfo.ping(gateway) else {
            findings.append(Finding("Ping router", .warning, "Could not run ping."))
            return findings
        }
        let latency = stats.avgMs.map { String(format: ", avg %.1f ms", $0) } ?? ""
        let detail = "\(stats.received)/\(stats.transmitted) replies\(latency)"
        if stats.received == 0 {
            findings.append(Finding("Ping router", .fail, "No replies from \(gateway).",
                                    advice: "The router isn't answering. Some routers block ping — check Layer 4 — otherwise restart the router.",
                                    code: .routerNoPing))
        } else if stats.lossPercent > 0 {
            findings.append(Finding("Ping router", .warning, "\(Int(stats.lossPercent))% packet loss · \(detail)",
                                    advice: "Packet loss on the local network usually means poor Wi‑Fi signal or interference, or a bad cable.",
                                    code: .packetLoss))
        } else if let avg = stats.avgMs, avg > 30 {
            findings.append(Finding("Ping router", .warning, "High local latency · \(detail)",
                                    advice: "Router latency should be under ~10 ms. Check Wi‑Fi signal and whether something is saturating the network.",
                                    code: .slowLocal))
        } else {
            findings.append(Finding("Ping router", .pass, detail))
        }
        return findings
    }
}

extension NetworkCheck {
    /// VPN check: whether a VPN is carrying traffic, or stuck trying to connect. A VPN that's on is
    /// only reported as a problem when something else fails too (see `NetworkAdvisor`).
    func vpnFinding(_ vpn: VPNService?, routedThroughTunnel tunnel: String?) -> Finding {
        if let vpn {
            let fixes = [Fix.disconnectVPN(serviceID: vpn.id, name: vpn.name)]
                + (vpn.providerID.map { [Fix.restartVPNApp(providerID: $0, name: vpn.name)] } ?? [])
            if vpn.isBusy {
                return Finding("VPN", .warning, "\(vpn.name) has been stuck “\(vpn.status.rawValue)” for over 5 seconds.",
                               advice: "A VPN stuck connecting blocks or slows everything. Turn it off, or restart the VPN app.",
                               code: .vpnStuck, fixes: fixes)
            }
            return Finding("VPN", .info, "\(vpn.name) is \(vpn.status.rawValue.lowercased())" + (tunnel.map { " · all traffic goes through it (\($0))" } ?? ""),
                           code: .vpnOn, fixes: fixes)
        }
        if let tunnel {
            return Finding("VPN", .info, "Traffic goes through a VPN tunnel (\(tunnel)) from an app macOS doesn't list.", code: .vpnOn)
        }
        return Finding("VPN", .info, "No VPN is on.")
    }

    /// Valid IP address: checks the address, subnet mask and router address form a working setup.
    func ipAddressFindings(ip: String, netmask: String?, gateway: String?, interface: String) -> [Finding] {
        let prefix = netmask.flatMap(NetworkInfo.prefixLength).map { "/\($0)" } ?? ""
        let problems = NetworkInfo.validateIPv4(address: ip, netmask: netmask, gateway: gateway)

        if problems == [.selfAssigned] {
            return [Finding("IP address", .fail, "\(ip) is self-assigned — DHCP did not answer.",
                            advice: "Renew the DHCP lease (System Settings → Network → Details → TCP/IP → Renew DHCP Lease) or restart the router.",
                            code: .selfAssignedIP)]
        }
        guard !problems.isEmpty else {
            return [Finding("IP address", .pass, "\(ip)\(prefix) on \(interface) is a valid address" +
                            (gateway.map { " in the same network as the router (\($0))" } ?? ""))]
        }

        let routerProblem = problems.contains(.gatewayOutsideSubnet) || problems.contains(.gatewayIsSelf)
        let detail = problems.map { problem -> String in
            switch problem {
            case .gatewayOutsideSubnet, .gatewayIsSelf: "\(ip)\(prefix) \(problem.explanation) (\(gateway ?? "?"))"
            default: "\(ip)\(prefix) \(problem.explanation)"
            }
        }.joined(separator: "; ")
        return [Finding("IP address", .fail, detail,
                        advice: "Set Configure IPv4 to \"Using DHCP\" in System Settings → Network → Details → TCP/IP so the router assigns a correct address.",
                        code: routerProblem ? .gatewayMismatch : .invalidIP)]
    }

    /// DNS settings: at least one DNS server is configured and every entry is a usable address.
    /// Reads local settings only, so it works offline.
    func dnsSettingsFinding(_ servers: [String]) -> Finding {
        let (valid, invalid) = NetworkInfo.validateDNSServers(servers)
        if servers.isEmpty {
            return Finding("DNS settings", .fail, "No DNS servers are configured.",
                           advice: "Add a DNS server such as 1.1.1.1 in System Settings → Network → Details → DNS.",
                           code: .noDNS)
        }
        if !invalid.isEmpty {
            return Finding("DNS settings", valid.isEmpty ? .fail : .warning,
                           "Invalid DNS server entries: \(invalid.joined(separator: ", "))" +
                           (valid.isEmpty ? "" : " · usable: \(valid.joined(separator: ", "))"),
                           advice: "Remove the invalid entries in System Settings → Network → Details → DNS.",
                           code: .badDNSServer)
        }
        return Finding("DNS settings", .pass, "DNS servers: \(valid.joined(separator: ", "))")
    }
}

// MARK: - Layer 4: Transport (offline)

struct TransportCheck: LayerCheck {
    let layer = OSILayer.transport

    func run() async -> [Finding] {
        let link = await PrimaryLink.current()
        var findings: [Finding] = []

        switch await LoopbackProbe.tcpSelfTest() {
        case .open:
            findings.append(Finding("Local TCP stack", .pass, "This Mac can open TCP connections to itself (127.0.0.1)."))
        case let outcome:
            findings.append(Finding("Local TCP stack", .fail, "Loopback connection failed: \(outcome.description)",
                                    advice: "This Mac's own TCP/IP stack is misbehaving. Restart your Mac; if it persists, remove any network filter or VPN software.",
                                    code: .tcpStackBroken))
        }

        if let gateway = link.gatewayIP, NetworkInfo.isLocalAddress(gateway) {
            async let dns = TCPProbe.probe(host: gateway, port: 53)
            async let http = TCPProbe.probe(host: gateway, port: 80)
            async let https = TCPProbe.probe(host: gateway, port: 443)
            let results = await [("53", dns), ("80", http), ("443", https)]
            let detail = results.map { "\($0.0) \($0.1.description)" }.joined(separator: " · ")
            if results.contains(where: { $0.1.answered }) {
                findings.append(Finding("TCP to router", .pass, "Router completes TCP handshakes · \(detail)"))
            } else {
                // Many routers (especially managed networks) silently drop these ports, so this alone isn't a fault.
                findings.append(Finding("TCP to router", .info,
                                        "Router didn't answer on 53/80/443 — it's likely filtering them. If Layer 3 ping also failed, restart the router."))
            }
        } else {
            findings.append(Finding("TCP to router", .skipped, "No local IPv4 gateway to test."))
        }

        findings.append(await localDNSFinding(gateway: link.gatewayIP))

        findings.append(firewallFinding(await SystemChecks.firewallState()))

        // The hosts file can block websites before any lookup happens.
        findings.append(Self.hostsFinding(SystemChecks.blockedSites()))
        findings += Self.proxyFindings(await SystemChecks.proxySettings())

        let established = await NetworkInfo.establishedTCPCount()
        findings.append(Finding("Open connections", .info, "\(established) established TCP connection(s) on this Mac"))
        return findings
    }
}

extension TransportCheck {
    /// DNS check: asks each DNS server on the local network (usually the router) a question and
    /// confirms it answers. DNS servers on the internet are never contacted.
    func localDNSFinding(gateway: String?) async -> Finding {
        let servers = NetworkInfo.validateDNSServers(await NetworkInfo.dnsServers()).valid
        let local = servers.filter { NetworkInfo.isLocalAddress($0.components(separatedBy: "%")[0]) }
        guard !local.isEmpty else {
            return Finding("Local DNS server", .skipped, servers.isEmpty
                           ? "No DNS servers to test."
                           : "Your DNS servers are on the internet (\(servers.joined(separator: ", "))), so Netfix doesn't test them.")
        }

        var results: [String] = []
        var anyAnswered = false
        for server in local.prefix(2) {
            let outcome = await DNSServerProbe.query(server: server)
            switch outcome {
            case .answered(let ms):
                anyAnswered = true
                results.append(String(format: "%@ answered in %.0f ms", server, ms))
            case .noAnswer:
                results.append("\(server) didn't answer")
            case .failed(let reason):
                results.append("\(server): \(reason)")
            }
        }
        let detail = results.joined(separator: " · ")
        if anyAnswered {
            return Finding("Local DNS server", .pass, detail)
        }
        return Self.localDNSDownFinding(detail: detail, servers: Array(local.prefix(2)), gateway: gateway)
    }

    /// No local DNS server answered. When the router is one of them, restarting it may help; when they're
    /// the network's own servers (large networks), only the network's owner can fix them.
    static func localDNSDownFinding(detail: String, servers: [String], gateway: String?) -> Finding {
        guard let gateway, !servers.contains(where: { $0.components(separatedBy: "%")[0] == gateway }) else {
            return Finding("Local DNS server", .fail, detail,
                           advice: "Your router isn't answering DNS. Restart the router, or set a public DNS server such as 1.1.1.1.",
                           code: .localDNSDown)
        }
        return Finding("Local DNS server", .fail, detail,
                       advice: "This network's own DNS servers (not the router) aren't answering. Only the network's owner can fix them.",
                       code: .networkDNSDown)
    }
}

extension NetworkCheck {
    /// VPN over the local network: the VPN routes this network's own address range (or part of it)
    /// into its tunnel, usually because home and work use the same range. Printers, the router's page
    /// and other devices here can't be reached while it's on. Reads the routing table only (offline).
    func vpnOverlapFinding(lanIP: String, lanMask: String, lanInterface: String, routes: [RouteEntry], vpnFixes: [Fix]) -> Finding? {
        let overlapping = NetworkInfo.tunnelRoutesOverLAN(lanIP: lanIP, lanMask: lanMask, routes: routes)
        guard let first = overlapping.first else { return nil }
        let prefix = NetworkInfo.prefixLength(hexNetmask: lanMask) ?? NetworkInfo.ipv4Value(lanMask)?.nonzeroBitCount ?? 0
        let ranges = overlapping.map(\.cidr).joined(separator: ", ")
        return Finding("VPN and local network", .warning,
                       "The VPN (\(first.interface)) takes over \(ranges), which overlaps this network (\(lanIP)/\(prefix) on \(lanInterface)).",
                       advice: "Devices on this network, like printers, can't be reached while the VPN is on. Turn the VPN off to use them.",
                       code: .vpnLocalOverlap, fixes: vpnFixes)
    }

    /// DHCP server: which device handed out this Mac's address. The router, or a server on another
    /// network (normal on large networks, through a relay), is fine. Another device on this network that isn't
    /// the router may be a second router someone plugged in (a "rogue" DHCP server), so it's a warning
    /// in Network Details only: some networks run their own address server on purpose.
    func dhcpServerFinding(_ lease: DHCPLease, ip: String, netmask: String?, gateway: String?) -> Finding {
        guard let server = lease.server else { return Finding("DHCP server", .info, "The address server didn't name itself.") }
        if server == gateway || lease.routers.contains(server) {
            return Finding("DHCP server", .pass, "Address handed out by the router (\(server))")
        }
        let mask = netmask.flatMap { $0.hasPrefix("0x") ? UInt32($0.dropFirst(2), radix: 16) : NetworkInfo.ipv4Value($0) }
        guard let mask, let s = NetworkInfo.ipv4Value(server), let me = NetworkInfo.ipv4Value(ip), s & mask == me & mask else {
            return Finding("DHCP server", .info, "Address handed out by \(server), a server on another network (normal on large networks)")
        }
        return Finding("DHCP server", .warning,
                       "Address handed out by \(server), a device on this network that isn't the router (\(gateway ?? lease.routers.first ?? "?"))",
                       advice: "Normal if this network has its own address server. If not, someone may have plugged in a second router. \(Support.contactStep)")
    }

    /// Address conflict: another device answered for this Mac's address in the last 30 minutes
    /// (from the kernel's "is using my IP address" log message).
    func addressConflictFinding(_ conflicts: [SystemChecks.AddressConflict], ip: String, interface: String) -> Finding {
        guard let conflict = conflicts.first(where: { $0.address == ip }) else {
            return Finding("Address conflict", .pass, "No other device has used \(ip) in the last 30 minutes.")
        }
        return Finding("Address conflict", .fail, "Device \(conflict.otherDevice) is also using \(ip) (on \(conflict.interface)).",
                       advice: "Two devices share one address, so connections break at random. Renew the address; if it's set by hand, get a free one from the network's owner.",
                       code: .ipConflict)
    }
}

extension TransportCheck {
    /// Firewall: whether macOS blocks connections coming in from other devices. Information unless
    /// "Block all incoming connections" is on, which stops screen sharing, file sharing and AirDrop.
    func firewallFinding(_ state: SystemChecks.FirewallState) -> Finding {
        guard state.enabled else { return Finding("Firewall", .info, "Off") }
        if state.blockAll {
            return Finding("Firewall", .warning, "On, blocking all incoming connections\(state.stealth ? " · stealth mode" : "")",
                           advice: "Screen sharing, file sharing and AirDrop to this Mac won't work. If you don't use those, leave it on.",
                           code: .firewallBlocksIncoming)
        }
        return Finding("Firewall", .pass, "On\(state.stealth ? " · stealth mode" : "")")
    }
}

extension TransportCheck {
    /// The hosts file blocking well-known sites (see `SystemChecks.blockedSites`). A file on this Mac only.
    static func hostsFinding(_ blocked: [String]) -> Finding {
        guard !blocked.isEmpty else { return Finding("Hosts file", .pass, "Doesn't block any well-known sites") }
        return Finding("Hosts file", .fail, "/etc/hosts blocks \(blocked.joined(separator: ", "))",
                       advice: "Comment out those lines in /etc/hosts, then flush the DNS cache.",
                       code: .hostsFileBlocks, fixes: [.unblockSites(names: blocked)])
    }

    /// Proxy: the web proxy or proxy file (PAC) set on this Mac, read from settings only (Netfix doesn't
    /// contact the proxy).
    static func proxyFindings(_ settings: ProxySettings) -> [Finding] {
        guard !settings.isEmpty else { return [Finding("Proxy", .info, "None set")] }
        var findings = settings.servers.map { Finding("Proxy", .info, "Websites go through \($0.host):\($0.port)") }
        if let pac = settings.pacURL { findings.append(Finding("Proxy file", .info, "Proxy settings come from \(pac)")) }
        if settings.autoDiscovery { findings.append(Finding("Proxy", .info, "Finds its proxy automatically on this network")) }
        return findings
    }
}

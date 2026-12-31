import AppKit
import CoreWLAN
import Foundation
import Network
import NetfixCLIKit

/// Netfix's binary is both the app and the `netfix` command line. `/usr/local/bin/netfix` (installed by the
/// installer or `macOS/scripts/install-cli.sh`) runs it with `NETFIX_CLI=1`; a known command or `--help` works too.
@main
enum NetfixLauncher {
    /// Runs the command line when Netfix is called with a command, `--help` or NETFIX_CLI=1; otherwise opens the app.
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        guard MacCLI.wanted(args, environment: ProcessInfo.processInfo.environment) else {
            NetfixApp.main()
            return
        }
        Task { @MainActor in
            let code = await CLIRunner.main(MacCLI(), args: args)
            exit(code)
        }
        dispatchMain()
    }
}

/// The macOS `netfix` command line: the shared commands (`NetfixCLIKit`) filled with the app's own checks.
/// Look-only: it never runs a fix, never asks for a permission (a check that needs one is listed as skipped).
@MainActor
final class MacCLI: NetfixPlatform {
    nonisolated var os: String { "macos" }
    nonisolated var version: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? NetfixVersion.current }
    nonisolated var programPath: String { "/usr/local/bin/netfix" }

    /// Command-line mode: `NETFIX_CLI=1` (the `netfix` wrapper), or a first argument that is a command or option.
    nonisolated static func wanted(_ args: [String], environment: [String: String]) -> Bool {
        if environment["NETFIX_CLI"] == "1" { return true }
        guard let first = args.first, !first.hasPrefix("-NS"), !first.hasPrefix("-Apple"), !first.hasPrefix("-psn") else { return false }
        return CLICommand.find(first) != nil || first.hasPrefix("--")
    }

    private lazy var state = AppState(headless: true)

    // MARK: - Identity

    /// Fills the report header: serial number, computer name, model, macOS version and user.
    func identify(_ report: Report) async {
        report.osVersion = .text("macOS " + DeviceInfo.macOSVersion())
        report.hostname = .of(ProcessInfo.processInfo.hostName.replacingOccurrences(of: ".local", with: ""))
        report.serial = .of(DeviceInfo.platformValue(kIOPlatformSerialNumberKey))
        report.serialSource = "hardware"
    }

    // MARK: - Network basics

    private var cachedNetwork: LocalNetwork??

    /// The Mac's main connection: interface, IP address, subnet mask, router, and whether it is online.
    func localNetwork() async -> LocalNetwork? {
        if let cachedNetwork { return cachedNetwork }
        async let route = NetworkInfo.defaultRoute()
        async let interfaces = NetworkInfo.interfaces()
        async let online = Self.pathOnline()
        async let routes = NetworkInfo.routes()
        let r = await route
        let list = await interfaces
        let name = NetworkInfo.inUseInterface(defaultRoute: r, routes: await routes,
                                              fallback: CWWiFiClient.shared().interface()?.interfaceName ?? "en0")
        let info = list.first { $0.name == name }
        let network = LocalNetwork(interface: name, ip: info?.ipv4.first,
                                   prefix: info?.ipv4Netmasks.first.flatMap(Net.prefixLength(netmask:)),
                                   gateway: r?.gateway, online: await online)
        cachedNetwork = .some(network)
        return network
    }

    /// Whether macOS says this Mac has a usable network path (no server is contacted).
    nonisolated static func pathOnline() async -> Bool {
        await withCheckedContinuation { c in
            let monitor = NWPathMonitor()
            let once = NSLock()
            var done = false
            func finish(_ v: Bool) {
                once.lock(); defer { once.unlock() }
                guard !done else { return }
                done = true
                monitor.cancel()
                c.resume(returning: v)
            }
            monitor.pathUpdateHandler = { finish($0.status == .satisfied) }
            monitor.start(queue: DispatchQueue(label: "netfix.cli.path"))
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { finish(monitor.currentPath.status == .satisfied) }
        }
    }

    /// Devices this Mac has talked to on its network (IP to hardware address), read from `arp -an`.
    func neighbors() async -> [String: String] {
        Self.parseARP(await Exec.run("/usr/sbin/arp", ["-an"], timeout: 10).text)
    }

    /// `arp -an`: "? (192.168.1.1) at a4:83:e7:12:34:56 on en0 ifscope [ethernet]". Incomplete entries are left out.
    nonisolated static func parseARP(_ text: String) -> [String: String] {
        var map: [String: String] = [:]
        for line in text.split(separator: "\n") {
            guard let open = line.firstIndex(of: "("), let close = line.firstIndex(of: ")"), let at = line.range(of: " at ") else { continue }
            let ip = String(line[line.index(after: open)..<close])
            let mac = String(line[at.upperBound...].prefix { !$0.isWhitespace })
            guard mac.contains(":"), mac != "ff:ff:ff:ff:ff:ff" else { continue }
            map[ip] = Self.paddedMAC(mac)
        }
        return map
    }

    /// macOS drops leading zeros ("a4:3:e7:…"); reports use two digits per byte.
    nonisolated static func paddedMAC(_ mac: String) -> String {
        mac.split(separator: ":").map { $0.count == 1 ? "0" + $0 : String($0) }.joined(separator: ":").lowercased()
    }

    // MARK: - Commands

    /// Runs one command and adds its sections and issues to the report.
    func collect(_ inv: CLIInvocation, into report: Report, progress: @escaping (String) -> Void) async {
        let network = await localNetwork()
        switch inv.command {
        case .deviceInfo:
            progress("reading this Mac…")
            await addDevice(report)
            await addInterfaces(report, network: network)
        case .networkInfo:
            progress("reading the network settings…")
            await addNetwork(report, network: network)
            await addInterfaces(report, network: network)
            addWiFi(report)
            await addVPNs(report)
        case .health:
            progress("reading processor, memory and storage…")
            await addHealth(report)
            let mac = await MacHealth.check(performance: true, hardware: true)
            addIssues(mac.issues, mac.healthy, to: report)
        case .check:
            await runCheck(inv.scope, report: report, network: network, progress: progress)
        case .connectionTest:
            await SharedCommands.connectionTest(seconds: inv.seconds, network: network, report: report, progress: progress)
        case .scanLAN:
            await SharedCommands.scanLAN(network: network, neighbors: { await self.neighbors() }, report: report, progress: progress)
        case .hostInfo:
            await SharedCommands.hostInfo(inv.target ?? "", network: network, neighbors: { await self.neighbors() }, report: report, progress: progress)
        case .printers:
            progress("checking printers…")
            await addPrinters(report)
        case .displays:
            progress("reading monitors…")
            await addDisplays(report)
        case .bluetooth:
            progress("reading Bluetooth…")
            await addBluetooth(report)
        case .audio:
            progress("reading speakers and microphones…")
            addAudio(report)
        case .capabilities, .help, .version:
            break
        }
    }

    // MARK: - Check (the app's Check My Device and custom scans)

    private func runCheck(_ scope: CheckScopeOption, report: Report, network: LocalNetwork?, progress: @escaping (String) -> Void) async {
        let result: CheckupResult
        switch scope {
        case .sound:
            progress("checking sound, camera and Bluetooth…")
            let sound = await AppState.soundCheck()
            result = CheckupResult(issues: sound.issues, healthy: sound.healthy, blocked: [])
        default:
            let appScope: CheckScope = switch scope {
            case .all: .full
            case .network: .network
            case .performance: .performance
            case .hardware: .hardware
            case .sound: .full
            }
            result = await state.diagnose(appScope, interactive: false) { step, _ in progress(step.lowercased()) }
        }
        let layers = (scope == .all || scope == .network) ? Array(state.reports.values) : []
        addIssues(result.issues, result.healthy, layers: layers, to: report)
        for topic in result.blocked {
            report.skip(Self.snake(topic.rawValue), result.skipped[topic] ?? "A more basic problem above stops this from being checked. Fix that first.")
        }
        if !layers.isEmpty {
            SharedCommands.addLayers(layers.map(Self.layerResult), scope: scope.rawValue, to: report)
        } else {
            report.add("check") { s in
                s["scope"] = .text(scope.rawValue)
                s["layers_checked"] = .list([])
                s["lowest_failing_layer"] = .notApplicable
                s["lowest_warning_layer"] = .notApplicable
            }
        }
        if scope == .all || scope == .hardware {
            await addPrinterList(result.printers, to: report)
        }
    }

    /// Turns one layer's report from the app's checks into the command line's layer result.
    static func layerResult(_ r: LayerReport) -> LayerResult {
        LayerResult(layer: r.layer.rawValue, findings: r.findings.map { .init($0.title, $0.status.label.lowercased(), $0.detail) })
    }

    /// The app's plain-language issues, in the shared format. Codes are `<topic>.<issue id>` in snake case, e.g.
    /// `connection.weak_signal`; network issues carry the layer that found them.
    private func addIssues(_ issues: [Issue], _ healthy: [HealthItem], layers: [LayerReport] = [], to report: Report) {
        var layerOf: [String: Int] = [:]
        for l in layers { for f in l.findings { if let code = f.code { layerOf[code.rawValue] = layerOf[code.rawValue] ?? l.layer.rawValue } } }
        for issue in issues {
            report.issues.append(ReportIssue(
                code: Self.snake(issue.topic.rawValue) + "." + Self.snake(issue.id),
                severity: issue.severity == .problem ? "problem" : "warning",
                layer: layerOf[issue.id],
                topic: Self.snake(issue.topic.rawValue),
                title: issue.title,
                explanation: issue.explanation,
                steps: issue.steps,
                fixIDs: issue.fixes.map(Self.fixID),
                fixes: issue.fixes.map(\.label),
                technical: issue.technical))
        }
        for item in healthy { report.healthy.append((Self.snake(item.topic.rawValue), item.detail)) }
    }

    /// "restartWiFi" → "restart_wifi"; "blocked-zoom.us" → "blocked_zoom_us".
    nonisolated static func snake(_ s: String) -> String { ReportCode.snake(s) }

    /// A fix's stable ID: its case name in snake case ("renewAddress(interface: …)" → "renew_address").
    nonisolated static func fixID(_ fix: Fix) -> String {
        let name = String(describing: fix).prefix { $0 != "(" }
        if case .open(let destination) = fix { return "open_" + snake(String(describing: destination)) }
        return snake(String(name))
    }

    // MARK: - Device

    private func addDevice(_ report: Report) async {
        async let computerName = Exec.run("/usr/sbin/scutil", ["--get", "ComputerName"], timeout: 5).text
        let model = Dock.sysctl("hw.model")
        let product = Power.productName()
        let volume = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey])
        let boot = DeviceInfo.lastRestart()
        let name = await computerName
        report.add("device") { s in
            s["computer_name"] = .of(name)
            s["hostname"] = .of(ProcessInfo.processInfo.hostName)
            s["model"] = .of(product)
            s["model_id"] = .of(model)
            s["processor"] = .of(Dock.sysctl("machdep.cpu.brand_string"))
            s["cpu_cores"] = .int(ProcessInfo.processInfo.processorCount)
            s["memory_gb"] = .of(Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824)
            s["storage_total_gb"] = .of(volume?.volumeTotalCapacity.map { Double($0) / 1e9 })
            s["storage_free_gb"] = .of(volume?.volumeAvailableCapacityForImportantUsage.map { Double($0) / 1e9 })
            s["os"] = .text("macOS")
            s["os_version"] = .text(DeviceInfo.macOSVersion())
            s["kernel_version"] = .of(Dock.sysctl("kern.osrelease"))
            s["architecture"] = .of(Self.architecture)
            s["serial"] = .of(DeviceInfo.platformValue(kIOPlatformSerialNumberKey))
            s["serial_source"] = .text("hardware")
            s["hardware_uuid"] = .of(DeviceInfo.platformValue(kIOPlatformUUIDKey))
            s["last_restart"] = .of(boot)
            s["uptime_seconds"] = .of(boot.map { Int(Date().timeIntervalSince($0)) })
            s["user"] = .of(NSUserName())
        }
    }

    nonisolated static var architecture: String {
        #if arch(arm64)
        "arm64"
        #else
        "x86_64"
        #endif
    }

    // MARK: - Interfaces and network

    private func addInterfaces(_ report: Report, network: LocalNetwork?) async {
        async let ifconfig = NetworkInfo.interfaces()
        async let portsText = Exec.run("/usr/sbin/networksetup", ["-listallhardwareports"], timeout: 5).text
        let interfaces = await ifconfig
        let ports = DeviceInfo.parseHardwareAddresses(await portsText)
        let wifi = CWWiFiClient.shared().interface()

        struct Row { var info: InterfaceInfo?; var name: String; var port: String?; var hardwareMAC: String? }
        // Like the app's network list: Wi-Fi, connected ports, and ports that can take a cable. Virtual ports
        // ("media: none") and Thunderbolt bridges are left out unless they're connected.
        var rows: [Row] = ports.filter { !$0.device.hasPrefix("bridge") }.compactMap { p in
            let info = interfaces.first { $0.name == p.device }
            let connected = info.map { $0.isActive && !$0.ipv4.isEmpty } ?? false
            let kind = NetworkInfo.linkKind(port: p.name)
            let realPort = kind == .ethernet && !p.name.hasPrefix("Thunderbolt") && (info?.media?.contains("autoselect") ?? false)
            guard kind == .wifi || connected || realPort else { return nil }
            return Row(info: info, name: p.device, port: p.name, hardwareMAC: p.mac)
        }
        // VPN tunnels that carry an address.
        for i in interfaces where i.isTunnel && !i.ipv4.isEmpty { rows.append(Row(info: i, name: i.name, port: nil, hardwareMAC: nil)) }
        // Interface 1 is the Wi‑Fi or cable in use (with both connected, the one carrying traffic), then the
        // other connected ones, then the rest; otherwise the order stays as listed.
        let rank: (Row) -> Int = { row in
            row.name == network?.interface ? 0 : (row.info.map { $0.isActive && !$0.ipv4.isEmpty } ?? false) ? 1 : 2
        }
        rows = rows.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)

        report.addList("interfaces", rows) { row, s in
            let kind = row.port.map { NetworkInfo.linkKind(port: $0) }
            let type = row.info?.isTunnel == true ? "vpn" : kind == .wifi ? "wifi" : kind == .ethernet ? "ethernet" : "other"
            let connected = row.info.map { $0.isActive && !$0.ipv4.isEmpty } ?? false
            let isWiFi = type == "wifi"
            s["name"] = .text(row.name)
            s["type"] = .text(type)
            s["description"] = .of(row.port ?? "VPN tunnel")
            s["status"] = .text(isWiFi && wifi?.powerOn() == false ? "off" : connected ? "connected" : "not_connected")
            s["is_primary"] = .bool(row.name == network?.interface)
            s["ip_addresses"] = .list(row.info?.ipv4 ?? [])
            s["prefix_length"] = .of(row.info?.ipv4Netmasks.first.flatMap(Net.prefixLength(netmask:)))
            s["ipv6_addresses"] = .list(row.info?.globalIPv6 ?? [])
            s["mac_address"] = row.hardwareMAC.map { .text(Self.paddedMAC($0)) } ?? (type == "vpn" ? .notApplicable : .unknown)
            if let seen = row.info?.mac, let hw = row.hardwareMAC, seen.lowercased() != hw.lowercased() {
                s["private_mac_address"] = .text(Self.paddedMAC(seen))
            } else {
                s["private_mac_address"] = .notApplicable
            }
            if isWiFi {
                let rate = wifi?.transmitRate() ?? 0
                s["link_mbps"] = connected && rate > 0 ? .of(rate) : .unknown
            } else if type == "ethernet", let media = row.info?.media {
                s["link_mbps"] = .of(NetworkInfo.parseMedia(media).mbps)
            } else {
                s["link_mbps"] = .notApplicable
            }
        }
    }

    private func addNetwork(_ report: Report, network: LocalNetwork?) async {
        async let dns = NetworkInfo.dnsServers()
        async let proxyText = Exec.run("/usr/sbin/scutil", ["--proxy"], timeout: 5).text
        async let vpns = VPN.services()
        let table = await neighbors()
        let proxies = Self.parseProxies(await proxyText)
        let vpnOn = await vpns.contains { $0.status == .connected }
        let ports = await NetworkInfo.hardwarePorts()
        let type: String = {
            guard let n = network else { return "none" }
            if n.interface.hasPrefix("utun") { return "vpn" }
            return switch NetworkInfo.linkKind(port: ports[n.interface] ?? "") { case .wifi: "wifi"; case .ethernet: "ethernet"; default: "other" }
        }()
        let dhcp = network != nil ? await NetworkInfo.usesDHCP(interface: network!.interface) : nil
        let servers = await dns
        report.add("network") { s in
            s["primary_interface"] = .of(network?.interface)
            s["primary_type"] = .text(type)
            s["ip_address"] = .of(network?.ip)
            s["prefix_length"] = .of(network?.prefix)
            s["router"] = .of(network?.gateway)
            s["router_mac_address"] = .of(network?.gateway.flatMap { table[$0] })
            s["dhcp"] = .of(dhcp)
            s["dns_servers"] = .list(servers)
            s["online"] = .of(network?.online)
            s["vpn_on"] = .bool(vpnOn)
            s["proxy_on"] = .bool(!proxies.isEmpty)
            s["proxies"] = .list(proxies)
        }
    }

    /// `scutil --proxy`: each proxy that's on ("HTTPS 10.0.0.5:8080", "Automatic (PAC) http://…").
    nonisolated static func parseProxies(_ text: String) -> [String] {
        var values: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2 { values[parts[0]] = parts[1] }
        }
        var out: [String] = []
        for (kind, label) in [("HTTP", "HTTP"), ("HTTPS", "HTTPS"), ("SOCKS", "SOCKS")] where values["\(kind)Enable"] == "1" {
            out.append("\(label) \(values["\(kind)Proxy"] ?? "?"):\(values["\(kind)Port"] ?? "?")")
        }
        if values["ProxyAutoConfigEnable"] == "1" { out.append("Automatic (PAC) \(values["ProxyAutoConfigURLString"] ?? "")") }
        return out
    }

    private func addWiFi(_ report: Report) {
        let wifi = CWWiFiClient.shared().interface()
        let rssi = wifi?.rssiValue() ?? 0
        let joined = rssi != 0
        report.add("wifi") { s in
            s["interface"] = .of(wifi?.interfaceName)
            s["present"] = .bool(wifi != nil)
            s["power_on"] = .of(wifi?.powerOn())
            s["connected"] = .bool(joined)
            // macOS only shares the network name with apps that have Location access: unknown otherwise.
            s["ssid"] = joined ? .of(wifi?.ssid()) : .notApplicable
            s["signal_dbm"] = joined ? .int(rssi) : .notApplicable
            s["noise_dbm"] = joined ? .of(wifi?.noiseMeasurement()) : .notApplicable
            s["signal_quality"] = joined ? .text(rssi >= -67 ? "strong" : rssi >= -72 ? "fair" : "weak") : .notApplicable
            if let ch = wifi?.wlanChannel(), joined {
                s["channel"] = .int(ch.channelNumber)
                s["band_ghz"] = .text(Self.band(ch.channelBand))
            } else {
                s["channel"] = joined ? .unknown : .notApplicable
                s["band_ghz"] = joined ? .unknown : .notApplicable
            }
            s["link_mbps"] = joined ? .of(wifi?.transmitRate()) : .notApplicable
        }
    }

    private func addVPNs(_ report: Report) async {
        let vpns = await VPN.services()
        var staysOn: [String: Bool] = [:]
        for v in vpns { staysOn[v.id] = await VPN.staysOn(id: v.id) }
        report.addList("vpns", vpns) { v, s in
            s["name"] = .text(v.name)
            s["status"] = .text(Self.vpnStatus(v.status))
            s["provider"] = .of(v.providerID)
            // Connect On Demand: turns itself back on.
            s["stays_on"] = .of(staysOn[v.id])
        }
    }

    // MARK: - Health

    private func addHealth(_ report: Report) async {
        async let memoryFree = MacHealth.memoryFreePercent()
        async let swapText = Exec.run("/usr/sbin/sysctl", ["-n", "vm.swapusage"], timeout: 5).text
        async let loadText = Exec.run("/usr/sbin/sysctl", ["-n", "vm.loadavg"], timeout: 5).text
        async let battText = Exec.run("/usr/bin/pmset", ["-g", "batt"], timeout: 5).text
        async let processes = Net.processes()
        let cores = ProcessInfo.processInfo.processorCount
        let total = Double(ProcessInfo.processInfo.physicalMemory)
        // The share of memory macOS can still give apps (`memory_pressure`, as the app's memory check uses).
        let freePercent = await memoryFree
        let load = Self.parseLoad(await loadText)
        let battery = Self.parseBattery(await battText)
        let volume = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey])
        let procs = await processes
        let swapMB = Self.parseSwapUsedMB(await swapText)
        let boot = DeviceInfo.lastRestart()
        let thermal: String = switch ProcessInfo.processInfo.thermalState {
        case .nominal: "normal"
        case .fair: "warm"
        case .serious: "hot"
        case .critical: "too_hot"
        @unknown default: "unknown"
        }
        report.add("health") { s in
            s["cpu_cores"] = .int(cores)
            s["cpu_used_percent"] = .of(min(100, procs.reduce(0) { $0 + $1.cpuPercent } / Double(max(cores, 1))))
            s["load_1m"] = .of(load?[0])
            s["load_5m"] = .of(load?[1])
            s["load_15m"] = .of(load?[2])
            s["memory_total_gb"] = .of(total / 1_073_741_824)
            s["memory_available_gb"] = .of(freePercent.map { Double($0) / 100 * total / 1_073_741_824 })
            s["memory_free_percent"] = .of(freePercent)
            s["swap_used_gb"] = .of(swapMB.map { $0 / 1024 })
            let totalGB = volume?.volumeTotalCapacity.map { Double($0) / 1e9 }
            let freeGB = volume?.volumeAvailableCapacityForImportantUsage.map { Double($0) / 1e9 }
            s["storage_total_gb"] = .of(totalGB)
            s["storage_free_gb"] = .of(freeGB)
            s["storage_used_percent"] = .of(totalGB.flatMap { t in freeGB.map { (t - $0) / t * 100 } })
            s["temperature"] = .text(thermal)
            s["temperature_c"] = .notApplicable
            s["battery_percent"] = battery.present ? .of(battery.percent) : .notApplicable
            s["battery_charging"] = battery.present ? .of(battery.charging) : .notApplicable
            s["power_source"] = .of(battery.source)
            s["uptime_seconds"] = .of(boot.map { Int(Date().timeIntervalSince($0)) })
            s["last_restart"] = .of(boot)
        }
        SharedCommands.addTopProcesses(procs, cores: cores, to: report)
    }

    /// "{ 1.23 1.45 1.67 }" → [1.23, 1.45, 1.67].
    nonisolated static func parseLoad(_ text: String) -> [Double]? {
        let values = text.split(whereSeparator: { $0 == " " || $0 == "{" || $0 == "}" || $0 == "\n" }).compactMap { Double($0) }
        return values.count >= 3 ? Array(values.prefix(3)) : nil
    }

    /// "total = 2048.00M  used = 1024.50M  free = …" → 1024.5.
    nonisolated static func parseSwapUsedMB(_ text: String) -> Double? {
        guard let r = text.range(of: "used = ") else { return nil }
        let rest = text[r.upperBound...]
        let number = rest.prefix { $0.isNumber || $0 == "." }
        guard var v = Double(number) else { return nil }
        if rest.dropFirst(number.count).hasPrefix("G") { v *= 1024 }
        return v
    }

    /// `pmset -g batt`: power source and the internal battery's level.
    nonisolated static func parseBattery(_ text: String) -> (present: Bool, percent: Int?, charging: Bool?, source: String?) {
        let source: String? = text.contains("'AC Power'") ? "ac" : text.contains("'Battery Power'") ? "battery" : nil
        guard let line = text.split(separator: "\n").first(where: { $0.contains("InternalBattery") }) else {
            return (false, nil, nil, source)
        }
        let percent = line.split(separator: "\t").last.flatMap { field in
            field.split(separator: ";").first.flatMap { Int($0.trimmingCharacters(in: CharacterSet(charactersIn: " %"))) }
        }
        let charging = line.contains("; charging") || line.contains("charged") ? true : line.contains("discharging") ? false : nil
        return (true, percent, charging, source)
    }

    /// The Wi-Fi band in GHz as the report writes it: "2.4", "5", "6" or unknown.
    nonisolated static func band(_ b: CWChannelBand) -> String {
        switch b { case .band2GHz: "2.4"; case .band5GHz: "5"; case .band6GHz: "6"; default: "unknown" }
    }

    /// A VPN's state as one report word: on, connecting, turning_off, off or not_set_up.
    nonisolated static func vpnStatus(_ status: VPNService.Status) -> String {
        switch status {
        case .connected: "on"
        case .connecting: "connecting"
        case .disconnecting: "turning_off"
        case .disconnected: "off"
        case .invalid, .unknown: "not_set_up"
        }
    }

    /// A printer's state as one report word, e.g. ready, paused or not_answering.
    nonisolated static func printerState(_ state: Printers.Status.State) -> String {
        switch state {
        case .ready: "ready"
        case .printing: "printing"
        case .paused: "paused"
        case .notAnswering(true): "not_answering"
        case .notAnswering(false): "not_on_this_network"
        case .notChecked: "not_checked"
        }
    }

    // MARK: - Hardware

    private func addPrinters(_ report: Report) async {
        let printers = await Printers.check(listAll: true)
        await addPrinterList(printers.list, to: report)
        addIssues(printers.issues, printers.healthy, to: report)
    }

    /// Each printer, its state, and where it is on the network now (`PrinterAddress`), looked up on every run.
    private func addPrinterList(_ list: [Printers.Status], to report: Report) async {
        let uris = PrinterAddress.lpstatURIs(await Exec.run("/usr/bin/lpstat", ["-v"], timeout: 5).text)
        let details = await PrinterAddress.lookUp(queues: list.map(\.queue), uris: uris)
        for p in list {
            if let d = details[p.queue], let issue = PrinterAddress.movedIssue(name: p.name, queue: p.queue, d) { report.issues.append(issue) }
        }
        report.addList("printers", list) { p, s in
            s["name"] = .text(p.name)
            s["queue"] = .text(p.queue)
            s["state"] = .text(Self.printerState(p.state))
            if let d = details[p.queue] { PrinterAddress.add(d, to: &s) }
        }
    }

    private func addDisplays(_ report: Report) async {
        async let usbText = Exec.run("/usr/sbin/ioreg", ["-p", "IOUSB", "-l", "-w0"], timeout: 5).text
        async let nativeText = Exec.run("/usr/sbin/ioreg", ["-l", "-w0", "-r", "-k", "DisplayAttributes"], timeout: 5).text
        let usb = await usbText
        let dockRunning = Displays.dock(inIORegistry: usb) != nil
            && !NSRunningApplication.runningApplications(withBundleIdentifier: Displays.displayLinkBundleID).isEmpty
        let screens = await Displays.screens(nativeVendors: Displays.nativeVendors(inIORegistry: await nativeText), dockRunning: dockRunning)
        report.addList("displays", screens) { d, s in
            s["name"] = .text(d.name)
            s["connection"] = .text(d.builtIn ? "built_in" : d.viaDock ? "dock" : "direct")
            s["width"] = d.width > 0 ? .int(d.width) : .unknown
            s["height"] = d.height > 0 ? .int(d.height) : .unknown
            s["refresh_hz"] = d.hertz > 0 ? .int(d.hertz) : .unknown
            s["state"] = .text(!d.drawn ? "asleep" : d.mirrorOf != nil ? "mirroring" : "on")
            s["mirror_of"] = d.mirrorOf.map { .text($0) } ?? .notApplicable
        }
        if screens.isEmpty {
            report.skip("displays", "No screens were found. Over SSH with nobody logged in, macOS may not list them.")
        }
    }

    private func addBluetooth(_ report: Report) async {
        let text = await Exec.run("/usr/sbin/system_profiler", ["SPBluetoothDataType", "-json"], timeout: 20).text
        let state = Bluetooth.parse(Data(text.utf8))
        report.add("bluetooth") { s in
            s["present"] = .bool(state != nil)
            s["on"] = .of(state?.on)
            s["devices_connected"] = .of(state?.connected.count)
        }
        report.addList("bluetooth_devices", state?.devices ?? []) { d, s in
            s["name"] = .text(d.name)
            s["kind"] = .of(d.kind)
            s["connected"] = .bool(d.connected)
            s["battery_percent"] = d.connected ? .of(d.battery) : .notApplicable
            s["address"] = .of(d.address)
        }
        if state == nil { report.errors.append("Couldn't read Bluetooth (system_profiler).") }
    }

    private func addAudio(_ report: Report) {
        let output = Calls.defaultDevice(input: false)
        let input = Calls.defaultDevice(input: true)
        func percent(_ v: Float?) -> ReportValue { .of(v.map { Int(($0 * 100).rounded()) }) }
        report.add("audio") { s in
            s["output_device"] = .of(output?.name)
            s["output_muted"] = output == nil ? .notApplicable : .of(output?.muted)
            s["output_volume_percent"] = output == nil ? .notApplicable : percent(output?.volume)
            s["input_device"] = .of(input?.name)
            s["input_muted"] = input == nil ? .notApplicable : .of(input?.muted)
            s["input_volume_percent"] = input == nil ? .notApplicable : percent(input?.volume)
        }
        func list(_ name: String, _ devices: [Calls.AudioDevice], current: Calls.AudioDevice?) {
            report.addList(name, devices) { d, s in
                s["name"] = .text(d.name)
                s["connection"] = .of(d.connection.isEmpty ? nil : d.connection.lowercased())
                s["in_use"] = .bool(d.uid == current?.uid)
                s["muted"] = .of(d.muted)
                s["volume_percent"] = percent(d.volume)
            }
        }
        list("audio_outputs", Calls.devices(input: false), current: output)
        list("audio_inputs", Calls.devices(input: true), current: input)
    }
}

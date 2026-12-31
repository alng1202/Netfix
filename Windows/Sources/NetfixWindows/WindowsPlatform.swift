import Foundation
import NetfixCLIKit

/// The Windows `netfix`: the same commands and report sections as macOS, read with Windows PowerShell 5.1
/// (CIM/WMI, the NetTCPIP cmdlets, the registry), `netsh wlan`, `arp` and `ping`, all built into Windows 10 and 11.
/// Nothing needs an administrator; as administrator the temperature can also be read on some PCs.
public final class WindowsPlatform: NetfixPlatform {
    public init() {}

    public var os: String { "windows" }
    public var version: String { NetfixVersion.current }
    public var programPath: String { #"C:\Program Files\Netfix\netfix.exe"# }

    // MARK: - Reading Windows (each read once per run)

    private var systemCache: WindowsParse.System?
    private var networkCache: WindowsParse.Network?
    private var wifiCache: WindowsParse.WiFi??

    func system() async -> WindowsParse.System {
        if let systemCache { return systemCache }
        let s = WindowsParse.system(await PowerShell.run(WindowsScripts.system))
        systemCache = s
        return s
    }

    func networkState() async -> WindowsParse.Network {
        if let networkCache { return networkCache }
        let n = WindowsParse.network(await PowerShell.run(WindowsScripts.network))
        networkCache = n
        return n
    }

    func wifi() async -> WindowsParse.WiFi? {
        if let wifiCache { return wifiCache }
        let out = await Exec.run("netsh", ["wlan", "show", "interfaces"], timeout: 10)
        let w = WindowsParse.netshWLAN(out.text)
        wifiCache = .some(w)
        return w
    }

    // MARK: - NetfixPlatform

    public func identify(_ report: Report) async {
        let s = await system()
        report.osVersion = .of([s.osName, s.displayVersion].compactMap { $0 }.joined(separator: " "))
        report.hostname = .of(s.hostname ?? s.computerName)
        report.serial = .of(s.serialNumber.value)
        report.serialSource = s.serialNumber.source
    }

    public func localNetwork() async -> LocalNetwork? {
        await networkState().primary
    }

    public func neighbors() async -> [String: String] {
        WindowsParse.arp(await Exec.run("arp", ["-a"], timeout: 10).text)
    }

    public func collect(_ inv: CLIInvocation, into report: Report, progress: @escaping (String) -> Void) async {
        let network = await localNetwork()
        switch inv.command {
        case .deviceInfo:
            progress("reading this computer…")
            await addDevice(report)
            await addInterfaces(report, network: network)
        case .networkInfo:
            progress("reading the network settings…")
            await addNetwork(report, network: network)
            await addInterfaces(report, network: network)
            await addWiFi(report)
            await addVPNs(report)
        case .health:
            progress("reading processor, memory and storage…")
            let health = await addHealth(report)
            WindowsCheck.healthIssues(health, performance: true, hardware: true, report: report)
        case .check:
            await WindowsCheck.run(inv.scope, platform: self, network: network, report: report, progress: progress)
        case .connectionTest:
            await SharedCommands.connectionTest(seconds: inv.seconds, network: network, report: report, progress: progress)
        case .scanLAN:
            await SharedCommands.scanLAN(network: network, neighbors: { await self.neighbors() }, report: report, progress: progress)
        case .hostInfo:
            await SharedCommands.hostInfo(inv.target ?? "", network: network, neighbors: { await self.neighbors() }, report: report, progress: progress)
        case .printers:
            progress("checking printers…")
            await addPrinters(report, network: network)
        case .displays:
            progress("reading monitors…")
            await addDisplays(report)
        case .bluetooth:
            progress("reading Bluetooth…")
            await addBluetooth(report)
        case .audio:
            progress("reading speakers and microphones…")
            _ = await addAudio(report)
        case .capabilities, .help, .version:
            break
        }
    }

    // MARK: - Device

    func addDevice(_ report: Report) async {
        let s = await system()
        let uptime = s.lastBoot.map { Date().timeIntervalSince($0) }
        report.add("device") { d in
            d["computer_name"] = .of(s.computerName)
            d["hostname"] = .of(s.hostname)
            d["model"] = .of(s.friendlyModel)
            d["model_id"] = .of(s.model)
            d["processor"] = .of(s.cpuName)
            d["cpu_cores"] = .int(ProcessInfo.processInfo.processorCount)
            d["memory_gb"] = .of(s.memoryTotalKB.map { $0 / 1_048_576 })
            d["storage_total_gb"] = .of(s.diskSizeBytes.map { $0 / 1e9 })
            d["storage_free_gb"] = .of(s.diskFreeBytes.map { $0 / 1e9 })
            d["os"] = .of(s.osName ?? "Windows")
            d["os_version"] = .of(s.osVersion)
            d["kernel_version"] = .of(s.version)
            d["architecture"] = .of(WindowsParse.architecture(s.architecture))
            d["serial"] = .of(s.serialNumber.value)
            d["serial_source"] = .text(s.serialNumber.source)
            d["hardware_uuid"] = .of(s.uuid)
            d["last_restart"] = .of(s.lastBoot)
            d["uptime_seconds"] = .of(uptime.map { Int($0) })
            d["user"] = .of(s.user ?? ProcessInfo.processInfo.environment["USERNAME"])
        }
        if s.serialNumber.source == "machine_id" {
            report.skip("serial", "This PC's maker didn't store a serial number (Win32_BIOS); the Windows machine ID is used instead.")
        }
    }

    // MARK: - Interfaces and network

    func addInterfaces(_ report: Report, network: LocalNetwork?) async {
        let n = await networkState()
        let w = await wifi()
        let shown = n.adapters.filter { $0.isPhysical || ($0.type == "vpn" && (!n.addresses($0.index).isEmpty || $0.isUp)) }
            .sorted { ($0.name == network?.interface ? 0 : 1, $0.name) < ($1.name == network?.interface ? 0 : 1, $1.name) }
        report.addList("interfaces", shown) { a, s in
            let ips = n.addresses(a.index)
            s["name"] = .text(a.name)
            s["type"] = .text(a.type)
            s["description"] = .text(a.description)
            let off = a.type == "wifi" && (w?.radioOff == true || a.isDisabled)
            s["status"] = .text(off ? "off" : a.isUp && !ips.isEmpty ? "connected" : "not_connected")
            s["is_primary"] = .bool(a.name == network?.interface)
            s["ip_addresses"] = .list(ips.map(\.ip))
            s["prefix_length"] = .of(ips.first?.prefix)
            s["ipv6_addresses"] = .list(n.ipv6.filter { $0.index == a.index }.map(\.ip))
            if a.type == "vpn" {
                s["mac_address"] = .notApplicable
                s["private_mac_address"] = .notApplicable
            } else if let permanent = a.permanentMac, let current = a.mac, permanent != current {
                // Windows' "random hardware addresses" for Wi-Fi.
                s["mac_address"] = .text(permanent)
                s["private_mac_address"] = .text(current)
            } else {
                s["mac_address"] = .of(a.permanentMac ?? a.mac)
                s["private_mac_address"] = .notApplicable
            }
            if a.type == "vpn" {
                s["link_mbps"] = .notApplicable
            } else if a.type == "wifi" {
                s["link_mbps"] = a.isUp ? .of(w?.receiveMbps ?? a.speedBps.map { $0 / 1e6 }) : .unknown
            } else {
                s["link_mbps"] = a.isUp ? .of(a.speedBps.flatMap { $0 > 0 ? $0 / 1e6 : nil }) : .unknown
            }
        }
    }

    func addNetwork(_ report: Report, network: LocalNetwork?) async {
        let n = await networkState()
        let table = await neighbors()
        let index = n.adapters.first { $0.name == network?.interface }?.index
        let address = index.flatMap { n.addresses($0).first { $0.ip == network?.ip } }
        let vpnOn = n.adapters.contains { $0.type == "vpn" && $0.isUp } || n.vpns.contains { $0.status == "on" }
        report.add("network") { s in
            s["primary_interface"] = .of(network?.interface)
            s["primary_type"] = .text(index.flatMap { n.adapter($0)?.type } ?? "none")
            s["ip_address"] = .of(network?.ip)
            s["prefix_length"] = .of(network?.prefix)
            s["router"] = .of(network?.gateway)
            s["router_mac_address"] = .of(network?.gateway.flatMap { table[$0] })
            s["dhcp"] = .of(index.flatMap { n.dhcp[$0] } ?? address.map { $0.origin?.lowercased() == "dhcp" })
            s["dns_servers"] = .list(n.dnsServers)
            s["online"] = .of(network?.online)
            s["vpn_on"] = .bool(vpnOn)
            s["proxy_on"] = .bool(!n.proxies.isEmpty)
            s["proxies"] = .list(n.proxies)
        }
    }

    func addWiFi(_ report: Report) async {
        let n = await networkState()
        let adapter = n.adapters.first { $0.isPhysical && $0.type == "wifi" }
        let w = await wifi()
        let joined = w?.connected ?? false
        report.add("wifi") { s in
            s["interface"] = .of(w?.name ?? adapter?.name)
            s["present"] = .bool(adapter != nil || (w != nil && w?.needsLocation == false))
            s["power_on"] = adapter == nil && w == nil ? .notApplicable : w?.needsLocation == true ? .unknown : .bool(!(w?.radioOff ?? false) && adapter?.isDisabled != true)
            s["connected"] = w?.needsLocation == true ? .of(adapter?.isUp) : .bool(joined)
            s["ssid"] = joined ? .of(w?.ssid) : w?.needsLocation == true ? .unknown : .notApplicable
            s["signal_dbm"] = joined ? .of(w?.signalDBm) : .notApplicable
            s["noise_dbm"] = joined ? .unknown : .notApplicable
            s["signal_quality"] = joined ? (w?.signalDBm).map { .text($0 >= -67 ? "strong" : $0 >= -72 ? "fair" : "weak") } ?? .unknown : .notApplicable
            s["channel"] = joined ? .of(w?.channel) : .notApplicable
            s["band_ghz"] = joined ? .of(w?.bandGHz) : .notApplicable
            s["link_mbps"] = joined ? .of(w?.receiveMbps) : .notApplicable
        }
        if w?.needsLocation == true {
            report.skip("wifi", "Windows only shares Wi-Fi details with apps that have Location turned on (Settings → Privacy & security → Location).")
        }
    }

    func addVPNs(_ report: Report) async {
        let n = await networkState()
        var vpns = n.vpns.map { (name: $0.name, status: $0.status, provider: $0.tunnel.map { "windows (\($0.lowercased()))" } ?? "windows", staysOn: $0.staysOn) }
        // VPN apps (OpenVPN, GlobalProtect, WireGuard…) bring their own network adapter.
        for a in n.adapters where a.type == "vpn" && !vpns.contains(where: { $0.name == a.name }) {
            vpns.append((a.name, a.isUp ? "on" : "off", a.description, nil))
        }
        report.addList("vpns", vpns) { v, s in
            s["name"] = .text(v.name)
            s["status"] = .text(v.status)
            s["provider"] = .text(v.provider)
            s["stays_on"] = .of(v.staysOn)
        }
    }

    // MARK: - Health

    public struct Health {
        public var cores: Int
        public var cpuPercent: Double?
        public var memoryFreePercent: Double?
        public var storageFreeGB: Double?
        public var storageFreePercent: Double?
        public var temperatureC: Double?
        public var uptimeDays: Int?
        public var processes: [Net.ProcessUse]
        public var batteryPercent: Int?
        public var charging: Bool?
    }

    @discardableResult
    func addHealth(_ report: Report) async -> Health {
        async let processJSON = PowerShell.run(WindowsScripts.processes)
        let s = await system()
        let processes = WindowsParse.processes(await processJSON)
        let cores = ProcessInfo.processInfo.processorCount
        let total = s.memoryTotalKB ?? 0
        let free = s.memoryFreeKB
        let freePercent = total > 0 ? free.map { $0 / total * 100 } : nil
        let sizeGB = s.diskSizeBytes.map { $0 / 1e9 }
        let freeGB = s.diskFreeBytes.map { $0 / 1e9 }
        let uptime = s.lastBoot.map { Date().timeIntervalSince($0) }
        let batt = s.battery
        let temp = s.temperatureC
        // Win32_Processor's load, else the processes' own total.
        let cpu = s.cpuLoad ?? (processes.isEmpty ? nil : min(100, processes.map(\.cpuPercent).reduce(0, +) / Double(max(cores, 1))))
        report.add("health") { h in
            h["cpu_cores"] = .int(cores)
            h["cpu_used_percent"] = .of(cpu)
            h["load_1m"] = .notApplicable
            h["load_5m"] = .notApplicable
            h["load_15m"] = .notApplicable
            h["memory_total_gb"] = .of(total > 0 ? total / 1_048_576 : nil)
            h["memory_available_gb"] = .of(free.map { $0 / 1_048_576 })
            h["memory_free_percent"] = .of(freePercent.map { $0.rounded() })
            h["swap_used_gb"] = .of(s.pageFileMB.map { $0 / 1024 })
            h["storage_total_gb"] = .of(sizeGB)
            h["storage_free_gb"] = .of(freeGB)
            h["storage_used_percent"] = .of(sizeGB.flatMap { t in freeGB.map { t > 0 ? (t - $0) / t * 100 : 0 } })
            h["temperature"] = temp.map { .text($0 < 80 ? "normal" : $0 < 90 ? "warm" : $0 < 100 ? "hot" : "too_hot") } ?? .unknown
            h["temperature_c"] = .of(temp)
            h["battery_percent"] = batt.present ? .of(batt.percent) : .notApplicable
            h["battery_charging"] = batt.present ? .of(batt.charging) : .notApplicable
            h["power_source"] = .text(batt.source)
            h["uptime_seconds"] = .of(uptime.map { Int($0) })
            h["last_restart"] = .of(s.lastBoot)
        }
        SharedCommands.addTopProcesses(processes, cores: cores, to: report)
        return Health(cores: cores, cpuPercent: cpu, memoryFreePercent: freePercent, storageFreeGB: freeGB,
                      storageFreePercent: sizeGB.flatMap { t in freeGB.map { t > 0 ? $0 / t * 100 : 0 } }, temperatureC: temp,
                      uptimeDays: uptime.map { Int($0 / 86_400) }, processes: processes,
                      batteryPercent: batt.percent, charging: batt.charging)
    }

    // MARK: - Hardware

    func addPrinters(_ report: Report, network: LocalNetwork?) async {
        guard let json = await PowerShell.run(WindowsScripts.printers) else {
            report.addList("printers", [Int]()) { _, _ in }
            report.skip("printers", "Windows didn't list printers (the Print Spooler service may be stopped).")
            return
        }
        let printers = WindowsParse.printers(json)
        var states: [String: String] = [:]
        for p in printers {
            guard let host = p.host, Net.isIPv4(host) else { states[p.name] = p.state == "ready" ? "not_checked" : p.state; continue }
            // Like the app: only a printer on this computer's own network can be called down.
            let local = network.flatMap { n in n.ip.flatMap { ip in n.prefix.map { Net.sameSubnet(host, ip, prefix: $0) } } } ?? false
            if !local { states[p.name] = "not_on_this_network"; continue }
            if p.state != "ready" { states[p.name] = p.state; continue }
            states[p.name] = await Net.tcpConnect(host, port: p.portNumber ?? 9100, timeout: 3).answered ? "ready" : "not_answering"
        }
        // Windows has no built-in tool for printers' announced names, so network_name is unknown there.
        var details: [String: PrinterAddress.Details] = [:]
        for p in printers {
            let uri = p.host.map { "ipp://\($0)/" } ?? ((p.port ?? "").uppercased().hasPrefix("USB") ? "usb://" : nil)
            details[p.name] = await PrinterAddress.details(uri: uri, announced: [])
        }
        report.addList("printers", printers) { p, s in
            s["name"] = .text(p.name)
            s["queue"] = .text(p.name)
            s["state"] = .text(states[p.name] ?? p.state)
            if let d = details[p.name] { PrinterAddress.add(d, to: &s) }
        }
        for p in printers {
            let id = ReportCode.snake(p.name)
            switch states[p.name] {
            case "paused":
                report.issues.append(ReportIssue(code: "printers.printer_paused_\(id)", severity: "warning", topic: "printers",
                                                 title: "\(p.name) is paused", explanation: "Print jobs wait until the printer is turned back on.",
                                                 steps: ["Open Settings, then Bluetooth & devices, then Printers & scanners.",
                                                         "Click \(p.name), then Open print queue.", "Click Printer, then untick Pause Printing.",
                                                         "Still not printing? Ask someone you trust with computers for help."],
                                                 fixIDs: ["resume_printer"], fixes: ["Resume printer"]))
            case "not_answering":
                report.issues.append(ReportIssue(code: "printers.printer_down_\(id)", severity: "warning", layer: 3, topic: "printers",
                                                 title: "\(p.name) isn't answering", explanation: "The printer is on this network but didn't answer.",
                                                 steps: ["Check the printer is on and shows no error.", "Still not answering? Ask someone you trust with computers for help."]))
            default: break
            }
        }
        if !printers.isEmpty, !report.issues.contains(where: { $0.topic == "printers" }) {
            report.healthy.append(("printers", "\(printers.count) \(printers.count == 1 ? "printer" : "printers"), nothing paused"))
        }
    }

    func addDisplays(_ report: Report) async {
        let parsed = WindowsParse.displays(await PowerShell.run(WindowsScripts.displays))
        let monitors = parsed.displays
        // WMI gives each graphics card's mode, not each monitor's: only exact when there's one of each.
        let single = monitors.count == 1 && parsed.controllers.count == 1 ? parsed.controllers.first : nil
        report.addList("displays", monitors) { m, s in
            s["name"] = .text(m.name)
            s["connection"] = .text(m.connection)
            s["width"] = .of(single?.width)
            s["height"] = .of(single?.height)
            s["refresh_hz"] = .of(single?.hz)
            s["state"] = .text(m.active ? "on" : "off")
            s["mirror_of"] = .unknown
        }
        if monitors.isEmpty {
            report.skip("displays", "No screens were found (a server, a virtual machine, or Windows didn't list them).")
        }
    }

    func addBluetooth(_ report: Report) async {
        let json = await PowerShell.run(WindowsScripts.bluetooth)
        let bt = WindowsParse.bluetooth(json)
        report.add("bluetooth") { s in
            s["present"] = .bool(bt.present)
            s["on"] = bt.present ? .of(bt.on) : .notApplicable
            s["devices_connected"] = bt.present ? .int(bt.devices.filter { $0.connected == true }.count) : .notApplicable
        }
        report.addList("bluetooth_devices", bt.devices) { d, s in
            s["name"] = .text(d.name)
            s["kind"] = .unknown
            s["connected"] = .of(d.connected)
            s["battery_percent"] = d.connected == true ? .unknown : .notApplicable
            s["address"] = .of(d.address)
        }
        if json == nil { report.skip("bluetooth", "Windows PowerShell didn't answer, so Bluetooth couldn't be read.") }
    }

    /// Returns the sound settings, for the sound check.
    func addAudio(_ report: Report) async -> WindowsParse.Audio? {
        guard let json = await PowerShell.run(WindowsScripts.audio) else {
            report.add("audio") { s in
                for k in ["output_device", "output_muted", "output_volume_percent", "input_device", "input_muted", "input_volume_percent"] { s[k] = .unknown }
            }
            report.addList("audio_outputs", [Int]()) { _, _ in }
            report.addList("audio_inputs", [Int]()) { _, _ in }
            report.skip("audio", "Windows PowerShell didn't answer, so sound couldn't be read.")
            return nil
        }
        let a = WindowsParse.audio(json)
        report.add("audio") { s in
            s["output_device"] = .of(a.output?.name)
            s["output_muted"] = a.output == nil && a.outputMuted == nil ? .notApplicable : .of(a.outputMuted)
            s["output_volume_percent"] = a.output == nil && a.outputVolume == nil ? .notApplicable : .of(a.outputVolume)
            s["input_device"] = .of(a.input?.name)
            s["input_muted"] = a.input == nil && a.inputMuted == nil ? .notApplicable : .of(a.inputMuted)
            s["input_volume_percent"] = a.input == nil && a.inputVolume == nil ? .notApplicable : .of(a.inputVolume)
        }
        for (name, list, muted, volume) in [("audio_outputs", a.outputs, a.outputMuted, a.outputVolume), ("audio_inputs", a.inputs, a.inputMuted, a.inputVolume)] {
            report.addList(name, list) { d, s in
                s["name"] = .text(d.name)
                s["connection"] = .of(WindowsParse.audioConnection(d.name))
                s["in_use"] = .bool(d.isDefault)
                s["muted"] = d.isDefault ? .of(muted) : .unknown
                s["volume_percent"] = d.isDefault ? .of(volume) : .unknown
            }
        }
        if let error = a.error { report.errors.append("audio volume: \(error)") }
        return a
    }
}

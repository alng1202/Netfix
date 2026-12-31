import Foundation

/// One OSI layer's result (layers 1-4: this computer and its local network), as every OS reports it in `[layers.N]`
/// and `[layer_findings.N]`.
public struct LayerResult: Equatable {
    public struct Finding: Equatable {
        public var title: String
        /// pass, info, warning, fail, skipped
        public var status: String
        public var detail: String
        public init(_ title: String, _ status: String, _ detail: String) {
            self.title = title
            self.status = status
            self.detail = detail
        }
    }

    public var layer: Int
    public var findings: [Finding]

    public init(layer: Int, findings: [Finding]) {
        self.layer = layer
        self.findings = findings
    }

    public static let names = [1: "Physical", 2: "Data Link", 3: "Network", 4: "Transport"]

    /// The worst status: fail > warning > pass; all skipped → skipped.
    public var status: String {
        let s = findings.map(\.status)
        if !s.isEmpty, s.allSatisfy({ $0 == "skipped" }) { return "skipped" }
        if s.contains("fail") { return "fail" }
        if s.contains("warning") { return "warning" }
        return "pass"
    }

    public var summary: String {
        let worst = findings.first { $0.status == status } ?? findings.first
        guard let worst else { return "No checks ran." }
        return status == "pass" ? "All checks passed." : "\(worst.title): \(worst.detail)"
    }

    public static func skipped(_ layer: Int, reason: String) -> LayerResult {
        LayerResult(layer: layer, findings: [Finding("Not run", "skipped", reason)])
    }
}

/// Commands and report pieces that are the same on every OS.
public enum SharedCommands {
    // MARK: - Layers

    /// `[check]`, `[layers.N]` and `[layer_findings.N]` for layers 1-4. Bottom-up: `lowest_failing_layer` is where to
    /// start.
    public static func addLayers(_ layers: [LayerResult], scope: String, to report: Report) {
        let sorted = layers.sorted { $0.layer < $1.layer }
        report.add("check") { s in
            s["scope"] = .text(scope)
            s["layers_checked"] = .list(sorted.filter { $0.status != "skipped" }.map { String($0.layer) })
            s["lowest_failing_layer"] = sorted.first { $0.status == "fail" }.map { .int($0.layer) } ?? .notApplicable
            s["lowest_warning_layer"] = sorted.first { $0.status == "warning" }.map { .int($0.layer) } ?? .notApplicable
        }
        report.addList("layers", sorted) { l, s in
            s["layer"] = .int(l.layer)
            s["name"] = .text(LayerResult.names[l.layer] ?? "")
            s["status"] = .text(l.status)
            s["summary"] = .text(l.summary)
        }
        let findings = sorted.flatMap { l in l.findings.map { (l.layer, $0) } }
        report.addList("layer_findings", findings) { item, s in
            s["layer"] = .int(item.0)
            s["title"] = .text(item.1.title)
            s["status"] = .text(item.1.status)
            s["detail"] = .text(item.1.detail)
        }
    }

    // MARK: - Health

    /// `[top_cpu.N]` and `[top_memory.N]`: the 5 processes using the most, with issues for an app hogging the
    /// processor. Returns the processes.
    @discardableResult
    public static func addTopProcesses(_ processes: [Net.ProcessUse], cores: Int, to report: Report) -> [Net.ProcessUse] {
        let byCPU = processes.sorted { $0.cpuPercent > $1.cpuPercent }.prefix(5)
        let byMemory = processes.sorted { $0.memoryMB > $1.memoryMB }.prefix(5)
        func fill(_ p: Net.ProcessUse, _ s: inout ReportSection) {
            s["name"] = .text(p.name)
            s["pid"] = .int(p.pid)
            s["cpu_percent"] = .of(p.cpuPercent)
            s["memory_mb"] = .of(p.memoryMB.rounded())
        }
        report.addList("top_cpu", Array(byCPU), fill)
        report.addList("top_memory", Array(byMemory), fill)
        return processes
    }

    // MARK: - Connection test

    /// `connection-test`: pings the router once a second for `seconds`, then says whether the connection to it drops.
    /// Local network only: nothing past the router is contacted.
    public static func connectionTest(seconds: Int, network: LocalNetwork?, report: Report, progress: @escaping (String) -> Void) async {
        let gateway = network?.gateway.flatMap { Net.isIPv4($0) && Net.isLocal($0) ? $0 : nil }
        progress("watching the connection to the router for \(seconds) seconds…")
        let router: Net.PingResult? = gateway == nil ? nil : await Net.ping(gateway!, count: seconds, interval: 1, wait: 1)

        report.add("connection_test") { s in
            s["seconds"] = .int(seconds)
            s["router"] = .of(gateway)
            s["router_sent"] = .of(router?.sent)
            s["router_lost"] = .of(router.map { $0.sent - $0.received })
            s["router_loss_percent"] = .of(router?.lossPercent)
            let times = router.map { Array($0.replies.values).sorted() } ?? []
            s["router_median_ms"] = times.isEmpty ? .unknown : .of(times[times.count / 2])
            s["router_jitter_ms"] = times.count < 2 ? .unknown : .of(jitter(router!))
            s["router_longest_outage_seconds"] = .of(router.map(longestOutage))
        }
        guard let router else {
            report.skip("connection-test router", "No router was found on this computer's network.")
            return
        }
        let routerLoss = router.lossPercent
        if routerLoss >= 5 {
            report.issues.append(ReportIssue(code: "connection.unstable", severity: routerLoss >= 20 ? "problem" : "warning", layer: 1, topic: "connection",
                                             title: "Your connection to the router keeps dropping",
                                             explanation: "\(Int(routerLoss.rounded()))% of checks to your router got no answer in \(seconds) seconds. The problem is between this computer and the router, usually Wi-Fi.",
                                             steps: ["Move closer to the Wi-Fi router, or use a network cable.", "Turn Wi-Fi off and on again.", "Still dropping? Ask someone you trust with computers for help."],
                                             fixIDs: ["restart_wifi"], fixes: ["Restart Wi-Fi"]))
        } else {
            report.healthy.append(("connection", "The connection to the router held up for \(seconds) seconds"))
        }
    }

    /// The most pings in a row without an answer (seconds, at one ping a second).
    static func longestOutage(_ p: Net.PingResult) -> Int {
        // macOS numbers pings from 0, Windows (`Net.parseWindowsPing`) from 1.
        #if os(macOS)
        let base = 0
        #else
        let base = 1
        #endif
        var longest = 0, run = 0
        for seq in base..<(base + p.sent) {
            if p.replies[seq] == nil {
                run += 1
                longest = max(longest, run)
            } else { run = 0 }
        }
        return longest
    }

    static func jitter(_ p: Net.PingResult) -> Double {
        let times = p.replies.sorted { $0.key < $1.key }.map(\.value)
        guard times.count >= 2 else { return 0 }
        let diffs = zip(times, times.dropFirst()).map { abs($0 - $1) }
        return diffs.reduce(0, +) / Double(diffs.count)
    }

    // MARK: - LAN

    /// `scan-lan`: pings every address on this computer's subnet (up to 1,022), then reads the neighbour table.
    /// Local network only (layers 1-3).
    public static func scanLAN(network: LocalNetwork?, neighbors: @escaping () async -> [String: String], report: Report,
                               progress: @escaping (String) -> Void) async {
        guard let network, let ip = network.ip, let prefix = network.prefix else {
            report.add("lan") { s in s["interface"] = .of(network?.interface); s["subnet"] = .unknown; s["devices_found"] = .unknown }
            report.addList("lan_devices", [Int]()) { _, _ in }
            report.skip("scan-lan", "This computer isn't connected to a network.")
            return
        }
        let hosts = Net.subnetHosts(ip: ip, prefix: prefix)
        progress("looking for devices on \(hosts.count) addresses…")
        var answered = Set<String>()
        await withTaskGroup(of: (String, Bool).self) { group in
            var it = hosts.makeIterator()
            for _ in 0..<64 { if let h = it.next() { group.addTask { (h, (await Net.ping(h, count: 1, wait: 1)?.received ?? 0) > 0) } } }
            for await (h, ok) in group {
                if ok { answered.insert(h) }
                if let next = it.next() { group.addTask { (next, (await Net.ping(next, count: 1, wait: 1)?.received ?? 0) > 0) } }
            }
        }
        let table = await neighbors()
        let inSubnet = Set(table.keys.filter { Net.sameSubnet($0, ip, prefix: prefix) && $0 != ip }).union(answered)
        let devices = inSubnet.sorted { (Net.ipv4Value($0) ?? 0) < (Net.ipv4Value($1) ?? 0) }
        progress("looking up names…")
        var names: [String: String] = [:]
        await withTaskGroup(of: (String, String?).self) { group in
            for d in devices { group.addTask { (d, await Net.reverseName(d)) } }
            for await (d, n) in group { if let n { names[d] = n } }
        }
        let mask: UInt32 = ~UInt32(0) << (32 - prefix)
        report.add("lan") { s in
            s["interface"] = .text(network.interface)
            s["this_computer_ip"] = .text(ip)
            s["subnet"] = .text("\(Net.ipv4String((Net.ipv4Value(ip) ?? 0) & mask))/\(prefix)")
            s["router"] = .of(network.gateway)
            s["addresses_scanned"] = .int(hosts.count)
            s["devices_found"] = .int(devices.count)
        }
        if hosts.isEmpty && prefix < 22 {
            report.skip("scan-lan sweep", "The network is too big to ping every address (/\(prefix)); only devices this computer already talked to are listed.")
        }
        report.addList("lan_devices", devices) { d, s in
            s["ip_address"] = .text(d)
            s["mac_address"] = .of(table[d])
            s["hostname"] = .of(names[d])
            s["answers_ping"] = .bool(answered.contains(d))
            s["is_router"] = .bool(d == network.gateway)
        }
    }

    /// Ports `host-info` tries, with what usually listens there.
    public static let commonPorts: [(port: UInt16, service: String)] = [
        (22, "ssh"), (53, "dns"), (80, "http"), (139, "netbios"), (443, "https"), (445, "smb"), (515, "lpd"), (548, "afp"),
        (631, "ipp_printing"), (3389, "rdp"), (5900, "vnc"), (8080, "http_alt"), (9100, "printer_raw"),
    ]

    /// `host-info <ip>`: does one device on this computer's network answer, its name, MAC address (same subnet only) and
    /// which common services listen. Only local addresses (private, link-local, loopback, carrier-grade NAT) are
    /// checked; an internet address is refused without being contacted.
    public static func hostInfo(_ ip: String, network: LocalNetwork?, neighbors: @escaping () async -> [String: String],
                                report: Report, progress: @escaping (String) -> Void) async {
        guard Net.isIPv4(ip) else {
            report.add("host") { s in s["ip_address"] = .text(ip); s["valid"] = .bool(false) }
            report.addList("host_ports", [Int]()) { _, _ in }
            report.errors.append("\(ip) isn't an IPv4 address (like 192.168.1.20).")
            return
        }
        guard Net.isLocal(ip) else {
            report.add("host") { s in s["ip_address"] = .text(ip); s["valid"] = .bool(false); s["local_network"] = .bool(false) }
            report.addList("host_ports", [Int]()) { _, _ in }
            report.errors.append("\(ip) isn't on a local network. host-info only checks devices on this computer's network (like 192.168.1.20).")
            return
        }
        let sameSubnet = network.flatMap { n in n.ip.flatMap { mine in n.prefix.map { Net.sameSubnet(ip, mine, prefix: $0) } } } ?? false
        progress("checking \(ip)…")
        async let pingResult = Net.ping(ip, count: 3, interval: 0.2, wait: 1)
        async let name = Net.reverseName(ip)
        let ports = await withTaskGroup(of: (UInt16, String, Net.TCPResult).self) { group -> [(UInt16, String, Net.TCPResult)] in
            for p in commonPorts { group.addTask { (p.port, p.service, await Net.tcpConnect(ip, port: p.port, timeout: 1.5)) } }
            var out: [(UInt16, String, Net.TCPResult)] = []
            for await r in group { out.append(r) }
            return out.sorted { $0.0 < $1.0 }
        }
        let ping = await pingResult
        let mac = sameSubnet ? await neighbors()[ip] : nil
        let hostname = await name
        let open = ports.filter { $0.2.isOpen }
        let answers = (ping?.received ?? 0) > 0 || ports.contains { $0.2.answered }
        report.add("host") { s in
            s["ip_address"] = .text(ip)
            s["valid"] = .bool(true)
            s["local_network"] = .bool(true)
            s["same_subnet"] = .bool(sameSubnet)
            s["is_router"] = .bool(ip == network?.gateway)
            s["reachable"] = .bool(answers)
            s["answers_ping"] = .bool((ping?.received ?? 0) > 0)
            s["ping_ms"] = .of(ping?.avgMs)
            s["ping_loss_percent"] = .of(ping?.lossPercent)
            s["hostname"] = .of(hostname)
            s["mac_address"] = sameSubnet ? .of(mac) : .notApplicable
            s["open_ports"] = .list(open.map { "\($0.0)" })
            s["services"] = .list(open.map { $0.1 })
        }
        report.addList("host_ports", ports) { p, s in
            s["port"] = .int(Int(p.0))
            s["service"] = .text(p.1)
            s["state"] = .text({
                switch p.2 {
                case .open: "open"
                case .refused: "closed"
                case .timeout: "no_answer"
                case .error: "error"
                }
            }())
        }
        if !answers {
            report.issues.append(ReportIssue(code: "host.not_answering", severity: "warning", layer: 3, topic: "host",
                                             title: "\(ip) doesn't answer", explanation: "\(ip) didn't answer pings or any common service. It may be off, asleep, on another network, or blocking checks.",
                                             steps: ["Check the device is on and connected.", "Still not answering? Ask someone you trust with computers for help."]))
        }
    }
}

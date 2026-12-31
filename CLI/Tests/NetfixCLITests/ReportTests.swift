import Foundation
import Testing
@testable import NetfixCLIKit

// MARK: - Report format (the convention in CLI/docs/CLI-Convention.md)

private func sample() -> Report {
    let r = Report(command: "device-info", args: ["device-info"], os: "windows", netfixVersion: "1.0",
                   created: Date(timeIntervalSince1970: 1_796_000_000))
    r.serial = .text("ABC123")
    r.hostname = .text("box")
    r.add("device") { s in
        s["name"] = .text("Home “PC”\u{2011}1")
        s["memory_gb"] = .of(15.6789)
        s["serial"] = .text("ABC123")
        s["gpu"] = .unknown
        s["battery_percent"] = .notApplicable
        s["dns_servers"] = .list(["1.1.1.1", "8.8.8.8"])
        s["vpn_on"] = .bool(false)
    }
    r.addList("printers", ["A", "B"]) { p, s in s["name"] = .text(p) }
    r.addList("vpns", [String]()) { _, _ in }
    return r
}

@Test func textReportHasHeaderSectionsAndConventions() {
    let text = ReportFormat.text(sample())
    #expect(text.hasPrefix("# Netfix report\n# os: windows\n"))
    #expect(!text.contains("# schema:") && !text.contains("# command:") && !text.contains("# created:"))
    #expect(ReportFormat.json(sample()).contains("\"command\": \"device-info\""))
    #expect(text.contains("# serial: ABC123\n"))
    #expect(text.contains("[device]\nname: Home \"PC\"-1\nmemory_gb: 15.68\n"))
    #expect(text.contains("gpu: unknown\n"))
    #expect(text.contains("battery_percent: n/a\n"))
    #expect(text.contains("dns_servers:\n  - 1.1.1.1\n  - 8.8.8.8\n"))
    #expect(text.contains("vpn_on: no\n"))
    #expect(text.contains("[printers.1]\nname: A\n\n[printers.2]\nname: B\n"))
    #expect(text.contains("[vpns]\ncount: 0\n"))
    // Every report ends with the four lists, even when empty.
    #expect(text.contains("[issues]\ncount: 0\n"))
    #expect(text.contains("[errors]\ncount: 0\n"))
}

@Test func jsonReportMatchesTheTextReport() throws {
    let json = ReportFormat.json(sample())
    let object = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    #expect(object["schema"] as? String == "netfix/2")
    #expect(object["serial"] as? String == "ABC123")
    let sections = try #require(object["sections"] as? [String: Any])
    let device = try #require(sections["device"] as? [String: Any])
    #expect(device["gpu"] is NSNull)                       // unknown → null
    #expect(device["battery_percent"] as? String == "n/a")  // not applicable → "n/a"
    #expect(device["memory_gb"] as? Double == 15.68)
    #expect(device["vpn_on"] as? Bool == false)
    #expect(device["dns_servers"] as? [String] == ["1.1.1.1", "8.8.8.8"])
    #expect((sections["printers"] as? [[String: Any]])?.count == 2)   // [printers.N] → array
    #expect((sections["vpns"] as? [String: Any])?["count"] as? Int == 0)
    #expect((object["issues"] as? [Any])?.isEmpty == true)
    // Keys keep the order they were added in.
    #expect(json.range(of: "\"name\"")!.lowerBound < json.range(of: "\"memory_gb\"")!.lowerBound)
}

@Test func issuesAreListedInBothFormats() throws {
    let r = sample()
    r.issues.append(ReportIssue(code: "connection.weak_signal", severity: "warning", layer: 1, topic: "connection",
                                title: "Your Wi-Fi signal is weak", explanation: "Weak.", steps: ["Move closer."],
                                fixIDs: ["restart_wifi"], fixes: ["Restart Wi-Fi"]))
    #expect(r.status == "issues")
    #expect(CLIRunner.exitCode(r) == CLIExit.issues)
    let text = ReportFormat.text(r)
    #expect(text.contains("[issues.1]\ncode: connection.weak_signal\nseverity: warning\nlayer: 1\n"))
    #expect(text.contains("technical: n/a\n"))
    let object = try #require(try JSONSerialization.jsonObject(with: Data(ReportFormat.json(r).utf8)) as? [String: Any])
    let issue = try #require((object["issues"] as? [[String: Any]])?.first)
    #expect(issue["fix_ids"] as? [String] == ["restart_wifi"])
}

@Test func statusAndExitCodes() {
    let r = sample()
    #expect(r.status == "ok" && CLIRunner.exitCode(r) == 0)
    r.skip("audio", "No sound server")
    #expect(r.status == "partial" && CLIRunner.exitCode(r) == 3)
}

@Test func redactHidesIdentifiersButKeepsAddresses() {
    let r = sample()
    r.add("network") { s in s["ip_address"] = .text("10.0.0.5"); s["mac_address"] = .text("aa:bb:cc:dd:ee:ff") }
    r.redact()
    let text = ReportFormat.text(r)
    #expect(!text.contains("ABC123"))
    #expect(!text.contains("aa:bb:cc"))
    #expect(text.contains("ip_address: 10.0.0.5"))
    #expect(text.contains("gpu: unknown"))
}

@Test func jsonEscapesControlCharacters() {
    #expect(ReportFormat.quote("a\"b\\c\u{1}") == "\"a\\\"b\\\\c\\u0001\"")
    #expect(ReportFormat.number(3) == "3")
    #expect(ReportFormat.number(2.5) == "2.5")
}

// MARK: - Files

@Test func fileNamesCarrySerialDateAndTime() {
    let date = Date(timeIntervalSince1970: 1_796_000_000)   // 2026-11-30 00:53:20 UTC
    let name = ReportStore.baseName(serial: "C02X/K1:AB", date: date)
    #expect(name == "netfix_C02XK1AB_2026-11-30_005320Z")
    #expect(ReportStore.date(inName: name + ".txt") == date)
    #expect(ReportStore.date(inName: "notes.txt") == nil)
}

@Test func savesBothFilesAndPrunesOnlyOldReports() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("netfix-test-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = ReportStore(folder: dir)
    let paths = try store.save(sample())
    #expect(paths.text.path.hasPrefix(dir.appendingPathComponent("txt").path))
    #expect(paths.json.pathExtension == "json")
    #expect(FileManager.default.fileExists(atPath: paths.text.path))

    let old = ReportStore.baseName(serial: "X", date: Date().addingTimeInterval(-91 * 86_400))
    let recent = ReportStore.baseName(serial: "X", date: Date().addingTimeInterval(-89 * 86_400))
    for name in [old + ".txt", old + ".json", recent + ".txt"] {
        let folder = name.hasSuffix(".txt") ? store.textFolder : store.jsonFolder
        try "x".write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }
    try "keep".write(to: store.textFolder.appendingPathComponent("my-notes.txt"), atomically: true, encoding: .utf8)
    #expect(store.prune() == 2)
    let left = try FileManager.default.contentsOfDirectory(atPath: store.textFolder.path)
    #expect(left.contains(recent + ".txt"))
    #expect(left.contains("my-notes.txt"))
    #expect(!left.contains(old + ".txt"))
}

// MARK: - Command line

@Test func parsesCommandsAliasesAndOptions() throws {
    #expect(try CLIParser.parse([]).command == .help)
    #expect(try CLIParser.parse(["--help"]).command == .help)
    #expect(try CLIParser.parse(["--device_info"]).command == .deviceInfo)
    // `all` (and its alias retrieve-info) was removed: the command line is for IT, who ask for one thing at a time.
    #expect(throws: CLIUsageError.self) { try CLIParser.parse(["all"]) }
    #expect(throws: CLIUsageError.self) { try CLIParser.parse(["retrieve_info"]) }
    let check = try CLIParser.parse(["check", "--scope", "network", "--print", "txt", "--redact"])
    #expect(check.command == .check && check.scope == .network && check.printFormat == "txt" && check.redact)
    // Layers 5-7 are gone, so `local` (layers 1-4) and `network` are the same scope.
    #expect(try CLIParser.parse(["check", "--scope", "local"]).scope == .network)
    #expect(try CLIParser.parse(["check", "--scope=network"]).scope == .network)
    #expect(try CLIParser.parse(["host-info", "192.168.1.20"]).target == "192.168.1.20")
    #expect(try CLIParser.parse(["connection-test", "--seconds", "30"]).seconds == 30)
    let plain = try CLIParser.parse(["scan-lan"])
    #expect(!plain.save && plain.printFormat == nil)
    #expect(try CLIParser.parse(["scan-lan", "--save"]).save)
    #expect(try CLIParser.parse(["check", "--print", "json"]).printFormat == "json")
    #expect(try CLIParser.parse(["check", "--help"]).command == .help)
    let out = try CLIParser.parse(["check", "--report_out", "/tmp/r"])
    #expect(out.reportOut == "/tmp/r" && out.save)
    #expect(try CLIParser.parse(["check", "--report-out=/tmp/r"]).reportOut == "/tmp/r")
}

@Test func rejectsBadInput() {
    #expect(throws: CLIUsageError.self) { try CLIParser.parse(["bogus"]) }
    #expect(throws: CLIUsageError.self) { try CLIParser.parse(["check", "--out", "/tmp/r"]) }
    #expect(throws: CLIUsageError.self) { try CLIParser.parse(["host-info"]) }
    // Internet commands were removed: Netfix only looks at this computer and its local network.
    #expect(throws: CLIUsageError.self) { try CLIParser.parse(["site-check", "okta.com"]) }
    #expect(throws: CLIUsageError.self) { try CLIParser.parse(["speed-test"]) }
    #expect(throws: CLIUsageError.self) { try CLIParser.parse(["check", "--scope", "everything"]) }
    #expect(throws: CLIUsageError.self) { try CLIParser.parse(["device-info", "extra"]) }
    #expect(throws: CLIUsageError.self) { try CLIParser.parse(["connection-test", "--seconds", "9999"]) }
    #expect(throws: CLIUsageError.self) { try CLIParser.parse(["device-info", "--frobnicate"]) }
}

@Test func helpListsEveryCommand() {
    let help = CLIHelp.text(os: "macos", version: "1.0", programPath: "/usr/local/bin/netfix")
    for c in CLICommand.allCases { #expect(help.contains(c.rawValue)) }
    let caps = CLIHelp.capabilities(os: "macos", version: "1.0", programPath: "/usr/local/bin/netfix")
    #expect((try? JSONSerialization.jsonObject(with: Data(caps.utf8))) != nil)
    #expect(!caps.contains("site-check") && !caps.contains("speed-test") && caps.contains("netfix/2"))
}

// MARK: - Shared helpers

@Test func parsesPingFromMacAndLinux() throws {
    let mac = """
    64 bytes from 10.0.0.1: icmp_seq=0 ttl=64 time=3.512 ms
    Request timeout for icmp_seq 1
    64 bytes from 10.0.0.1: icmp_seq=2 ttl=64 time=4.100 ms

    --- 10.0.0.1 ping statistics ---
    3 packets transmitted, 2 packets received, 33.3% packet loss
    round-trip min/avg/max/stddev = 3.512/3.806/4.100/0.294 ms
    """
    let m = try #require(Net.parsePing(mac))
    #expect(m.sent == 3 && m.received == 2 && m.avgMs == 3.806 && m.replies[2] == 4.1)
    let linux = """
    64 bytes from 192.168.1.1: icmp_seq=1 ttl=64 time=1.23 ms
    --- 192.168.1.1 ping statistics ---
    4 packets transmitted, 4 received, 0% packet loss, time 3004ms
    rtt min/avg/max/mdev = 1.105/1.300/1.520/0.150 ms
    """
    let l = try #require(Net.parsePing(linux))
    #expect(l.sent == 4 && l.received == 4 && l.avgMs == 1.3 && l.lossPercent == 0)
}

@Test func ipv4Math() {
    #expect(Net.isLocal("192.168.1.5") && Net.isLocal("10.2.3.4") && Net.isLocal("172.20.0.1") && !Net.isLocal("8.8.8.8"))
    #expect(Net.subnetHosts(ip: "192.168.1.5", prefix: 24).count == 253)
    #expect(Net.subnetHosts(ip: "10.0.0.5", prefix: 16).isEmpty)   // too big to sweep
    #expect(Net.prefixLength(netmask: "0xffffff00") == 24)
    #expect(Net.prefixLength(netmask: "255.255.252.0") == 22)
    #expect(Net.sameSubnet("192.168.4.1", "192.168.5.9", prefix: 22))
}

@Test func parsesProcessList() {
    let rows = Net.parsePS("  123  45.6  20480 Google Chrome Helper\n 7 0,0 1024 /usr/sbin/sshd\n")
    #expect(rows.count == 2)
    #expect(rows[0] == Net.ProcessUse(pid: 123, cpuPercent: 45.6, memoryMB: 20, name: "Google Chrome Helper"))
    #expect(rows[1].name == "sshd")
}

@Test func dnsQueryPacketAndReply() {
    let p = Net.dnsPacket(name: "www.apple.com", id: 0x1234)
    #expect(Array(p.prefix(4)) == [0x12, 0x34, 0x01, 0x00])
    #expect(Array(p[12...16]) == [3, 0x77, 0x77, 0x77, 5])
    var reply = p
    reply[2] = 0x81; reply[3] = 0x80; reply[7] = 1
    #expect(Net.dnsReplyHasAnswer(reply, id: 0x1234))
    reply[3] = 0x83   // NXDOMAIN
    #expect(!Net.dnsReplyHasAnswer(reply, id: 0x1234))
}

@Test func hostInfoRefusesInternetAddresses() async {
    let r = Report(command: "host-info", args: ["host-info", "8.8.8.8"], os: "macos", netfixVersion: "1.0")
    await SharedCommands.hostInfo("8.8.8.8", network: nil, neighbors: { [:] }, report: r, progress: { _ in })
    let json = ReportFormat.json(r)
    #expect(json.contains("\"valid\": false") && json.contains("\"local_network\": false"))
    #expect(r.errors.count == 1 && r.issues.isEmpty)
}

@Test func layerStatusIsTheWorstFinding() {
    let l = LayerResult(layer: 3, findings: [.init("IP", "pass", "ok"), .init("Ping", "warning", "slow")])
    #expect(l.status == "warning" && l.summary == "Ping: slow")
    #expect(LayerResult.skipped(4, reason: "no router").status == "skipped")
    #expect(LayerResult.names.keys.sorted() == [1, 2, 3, 4])
}

@Test func issueCodesAreSnakeCase() {
    #expect(ReportCode.snake("restartWiFi") == "restart_wifi")
    #expect(ReportCode.snake("selfAssignedIP") == "self_assigned_ip")
    #expect(ReportCode.snake("blocked-zoom.us") == "blocked_zoom_us")
    #expect(ReportCode.snake("networkUsage") == "network_usage")
}

import Foundation
import Testing
import NetfixCLIKit
@testable import Netfix

// The macOS `netfix` command line (MacCLI.swift).

@Test func cliModeOnlyForCommandsOrTheWrapper() {
    #expect(MacCLI.wanted(["--help"], environment: [:]))
    #expect(MacCLI.wanted(["device-info"], environment: [:]))
    #expect(MacCLI.wanted(["anything"], environment: ["NETFIX_CLI": "1"]))
    #expect(!MacCLI.wanted([], environment: [:]))
    #expect(!MacCLI.wanted(["-NSDocumentRevisionsDebugMode", "YES"], environment: [:]))
    #expect(!MacCLI.wanted(["-psn_0_12345"], environment: [:]))
}

@Test func macARPTableHasTwoDigitBytes() {
    let t = MacCLI.parseARP("""
    ? (192.168.4.1) at 0:11:22:0:1:1 on en0 ifscope [ethernet]
    ? (192.168.4.50) at (incomplete) on en0 ifscope [ethernet]
    ? (192.168.7.255) at ff:ff:ff:ff:ff:ff on en0 ifscope [ethernet]
    """)
    #expect(t == ["192.168.4.1": "00:11:22:00:01:01"])
}

@Test func macProxies() {
    let p = MacCLI.parseProxies("<dictionary> {\n  HTTPEnable : 0\n  HTTPSEnable : 1\n  HTTPSPort : 8080\n  HTTPSProxy : 10.0.0.5\n  ProxyAutoConfigEnable : 1\n  ProxyAutoConfigURLString : http://wpad/wpad.dat\n}")
    #expect(p == ["HTTPS 10.0.0.5:8080", "Automatic (PAC) http://wpad/wpad.dat"])
}

@Test func macBatteryLoadAndSwap() {
    let b = MacCLI.parseBattery("Now drawing from 'AC Power'\n -InternalBattery-0 (id=123)\t85%; charging; 0:40 remaining present: true\n")
    #expect(b.present && b.percent == 85 && b.charging == true && b.source == "ac")
    #expect(MacCLI.parseBattery("Now drawing from 'AC Power'\n").present == false)
    #expect(MacCLI.parseLoad("{ 3.20 3.40 2.97 }") == [3.2, 3.4, 2.97])
    #expect(MacCLI.parseSwapUsedMB("total = 6144.00M  used = 4905.25M  free = 1238.75M  (encrypted)") == 4905.25)
}

@Test func macIssueCodesAndFixIDs() {
    #expect(MacCLI.fixID(.restartWiFi) == "restart_wifi")
    #expect(MacCLI.fixID(.renewAddress(interface: "en0")) == "renew_address")
    #expect(MacCLI.fixID(.open(.wifiSettings)) == "open_wifi_settings")
    #expect(MacCLI.snake(Topic.networkUsage.rawValue) == "network_usage")
}

@Test func uninstallMovesReportsToDocuments() throws {
    let fm = FileManager.default
    let home = fm.temporaryDirectory.appendingPathComponent("netfix-home-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: home) }
    for (folder, name) in [("txt", "netfix_A_2026-12-08_100000Z.txt"), ("json", "netfix_A_2026-12-08_100000Z.json"), ("txt", "same.txt")] {
        try fm.createDirectory(at: home.appendingPathComponent("Netfix/\(folder)"), withIntermediateDirectories: true)
        try "x".write(to: home.appendingPathComponent("Netfix/\(folder)/\(name)"), atomically: true, encoding: .utf8)
    }
    // A report with the same name already in Documents isn't overwritten, and its original isn't deleted.
    try fm.createDirectory(at: home.appendingPathComponent("Documents/Netfix Reports/txt"), withIntermediateDirectories: true)
    try "old".write(to: home.appendingPathComponent("Documents/Netfix Reports/txt/same.txt"), atomically: true, encoding: .utf8)

    Uninstaller.keepCommandLineReports(home: home)
    #expect(fm.fileExists(atPath: home.appendingPathComponent("Documents/Netfix Reports/txt/netfix_A_2026-12-08_100000Z.txt").path))
    #expect(fm.fileExists(atPath: home.appendingPathComponent("Documents/Netfix Reports/json/netfix_A_2026-12-08_100000Z.json").path))
    #expect(try String(contentsOf: home.appendingPathComponent("Documents/Netfix Reports/txt/same.txt"), encoding: .utf8) == "old")
    #expect(fm.fileExists(atPath: home.appendingPathComponent("Netfix/txt/same.txt").path))
    #expect(!fm.fileExists(atPath: home.appendingPathComponent("Netfix/json").path))
}

@Test func interfaceInUseIsTheDefaultRoutesPort() {
    // Wi‑Fi and Ethernet both connected: the default route's port wins.
    let both = NetworkInfo.parseRoutes("""
    default            10.0.0.1           UGScg                 en7
    default            10.0.0.1           UGScIg                en0
    """)
    #expect(NetworkInfo.inUseInterface(defaultRoute: DefaultRoute(gateway: "10.0.0.1", interface: "en7"),
                                       routes: both, fallback: "en0") == "en7")
    // Under a VPN the default route is the tunnel: the first real port's default route is the one in use.
    let vpn = NetworkInfo.parseRoutes("""
    default            link#22            UCSg                  utun4
    default            10.0.0.1           UGScIg                en7
    default            10.0.0.1           UGScIg                en0
    """)
    #expect(NetworkInfo.inUseInterface(defaultRoute: DefaultRoute(gateway: nil, interface: "utun4"),
                                       routes: vpn, fallback: "en0") == "en7")
    // Offline: Wi‑Fi.
    #expect(NetworkInfo.inUseInterface(defaultRoute: nil, routes: [], fallback: "en0") == "en0")
}

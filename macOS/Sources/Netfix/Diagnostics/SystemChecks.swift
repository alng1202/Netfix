import Foundation

// Checks that read this Mac's own network settings and logs — the macOS equivalents of what the
// Windows network troubleshooter looks at: proxy settings, a connection turned off in settings,
// another device using the same address, and the firewall. All local, no password needed.

/// The web proxy settings from `scutil --proxy`.
struct ProxySettings: Equatable {
    var httpHost: String?
    var httpPort: Int?
    var httpsHost: String?
    var httpsPort: Int?
    /// A proxy configuration file (PAC) address.
    var pacURL: String?
    var autoDiscovery = false

    var isEmpty: Bool { httpHost == nil && httpsHost == nil && pacURL == nil && !autoDiscovery }

    /// The proxies to test, without duplicates: (host, port).
    var servers: [(host: String, port: Int)] {
        var list: [(String, Int)] = []
        for (host, port) in [(httpHost, httpPort), (httpsHost, httpsPort)] {
            if let host, let port, !list.contains(where: { $0.0 == host && $0.1 == port }) { list.append((host, port)) }
        }
        return list
    }
}

enum SystemChecks {
    // MARK: Proxy

    /// This Mac's proxy settings (`scutil --proxy`).
    static func proxySettings() async -> ProxySettings {
        parseProxySettings(await Shell.run("/usr/sbin/scutil", ["--proxy"], timeout: 5).text)
    }

    /// Parses `scutil --proxy`: only proxies that are switched on (`…Enable : 1`) count. Pure, unit-tested.
    static func parseProxySettings(_ text: String) -> ProxySettings {
        var values: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2 { values[parts[0]] = parts[1] }
        }
        func on(_ key: String) -> Bool { values[key] == "1" }
        var settings = ProxySettings()
        if on("HTTPEnable") { settings.httpHost = values["HTTPProxy"]; settings.httpPort = values["HTTPPort"].flatMap { Int($0) } }
        if on("HTTPSEnable") { settings.httpsHost = values["HTTPSProxy"]; settings.httpsPort = values["HTTPSPort"].flatMap { Int($0) } }
        if on("ProxyAutoConfigEnable") { settings.pacURL = values["ProxyAutoConfigURLString"] }
        settings.autoDiscovery = on("ProxyAutoDiscoveryEnable")
        return settings
    }

    // MARK: Connections turned off in Network settings

    /// Network services switched off in System Settings → Network, by device (e.g. ["en0": "Wi-Fi"]).
    static func disabledServices() async -> [String: String] {
        parseDisabledServices(await Shell.run("/usr/sbin/networksetup", ["-listnetworkserviceorder"], timeout: 5).text)
    }

    /// Services marked `(*)` in `networksetup -listnetworkserviceorder`. Pure, unit-tested.
    static func parseDisabledServices(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        var disabledName: String?
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("(*)") {
                disabledName = line.dropFirst(3).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("(Hardware Port:") {
                if let name = disabledName, let range = line.range(of: "Device: ") {
                    let device = line[range.upperBound...].prefix { $0 != ")" }
                    if !device.isEmpty { result[String(device)] = name }
                }
                disabledName = nil
            } else if line.hasPrefix("(") {
                disabledName = nil
            }
        }
        return result
    }

    // MARK: Another device using the same address

    struct AddressConflict: Equatable {
        var otherDevice: String
        var address: String
        var interface: String
    }

    /// Address conflicts the Mac logged in the last 30 minutes (the kernel logs
    /// "… is using my IP address …" when another device answers for the Mac's address).
    static func recentAddressConflicts() async -> [AddressConflict] {
        let out = await Shell.run("/usr/bin/log", ["show", "--last", "30m", "--style", "compact", "--predicate",
                                                   "process == \"kernel\" AND eventMessage CONTAINS \"is using my IP address\""],
                                  timeout: 15)
        return parseAddressConflicts(out.text)
    }

    /// Parses lines like `arp: 0:11:22:33:44:55 is using my IP address 192.168.1.20 on en0!`. Pure, unit-tested.
    static func parseAddressConflicts(_ text: String) -> [AddressConflict] {
        var conflicts: [AddressConflict] = []
        for line in text.split(separator: "\n") {
            guard let using = line.range(of: " is using my IP address ") else { continue }
            let other = line[..<using.lowerBound].split(separator: " ").last.map(String.init) ?? "?"
            let rest = line[using.upperBound...].split(separator: " ")
            guard let address = rest.first else { continue }
            let iface = rest.count >= 3 && rest[1] == "on" ? String(rest[2]).trimmingCharacters(in: CharacterSet(charactersIn: "!")) : "?"
            let conflict = AddressConflict(otherDevice: other, address: String(address), interface: iface)
            if !conflicts.contains(conflict) { conflicts.append(conflict) }
        }
        return conflicts
    }

    // MARK: Firewall

    struct FirewallState: Equatable {
        var enabled: Bool
        var blockAll: Bool
        var stealth: Bool
    }

    /// The firewall's on/off, block-all and stealth settings (no password needed).
    static func firewallState() async -> FirewallState {
        let tool = "/usr/libexec/ApplicationFirewall/socketfilterfw"
        async let global = Shell.run(tool, ["--getglobalstate"], timeout: 5)
        async let blockAll = Shell.run(tool, ["--getblockall"], timeout: 5)
        async let stealth = Shell.run(tool, ["--getstealthmode"], timeout: 5)
        let (g, b, s) = await (global, blockAll, stealth)
        return parseFirewall(global: g.text, blockAll: b.text, stealth: s.text)
    }

    /// Reads `socketfilterfw --getglobalstate / --getblockall / --getstealthmode`. Pure, unit-tested.
    static func parseFirewall(global: String, blockAll: String, stealth: String) -> FirewallState {
        FirewallState(enabled: global.contains("enabled") || global.contains("State = 1") || global.contains("State = 2"),
                      blockAll: blockAll.contains("block all state set to enabled") || global.contains("State = 2"),
                      stealth: stealth.contains("stealth mode is on"))
    }

    // MARK: Hosts file

    /// Well-known sites people use every day. A hosts-file line that blocks one of these (or a site under it)
    /// is almost always left over from old software or a tracker blocker. Blocks of other sites are left alone:
    /// people block ads and trackers on purpose.
    static let watchedSites = ["apple.com", "icloud.com", "google.com", "gstatic.com", "googleapis.com", "youtube.com",
                               "microsoft.com", "office.com", "office365.com", "microsoftonline.com", "live.com",
                               "outlook.com", "windows.net", "zoom.us", "cloudflare.com",
                               "example.com", "amazon.com"]

    /// Names in `/etc/hosts` (its text) that block a watched site: pointed at 0.0.0.0, 127.x, :: or ::1.
    /// Lines that are comments, and names that only send a site somewhere else, aren't counted.
    static func blockedSites(hosts text: String, watched: [String] = watchedSites) -> [String] {
        var names: [String] = []
        for raw in text.split(separator: "\n") {
            let line = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard fields.count >= 2 else { continue }
            let address = fields[0]
            guard NetworkInfo.isBlockingAddress(address) else { continue }
            for name in fields.dropFirst() {
                let lower = name.lowercased()
                if watched.contains(where: { lower == $0 || lower.hasSuffix("." + $0) }), !names.contains(lower) {
                    names.append(lower)
                }
            }
        }
        return names
    }

    /// The watched sites `/etc/hosts` blocks on this Mac.
    static func blockedSites() -> [String] {
        guard let text = try? String(contentsOfFile: "/etc/hosts", encoding: .utf8) else { return [] }
        return blockedSites(hosts: text)
    }
}

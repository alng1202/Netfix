import CoreWLAN
import Foundation

/// The diagnostic report's "WI‑FI NETWORK" section, read by Netfix itself through CoreWLAN: the network's name, the
/// access point the Mac is on (BSSID: tells a network engineer which access point to look at), its channel and
/// signal, and the nearby access points, strongest first. macOS shows names and BSSIDs only with Location Services
/// (`LocationAccess`); without it the section says so instead.
enum WiFiNetworkReport {
    struct AccessPoint: Equatable {
        var name: String?
        var bssid: String?
        var channel: Int?
        var band: String?
        var widthMHz: Int?
        var rssi: Int
    }

    /// The section's lines, or nil when the Mac has no Wi‑Fi. A scan may take a few seconds.
    static func lines() async -> [String]? {
        await Task.detached(priority: .userInitiated) { () -> [String]? in
            guard let wifi = CWWiFiClient.shared().interface() else { return nil }
            guard wifi.powerOn() else { return ["Wi‑Fi is turned off."] }
            let current = wifi.rssiValue() == 0 ? nil : AccessPoint(
                name: wifi.ssid(), bssid: wifi.bssid(), channel: wifi.wlanChannel()?.channelNumber,
                band: wifi.wlanChannel().map { WiFiBand($0.channelBand).label },
                widthMHz: wifi.wlanChannel().flatMap { WiFiBand.widthMHz($0.channelWidth) }, rssi: wifi.rssiValue())
            var networks = wifi.cachedScanResults() ?? []
            if networks.isEmpty, let scanned = try? wifi.scanForNetworks(withName: nil) { networks = scanned }
            let nearby = networks.map { network in
                AccessPoint(name: network.ssid, bssid: network.bssid, channel: network.wlanChannel?.channelNumber,
                            band: network.wlanChannel.map { WiFiBand($0.channelBand).label },
                            widthMHz: network.wlanChannel.flatMap { WiFiBand.widthMHz($0.channelWidth) },
                            rssi: network.rssiValue)
            }
            return format(current: current, noise: wifi.noiseMeasurement(), nearby: nearby,
                          namesHidden: wifi.ssid() == nil && current != nil)
        }.value
    }

    /// Pure formatting (tested): the current access point, every access point on the same network (strongest first,
    /// at most 15: the useful clue is a much stronger one than the Mac's), then other networks in one line. Large
    /// access points broadcast several network names from one radio, so listing every name would repeat each one.
    /// When macOS hides names, the 10 strongest access points are listed instead.
    static func format(current: AccessPoint?, noise: Int, nearby: [AccessPoint], namesHidden: Bool) -> [String] {
        var lines: [String] = []
        if namesHidden {
            lines.append("Network names and access points: hidden by macOS. To include them, turn on Netfix in "
                         + "System Settings → Privacy & Security → Location Services.")
        }
        if let current {
            lines.append("Network: \(current.name ?? "(hidden)")")
            lines.append("Access point (BSSID): \(current.bssid ?? "(hidden)")")
            lines.append("Channel: \(describe(current))")
            lines.append("Signal: \(current.rssi) dBm, noise \(noise) dBm, SNR \(current.rssi - noise) dB")
        } else {
            lines.append("Not connected to a Wi‑Fi network.")
        }
        let others = nearby.filter { $0.bssid == nil || $0.bssid != current?.bssid }.sorted { $0.rssi > $1.rssi }
        guard !others.isEmpty else { return lines }
        guard let name = current?.name else {
            lines.append("Nearby access points (\(others.count), strongest first):")
            lines += others.prefix(10).map { "  \(row($0))" }
            if others.count > 10 { lines.append("  … and \(others.count - 10) more") }
            return lines
        }
        let same = others.filter { $0.name == name }
        if same.isEmpty {
            lines.append("Other access points on this network: none in range")
        } else {
            lines.append("Other access points on this network (\(same.count), strongest first):")
            lines += same.prefix(15).map { "  \($0.rssi) dBm · \($0.bssid ?? "(hidden)") · channel \(describe($0))" }
            if same.count > 15 { lines.append("  … and \(same.count - 15) more") }
        }
        let rest = others.filter { $0.name != name }
        if let strongest = rest.first {
            var names: [String] = []
            for ap in rest { if let n = ap.name, !names.contains(n) { names.append(n) } }
            let shown = names.prefix(5).joined(separator: ", ") + (names.count > 5 ? " +\(names.count - 5) more" : "")
            lines.append("Other networks nearby: \(rest.count) access points (\(shown)); strongest \(strongest.rssi) dBm on channel \(describe(strongest))")
        }
        return lines
    }

    /// "-47 dBm · SE BYOD · c2:… · channel 6 (2.4 GHz, 20 MHz)".
    private static func row(_ ap: AccessPoint) -> String {
        "\(ap.rssi) dBm · \(ap.name ?? "(hidden)") · \(ap.bssid ?? "(hidden)") · channel \(describe(ap))"
    }

    /// "100 (5 GHz, 80 MHz)".
    private static func describe(_ ap: AccessPoint) -> String {
        guard let channel = ap.channel else { return "unknown" }
        let details = [ap.band, ap.widthMHz.map { "\($0) MHz" }].compactMap { $0 }
        return details.isEmpty ? "\(channel)" : "\(channel) (\(details.joined(separator: ", ")))"
    }
}

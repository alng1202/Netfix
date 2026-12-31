import Foundation

/// A VPN that macOS knows about, as listed by `scutil --nc list`.
struct VPNService: Equatable, Hashable {
    enum Status: String {
        case connected = "Connected", connecting = "Connecting", disconnecting = "Disconnecting"
        case disconnected = "Disconnected", invalid = "Invalid", unknown
    }

    var id: String
    var name: String
    var status: Status
    /// The VPN app's network extension (e.g. `com.example.endpoint.network`), nil for built-in VPN types.
    var providerID: String?

    /// Stuck half-way: an "Always-On" VPN that can't reach its server keeps trying.
    var isBusy: Bool { status == .connecting || status == .disconnecting }

}

/// Reads VPN state from this Mac. Everything here is local and works offline.
enum VPN {
    /// Every VPN macOS knows about, from any vendor (`scutil --nc list`).
    static func services() async -> [VPNService] {
        parseServices(await Shell.run("/usr/sbin/scutil", ["--nc", "list"], timeout: 5).text)
    }

    /// One VPN's current status (`scutil --nc status <ID>`).
    static func status(id: String) async -> VPNService.Status {
        let first = await Shell.run("/usr/sbin/scutil", ["--nc", "status", id], timeout: 5).text
            .split(separator: "\n").first.map(String.init) ?? ""
        return VPNService.Status(rawValue: first.trimmingCharacters(in: .whitespaces)) ?? .unknown
    }

    /// Whether macOS turns this VPN back on by itself ("Connect On Demand", which is how
    /// an always-on VPN usually works), from `scutil --nc show <ID>`.
    static func staysOn(id: String) async -> Bool {
        parseStaysOn(await Shell.run("/usr/sbin/scutil", ["--nc", "show", id], timeout: 5).text)
    }

    /// The VPN carrying traffic or trying to, waiting a few seconds to tell "connecting" from "stuck".
    static func activeService() async -> VPNService? {
        guard var vpn = await services().first(where: { $0.status != .disconnected && $0.status != .invalid }) else { return nil }
        if vpn.isBusy {
            try? await Task.sleep(for: .seconds(5))
            vpn.status = await status(id: vpn.id)
            if vpn.status == .disconnected { return nil }
        }
        return vpn
    }

    // MARK: - Parsers (pure, unit-tested)

    /// Parses lines such as
    /// `* (Connected)   2B3C4D5E-… VPN (com.example.endpoint.network) "Example VPN"   [VPN:com.example.endpoint.network]`.
    static func parseServices(_ text: String) -> [VPNService] {
        text.split(separator: "\n").compactMap { raw in
            let line = String(raw)
            guard let open = line.firstIndex(of: "("), let close = line.firstIndex(of: ")"), open < close,
                  let firstQuote = line.firstIndex(of: "\""),
                  let lastQuote = line.lastIndex(of: "\""), firstQuote < lastQuote else { return nil }
            let status = VPNService.Status(rawValue: String(line[line.index(after: open)..<close])) ?? .unknown
            guard let id = line[line.index(after: close)...].split(separator: " ").first.map(String.init),
                  id.count >= 8 else { return nil }
            let name = String(line[line.index(after: firstQuote)..<lastQuote])
            var provider: String?
            if let bracket = line.range(of: "[VPN:"), let end = line[bracket.upperBound...].firstIndex(of: "]") {
                provider = String(line[bracket.upperBound..<end])
            }
            return VPNService(id: id, name: name, status: status, providerID: provider)
        }
    }

    /// `OnDemandEnabled : TRUE` (or `1`) in `scutil --nc show` output.
    static func parseStaysOn(_ text: String) -> Bool {
        text.split(separator: "\n").contains { line in
            let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            return parts.count == 2 && parts[0] == "OnDemandEnabled" && ["TRUE", "1"].contains(parts[1].uppercased())
        }
    }

    /// Bundle IDs the VPN's app might have, most specific first:
    /// `com.example.vpn.mac.tunnel` → `com.example.vpn.mac`, `com.example.vpn`.
    static func appBundleIDCandidates(providerID: String) -> [String] {
        var parts = providerID.split(separator: ".").map(String.init)
        var candidates: [String] = []
        while parts.count >= 2 {
            candidates.append(parts.joined(separator: "."))
            parts.removeLast()
        }
        return candidates
    }

    /// The region whose VPN location is usually fastest, from the Mac's time zone (works offline).
    /// VPN apps name their locations differently ("US‑Net", "United States", "Americas"), so this
    /// names the region rather than a specific server.
    static func nearestRegion(timeZone: String = TimeZone.current.identifier) -> String? {
        if timeZone == "Pacific/Honolulu" { return "North America" }
        switch timeZone.split(separator: "/").first {
        case "America", "US", "Canada": return "North or South America"
        case "Europe", "Atlantic": return "Europe"
        case "Africa": return "Europe or Africa"
        case "Asia", "Australia", "Pacific", "Indian": return "Asia‑Pacific"
        default: return nil
        }
    }
}

import Foundation

/// The OSI layers Netfix troubleshoots: 1–4 only, all on this Mac and its local network.
///
/// Project rule: Netfix never contacts a server on the internet. Layers 5–7 (which would need one)
/// are not checked.
enum OSILayer: Int, CaseIterable, Identifiable, Comparable, Hashable {
    case physical = 1
    case dataLink
    case network
    case transport

    var id: Int { rawValue }

    static func < (lhs: OSILayer, rhs: OSILayer) -> Bool { lhs.rawValue < rhs.rawValue }

    var name: String {
        switch self {
        case .physical: "Physical"
        case .dataLink: "Data Link"
        case .network: "Network"
        case .transport: "Transport"
        }
    }

    var title: String { "Layer \(rawValue) · \(name)" }

    var symbol: String {
        switch self {
        case .physical: "cable.connector"
        case .dataLink: "point.3.connected.trianglepath.dotted"
        case .network: "network"
        case .transport: "arrow.left.arrow.right"
        }
    }

    /// Short description of what Netfix checks at this layer.
    var blurb: String {
        switch self {
        case .physical: "Link status of Wi‑Fi and Ethernet, Wi‑Fi signal and noise."
        case .dataLink: "MAC address and whether the router answers ARP."
        case .network: "A valid IP address, default gateway, DNS settings, and ping to the router."
        case .transport: "TCP handshakes with the router and whether local DNS answers."
        }
    }

    /// Longer plain-language explanation.
    var explanation: String {
        switch self {
        case .physical:
            "Layer 1 (Physical) is the actual signal: the Ethernet cable, or the Wi‑Fi radio waves. Problems here look like unplugged cables, Wi‑Fi turned off, or weak signal / heavy interference."
        case .dataLink:
            "Layer 2 (Data Link) moves frames between devices on the same local network using MAC addresses. Netfix checks your Mac has a MAC address and that your router answers ARP — if it doesn't, your Mac can't hand any traffic to it."
        case .network:
            "Layer 3 (Network) is IP addressing and routing. Netfix checks your IP address is valid and on the same network as your router (not a 169.254.x.x self-assigned one), that there's a default gateway, that your DNS settings are usable, and that the router answers ping."
        case .transport:
            "Layer 4 (Transport) is TCP/UDP — ports and connections. Netfix tries TCP handshakes with your router to confirm connections can be set up on the local network, and checks that a DNS server on your local network answers."
        }
    }
}

import Foundation

enum CheckStatus: Int, Comparable {
    // Ordered by severity so the worst status of a report is simply `max`.
    case info = 0
    case skipped
    case pass
    case warning
    case fail

    static func < (lhs: CheckStatus, rhs: CheckStatus) -> Bool { lhs.rawValue < rhs.rawValue }

    var label: String {
        switch self {
        case .info: "Info"
        case .skipped: "Skipped"
        case .pass: "Pass"
        case .warning: "Warning"
        case .fail: "Fail"
        }
    }

    var symbol: String {
        switch self {
        case .info: "info.circle.fill"
        case .skipped: "minus.circle.fill"
        case .pass: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .fail: "xmark.octagon.fill"
        }
    }
}

/// Identifies a known problem so it can be explained in plain language (see `NetworkAdvisor`).
enum IssueCode: String, Hashable {
    case noLink, wifiOff, weakSignal, fairSignal, interference
    /// Many nearby networks share the Mac's Wi‑Fi channel (on 2.4 GHz, or on 5/6 GHz).
    case crowdedChannel2GHz, crowdedChannel
    /// The VPN routes this network's own address range into its tunnel, so local devices are unreachable.
    case vpnLocalOverlap
    /// A laptop on a cable (often a dock) whose Wi‑Fi is off, or on but not joined to a network:
    /// unplugging the cable leaves it offline.
    case wifiOffOnCable, wifiNotJoinedOnCable
    case cableSlow, cableHalfDuplex, cableErrors
    case manualAddress
    case vpnOn, vpnStuck
    /// Information only: the VPN is set to turn itself back on.
    case vpnStaysOn
    case serviceDisabled, ipConflict, firewallBlocksIncoming
    case routerUnreachable, routerNoPing, selfAssignedIP, noIP, invalidIP, gatewayMismatch, noGateway, packetLoss, slowLocal
    case badDNSServer
    case tcpStackBroken, localDNSDown
    /// The network's own DNS servers (not the router) don't answer.
    case networkDNSDown
    /// Wide routes left by a VPN that's no longer on, sending internet traffic to a gateway that isn't the router.
    case vpnLeftoverRoutes
    case noDNS
    /// `/etc/hosts` blocks a well-known site (left by old software or a blocker).
    case hostsFileBlocks
}

/// One observation made while checking a layer.
struct Finding: Identifiable, Hashable {
    let id = UUID()
    var title: String
    var status: CheckStatus
    var detail: String
    /// Suggested fix, shown when the finding is a warning or failure.
    var advice: String?
    var code: IssueCode?
    /// One-click fixes that need details only the check knows (which VPN, which port).
    var fixes: [Fix]

    init(_ title: String, _ status: CheckStatus, _ detail: String, advice: String? = nil, code: IssueCode? = nil, fixes: [Fix] = []) {
        self.title = title
        self.status = status
        self.detail = detail
        self.advice = advice
        self.code = code
        self.fixes = fixes
    }
}

/// The result of checking a single OSI layer.
struct LayerReport: Identifiable, Hashable {
    var id: OSILayer { layer }
    let layer: OSILayer
    let findings: [Finding]
    let date: Date

    init(layer: OSILayer, findings: [Finding], date: Date = .now) {
        self.layer = layer
        self.findings = findings
        self.date = date
    }

    var status: CheckStatus {
        let statuses = findings.map(\.status)
        if statuses.allSatisfy({ $0 == .skipped }), !statuses.isEmpty { return .skipped }
        return statuses.filter { $0 != .info && $0 != .skipped }.max() ?? .pass
    }

    /// One-line summary: the most severe finding's detail.
    var summary: String {
        let worst = findings
            .filter { $0.status == status }
            .first ?? findings.first
        guard let worst else { return "No checks ran." }
        return status == .pass ? "All checks passed." : "\(worst.title): \(worst.detail)"
    }

    var advice: [String] {
        findings.filter { $0.status >= .warning }.compactMap(\.advice)
    }

    static func skipped(_ layer: OSILayer, reason: String) -> LayerReport {
        LayerReport(layer: layer, findings: [Finding("Not run", .skipped, reason)])
    }
}

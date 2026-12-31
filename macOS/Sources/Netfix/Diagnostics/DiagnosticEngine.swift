import Foundation
import Network

/// Runs the layer checks (1–4). They only touch this Mac and the local network, so they always run.
struct DiagnosticEngine {
    var checks: [OSILayer: any LayerCheck]

    static func live() -> DiagnosticEngine {
        let all: [any LayerCheck] = [PhysicalCheck(), DataLinkCheck(), NetworkCheck(), TransportCheck()]
        return DiagnosticEngine(checks: Dictionary(uniqueKeysWithValues: all.map { ($0.layer, $0) }))
    }

    func run(_ layer: OSILayer) async -> LayerReport {
        guard let check = checks[layer] else {
            return .skipped(layer, reason: "No check is available for this layer.")
        }
        return LayerReport(layer: layer, findings: await check.run())
    }
}

/// Watches whether macOS says the Mac has a usable network path (local only: no server is contacted).
@MainActor
final class ConnectivityMonitor: ObservableObject {
    @Published private(set) var isOnline = false
    @Published private(set) var description = "Checking…"

    nonisolated private let monitor = NWPathMonitor()

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in self?.update(path) }
        }
        monitor.start(queue: DispatchQueue(label: "netfix.path-monitor"))
    }

    /// Thread-safe snapshot used by the engine at the moment a check starts.
    nonisolated var currentlyOnline: Bool { monitor.currentPath.status == .satisfied }

    private func update(_ path: NWPath) {
        isOnline = path.status == .satisfied
        let medium: String
        if path.usesInterfaceType(.wifi) { medium = "Wi‑Fi" }
        else if path.usesInterfaceType(.wiredEthernet) { medium = "Ethernet" }
        else if path.usesInterfaceType(.cellular) { medium = "Cellular" }
        else if path.usesInterfaceType(.other) { medium = "VPN / other" }
        else { medium = "No interface" }
        description = isOnline ? "Connected via \(medium)" : "Not connected"
    }
}

/// Turns a set of reports into a bottom-up troubleshooting verdict.
enum Diagnosis {
    static func summarize(_ reports: [LayerReport]) -> String {
        let sorted = reports.sorted { $0.layer < $1.layer }
        guard !sorted.isEmpty else { return "No layers have been checked yet." }

        var lines: [String] = []
        let ran = sorted.filter { $0.status != .skipped }
        let skipped = sorted.filter { $0.status == .skipped }

        if let failing = ran.first(where: { $0.status == .fail }) {
            lines.append("**The lowest failing layer is \(failing.layer.title).** \(failing.summary)")
            lines.append("Fix this first — every layer above it depends on it.")
            lines += failing.advice.map { "• \($0)" }
        } else if !ran.isEmpty, ran.allSatisfy({ $0.status == .pass }) {
            let names = ran.map { "\($0.layer.rawValue)" }.joined(separator: ", ")
            lines.append("**Everything checked looks healthy** (layer\(ran.count == 1 ? "" : "s") \(names)).")
        }

        let warnings = ran.filter { $0.status == .warning }
        if !warnings.isEmpty {
            lines.append("Worth a look:")
            for report in warnings {
                lines.append("• \(report.layer.title): \(report.summary)")
                if let advice = report.advice.first { lines.append("  ↳ \(advice)") }
            }
        }

        if !skipped.isEmpty {
            lines.append("Skipped: " + skipped.map(\.layer.title).joined(separator: ", ") + ".")
        }
        return lines.joined(separator: "\n")
    }
}

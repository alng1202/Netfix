import Foundation
import Network

/// How macOS describes the current connection: a phone hotspot is "expensive", Low Data Mode is "constrained".
struct PathTraits: Equatable {
    var online: Bool
    var expensive: Bool
    var constrained: Bool

    /// Reads the current path once from macOS (local only).
    static func current() async -> PathTraits {
        await withCheckedContinuation { continuation in
            let monitor = NWPathMonitor()
            let once = OnceFlag()
            monitor.pathUpdateHandler = { path in
                guard once.claim() else { return }
                monitor.cancel()
                continuation.resume(returning: PathTraits(online: path.status == .satisfied,
                                                          expensive: path.isExpensive, constrained: path.isConstrained))
            }
            monitor.start(queue: DispatchQueue(label: "netfix.path-once"))
        }
    }
}

private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    /// True the first time only, so a continuation is resumed once.
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

extension NetworkInfo {
    /// Phone hotspot: an iPhone over USB, a connection macOS marks as expensive (Personal Hotspot),
    /// or a router address in the iPhone hotspot range (172.20.10.0/28).
    static func isLikelyHotspot(kind: LinkKind, expensive: Bool, gateway: String?) -> Bool {
        if kind == .iPhone || expensive { return true }
        guard let gateway, let gw = ipv4Value(gateway) else { return false }
        return gw & 0xFFFF_FFF0 == 0xAC14_0A00   // 172.20.10.0/28
    }
}

/// One-minute connection test for trains, ferries, hotspots and other unstable connections.
///
/// It pings the router (or hotspot) once a second. Local only: nothing beyond the router is contacted.
enum ConnectionQuality {
    /// A run of this many lost replies in a row (one per second) counts as an outage.
    static let outageSeconds = 3
    struct LinkStats: Equatable {
        var sent: Int
        var lost: Int
        var medianMs: Double?
        /// Spread of reply times (standard deviation). High jitter makes calls stutter.
        var jitterMs: Double?
        /// Length in seconds of every outage.
        var outages: [Int]

        var lossPercent: Double { sent == 0 ? 0 : Double(lost) / Double(sent) * 100 }
        var longestOutage: Int { outages.max() ?? 0 }
    }

    struct Result: Equatable {
        var seconds: Int
        var router: String?
        /// nil when there is no router on the local network to ping.
        var routerStats: LinkStats?
        var hotspot: Bool
    }

    /// Runs the test: pings the router once a second for `seconds`.
    static func measure(seconds: Int = 60, progress: @escaping @Sendable (Int) -> Void = { _ in }) async -> Result {
        async let pathTraits = PathTraits.current()
        async let routeLookup = NetworkInfo.defaultRoute()
        let (traits, route) = await (pathTraits, routeLookup)
        let gateway = route?.gateway.flatMap { NetworkInfo.isIPv4($0) && NetworkInfo.isLocalAddress($0) ? $0 : nil }
        let hotspot = NetworkInfo.isLikelyHotspot(kind: .ethernet, expensive: traits.expensive, gateway: gateway)

        async let routerText = optionalPing(gateway, count: seconds)
        let ticker = Task {
            for second in 1...max(seconds, 1) {
                try await Task.sleep(for: .seconds(1))
                progress(second)
            }
        }
        let rText = await routerText
        ticker.cancel()

        return Result(seconds: seconds, router: gateway,
                      routerStats: rText.map { stats(parseReplies($0, count: seconds)) }, hotspot: hotspot)
    }

    /// Pings `host` once a second for `count` seconds; nil when there is nothing to ping.
    private static func optionalPing(_ host: String?, count: Int) async -> String? {
        guard let host else { return nil }
        return await Shell.run("/sbin/ping", ["-n", "-c", "\(count)", "-i", "1", "-W", "1000", host],
                        timeout: TimeInterval(count + 5)).text
    }

    // MARK: - Parsing and statistics (pure, unit-tested)

    /// Reply time for each `icmp_seq` from 0 to `count - 1`; nil where no reply came back.
    static func parseReplies(_ text: String, count: Int) -> [Double?] {
        var replies = [Double?](repeating: nil, count: count)
        for line in text.split(separator: "\n") where line.contains("bytes from") {
            guard let seqRange = line.range(of: "icmp_seq="), let timeRange = line.range(of: "time=") else { continue }
            let seq = Int(line[seqRange.upperBound...].prefix { $0.isNumber })
            let ms = Double(line[timeRange.upperBound...].prefix { $0.isNumber || $0 == "." })
            if let seq, seq >= 0, seq < count { replies[seq] = ms }
        }
        return replies
    }

    /// Loss, median, spread and outages (3+ lost in a row) for one host.
    static func stats(_ replies: [Double?]) -> LinkStats {
        let times = replies.compactMap { $0 }.sorted()
        var outages: [Int] = []
        var run = 0
        for reply in replies + [0] {
            if reply == nil { run += 1; continue }
            if run >= outageSeconds { outages.append(run) }
            run = 0
        }
        var median: Double?
        var jitter: Double?
        if !times.isEmpty {
            median = times.count % 2 == 1 ? times[times.count / 2] : (times[times.count / 2 - 1] + times[times.count / 2]) / 2
            let mean = times.reduce(0, +) / Double(times.count)
            jitter = (times.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(times.count)).squareRoot()
        }
        return LinkStats(sent: replies.count, lost: replies.count - times.count, medianMs: median, jitterMs: jitter, outages: outages)
    }

    // MARK: - Verdict (pure, unit-tested)

    /// Plain-language problems found, plus a healthy item when the connection held up.
    static func evaluate(_ r: Result) -> (issues: [Issue], healthy: [HealthItem]) {
        var issues: [Issue] = []

        if let router = r.routerStats, router.lossPercent >= 5 || !router.outages.isEmpty {
            issues.append(Issue(
                id: "quality-wifi", severity: router.lossPercent >= 15 || router.outages.count >= 2 ? .problem : .warning,
                topic: .connection,
                title: r.hotspot ? "The Wi‑Fi link to your hotspot keeps dropping" : "Your Wi‑Fi keeps dropping",
                explanation: "Your Mac lost touch with \(r.hotspot ? "the hotspot" : "the Wi‑Fi") \(describe(router)) during the test. The Wi‑Fi itself is the problem.",
                fixes: [.restartWiFi],
                steps: r.hotspot ? hotspotWiFiSteps : ["Move closer to the Wi‑Fi.", "Click Restart Wi‑Fi above.", "On a train, boat or in a café? Use your phone's hotspot instead.", "Still dropping? Restart your router."],
                technical: technical(r)))
        }

        var healthy: [HealthItem] = []
        if issues.isEmpty, let router = r.routerStats {
            healthy.append(HealthItem(topic: .router, detail: String(format: "Steady for %d seconds (%.0f ms)", r.seconds, router.medianMs ?? 0)))
        }
        return (issues, healthy)
    }

    /// “N times out of M — K outages, the longest S seconds”.
    private static func describe(_ s: LinkStats) -> String {
        let outages = s.outages.isEmpty ? "" : " — \(s.outages.count) outage\(s.outages.count == 1 ? "" : "s"), the longest \(s.longestOutage) seconds"
        return "\(s.lost) times out of \(s.sent)\(outages)"
    }

    /// The numbers behind a verdict, for the Technical details line.
    private static func technical(_ r: Result) -> String {
        func line(_ name: String, _ s: LinkStats?) -> String? {
            guard let s else { return nil }
            return String(format: "%@: %.0f%% lost, median %.0f ms, jitter %.0f ms, outages %@", name, s.lossPercent,
                          s.medianMs ?? 0, s.jitterMs ?? 0, s.outages.isEmpty ? "none" : s.outages.map { "\($0)s" }.joined(separator: ", "))
        }
        return ([line("Router \(r.router ?? "?")", r.routerStats),
                 r.hotspot ? "Connection: phone hotspot" : nil] as [String?]).compactMap { $0 }.joined(separator: " · ")
    }

    static let hotspotWiFiSteps = [
        "Keep your phone next to your Mac, not in a bag or pocket.",
        "Keep the hotspot screen open on your phone.",
        "Still dropping? Connect your phone to your Mac with its charging cable.",
    ]
}

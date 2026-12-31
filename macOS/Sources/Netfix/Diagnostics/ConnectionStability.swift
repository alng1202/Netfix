import Foundation

/// Watches the connection to the router for about 10 seconds to catch drops. Local only, so it works offline.
enum ConnectionStability {
    struct Result: Equatable {
        var router: String
        var stats: PingStats
    }

    static func measure(count: Int = 40, interval: Double = 0.25) async -> Result? {
        guard let gateway = await NetworkInfo.defaultRoute()?.gateway, NetworkInfo.isIPv4(gateway),
              NetworkInfo.isLocalAddress(gateway) else { return nil }
        let seconds = Int(Double(count) * interval) + 3
        guard let stats = await NetworkInfo.ping(gateway, count: count, interval: interval, timeout: seconds) else { return nil }
        return Result(router: gateway, stats: stats)
    }

    /// Plain-language verdict on a measurement, or nil when nothing was lost.
    static func issue(for result: Result) -> Issue? {
        let loss = result.stats.lossPercent
        guard loss > 0 else { return nil }
        let severity: Issue.Severity = loss >= 5 ? .problem : .warning
        return Issue(id: "stability", severity: severity, topic: .router,
                     title: loss >= 100 ? "Your connection to the router dropped completely"
                                        : "Your connection dropped \(Int(loss.rounded()))% of the time",
                     explanation: "Some of what your Mac sent never reached the router. That's what makes calls freeze and pages stall.",
                     fixes: [.restartWiFi],
                     steps: ["Move closer to your router (the Wi‑Fi box), or plug in a network cable.",
                             "Click Restart Wi‑Fi above.",
                             "At home? Restart your router.",
                             "Still dropping? \(Support.contactStep)"],
                     technical: "\(result.stats.received)/\(result.stats.transmitted) pings to \(result.router) answered")
    }
}

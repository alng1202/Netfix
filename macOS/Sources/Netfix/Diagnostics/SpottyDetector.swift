import Foundation

/// One background check: did the router answer? Local only: nothing beyond the router is contacted.
struct WatchSample: Equatable {
    var date: Date
    /// nil when there's no local router to ask.
    var routerOK: Bool?
    /// macOS says the Mac has a usable network path.
    var online: Bool

    var failed: Bool { !online || routerOK == false }
}

/// Decides from recent background checks whether the connection is unstable. Pure, unit-tested.
enum SpottyDetector {
    /// How often the watcher checks, and how far back it looks.
    static let interval: TimeInterval = 5
    static let window = 24          // 2 minutes
    static let minimumSamples = 12  // 1 minute before judging
    /// Failed checks in the window that count as spotty.
    static let spottyFailures = 3

    enum Verdict: Equatable {
        case spotty(failed: Int, of: Int, allDown: Bool)
        case steady
    }

    /// nil while there isn't enough to judge, or when the connection is in between.
    static func verdict(_ samples: [WatchSample]) -> Verdict? {
        let recent = Array(samples.suffix(window))
        guard recent.count >= minimumSamples else { return nil }
        // A router that never answers ping while the Mac stays connected just ignores ping: leave it out.
        let routerIgnoresPing = recent.allSatisfy { $0.routerOK != true && $0.online }
        let failed = recent.filter { !$0.online || (!routerIgnoresPing && $0.routerOK == false) }.count

        if failed >= spottyFailures {
            return .spotty(failed: failed, of: recent.count, allDown: failed == recent.count)
        }
        if recent.suffix(minimumSamples).allSatisfy({ $0.online && (routerIgnoresPing || $0.routerOK != false) }) {
            return .steady
        }
        return nil
    }

    /// The notification text for an unstable verdict.
    static func message(_ verdict: Verdict, hotspot: Bool) -> (title: String, body: String)? {
        guard case let .spotty(failed, total, allDown) = verdict else { return nil }
        let minutes = Int((Double(total) * interval / 60).rounded())
        if allDown {
            return ("Your connection is down",
                    "Your Mac hasn't reached \(hotspot ? "the hotspot" : "the router") for about \(minutes) minute\(minutes == 1 ? "" : "s"). Click to find out why.")
        }
        return ("Your connection is unstable",
                "\(hotspot ? "The Wi‑Fi link to your hotspot keeps dropping." : "Your Wi‑Fi keeps dropping.") \(failed) of the last \(total) checks failed. Click to test your connection.")
    }
}

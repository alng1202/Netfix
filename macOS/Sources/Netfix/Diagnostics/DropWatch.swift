import Foundation

/// Notices when a working connection drops and stays down, so the watcher can check why (layers 1–4,
/// offline) and offer the fix in a notification. macOS usually rejoins by itself within a few seconds,
/// so it waits `grace` first. Pure, unit-tested.
struct DropWatch {
    /// How long the connection must stay down before checking.
    static let grace: TimeInterval = 20
    /// At most one check (and notification) per this many seconds, so a flapping connection doesn't nag.
    static let cooldown: TimeInterval = 10 * 60

    private var wasUp = false
    private var downSince: Date?
    private var checked = false
    private var lastCheck: Date?

    /// Down: the Mac has no network, or its router stopped answering.
    static func isDown(_ sample: WatchSample) -> Bool { !sample.online || sample.routerOK == false }

    /// True while a drop that started after a working connection is still going on.
    var isInDrop: Bool { downSince != nil }

    /// Records one background check. True once per drop, when it has lasted `grace` seconds.
    /// Only a connection that was working counts, so a Mac that starts out offline isn't a "drop".
    mutating func shouldCheck(down: Bool, now: Date) -> Bool {
        guard down else {
            wasUp = true
            downSince = nil
            checked = false
            return false
        }
        guard wasUp else { return false }
        if downSince == nil { downSince = now }
        guard !checked, let downSince, now.timeIntervalSince(downSince) >= Self.grace else { return false }
        if let lastCheck, now.timeIntervalSince(lastCheck) < Self.cooldown { return false }
        checked = true
        lastCheck = now
        return true
    }

    /// What to tell the user about a drop.
    struct Alert: Equatable {
        var issue: Issue
        /// The one-click fix offered as the notification's button, if there is one.
        var fix: Fix?
        var title: String
        var body: String
    }

    /// The alert for a drop's check: the most basic network problem found, with its best fix.
    /// nil when nothing is wrong (it came back), when an outside cause explains it (that has its
    /// own notification), or when Wi‑Fi was turned off (most likely on purpose).
    static func alert(for result: CheckupResult) -> Alert? {
        guard !result.issues.contains(where: { $0.topic == .outside }),
              let issue = result.issues.first(where: { $0.severity == .problem && !$0.topic.isMac }),
              issue.fixes.first != .turnWiFiOn else { return nil }
        let fix = issue.fixes.first
        let next = fix.map { "Click \($0.label) to fix it." } ?? issue.steps.first ?? "Click here to see what to do."
        return Alert(issue: issue, fix: fix, title: issue.title, body: "\(issue.explanation) \(next)")
    }

    /// Restart Wi‑Fi by itself (only when the user turned this on): only when that's the fix for
    /// what was found, the Mac is on Wi‑Fi with Wi‑Fi on, and no call is going on.
    static func shouldRestartWiFi(_ alert: Alert, onWiFi: Bool, wifiOn: Bool, inCall: Bool) -> Bool {
        alert.fix == .restartWiFi && onWiFi && wifiOn && !inCall
    }

    /// The notification after restarting Wi‑Fi by itself.
    static func restartedMessage(_ alert: Alert, outcome: FixRunner.Outcome) -> (title: String, body: String) {
        switch outcome {
        case .done:
            ("Netfix restarted your Wi‑Fi", "\(alert.issue.title), so Netfix restarted Wi‑Fi. It should reconnect in a few seconds.")
        case .failed(let message):
            (alert.title, message)
        case .cancelled:
            (alert.title, alert.body)
        }
    }
}

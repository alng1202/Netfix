import CoreGraphics
import Foundation

/// Records external monitors dropping out and coming back while Netfix is open, which users see as flickering
/// or a screen blinking off and on. Uses macOS's display-change callback, so it costs nothing while nothing
/// changes. A monitor that's gone and back within 30 seconds is a dropout; two or more in 15 minutes means a
/// loose cable or a struggling dock connection.
enum DisplayWatch {
    struct Event: Equatable {
        /// The monitor's maker and serial number: DisplayLink gives a monitor a new display number when it comes back.
        let key: String
        let name: String
        let removed: Bool
        let date: Date
    }

    static let window: TimeInterval = 15 * 60
    static let backWithin: TimeInterval = 30

    private static let lock = NSLock()
    nonisolated(unsafe) private static var events: [Event] = []
    nonisolated(unsafe) private static var known: [CGDirectDisplayID: (key: String, name: String)] = [:]
    nonisolated(unsafe) private static var started = false
    nonisolated(unsafe) private static var ignoreUntil = Date.distantPast

    /// Starts listening (once). Call on the main thread, which delivers the callbacks.
    static func start() {
        lock.lock()
        defer { lock.unlock() }
        guard !started else { return }
        started = true
        activeDisplays().forEach { remember($0) }
        CGDisplayRegisterReconfigurationCallback({ display, flags, _ in
            guard !flags.contains(.beginConfigurationFlag),
                  flags.contains(.addFlag) || flags.contains(.removeFlag) else { return }
            DisplayWatch.record(display, removed: flags.contains(.removeFlag))
        }, nil)
    }

    /// Netfix's own fixes (restarting DisplayLink) make monitors drop out on purpose: don't count those.
    static func ignore(for seconds: TimeInterval) {
        lock.lock()
        ignoreUntil = Date().addingTimeInterval(seconds)
        lock.unlock()
    }

    /// Monitors that dropped out two or more times in the last 15 minutes, by name, with how many times.
    static func recentDropouts(now: Date = .now) -> [(name: String, count: Int)] {
        lock.lock()
        let copy = events
        lock.unlock()
        return dropouts(in: copy, now: now)
    }

    /// Counts dropouts (gone, then back within 30 seconds) per monitor in the last 15 minutes; keeps those with two or more.
    static func dropouts(in events: [Event], now: Date) -> [(name: String, count: Int)] {
        var counts: [String: (name: String, count: Int)] = [:]
        for gone in events where gone.removed && now.timeIntervalSince(gone.date) <= window {
            let back = events.contains { !$0.removed && $0.key == gone.key && $0.date > gone.date
                && $0.date.timeIntervalSince(gone.date) <= backWithin }
            if back { counts[gone.key, default: (gone.name, 0)].count += 1 }
        }
        return counts.values.filter { $0.count >= 2 }.sorted { $0.name < $1.name }
    }

    /// Notes one monitor going or coming back (skipping the Mac's own screen and Netfix's own restarts).
    private static func record(_ display: CGDirectDisplayID, removed: Bool) {
        guard CGDisplayIsBuiltin(display) == 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        if !removed { remember(display) }
        guard Date() >= ignoreUntil, let info = known[display] else { return }
        events.append(Event(key: info.key, name: info.name, removed: removed, date: Date()))
        events.removeAll { Date().timeIntervalSince($0.date) > window + backWithin }
    }

    /// Keeps a monitor's name and maker/serial key, so it can be named after it has gone.
    private static func remember(_ display: CGDirectDisplayID) {
        guard CGDisplayIsBuiltin(display) == 0 else { return }
        known[display] = ("\(CGDisplayVendorNumber(display))-\(CGDisplayModelNumber(display))-\(CGDisplaySerialNumber(display))",
                          Displays.productName(display) ?? "Your monitor")
    }

    /// The screens macOS is drawing on now.
    private static func activeDisplays() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        return Array(ids.prefix(Int(count)))
    }
}

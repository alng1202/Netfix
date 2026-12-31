import Foundation
import IOKit.ps

/// Problems that come from outside the user's device and that they can't fix themselves: a power cut,
/// or the network equipment going off or restarting.
///
/// Everything here is local and works offline: the Mac's power source, its own network link, and
/// whether the router answers. When a cause is found, Netfix says plainly that the device is fine.
enum OutsideCause: Equatable {
    /// The charger stopped powering the Mac at the same moment the network went down.
    case powerCut(since: Date, restored: Date?)
    /// The network equipment went off or is restarting: the cable lost its signal with the cable still
    /// plugged in, or Wi‑Fi stayed connected while the router stopped answering.
    case networkEquipment(since: Date, wired: Bool, restored: Date?)

    var since: Date {
        switch self {
        case .powerCut(let d, _), .networkEquipment(let d, _, _): d
        }
    }

    var restored: Date? {
        switch self {
        case .powerCut(_, let r), .networkEquipment(_, _, let r): r
        }
    }

    /// Same kind of cause, regardless of when (for "already notified" checks).
    var kind: String {
        switch self {
        case .powerCut: "power"
        case .networkEquipment: "equipment"
        }
    }
}

/// What the Mac's charger is doing. Desktops without a battery always report AC.
enum PowerSource {
    /// True on AC power, false on battery, nil when macOS doesn't say.
    static func onAC() -> Bool? {
        let snapshot = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        let type = IOPSGetProvidingPowerSourceType(snapshot).takeUnretainedValue() as String
        switch type {
        case kIOPMACPowerKey: return true
        case kIOPMBatteryPowerKey, kIOPMUPSPowerKey: return false
        default: return nil
        }
    }

    /// True on a laptop (the Mac has a built-in battery), false on a desktop.
    static func hasBattery() -> Bool {
        let snapshot = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        let sources = IOPSCopyPowerSourcesList(snapshot).takeRetainedValue() as [CFTypeRef]
        return sources.contains { source in
            let info = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue() as? [String: Any]
            return info?[kIOPSTypeKey] as? String == kIOPSInternalBatteryType
        }
    }

    /// When the Mac last switched from the charger to its battery, from macOS's power log
    /// (`pmset -g log`). Used by the checkup when the background watcher wasn't running.
    static func lastSwitchToBattery() async -> Date? {
        let text = await Shell.run("/bin/sh", ["-c", "/usr/bin/pmset -g log | /usr/bin/grep -E 'Using (AC|Batt)' | /usr/bin/tail -n 200"],
                                   timeout: 10).text
        return parseLastSwitchToBattery(text)
    }

    /// Finds the moment "Using AC" last turned into "Using Batt". Pure, unit-tested.
    static func parseLastSwitchToBattery(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        var previousAC: Bool?
        var switchedAt: Date?
        for line in text.split(separator: "\n") {
            let onAC: Bool
            if line.contains("Using AC") { onAC = true } else if line.contains("Using Batt") { onAC = false } else { continue }
            if previousAC == true, !onAC, let date = formatter.date(from: String(line.prefix(25))) { switchedAt = date }
            if onAC { switchedAt = nil }
            previousAC = onAC
        }
        return switchedAt
    }
}

/// One background observation for outside-cause detection (taken with each unstable-connection check).
struct OutsideSample: Equatable {
    var date: Date
    /// nil when macOS doesn't report a power source.
    var onAC: Bool?
    /// The network port the Mac was using (e.g. en0 or en5).
    var link: String?
    var wired: Bool
    /// The port still exists (a cable port disappears when a dock is unplugged).
    var linkPresent: Bool
    /// The port has a live link (cable signal, or Wi‑Fi joined).
    var linkUp: Bool
    var routerOK: Bool?

    var networkDown: Bool { !linkUp || routerOK == false }
}

/// Decides which outside causes to notify about: once when one starts, once when it's over. A cause of
/// the same kind that starts again within `quietPeriod` of the last time it was seen is the same outage
/// coming and going, so it isn't announced again. Pure, unit-tested.
struct OutsideAnnouncer {
    /// How long after an outage was last seen a new one of the same kind still counts as the same one.
    static let quietPeriod: TimeInterval = 15 * 60

    /// The cause the user was last told about (updated silently while the same outage continues).
    private(set) var current: OutsideCause?
    /// When an ongoing cause of `current`'s kind was last seen.
    private var lastSeen: Date?
    private var endSent = false

    /// Takes the latest cause and returns the one to notify about now, if any (its `restored` says
    /// whether it's the "it's back" message).
    mutating func next(_ cause: OutsideCause?, now: Date) -> OutsideCause? {
        guard let cause else { return nil }
        let same = current.map { previous in
            previous.kind == cause.kind
                && (previous.since == cause.since || lastSeen.map { now.timeIntervalSince($0) < Self.quietPeriod } ?? false)
        } ?? false
        if cause.restored == nil { lastSeen = now }
        guard same else {
            // A cause that's already over and was never announced isn't worth a notification.
            guard cause.restored == nil else { return nil }
            current = cause
            endSent = false
            return cause
        }
        current = cause
        if cause.restored != nil, !endSent {
            endSent = true
            return cause
        }
        return nil
    }
}

/// Decides from recent observations whether an outside cause explains a drop. Pure, unit-tested.
enum OutsideCauseDetector {
    /// How far apart the charger and the network may fail and still count as one power cut.
    static let powerCutWindow: TimeInterval = 90
    /// How long the router or link must stay down before blaming the equipment.
    static let equipmentMinimum: TimeInterval = 30
    /// Causes older than this are no longer reported.
    static let memory: TimeInterval = 30 * 60

    /// The most recent outside cause in the last 30 minutes, or nil when the timing doesn't point to one.
    static func cause(_ samples: [OutsideSample], now: Date) -> OutsideCause? {
        let recent = samples.filter { now.timeIntervalSince($0.date) <= memory }
        guard recent.count >= 2 else { return nil }

        // The last moment the network went from working to down, and when it came back.
        var dropIndex: Int?
        for i in 1..<recent.count where !recent[i - 1].networkDown && recent[i].networkDown { dropIndex = i }
        if let drop = dropIndex {
            let dropDate = recent[drop].date
            let restored = recent[drop...].first { !$0.networkDown }?.date
            let downFor = (restored ?? now).timeIntervalSince(dropDate)

            // Power cut: the charger stopped at about the same time, and the port didn't disappear
            // (a disappearing port means a dock was unplugged, which also cuts the charger).
            let acLoss = (1..<recent.count).last { recent[$0 - 1].onAC == true && recent[$0].onAC == false }
            if let acLoss, abs(recent[acLoss].date.timeIntervalSince(dropDate)) <= powerCutWindow {
                let window = recent.filter { abs($0.date.timeIntervalSince(dropDate)) <= powerCutWindow }
                if window.allSatisfy(\.linkPresent) {
                    return .powerCut(since: min(recent[acLoss].date, dropDate), restored: restored)
                }
            }

            // Network equipment: the cable lost its signal while still plugged in, or Wi‑Fi stayed
            // joined while the router stopped answering. (Wi‑Fi dropping on its own isn't counted:
            // that's usually distance or the Mac moving.)
            let sample = recent[drop]
            let equipment = sample.wired ? (sample.linkPresent && !sample.linkUp) : (sample.linkUp && sample.routerOK == false)
            if equipment, downFor >= equipmentMinimum {
                return .networkEquipment(since: dropDate, wired: sample.wired, restored: restored)
            }
        }

        return nil
    }

    // MARK: - Wording

    /// A time like "10:42 AM", in the user's own format.
    static func timeText(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .shortened)
    }

    /// Plain-language problem card for a cause.
    static func issue(for cause: OutsideCause) -> Issue {
        let back = cause.restored.map { " It came back at \(timeText($0))." } ?? ""
        switch cause {
        case .powerCut(let since, _):
            return Issue(id: "outside-power", severity: cause.restored == nil ? .problem : .warning, topic: .outside,
                         title: cause.restored == nil ? "Looks like a power cut" : "There was a power cut",
                         explanation: "Your charger and the network both stopped at \(timeText(since)), so the Wi‑Fi probably lost power too.\(back) Your Mac is fine. The problem is the power to the Wi‑Fi.",
                         steps: ["Check if the lights around you are off too.",
                                 "Wait for the power to come back. The Wi‑Fi takes about 5 minutes to start again.",
                                 "Need to work now? Use your phone's hotspot.",
                                 "Only your desk lost power? Check the charger is plugged in and switched on."],
                         technical: "Charger (AC) lost and network dropped within \(Int(OutsideCauseDetector.powerCutWindow)) s, starting \(since.formatted())")
        case .networkEquipment(let since, let wired, _):
            return Issue(id: "outside-equipment", severity: cause.restored == nil ? .problem : .warning, topic: .outside,
                         title: cause.restored == nil ? "The network equipment seems to be off or restarting" : "The network equipment went down for a while",
                         explanation: (wired
                            ? "Your cable is still plugged in, but the network stopped at \(timeText(since)). The equipment at the other end is off or restarting."
                            : "Your Mac is still on the Wi‑Fi, but the network stopped answering at \(timeText(since)). The equipment is off or restarting.") + "\(back) Your Mac is fine. The problem is the router or the network equipment.",
                         steps: ["Check if people near you are offline too.",
                                 "Wait a few minutes. It usually comes back by itself.",
                                 "Check your router's lights are on.",
                                 "Need to work now? Use your phone's hotspot."],
                         technical: "\(wired ? "Cable carrier lost with the port still present" : "Router unanswered while Wi‑Fi stayed joined") from \(since.formatted())")
        }
    }

    /// Notification wording for a newly found cause, and for its end.
    static func message(_ cause: OutsideCause) -> (title: String, body: String) {
        if let restored = cause.restored {
            switch cause {
            case .powerCut: return ("The network is back after the power cut", "Everything got through again at \(timeText(restored)).")
            case .networkEquipment: return ("The network equipment is back", "Your connection came back at \(timeText(restored)).")
            }
        }
        switch cause {
        case .powerCut(let since, _):
            return ("Looks like a power cut", "Your charger and the network went off at the same moment (\(timeText(since))). Your Mac is fine.")
        case .networkEquipment(let since, let wired, _):
            return ("The network equipment seems to be off", (wired ? "The cable lost its signal" : "The router stopped answering") + " at \(timeText(since)). Your Mac is fine. The problem is the router or the network equipment.")
        }
    }
}

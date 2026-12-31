import Foundation
import IOKit
import IOKit.ps

/// Battery and sleep, for laptops (part of the hardware scan): apps keeping the Mac awake (`pmset -g assertions`),
/// the battery draining while the Mac was asleep (`pmset -g log`), the battery's condition, and a plain word on
/// "charging paused", which is the charge limit working, not a fault, and a charger or dock that gives the Mac
/// fewer watts than it needs (`chargerIssue`). Entirely offline.
enum Power {
    /// One app holding off sleep, and for how long.
    struct Blocker: Equatable {
        let pid: Int32
        let process: String
        let kind: String
        let seconds: Int
        /// The app the assertion was made for (coreaudiod and friends hold some on an app's behalf).
        var forPID: Int32?
    }

    /// The last time the Mac slept on battery: how long, the charge before and after, and how often it woke up.
    struct SleepSession: Equatable {
        let start: Date
        let end: Date
        let chargeBefore: Int
        let chargeAfter: Int
        let darkWakes: Int
        var hours: Double { end.timeIntervalSince(start) / 3600 }
        var drop: Int { chargeBefore - chargeAfter }
    }

    struct Battery: Equatable {
        var percent: Int
        var onPower: Bool
        /// On power but not charging, below full: the charge limit or Optimized Charging holding it.
        var paused: Bool
        var condition: String?
    }

    /// Kinds of assertion that keep the whole Mac awake (not just the screen).
    static let keepsAwake: Set<String> = ["PreventUserIdleSystemSleep", "PreventSystemSleep", "NoIdleSleepAssertion"]

    /// Reads sleep blockers, the battery and the sleep log (laptops only), then evaluates them.
    static func check() async -> (issues: [Issue], healthy: [HealthItem]) {
        guard PowerSource.hasBattery() else { return ([], []) }
        async let assertions = Shell.run("/usr/bin/pmset", ["-g", "assertions"], timeout: 5).text
        async let batt = Shell.run("/usr/bin/pmset", ["-g", "batt"], timeout: 5).text
        async let log = Shell.run("/usr/bin/pmset", ["-g", "log"], timeout: 15).text
        async let profile = Shell.run("/usr/sbin/system_profiler", ["SPPowerDataType"], timeout: 10).text
        async let charger = readCharger()
        var battery = parseBattery(await batt)
        battery?.condition = parseCondition(await profile)

        // Name each app keeping the Mac awake, skipping macOS itself, call apps (calls should keep it awake) and Netfix.
        let blockers = parseAssertions(await assertions)
        var apps: [(owner: MacHealth.Owner, seconds: Int)] = []
        for blocker in blockers where keepsAwake.contains(blocker.kind) {
            let pid = blocker.forPID ?? blocker.pid
            guard pid != ProcessInfo.processInfo.processIdentifier,
                  let path = await processPath(pid), path.contains(".app/") else { continue }
            let owner = MacHealth.owner(forPath: path)
            guard Calls.callApp(owner.key) == nil, !apps.contains(where: { $0.owner.key == owner.key }) else { continue }
            apps.append((owner, blocker.seconds))
        }
        let session = lastSleepOnBattery(await log)
        var result = evaluate(battery: battery, awake: apps.map { ($0.owner.name, $0.owner.quitBundleID, $0.seconds) }, sleep: session)
        let need = neededWatts(product: productName(), chip: Dock.sysctl("machdep.cpu.brand_string"))
        if let charger = await charger {
            if let issue = chargerIssue(charger, need: need) {
                result.issues.insert(issue, at: 0)
                result.healthy = []
            } else if let watts = charger.watts {
                result.healthy = result.healthy.map { HealthItem(topic: $0.topic, detail: $0.detail + " · \(watts) W charger") }
            }
        }
        return result
    }

    // MARK: - Charger and dock wattage

    /// What's powering the Mac: a charger, or a dock passing power through its cable.
    struct Charger: Equatable {
        /// The power it offers, in watts; nil when macOS doesn't say.
        var watts: Int?
        /// e.g. "96W USB-C Power Adapter" (docks usually give no name).
        var name: String?
        var manufacturer: String?
        /// The dock plugged in, when the power isn't from an Apple charger, so it most likely comes through the dock.
        var dock: String?
        /// The battery went down while plugged in, on two readings 2 seconds apart.
        var draining = false
    }

    /// Battery current (mA) below this, while plugged in, means the charger can't keep up.
    static let drainLimit = 200

    /// The charger or dock powering the Mac, from IOKit (`IOPSCopyExternalPowerAdapterDetails`); nil on battery.
    static func readCharger() async -> Charger? {
        guard PowerSource.onAC() == true else { return nil }
        let details = IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any] ?? [:]
        var charger = Charger(watts: (details[kIOPSPowerAdapterWattsKey] as? Int).flatMap { $0 > 0 ? $0 : nil },
                              name: details["Name"] as? String, manufacturer: details["Manufacturer"] as? String)
        if let first = batteryCurrent(), first < -drainLimit {
            try? await Task.sleep(for: .seconds(2))
            charger.draining = PowerSource.onAC() == true && (batteryCurrent() ?? 0) < -drainLimit
        }
        if charger.manufacturer?.localizedCaseInsensitiveContains("Apple") != true {
            let usb = await Shell.run("/usr/sbin/ioreg", ["-p", "IOUSB", "-l", "-w0"], timeout: 5).text
            charger.dock = Dock.find(in: Dock.parseUSBTree(usb))?.name
        }
        return charger
    }

    /// The built-in battery's current in mA (negative while it runs down), from IOKit.
    static func batteryCurrent() -> Int? {
        let snapshot = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        for source in IOPSCopyPowerSourcesList(snapshot).takeRetainedValue() as [CFTypeRef] {
            guard let info = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue() as? [String: Any],
                  info[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else { continue }
            return info[kIOPSCurrentKey] as? Int
        }
        return nil
    }

    /// The Mac's name as Apple sells it, e.g. "MacBook Pro (14-inch, Nov 2023)" (IORegistry `product-name`);
    /// older Macs without it fall back to `hw.model`, e.g. "MacBookPro16,1".
    static func productName() -> String {
        let entry = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/product")
        defer { if entry != 0 { IOObjectRelease(entry) } }
        if entry != 0, let data = IORegistryEntryCreateCFProperty(entry, "product-name" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Data, let name = String(data: data, encoding: .utf8) {
            return name.trimmingCharacters(in: CharacterSet(charactersIn: "\0").union(.whitespaces))
        }
        return Dock.sysctl("hw.model")
    }

    /// The fewest watts this kind of Mac should get before its charger counts as too weak, and what Apple's own
    /// charger for it gives (`recommended`). MacBook Air: 30 W (Apple's: 30–35 W). 13- and 14-inch MacBook Pro:
    /// 60 W (Apple's: 61–70 W), or 90 W with a Max chip (96 W). 16-inch MacBook Pro: 90 W (96–140 W).
    /// nil for other Macs. Pure, unit-tested.
    static func neededWatts(product: String, chip: String) -> (minimum: Int, recommended: Int)? {
        let compact = product.replacingOccurrences(of: " ", with: "")
        if compact.hasPrefix("MacBookAir") { return (30, product.contains("15-inch") ? 35 : 30) }
        guard compact.hasPrefix("MacBookPro") else { return nil }
        if product.contains("16-inch") { return (90, 140) }
        if chip.contains("Max") { return (90, 96) }
        return (60, 70)
    }

    /// A charger or dock too weak for this Mac. A problem when the battery runs down while plugged in; a warning
    /// when it gives fewer watts than `need.minimum` (the Mac charges slowly and may run down under heavy work).
    /// Steps only: nothing on the Mac can make a charger stronger. Pure, unit-tested.
    static func chargerIssue(_ charger: Charger, need: (minimum: Int, recommended: Int)?) -> Issue? {
        let weak = charger.watts.map { watts in need.map { watts < $0.minimum } ?? false } ?? false
        guard charger.draining || weak else { return nil }
        let gives = charger.watts.map { "It gives \($0) W" } ?? "It doesn't give enough power"
        let wants = need.map { " Your Mac needs about \($0.recommended) W." } ?? ""
        let ask = "Need a stronger charger? \(Support.contactStep)" + (need.map { " Ask for one of \($0.recommended) W or more." } ?? "")
        let technical = "Adapter: \(charger.watts.map { "\($0) W" } ?? "watts unknown")"
            + (charger.name.map { ", \($0)" } ?? "") + (charger.manufacturer.map { " (\($0))" } ?? "")
            + (charger.dock.map { "; dock: \($0)" } ?? "")
            + "; battery running down while plugged in: \(charger.draining ? "yes" : "no")"
            + (need.map { "; this Mac: at least \($0.minimum) W, Apple's charger \($0.recommended) W" } ?? "")
        if let dock = charger.dock {
            return Issue(id: "chargerWeak", severity: charger.draining ? .problem : .warning, topic: .battery,
                         title: "Your dock isn't giving your Mac enough power",
                         explanation: "Your Mac gets its power through \(dock). \(gives).\(wants) "
                            + (charger.draining ? "So your battery is going down even though it's plugged in." : "So it charges slowly and can run down during heavy work."),
                         steps: ["Plug your Mac's own charger straight into your Mac.",
                                 "Keep the dock plugged in too. Your Mac takes power from whichever gives more.",
                                 ask],
                         technical: technical)
        }
        return Issue(id: "chargerWeak", severity: charger.draining ? .problem : .warning, topic: .battery,
                     title: "Your charger isn't strong enough for your Mac",
                     explanation: "\(gives).\(wants) "
                        + (charger.draining ? "So your battery is going down even though it's plugged in." : "So your Mac charges slowly and can run down during heavy work."),
                     steps: ["Use the charger that came with your Mac.",
                             "Or check the number with a W on the charger. Pick one with a bigger number.",
                             "Phone and tablet chargers are too weak for a Mac.",
                             ask],
                     technical: technical)
    }

    /// Long sleep blockers (an hour on battery, three on power), overnight drain, and the battery's condition.
    static func evaluate(battery: Battery?, awake: [(name: String, bundleID: String?, seconds: Int)],
                         sleep: SleepSession?) -> (issues: [Issue], healthy: [HealthItem]) {
        guard let battery else { return ([], []) }
        var issues: [Issue] = []
        let limit = battery.onPower ? 3 * 3600 : 3600
        for app in awake where app.seconds >= limit {
            let hours = app.seconds / 3600
            issues.append(Issue(id: "keepsAwake-\(app.name)", severity: .warning, topic: .battery,
                                title: "\(app.name) is keeping your Mac awake",
                                explanation: "It has stopped your Mac from sleeping for \(hours == 1 ? "an hour" : "\(hours) hours")\(battery.onPower ? "" : ", which drains the battery").",
                                fixes: app.bundleID.map { [.quitApp(name: app.name, bundleID: $0)] } ?? [],
                                steps: ["Finish what \(app.name) is doing, like a download or video.", "Then quit it, or click Quit \(app.name)."],
                                technical: "pmset -g assertions: held \(app.seconds / 60) min"))
        }
        if let sleep, sleep.hours >= 4, sleep.drop >= 10, Double(sleep.drop) / sleep.hours >= 1.5 {
            issues.append(Issue(id: "sleepDrain", severity: .warning, topic: .battery,
                                title: "Your battery drained \(sleep.drop)% while your Mac was asleep",
                                explanation: "It woke up \(sleep.darkWakes) times in \(Int(sleep.hours.rounded())) hours to check for mail, updates and network activity. Each wake-up uses battery.",
                                fixes: [.open(.batterySettings)],
                                steps: ["Click Open Battery settings, then Options.",
                                        "Set “Wake for network access” to “Only on Power Adapter”.",
                                        "Unplug USB drives and docks before you close the lid."],
                                technical: "pmset -g log: \(sleep.chargeBefore)% → \(sleep.chargeAfter)%, \(sleep.darkWakes) DarkWakes"))
        }
        if let condition = battery.condition, condition.lowercased() != "normal" {
            issues.append(Issue(id: "batteryService", severity: .warning, topic: .battery,
                                title: "Your battery needs servicing",
                                explanation: "macOS says the battery holds much less charge than when it was new, so it runs down quickly.",
                                steps: [Support.contactStep],
                                technical: "Battery condition: \(condition)"))
        }
        guard issues.isEmpty else { return (issues, []) }
        let state = battery.paused ? "charging paused to protect the battery (normal)"
            : battery.onPower ? (battery.percent >= 100 ? "charged" : "charging") : "on battery"
        return ([], [HealthItem(topic: .battery, detail: "\(battery.percent)%, \(state)")])
    }

    // MARK: - Parsers

    /// `pmset -g assertions`, "Listed by owning process": each assertion's process, kind and age.
    static func parseAssertions(_ text: String) -> [Blocker] {
        var blockers: [Blocker] = []
        for line in text.split(separator: "\n").map(String.init) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("pid "), let open = trimmed.firstIndex(of: "("), let close = trimmed.firstIndex(of: ")"),
               let pid = Int32(trimmed[trimmed.index(trimmed.startIndex, offsetBy: 4)..<open]) {
                let rest = Array(trimmed[trimmed.index(after: close)...].split(separator: " ").drop { $0 == ":" })
                // rest: "[0x…]", "00:14:16", "Kind", "named:", …
                guard rest.count >= 3 else { continue }
                let parts = rest[1].split(separator: ":").compactMap { Int($0) }
                let seconds = parts.count == 3 ? parts[0] * 3600 + parts[1] * 60 + parts[2] : 0
                blockers.append(Blocker(pid: pid, process: String(trimmed[trimmed.index(after: open)..<close]),
                                        kind: String(rest[2]), seconds: seconds))
            } else if trimmed.hasPrefix("Created for PID:"), let pid = Int32(trimmed.dropFirst(16).trimmingCharacters(in: CharacterSet(charactersIn: " ."))),
                      !blockers.isEmpty {
                blockers[blockers.count - 1].forPID = pid
            }
        }
        return blockers
    }

    /// `pmset -g batt`: charge, on power or not, and "not charging" below full (the charge limit doing its job).
    static func parseBattery(_ text: String) -> Battery? {
        guard let line = text.split(separator: "\n").first(where: { $0.contains("InternalBattery") }),
              let percentEnd = line.firstIndex(of: "%") else { return nil }
        let digits = line[..<percentEnd].reversed().prefix { $0.isNumber }
        guard let percent = Int(String(digits.reversed())) else { return nil }
        let onPower = text.contains("'AC Power'")
        return Battery(percent: percent, onPower: onPower,
                       paused: onPower && percent < 100 && (line.contains("not charging") || line.contains("on hold")))
    }

    /// "Condition: Normal" (or "Service Recommended") from `system_profiler SPPowerDataType`.
    static func parseCondition(_ text: String) -> String? {
        text.split(separator: "\n").first { $0.contains("Condition:") }
            .map { $0.split(separator: ":", maxSplits: 1).last!.trimmingCharacters(in: .whitespaces) }
    }

    /// The most recent sleep on battery that ended with the user waking the Mac, from `pmset -g log`.
    static func lastSleepOnBattery(_ log: String) -> SleepSession? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        func charge(_ line: Substring) -> Int? {
            guard line.range(of: "Using B", options: .caseInsensitive) != nil, let r = line.range(of: "Charge:") else { return nil }
            return Int(line[r.upperBound...].prefix { $0.isNumber })
        }
        var start: (date: Date, charge: Int)?
        var wakes = 0
        var last: SleepSession?
        // Only the end of the log matters; it can be several megabytes.
        for line in log.split(separator: "\n").suffix(4000) {
            guard line.count > 26, let date = formatter.date(from: String(line.prefix(25))) else { continue }
            let event = line.dropFirst(26).prefix(20).trimmingCharacters(in: .whitespaces)
            switch event {
            case "Sleep":
                if start == nil, let c = charge(line) { start = (date, c); wakes = 0 }
            case "DarkWake":
                if start != nil { wakes += 1 }
            case "Wake":
                if let s = start, let c = charge(line) {
                    last = SleepSession(start: s.date, end: date, chargeBefore: s.charge, chargeAfter: c, darkWakes: wakes)
                }
                start = nil
            default:
                break
            }
        }
        return last
    }

    /// The executable path of a process, from `ps`.
    private static func processPath(_ pid: Int32) async -> String? {
        let text = await Shell.run("/bin/ps", ["-o", "comm=", "-p", String(pid)], timeout: 5).text
        let path = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : path
    }
}

import Foundation

/// The docking station (e.g. Example DS100) and what's plugged into it: monitors, USB devices such as
/// webcams, its sound and its wired network port. Notices monitors that have gone from the dock (fewer than
/// Netfix saw on it before, or none at all on a DisplayLink dock) and asks whether they were unplugged on purpose
/// before treating it as a problem; also flags a dock connected at
/// USB 2 speed, too slow for its monitors and network, and a dock short of power (`powerIssue`). Entirely offline.
///
/// macOS lists the dock's USB hub ports, but not which of them are sockets on the outside and which are
/// wired to parts inside it, so free ports aren't counted.
enum Dock {
    /// One entry of the USB tree (`ioreg -p IOUSB -l -w0`).
    struct USBNode: Hashable {
        let name: String
        var depth = 0
        var vendor = 0
        var serial = ""
        /// Bits per second the link runs at, e.g. 480000000 for USB 2.
        var speed: Int64 = 0
        /// Index of the node it's plugged into, nil for one plugged into the Mac.
        var parent: Int?
    }

    struct Info: Equatable {
        let name: String
        /// Tells this dock apart from others of the same model: its DisplayLink chip's serial number.
        var id = ""
        var hasDisplayLink = false
        /// Fastest link between the Mac and the dock, in bits per second.
        var speed: Int64 = 0
        /// Things plugged into the dock's USB ports, e.g. "Logitech Webcam C925e".
        var devices: [String] = []
        var monitors: [String] = []
        var hasSound = false
        /// nil when the dock has no network port; true when a cable is plugged in and working.
        var networkConnected: Bool?
        var networkInterface: String?

        var technical: String {
            "\(name), linked at \(Dock.speedText(speed)); USB devices: \(devices.isEmpty ? "none" : devices.joined(separator: ", "))"
                + "; monitors: \(monitors.isEmpty ? "none" : monitors.joined(separator: ", "))"
                + (networkInterface.map { "; network port \($0): \(networkConnected == true ? "active" : "inactive")" } ?? "")
                + (hasSound ? "; sound: yes" : "")
        }
    }

    /// How many monitors Netfix expects on one dock, and when it last saw that many. It goes up as monitors are
    /// added, and down when the user says they unplugged one on purpose (or after a week).
    struct Seen: Equatable {
        var monitors: Int
        var date: Date
    }

    /// After this long without seeing that many monitors, the lower number counts as normal (a monitor was taken away).
    static let forgetAfter: TimeInterval = 7 * 86_400

    /// Finds the dock in the USB tree and fills in what's plugged into it. `checkMonitors` is false when a
    /// DisplayLink problem already explains missing monitors. `monitorDropouts` names the dock's monitors that keep
    /// cutting out (`DisplayWatch`), a sign the dock may be short of power.
    static func check(usbTree: String, screens: [Displays.Screen], checkMonitors: Bool,
                      monitorDropouts: [String] = []) async -> (issues: [Issue], healthy: [HealthItem]) {
        guard var dock = find(in: parseUSBTree(usbTree)) else { return ([], []) }
        async let overCurrent = recentOverCurrent()
        dock.monitors = screens.filter(\.viaDock).map(\.name)
        dock.hasSound = (Calls.devices(input: false) + Calls.devices(input: true)).contains { sameModel($0.name, as: dock.name) }
        if let port = parseHardwarePorts(await Shell.run("/usr/sbin/networksetup", ["-listallhardwareports"], timeout: 5).text)
            .first(where: { sameModel($0.name, as: dock.name) }) {
            dock.networkInterface = port.device
            dock.networkConnected = await Shell.run("/sbin/ifconfig", [port.device], timeout: 5).text.contains("status: active")
        }
        var missing: Issue?
        if checkMonitors {
            let before = seen(dock.id)
            let now = Date()
            missing = missingMonitorsIssue(dock, before: before, now: now)
            remember(dock.id, update(before, monitors: dock.monitors.count, now: now))
        }
        var oneMonitor: Issue?
        if !onlyOneMonitor(dock.id) {
            let chip = sysctl("machdep.cpu.brand_string")
            oneMonitor = oneMonitorIssue(dock, directMonitors: screens.filter { !$0.builtIn && !$0.viaDock }.count,
                                         chip: chip, limit: externalLimit(chip: chip, model: sysctl("hw.model")))
        }
        let power = powerIssue(dock, overCurrent: await overCurrent, monitorDropouts: monitorDropouts, monitorsMissing: missing != nil)
        let result = evaluate(dock)
        return ((power.map { [$0] } ?? []) + (missing.map { [$0] } ?? []) + (oneMonitor.map { [$0] } ?? []) + result.issues, result.healthy)
    }

    // MARK: - Power

    static let powerIssueID = "dockPower"

    /// Docks whose own power adapter is known not to run everything plugged into them reliably: monitors go dark or
    /// cut out, USB devices drop off. Matched against the dock's name, e.g. "Kensington SD4750P".
    static let underpoweredModels = ["SD4750"]

    /// Whether this dock is one of the `underpoweredModels`.
    static func isUnderpowered(_ name: String) -> Bool {
        underpoweredModels.contains { name.localizedCaseInsensitiveContains($0) }
    }

    /// macOS can't measure a dock's power supply, so Netfix goes by the signs:
    /// - macOS switched off a USB port because a device needed more power than it could get (`overCurrent`, from the
    ///   kernel log): a problem on any dock.
    /// - On a dock model known to run short of power (`underpoweredModels`): its monitors cutting out, or fewer
    ///   monitors than it had earlier.
    /// No one-click fix: it's the dock's hardware, so the steps lighten its load and end with a newer dock.
    static func powerIssue(_ dock: Info, overCurrent: Int, monitorDropouts: [String], monitorsMissing: Bool) -> Issue? {
        let weak = isUnderpowered(dock.name)
        guard overCurrent > 0 || (weak && (!monitorDropouts.isEmpty || monitorsMissing)) else { return nil }
        var signs: [String] = []
        if !monitorDropouts.isEmpty {
            signs.append(monitorDropouts.count == 1 ? "\(monitorDropouts[0]) keeps cutting out" : "your monitors keep cutting out")
        } else if monitorsMissing && weak {
            signs.append("a monitor stopped showing up")
        }
        if overCurrent > 0 {
            signs.append("your Mac switched off a USB port \(overCurrent == 1 ? "once" : "\(overCurrent) times") in the last 30 minutes because a device needed more power than it could get")
        }
        let because = ListFormatter.localizedString(byJoining: signs)
        let explanation = weak
            ? "\(dock.name) is an older dock whose power adapter can't always run everything plugged into it. That's likely why \(because)."
            : "\(because.prefix(1).uppercased() + because.dropFirst()). Devices on \(dock.name) can stop working, and its monitors can go dark."
        let help = "Still happening? You may need a newer dock. \(Support.contactStep)"
        return Issue(id: powerIssueID, severity: .problem, topic: .dock,
                     title: weak ? "Your dock isn't getting enough power" : "Something on your dock needs too much power",
                     explanation: explanation,
                     steps: ["Push the dock's power cable firmly into the dock.",
                             "Check the dock is using the power adapter that came with it.",
                             "Unplug anything you don't need from the dock, like a phone charging from it.",
                             "Plug your webcam or other USB devices into your Mac instead, if it has a free port.",
                             weak ? help : "Still not working? " + help],
                     technical: dock.technical
                        + "; USB over-current events in the kernel log (last 30 min): \(overCurrent)"
                        + (monitorDropouts.isEmpty ? "" : "; monitors on the dock cutting out: \(monitorDropouts.joined(separator: ", "))")
                        + (monitorsMissing ? "; fewer monitors than seen on this dock before" : "")
                        + (weak ? "; model known to be underpowered (\(underpoweredModels.joined(separator: ", ")))" : ""))
    }

    /// How many times in the last 30 minutes macOS logged a USB over-current (a device drawing more power than the
    /// port, or the dock behind it, can give; macOS switches that port off and shows "USB Accessories Disabled").
    static func recentOverCurrent() async -> Int {
        let out = await Shell.run("/usr/bin/log", ["show", "--last", "30m", "--style", "compact", "--predicate",
                                                   "process == \"kernel\" AND (eventMessage CONTAINS[c] \"overcurrent\" OR eventMessage CONTAINS[c] \"over-current\" OR eventMessage CONTAINS[c] \"over current\")"],
                                  timeout: 15)
        return countOverCurrent(out.text)
    }

    /// Counts over-current lines in `log show` output (the header line is skipped). Pure, unit-tested.
    static func countOverCurrent(_ text: String) -> Int {
        text.split(separator: "\n").filter { line in
            ["overcurrent", "over-current", "over current"].contains { line.localizedCaseInsensitiveContains($0) }
                && !line.contains("log run noninteractively")
        }.count
    }

    /// A text value from `sysctl`, e.g. "Apple M3" for machdep.cpu.brand_string.
    static func sysctl(_ name: String) -> String {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &bytes, &size, nil, 0) == 0 else { return "" }
        return String(cString: bytes)
    }

    /// What to remember after seeing `monitors` on the dock: a new high, or a lower number once the old one is stale.
    static func update(_ before: Seen?, monitors: Int, now: Date) -> Seen? {
        guard let before, before.monitors > monitors, now.timeIntervalSince(before.date) < forgetAfter else {
            return monitors > 0 ? Seen(monitors: monitors, date: now) : before
        }
        return before
    }

    /// Fewer monitors on the dock than Netfix saw on it in the last week, or none at all on a DisplayLink dock it
    /// knows nothing about. The user may have unplugged them on purpose, so it asks first ("Did you unplug a
    /// monitor?"): **Yes, I unplugged it** lowers the number Netfix expects; otherwise Restart DisplayLink and the steps.
    static func missingMonitorsIssue(_ dock: Info, before: Seen?, now: Date) -> Issue? {
        let current = dock.monitors.count
        var expected = 0
        var sure = true
        if let before, before.monitors > current, now.timeIntervalSince(before.date) < forgetAfter {
            expected = before.monitors
        } else if current == 0, dock.hasDisplayLink, before == nil {
            expected = 1
            sure = false
        }
        guard expected > current else { return nil }
        let gone = expected - current
        let title = !sure ? "Do you have monitors plugged into your dock?"
            : gone == 1 ? "Did you unplug a monitor from your dock?" : "Did you unplug \(gone) monitors from your dock?"
        let now = current == 0 ? "no monitors" : current == 1 ? "1 monitor" : "\(current) monitors"
        let explanation = sure
            ? "Earlier, \(expected) monitors were working on \(dock.name). Now your Mac sees \(now). If you didn't unplug \(gone == 1 ? "it" : "them"), \(gone == 1 ? "its" : "a") cable has probably lost its connection: click Restart DisplayLink or try the steps."
            : "Your Mac sees no monitors on \(dock.name). If some are plugged in, a cable has probably lost its connection: click Restart DisplayLink or try the steps."
        return Issue(id: "dockMonitorMissing", severity: .warning, topic: .displays, title: title,
                     explanation: explanation,
                     fixes: [.monitorsUnpluggedOnPurpose(dock: dock.id, monitors: current, none: !sure)] + (dock.hasDisplayLink ? [.restartDisplayLink] : [])
                        + (dock.hasDisplayLink && current == 0 ? [.open(.screenRecordingPrivacy)] : []),
                     steps: ["Check the monitor is on. Its power light should be lit.",
                             "On the monitor, press the button labeled Input or Source.",
                             "Pick HDMI. If the screen stays dark, try the other choices one at a time.",
                             "Unplug the monitor's cable from the dock.",
                             "Wait 10 seconds, then plug it back in.",
                             "Still dark? Unplug the dock's cable from your Mac.",
                             "Wait 10 seconds, then plug it back in.",
                             ] + (dock.hasDisplayLink && current == 0
                                  ? ["None at all? Click Open Privacy settings, then Screen & System Audio Recording, and turn on DisplayLink Manager."] : [])
                             + [Support.stillNotWorking],
                     technical: dock.technical + (before.map { "; most monitors seen on this dock: \($0.monitors), \($0.date.formatted())" } ?? "")
                        + "; DisplayLink Manager shows “No DisplayLink monitors connected” for a monitor it can't see")
    }

    private static let seenKey = "dockMonitorsSeen"

    // MARK: - Docks that can't run two monitors

    /// How many external monitors a Mac can run by itself (without DisplayLink), when it's fewer than two.
    /// Macs with the plain M1, M2 or M3 chip (not Pro, Max or Ultra) run one, except the Mac mini (two);
    /// the M3 MacBook Air runs two with its lid closed. Everything else runs two or more.
    static func externalLimit(chip: String, model: String) -> (monitors: Int, twoWithLidClosed: Bool)? {
        guard ["Apple M1", "Apple M2", "Apple M3"].contains(chip.trimmingCharacters(in: .whitespaces)),
              !["Macmini9,1", "Mac14,3"].contains(model) else { return nil }
        return (1, ["Mac15,12", "Mac15,13"].contains(model))
    }

    /// A dock without DisplayLink, and one monitor showing through the Mac's own video: the usual answer to
    /// "why won't my dock run two monitors?". Asked as a question, since most people with one monitor are fine.
    /// - The Mac itself runs only one extra monitor (`limit`).
    /// - Or the dock can't: without DisplayLink, most docks send a Mac only one picture (macOS doesn't split one
    ///   cable into two monitors, MST), so the second one stays dark or copies the first. Thunderbolt docks can.
    static func oneMonitorIssue(_ dock: Info, directMonitors: Int, chip: String, limit: (monitors: Int, twoWithLidClosed: Bool)?) -> Issue? {
        guard !dock.hasDisplayLink, directMonitors == 1 else { return nil }
        let answer = Fix.onlyOneMonitor(dock: dock.id)
        let help = "Need two monitors? You need a dock with DisplayLink. \(Support.contactStep)"
        if let limit {
            return Issue(id: "oneMonitorLimit", severity: .warning, topic: .displays,
                         title: "Your Mac can only use one monitor through this dock",
                         explanation: "Macs with the \(chip.replacingOccurrences(of: "Apple ", with: "")) chip can run only \(limit.monitors) extra monitor on their own. A second monitor on \(dock.name) stays dark or shows the same picture.",
                         fixes: [answer],
                         steps: [help] + (limit.twoWithLidClosed ? ["Or close your Mac's lid. With the lid closed, it can run two monitors."] : []),
                         technical: "Chip: \(chip); external monitors without DisplayLink: \(directMonitors); \(dock.technical)")
        }
        return Issue(id: "oneMonitorDock", severity: .warning, topic: .displays,
                     title: "Trying to use two monitors on this dock?",
                     explanation: "\(dock.name) has no DisplayLink, so it can probably send your Mac only one picture. A second monitor stays dark or shows the same picture. Thunderbolt docks are the exception.",
                     fixes: [answer],
                     steps: ["Plug the second monitor straight into your Mac instead.", help],
                     technical: "No DisplayLink chip; macOS doesn't support MST (one cable split into two monitors); \(dock.technical)")
    }

    private static let oneMonitorKey = "dockOneMonitorAnswered"

    /// The user said they only use one monitor with this dock.
    static func onlyOneMonitor(_ id: String) -> Bool {
        (UserDefaults.standard.stringArray(forKey: oneMonitorKey) ?? []).contains(id)
    }

    /// Remembers that the user only uses one monitor with this dock, so Netfix stops asking.
    static func rememberOnlyOneMonitor(_ id: String) {
        let ids = UserDefaults.standard.stringArray(forKey: oneMonitorKey) ?? []
        if !ids.contains(id) { UserDefaults.standard.set(ids + [id], forKey: oneMonitorKey) }
    }

    /// What Netfix remembers about this dock's monitors (in its own settings).
    static func seen(_ id: String) -> Seen? {
        guard let entry = UserDefaults.standard.dictionary(forKey: seenKey)?[id] as? [String: Any],
              let monitors = entry["monitors"] as? Int, let date = entry["date"] as? Date else { return nil }
        return Seen(monitors: monitors, date: date)
    }

    /// Saves what to remember about this dock's monitors; nil leaves it as it was.
    static func remember(_ id: String, _ value: Seen?) {
        guard let value else { return }
        var all = UserDefaults.standard.dictionary(forKey: seenKey) ?? [:]
        all[id] = ["monitors": value.monitors, "date": value.date]
        UserDefaults.standard.set(all, forKey: seenKey)
    }

    /// A dock on a slow link is a warning; otherwise a "looks good" line listing what's plugged into it.
    static func evaluate(_ dock: Info) -> (issues: [Issue], healthy: [HealthItem]) {
        if dock.speed > 0, dock.speed <= 480_000_000 {
            return ([Issue(id: "dockSlow", severity: .warning, topic: .dock,
                           title: "Your dock is connected at slow speed",
                           explanation: "\(dock.name) is running at old USB 2 speed, so its monitors, network and devices can be slow or flicker. Old USB 2 docks often run only one monitor.",
                           steps: ["Unplug the dock's cable from your Mac.",
                                   "Plug it into a different port on your Mac.",
                                   "Use the cable that came with the dock.",
                                   Support.stillNotWorking],
                           technical: dock.technical)], [])
        }
        return ([], [HealthItem(topic: .dock, detail: summary(dock))])
    }

    /// "Example DS100: HP 24mh (1), HP 24mh (2), Logitech Webcam C925e and sound; network port: no cable".
    static func summary(_ dock: Info) -> String {
        var inUse = dock.monitors + dock.devices
        if dock.hasSound { inUse.append("sound") }
        var text = dock.name + ": " + (inUse.isEmpty ? "nothing plugged in" : ListFormatter.localizedString(byJoining: inUse))
        if let connected = dock.networkConnected { text += connected ? "; network cable connected" : "; network port: no cable" }
        return text
    }

    // MARK: - Reading the Mac

    /// The dock: a device plugged into the Mac that has a DisplayLink chip inside, or calls itself a dock.
    /// Its USB 2 and USB 3 halves show up as two devices with the same name; they're one dock.
    static func find(in nodes: [USBNode]) -> Info? {
        func subtree(_ root: Int) -> [Int] {
            nodes.indices.filter { i in
                var p: Int? = i
                while let at = p { if at == root { return true }; p = nodes[at].parent }
                return false
            }
        }
        let topLevel = nodes.indices.filter { nodes[$0].parent == nil }
        // A dock: has a DisplayLink chip, calls itself a dock, or is a hub with a USB-C "billboard" inside,
        // the part that reports video (DisplayPort) support. A plain video adapter is a billboard on its own.
        guard let first = topLevel.first(where: { i in
            let inside = subtree(i)
            return nodes[i].name.localizedCaseInsensitiveContains("dock")
                || inside.contains { nodes[$0].vendor == Displays.displayLinkVendorID }
                || (inside.count > 1 && inside.contains { nodes[$0].name.localizedCaseInsensitiveContains("billboard") })
        }) else { return nil }
        let name = nodes[first].name
        let parts = topLevel.filter { nodes[$0].name == name }.flatMap(subtree)
        let chip = parts.first { nodes[$0].vendor == Displays.displayLinkVendorID }
        var devices: [String] = []
        for i in parts {
            let node = nodes[i]
            // The dock's own insides: hubs and chips named after it, its DisplayLink chip, the USB-C billboard.
            guard node.name != name, node.vendor != Displays.displayLinkVendorID,
                  !node.name.localizedCaseInsensitiveContains("billboard"), !devices.contains(node.name) else { continue }
            devices.append(node.name)
        }
        return Info(name: name, id: chip.map { nodes[$0].serial }.flatMap { $0.isEmpty ? nil : $0 } ?? name,
                    hasDisplayLink: chip != nil, speed: parts.map { nodes[$0].speed }.max() ?? 0, devices: devices)
    }

    /// The USB tree from `ioreg -p IOUSB -l -w0`: each device with how deep it is, its maker and its link speed.
    /// The USB controllers themselves are left out, so a device plugged into the Mac has no parent.
    static func parseUSBTree(_ text: String) -> [USBNode] {
        var nodes: [USBNode] = []
        var stack: [(column: Int, index: Int?)] = []
        for line in text.split(separator: "\n") {
            if let marker = line.range(of: "+-o ") {
                let column = line.distance(from: line.startIndex, to: marker.lowerBound)
                while let last = stack.last, last.column >= column { stack.removeLast() }
                let rest = line[marker.upperBound...]
                guard rest.contains("<class IOUSBHostDevice") || rest.contains("<class IOUSBDevice") else {
                    stack.append((column, nil))   // the root and the USB controllers
                    continue
                }
                let name = rest.split(separator: "@", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
                let parent = stack.last(where: { $0.index != nil })?.index
                nodes.append(USBNode(name: name, depth: stack.count, parent: parent))
                stack.append((column, nodes.count - 1))
            } else if let i = stack.last?.index, i == nodes.count - 1 {
                if let v = value(line, "idVendor") { nodes[i].vendor = Int(v) ?? 0 }
                if let v = value(line, "UsbLinkSpeed") { nodes[i].speed = Int64(v) ?? 0 }
                if let r = line.range(of: "\"USB Serial Number\" = \"") {
                    nodes[i].serial = String(line[r.upperBound...].prefix { $0 != "\"" })
                }
            }
        }
        return nodes
    }

    /// Hardware ports and their devices from `networksetup -listallhardwareports`.
    static func parseHardwarePorts(_ text: String) -> [(name: String, device: String)] {
        var ports: [(name: String, device: String)] = []
        var name: String?
        for line in text.split(separator: "\n") {
            if line.hasPrefix("Hardware Port: ") { name = String(line.dropFirst("Hardware Port: ".count)) }
            else if line.hasPrefix("Device: "), let n = name { ports.append((n, String(line.dropFirst("Device: ".count)))); name = nil }
        }
        return ports
    }

    /// Whether a device name belongs to the dock: the dock's name, or its model number (a word with a digit,
    /// e.g. "DS100 Audio" for "Example DS100").
    static func sameModel(_ device: String, as dock: String) -> Bool {
        if device.localizedCaseInsensitiveContains(dock) { return true }
        return dock.split(separator: " ").contains { word in
            word.count >= 4 && word.contains(where: \.isNumber) && device.localizedCaseInsensitiveContains(word)
        }
    }

    /// "10 Gb/s", "480 Mb/s".
    static func speedText(_ bits: Int64) -> String {
        bits >= 1_000_000_000 ? "\(bits / 1_000_000_000) Gb/s" : "\(bits / 1_000_000) Mb/s"
    }

    /// The number after `"key" = ` on one `ioreg` property line.
    private static func value(_ line: Substring, _ key: String) -> String? {
        guard let r = line.range(of: "\"\(key)\" = ") else { return nil }
        return String(line[r.upperBound...].prefix { $0.isNumber })
    }
}

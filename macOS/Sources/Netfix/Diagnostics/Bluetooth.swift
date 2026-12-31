import CoreAudio
import Foundation
import IOBluetooth
import IOKit

/// Bluetooth, for the "Sound, camera & Bluetooth" scan: whether it's on, what's connected and its battery,
/// devices that keep disconnecting (`BluetoothWatch`), and headphones stuck in their low-quality call mode
/// because the Mac uses their microphone. Read with `system_profiler SPBluetoothDataType`, which needs no
/// Bluetooth permission; only the Turn on / Restart Bluetooth fixes touch the radio. Entirely offline.
enum Bluetooth {
    struct Device: Equatable {
        let name: String
        /// "Headphones", "Mouse", "Keyboard"… as macOS reports it.
        var kind = ""
        var connected = false
        /// The lowest battery level it reports (AirPods report each earbud and the case).
        var battery: Int?
        /// Its Bluetooth address ("D0:DA:D7:00:00:C3"), to connect it.
        var address: String?
        /// Headphones, earbuds or a headset: something people listen through.
        var isHeadphones: Bool { ["Headphones", "Headset", "Earbuds"].contains { kind.localizedCaseInsensitiveContains($0) } }
    }

    struct State: Equatable {
        var on: Bool
        var devices: [Device]
        var connected: [Device] { devices.filter(\.connected) }
    }

    /// Below this, a connected device's battery is worth a warning: it's about to drop out.
    static let lowBattery = 15

    /// Reads Bluetooth, the microphone in use and recent dropouts, then evaluates them. `pairedHeadphones` is a
    /// pair of headphones that's paired but not connected, offered as a second fix when the Mac's sound is off.
    static func check() async -> (issues: [Issue], healthy: [HealthItem], pairedHeadphones: Device?) {
        let state = parse(Data(await Shell.run("/usr/sbin/system_profiler", ["SPBluetoothDataType", "-json"], timeout: 15).text.utf8))
        let input = Calls.defaultDevice(input: true)
        let headset = input.flatMap { $0.transport == kAudioDeviceTransportTypeBluetooth ? $0.name : nil }
        let macMic = Calls.devices(input: true).contains(where: \.isBuiltIn)
        var result = evaluate(state, dropouts: BluetoothWatch.recentDropouts(), headsetMicrophone: headset, macHasMicrophone: macMic)
        if let issue = headphonesIssue(state, output: Calls.defaultDevice(input: false), outputs: Calls.devices(input: false)) {
            result.issues.insert(issue, at: 0)
            result.healthy = []
        }
        return (result.issues, result.healthy, pairedHeadphones(state))
    }

    /// Sound plays from the Mac's own speakers while headphones are connected but not in use (a Bluetooth pair,
    /// wired headphones in the jack, a USB headset). Headphones that are only paired don't count: using the
    /// Mac's speakers and microphone is a normal choice (see `offerHeadphones` for muted speakers).
    static func headphonesIssue(_ state: State?, output: Calls.AudioDevice?, outputs: [Calls.AudioDevice]) -> Issue? {
        func headphoneName(_ name: String) -> Bool {
            ["headphone", "headset", "airpods", "earbuds", "buds"].contains { name.lowercased().contains($0) }
        }
        guard let output, output.isBuiltIn, !headphoneName(output.name) else { return nil }
        let bluetooth = Set((state?.connected ?? []).filter(\.isHeadphones).map(\.name))
        if let ready = outputs.first(where: { $0.uid != output.uid && (bluetooth.contains($0.name) || headphoneName($0.name)) }) {
            return Issue(id: "headphonesNotUsed", severity: .warning, topic: .sound,
                         title: "Your sound is playing from your Mac, not \(ready.name)",
                         explanation: "\(ready.name) \(ready.name.hasSuffix("s") ? "are" : "is") connected, but your Mac is using its own speakers.",
                         fixes: [.useSpeaker(uid: ready.uid, name: ready.name)],
                         steps: ["Click Use \(ready.name).", "In Zoom or Teams, set the speaker to “Same as System” if it asks."],
                         technical: "Default output: \(output.name); available: \(ready.name)")
        }
        return nil
    }

    /// Headphones that are paired but not connected (in their case, or on the iPhone), with Bluetooth on.
    static func pairedHeadphones(_ state: State?) -> Device? {
        guard let state, state.on, !state.devices.contains(where: { $0.connected && $0.isHeadphones }) else { return nil }
        return state.devices.first { !$0.connected && $0.isHeadphones && $0.address != nil }
    }

    /// "Your sound is turned off" with paired headphones nearby: turning the Mac's sound on stays the first fix
    /// (the person may be using the Mac's speakers on purpose); connecting the headphones is offered second.
    static func offerHeadphones(_ issues: [Issue], pair: Device?) -> [Issue] {
        guard let pair, let address = pair.address else { return issues }
        return issues.map { issue in
            guard issue.id == "speakersOff" else { return issue }
            var issue = issue
            issue.fixes.append(.connectBluetooth(address: address, name: pair.name))
            issue.steps.insert("Want to use \(pair.name)? Take them out of the case and click Connect \(pair.name).", at: 1)
            issue.technical = (issue.technical.map { $0 + "; " } ?? "") + "\(pair.name) paired, not connected"
            return issue
        }
    }

    /// Connects a paired Bluetooth device and waits for it to show up as a speaker. Returns its name in CoreAudio.
    static func connect(address: String, name: String) async -> Calls.AudioDevice? {
        if state(on: false) { _ = await setPower(true) }
        guard let device = IOBluetoothDevice(addressString: address) else { return nil }
        if !device.isConnected() { _ = device.openConnection() }
        for _ in 0..<20 {
            if let speaker = Calls.devices(input: false).first(where: { $0.name == name || $0.name.hasPrefix(name) }) { return speaker }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return nil
    }

    /// Whether Bluetooth's power is `on` (false if it can't be read).
    private static func state(on: Bool) -> Bool {
        guard let power = power() else { return false }
        return (power.get() == 1) == on
    }

    /// Off with devices paired, devices that keep dropping, headphones in call mode, low batteries; otherwise
    /// a "looks good" line naming what's connected.
    static func evaluate(_ state: State?, dropouts: [(name: String, count: Int)], headsetMicrophone: String?,
                         macHasMicrophone: Bool) -> (issues: [Issue], healthy: [HealthItem]) {
        guard let state else { return ([], []) }
        if !state.on {
            guard !state.devices.isEmpty else { return ([], []) }
            return ([Issue(id: "btOff", severity: .problem, topic: .bluetooth,
                           title: "Bluetooth is off",
                           explanation: "Your Bluetooth headphones, mouse or keyboard can't connect while it's off.",
                           fixes: [.turnBluetoothOn],
                           steps: ["Click Turn Bluetooth on.", "Wait a few seconds for your devices to connect."],
                           technical: "Paired: " + state.devices.map(\.name).joined(separator: ", "))], [])
        }

        var issues: [Issue] = dropouts.map { name, count in
            Issue(id: "btDropouts-\(name)", severity: .problem, topic: .bluetooth,
                  title: "\(name) keeps disconnecting",
                  explanation: "It dropped out and came back \(count) times in the last 15 minutes.",
                  fixes: [.restartBluetooth, .open(.bluetoothSettings)],
                  steps: ["Click Restart Bluetooth.",
                          "Move USB hubs and drives away from your Mac. They can get in the way of Bluetooth.",
                          "Using AirPods? In Bluetooth settings, click ⓘ next to them and set Connect to This Mac to “When Last Connected to This Mac”.",
                          "Still dropping? Click ⓘ next to the device, click Forget This Device, then pair it again.",
                          Support.stillNotWorking],
                  technical: "Disconnected and reconnected within 30 s, \(count) times in 15 minutes (counted while Netfix is open)")
        }
        if let headset = headsetMicrophone, macHasMicrophone {
            issues.append(Issue(id: "btCallMode", severity: .warning, topic: .bluetooth,
                                title: "\(headset) sound worse while their microphone is on",
                                explanation: "Bluetooth headphones switch to a low-quality call mode when their microphone is in use, so sound gets flat and muffled. Use your Mac's microphone and they keep full sound.",
                                fixes: [.useMacMicrophone],
                                steps: ["Click Use Mac microphone.", "In Zoom or Teams, pick your Mac's microphone if it asks."],
                                technical: "Default input: \(headset) (Bluetooth: hands-free profile replaces high-quality audio while the mic is open)"))
        }
        for device in state.connected {
            if let level = device.battery, level < lowBattery {
                issues.append(Issue(id: "btBattery-\(device.name)", severity: .warning, topic: .bluetooth,
                                    title: "\(device.name) \(device.name.hasSuffix("s") ? "are" : "is") almost out of battery",
                                    explanation: "Only \(level)% left, so \(device.name.hasSuffix("s") ? "they" : "it") may disconnect soon.",
                                    steps: ["Charge \(device.name)."]))
            }
        }
        guard issues.isEmpty else { return (issues, []) }
        let connected = state.connected.map { d in d.battery.map { "\(d.name) (\($0)%)" } ?? d.name }
        return ([], [HealthItem(topic: .bluetooth, detail: connected.isEmpty ? "On, nothing connected"
                                                                              : "On · " + ListFormatter.localizedString(byJoining: connected))])
    }

    /// `system_profiler SPBluetoothDataType -json`: on or off, and paired devices with their batteries.
    static func parse(_ json: Data) -> State? {
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let info = (root["SPBluetoothDataType"] as? [[String: Any]])?.first else { return nil }
        let controller = info["controller_properties"] as? [String: Any]
        var devices: [Device] = []
        for (key, connected) in [("device_connected", true), ("device_not_connected", false)] {
            for entry in info[key] as? [[String: Any]] ?? [] {
                for (name, value) in entry {
                    let props = value as? [String: Any] ?? [:]
                    let levels = props.filter { $0.key.hasPrefix("device_batteryLevel") }
                        .compactMap { ($0.value as? String).flatMap { Int($0.trimmingCharacters(in: CharacterSet(charactersIn: "% "))) } }
                    devices.append(Device(name: name, kind: props["device_minorType"] as? String ?? "",
                                          connected: connected, battery: levels.min(), address: props["device_address"] as? String))
                }
            }
        }
        return State(on: (controller?["controller_state"] as? String) == "attrib_on", devices: devices)
    }

    // MARK: - Turning the radio off and on

    private typealias SetPower = @convention(c) (Int32) -> Void
    private typealias GetPower = @convention(c) () -> Int32

    /// Bluetooth's power switch (IOBluetooth's preference calls, looked up at run time), or nil if missing.
    private static func power() -> (get: GetPower, set: SetPower)? {
        guard let library = dlopen("/System/Library/Frameworks/IOBluetooth.framework/IOBluetooth", RTLD_LAZY),
              let get = dlsym(library, "IOBluetoothPreferenceGetControllerPowerState"),
              let set = dlsym(library, "IOBluetoothPreferenceSetControllerPowerState") else { return nil }
        return (unsafeBitCast(get, to: GetPower.self), unsafeBitCast(set, to: SetPower.self))
    }

    /// Turns Bluetooth on or off. Returns whether it ended up that way.
    static func setPower(_ on: Bool) async -> Bool {
        guard let power = power() else { return false }
        power.set(on ? 1 : 0)
        for _ in 0..<10 where (power.get() == 1) != on { try? await Task.sleep(for: .milliseconds(500)) }
        return (power.get() == 1) == on
    }
}

/// Records Bluetooth devices disconnecting and coming back while Netfix is open: headphones and speakers from
/// CoreAudio's device list, mice and keyboards from IOKit registry notifications. Both are notifications, so this costs
/// nothing while nothing changes. Gone and back within 30 seconds is a dropout; two or more in 15 minutes is a problem.
enum BluetoothWatch {
    struct Event: Equatable {
        let name: String
        let removed: Bool
        let date: Date
    }

    static let window: TimeInterval = 15 * 60
    static let backWithin: TimeInterval = 30

    private static let lock = NSLock()
    nonisolated(unsafe) private static var events: [Event] = []
    nonisolated(unsafe) private static var audio: Set<String> = []
    nonisolated(unsafe) private static var started = false
    nonisolated(unsafe) private static var ignoreUntil = Date.distantPast
    nonisolated(unsafe) private static var port: IONotificationPortRef?

    /// Starts listening (once). Call on the main thread.
    static func start() {
        lock.lock()
        guard !started else { lock.unlock(); return }
        started = true
        audio = bluetoothAudioNames()
        lock.unlock()

        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main) { _, _ in
            BluetoothWatch.audioDevicesChanged()
        }

        // Bluetooth mice and keyboards: IOKit registry notifications only. The devices are never opened, so
        // macOS doesn't ask for Input Monitoring permission.
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        self.port = port
        CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(port).takeUnretainedValue(), .defaultMode)
        let callback: IOServiceMatchingCallback = { refcon, iterator in
            BluetoothWatch.drain(iterator, removed: refcon != nil)
        }
        for transport in ["Bluetooth", "Bluetooth Low Energy"] {
            for (kind, removed) in [(kIOFirstMatchNotification, false), (kIOTerminatedNotification, true)] {
                let matching = ["IOProviderClass": "IOHIDDevice", "IOPropertyMatch": ["Transport": transport]] as NSDictionary
                var iterator: io_iterator_t = 0
                // refcon: non-nil means "removed".
                IOServiceAddMatchingNotification(port, kind, matching as CFDictionary, callback,
                                                 removed ? UnsafeMutableRawPointer(bitPattern: 1) : nil, &iterator)
                drain(iterator, removed: removed, record: false)   // devices already there: arm the notification
            }
        }
    }

    /// Reads a notification's devices (which arms it again).
    private static func drain(_ iterator: io_iterator_t, removed: Bool, record shouldRecord: Bool = true) {
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            if shouldRecord, let name = IORegistryEntryCreateCFProperty(service, "Product" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String {
                record(name, removed: removed)
            }
        }
    }

    /// Restarting Bluetooth disconnects everything on purpose: don't count that.
    static func ignore(for seconds: TimeInterval) {
        lock.lock()
        ignoreUntil = Date().addingTimeInterval(seconds)
        lock.unlock()
    }

    /// Devices that dropped out twice or more in the last 15 minutes.
    static func recentDropouts(now: Date = .now) -> [(name: String, count: Int)] {
        lock.lock()
        let copy = events
        lock.unlock()
        return dropouts(in: copy, now: now)
    }

    /// Per device: times it was gone and back within 30 seconds, in the last 15 minutes; keeps two or more.
    static func dropouts(in events: [Event], now: Date) -> [(name: String, count: Int)] {
        var counts: [String: Int] = [:]
        for gone in events where gone.removed && now.timeIntervalSince(gone.date) <= window {
            if events.contains(where: { !$0.removed && $0.name == gone.name && $0.date > gone.date
                && $0.date.timeIntervalSince(gone.date) <= backWithin }) {
                counts[gone.name, default: 0] += 1
            }
        }
        return counts.filter { $0.value >= 2 }.map { ($0.key, $0.value) }.sorted { $0.name < $1.name }
    }

    /// Names of the Bluetooth speakers, headphones and microphones macOS has right now.
    private static func bluetoothAudioNames() -> Set<String> {
        Set((Calls.devices(input: false) + Calls.devices(input: true))
            .filter { $0.transport == kAudioDeviceTransportTypeBluetooth || $0.transport == kAudioDeviceTransportTypeBluetoothLE }
            .map(\.name))
    }

    /// Compares the Bluetooth audio devices before and after a change in macOS's device list.
    private static func audioDevicesChanged() {
        let now = bluetoothAudioNames()
        lock.lock()
        let before = audio
        audio = now
        lock.unlock()
        before.subtracting(now).forEach { record($0, removed: true) }
        now.subtracting(before).forEach { record($0, removed: false) }
    }

    /// Notes one device going or coming back (not while Netfix restarts Bluetooth).
    private static func record(_ name: String, removed: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard Date() >= ignoreUntil else { return }
        events.append(Event(name: name, removed: removed, date: Date()))
        events.removeAll { Date().timeIntervalSince($0.date) > window + backWithin }
    }
}

import AppKit
import CoreGraphics
import IOKit
import Foundation

/// Monitors: which screens are in use (by name, and whether they come through a dock); screens that are
/// connected but show nothing (asleep, copying another screen, or switched to standby on the monitor itself,
/// which only monitors plugged straight into the Mac can report over DDC/CI); and monitors on a DisplayLink dock (e.g. Kensington) that stay
/// dark because DisplayLink Manager isn't installed, isn't running, or has the monitor switched off.
/// Entirely offline.
enum Displays {
    static let displayLinkBundleID = "com.displaylink.DisplayLinkUserAgent"
    /// DisplayLink's USB vendor ID (0x17e9): the chip inside DisplayLink docks.
    static let displayLinkVendorID = 6121

    /// A monitor DisplayLink Manager has switched off. `key` is its entry in the app's settings,
    /// e.g. "HP 24mh (16843009#3CM53502XX)".
    struct Monitor: Hashable {
        let key: String
        var name: String { key.range(of: " (").map { String(key[..<$0.lowerBound]) } ?? key }
    }

    /// A screen macOS is drawing on.
    struct Screen: Hashable {
        /// As macOS shows it in System Settings → Displays, e.g. "HP 24mh (1)".
        let name: String
        var builtIn = false
        /// Drawn through a DisplayLink dock rather than plugged straight into the Mac.
        var viaDock = false
        var width = 0, height = 0, hertz = 0
        var vendor: UInt32 = 0, serial: UInt32 = 0
        /// macOS is drawing on it and it isn't asleep.
        var drawn = true
        /// The screen it copies, when mirroring is on.
        var mirrorOf: String?
        var id: CGDirectDisplayID = 0

        var details: String {
            "\(name): \(builtIn ? "built in" : viaDock ? "DisplayLink dock" : "direct"), \(width)×\(height)"
                + (hertz > 0 ? " @ \(hertz) Hz" : "") + (builtIn ? "" : ", vendor \(vendor), serial \(serial)")
        }
    }

    struct DisplayLinkState {
        /// The DisplayLink chip's name, e.g. "Example DS100"; nil if no DisplayLink dock is plugged in.
        var dock: String?
        var installed = false
        var running = false
        var turnedOff: [Monitor] = []
    }

    /// Reads the screens, the USB devices and DisplayLink Manager's state on this Mac, then evaluates them,
    /// along with the dock and what's plugged into it (`Dock`).
    static func check() async -> (issues: [Issue], healthy: [HealthItem]) {
        let usb = await Shell.run("/usr/sbin/ioreg", ["-p", "IOUSB", "-l", "-w0"], timeout: 5).text
        var state = DisplayLinkState(dock: dock(inIORegistry: usb),
                                     installed: NSWorkspace.shared.urlForApplication(withBundleIdentifier: displayLinkBundleID) != nil,
                                     running: !NSRunningApplication.runningApplications(withBundleIdentifier: displayLinkBundleID).isEmpty)
        let native = nativeVendors(inIORegistry: await Shell.run("/usr/sbin/ioreg", ["-l", "-w0", "-r", "-k", "DisplayAttributes"], timeout: 5).text)
        let screens = await screens(nativeVendors: native, dockRunning: state.dock != nil && state.running)
        // DisplayLink's settings are in its own app folder, so reading them makes macOS ask once "Netfix would like
        // to access data from other apps". If the user says no, this check is skipped (nil) and asked again next scan.
        if state.dock != nil, state.installed, state.running {
            state.turnedOff = turnedOffMonitors() ?? []
        }
        let direct = screens.filter { !$0.builtIn && !$0.viaDock && $0.drawn }
        var standby: [String] = []
        if !direct.isEmpty, ddcPowerModes().contains(where: { (2...5).contains($0) }) {
            standby = [direct.count == 1 ? direct[0].name : "A monitor plugged into your Mac"]
        }
        let dropouts = DisplayWatch.recentDropouts()
        let monitors = evaluate(screens: screens, displayLink: state, standby: standby, dropouts: dropouts)
        let onDock = dropouts.map(\.name).filter { name in screens.contains { $0.viaDock && $0.name.hasPrefix(name) } }
        let dock = await Dock.check(usbTree: usb, screens: screens, checkMonitors: monitors.issues.isEmpty, monitorDropouts: onDock)
        return (Self.merge(monitors.issues, dock: dock.issues, dockDropouts: onDock), monitors.healthy + dock.healthy)
    }

    /// When the dock is short of power, that explains its monitors cutting out: the power card replaces their
    /// "keeps cutting out" cards and comes first.
    static func merge(_ monitors: [Issue], dock: [Issue], dockDropouts: [String]) -> [Issue] {
        guard let power = dock.first(where: { $0.id == Dock.powerIssueID }), !dockDropouts.isEmpty else { return monitors + dock }
        let explained = Set(dockDropouts.map { "screenDropouts-\($0)" })
        return [power] + monitors.filter { !explained.contains($0.id) } + dock.filter { $0.id != Dock.powerIssueID }
    }

    /// The plain-language result: screens that are connected but dark, and DisplayLink problems; with neither,
    /// a "looks good" line naming the screens. `standby` names monitors that report they're off or in standby.
    static func evaluate(screens: [Screen], displayLink dl: DisplayLinkState, standby: [String] = [],
                         dropouts: [(name: String, count: Int)] = []) -> (issues: [Issue], healthy: [HealthItem]) {
        let dark = dropoutIssues(dropouts, screens: screens, displayLinkRunning: dl.dock != nil && dl.running)
            + darkScreenIssues(screens, standby: standby)
        let displayLink = evaluateDisplayLink(screens: screens, displayLink: dl)
        guard dark.isEmpty else { return (dark + displayLink.issues, []) }
        return displayLink
    }

    /// Monitors that keep dropping out and coming back (`DisplayWatch`), which users see as flickering.
    static func dropoutIssues(_ dropouts: [(name: String, count: Int)], screens: [Screen], displayLinkRunning: Bool) -> [Issue] {
        dropouts.map { name, count in
            let onDock = screens.contains { $0.viaDock && $0.name.hasPrefix(name) }
            let other = onDock ? "the dock" : "your Mac"
            return Issue(id: "screenDropouts-\(name)", severity: .problem, topic: .displays,
                         title: "\(name) keeps cutting out",
                         explanation: "It went dark and came back \(count) times in the last 15 minutes, which looks like flickering. A loose cable or a weak dock connection usually causes this.",
                         fixes: onDock && displayLinkRunning ? [.restartDisplayLink] : [],
                         steps: ["Push the monitor's cable firmly into the monitor and into \(other).",
                                 "Try a different cable, if you have one.",
                                 onDock ? "Unplug the dock's cable from your Mac." : "Plug the cable into a different port on your Mac.",
                                 onDock ? "Plug it into a different port on your Mac." : "Restart the monitor with its power button.",
                                 Support.stillNotWorking],
                         technical: "Display removed and re-added \(count) times in 15 minutes (CGDisplayRegisterReconfigurationCallback, counted only while Netfix is open)")
        }
    }

    /// Screens macOS can see that show nothing: asleep, copying another screen, or switched to standby.
    static func darkScreenIssues(_ screens: [Screen], standby: [String]) -> [Issue] {
        var issues: [Issue] = []
        let technical = "Screens: " + screens.map { $0.details + ($0.drawn ? "" : ", asleep") + ($0.mirrorOf.map { ", mirrors \($0)" } ?? "") }.joined(separator: "; ")
        // Only an external monitor that's asleep while another screen is awake: when every screen sleeps, the
        // Mac is just idle (nobody is looking), and the Mac's own screen sleeps with the Mac.
        let asleep = screens.contains(where: \.drawn) ? screens.filter { !$0.builtIn && !$0.drawn && $0.mirrorOf == nil } : []
        if !asleep.isEmpty {
            let one = asleep.count == 1
            issues.append(Issue(id: "screenAsleep", severity: .problem, topic: .displays,
                                title: one ? "\(asleep[0].name) is connected but showing nothing" : "\(asleep.count) monitors are connected but showing nothing",
                                explanation: "Your Mac can see \(one ? "it" : "them"), but \(one ? "it has" : "they have") gone to sleep.",
                                fixes: [.wakeScreens],
                                steps: ["Click Wake screens.", "Still dark? Press the monitor's power button.", Support.stillNotWorking],
                                technical: technical))
        }
        if let copy = screens.first(where: { $0.mirrorOf != nil }), let original = copy.mirrorOf {
            issues.append(Issue(id: "screenMirrored", severity: .warning, topic: .displays,
                                title: "\(copy.name) is showing the same picture as \(original)",
                                explanation: "It copies that screen instead of giving you more space. If you meant to do that, for example to present, you can ignore this.",
                                fixes: [.stopMirroring],
                                steps: ["Click Use as separate screen.", "Or open System Settings, click Displays, and turn off Mirror."],
                                technical: technical))
        }
        if let name = standby.first {
            issues.append(Issue(id: "monitorStandby", severity: .problem, topic: .displays,
                                title: "\(name) is switched off or in standby",
                                explanation: "Your Mac is sending it a picture, but the monitor says it's switched off.",
                                steps: ["Press the monitor's power button.", "Wait a few seconds for the picture.", Support.stillNotWorking],
                                technical: technical + "; DDC/CI power mode (VCP D6) is not “on”"))
        }
        return issues
    }

    /// DisplayLink problems: missing, closed, or a monitor switched off in it; otherwise the screens in use.
    static func evaluateDisplayLink(screens: [Screen], displayLink dl: DisplayLinkState) -> (issues: [Issue], healthy: [HealthItem]) {
        let technical = "Screens in use: " + (screens.isEmpty ? "none" : screens.map(\.details).joined(separator: "; "))
            + (dl.dock.map { "; DisplayLink device: \($0)" } ?? "")
        guard let dock = dl.dock else {
            return ([], [HealthItem(topic: .displays, detail: summary(screens))])
        }

        if !dl.installed {
            return ([Issue(id: "displayLinkMissing", severity: .problem, topic: .displays,
                           title: "Your dock needs the DisplayLink app",
                           explanation: "Monitors plugged into your dock (\(dock)) only work once DisplayLink Manager is installed on this Mac.",
                           steps: ["Install DisplayLink Manager from the DisplayLink website.", Support.stillNotWorking],
                           technical: technical)], [])
        }
        if !dl.running {
            return ([Issue(id: "displayLinkNotRunning", severity: .problem, topic: .displays,
                           title: "DisplayLink isn't running",
                           explanation: "Monitors plugged into your dock stay dark while DisplayLink Manager is closed.",
                           fixes: [.open(.displayLink)],
                           steps: ["Click Open DisplayLink Manager.", "Wait a few seconds for your monitors to light up."],
                           technical: technical)], [])
        }
        if !dl.turnedOff.isEmpty {
            let names = dl.turnedOff.map(\.name)
            let one = names.count == 1
            return ([Issue(id: "displayLinkMonitorOff", severity: .problem, topic: .displays,
                           title: one ? "Your \(names[0]) monitor is turned off" : "\(names.count) of your monitors are turned off",
                           explanation: "DisplayLink Manager has \(one ? "this monitor" : "them") switched off, so \(one ? "it stays" : "they stay") dark even though \(one ? "it's" : "they're") plugged into your dock.",
                           fixes: [.turnOnDockMonitors(keys: dl.turnedOff.map(\.key))],
                           steps: ["Click the DisplayLink icon at the top of your screen.",
                                   "Turn on \(ListFormatter.localizedString(byJoining: names)).",
                                   Support.stillNotWorking],
                           technical: technical + "; turned off in DisplayLink Manager: " + dl.turnedOff.map(\.key).joined(separator: ", "))], [])
        }
        return ([], [HealthItem(topic: .displays, detail: summary(screens))])
    }

    /// "Built-in screen, plus HP 24mh (1) and HP 24mh (2) through your dock".
    static func summary(_ screens: [Screen]) -> String {
        func names(_ list: [Screen]) -> String { ListFormatter.localizedString(byJoining: list.map(\.name)) }
        let builtIn = screens.filter(\.builtIn), direct = screens.filter { !$0.builtIn && !$0.viaDock }, docked = screens.filter(\.viaDock)
        var parts: [String] = []
        if !builtIn.isEmpty { parts.append("Built-in screen") }
        if !direct.isEmpty { parts.append(names(direct)) }
        if !docked.isEmpty { parts.append(names(docked) + " through your dock") }
        guard !parts.isEmpty else { return "No screens in use" }
        return parts.count == 1 ? parts[0] : parts[0] + ", plus " + parts.dropFirst().joined(separator: ", ")
    }

    // MARK: - Reading the Mac

    /// Screens macOS is drawing on right now, including the Mac's own.
    static func screenCount() -> Int {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        return Int(count)
    }

    /// DisplayLink Manager's settings. It's sandboxed, so they're in its container, not the usual place;
    /// older, unsandboxed versions keep them under its plain name.
    static func displayLinkSettings() -> UserDefaults? {
        let container = NSHomeDirectory() + "/Library/Containers/\(displayLinkBundleID)/Data/Library/Preferences/\(displayLinkBundleID)"
        return FileManager.default.fileExists(atPath: container + ".plist")
            ? UserDefaults(suiteName: container) : UserDefaults(suiteName: displayLinkBundleID)
    }

    /// Every screen in use, by the name macOS gives it. An external screen whose maker has no entry among the
    /// Mac's own display connections (`nativeVendors`) is drawn by DisplayLink, when a dock is running it.
    static func screens(nativeVendors: [UInt32], dockRunning: Bool) async -> [Screen] {
        // NSScreen has the names macOS shows, but only for screens it's drawing on.
        let named = await MainActor.run {
            Dictionary(NSScreen.screens.compactMap { screen -> (CGDirectDisplayID, String)? in
                (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID).map { ($0, screen.localizedName) }
            }, uniquingKeysWith: { a, _ in a })
        }
        var count: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(count, &ids, &count)
        func name(_ id: CGDirectDisplayID) -> String { named[id] ?? productName(id) ?? (CGDisplayIsBuiltin(id) != 0 ? "Built-in screen" : "A monitor") }

        var unclaimed = nativeVendors
        return ids.prefix(Int(count)).map { id in
            let mode = CGDisplayCopyDisplayMode(id)
            let original = CGDisplayMirrorsDisplay(id)
            var screen = Screen(name: name(id), builtIn: CGDisplayIsBuiltin(id) != 0,
                                width: mode?.width ?? CGDisplayPixelsWide(id), height: mode?.height ?? CGDisplayPixelsHigh(id),
                                hertz: Int((mode?.refreshRate ?? 0).rounded()),
                                vendor: CGDisplayVendorNumber(id), serial: CGDisplaySerialNumber(id),
                                drawn: CGDisplayIsActive(id) != 0 && CGDisplayIsAsleep(id) == 0,
                                mirrorOf: original == kCGNullDirectDisplay ? nil : name(original),
                                id: id)
            if let i = unclaimed.firstIndex(of: screen.vendor) {
                unclaimed.remove(at: i)
            } else if !screen.builtIn {
                screen.viaDock = dockRunning
            }
            return screen
        }.sorted { ($0.builtIn ? 0 : 1, $0.name) < ($1.builtIn ? 0 : 1, $1.name) }
    }

    /// The monitor's own name (CoreDisplay's info dictionary, in English when it has one), for screens NSScreen doesn't list.
    static func productName(_ id: CGDirectDisplayID) -> String? {
        typealias InfoFunction = @convention(c) (CGDirectDisplayID) -> Unmanaged<CFDictionary>?
        guard let library = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY),
              let symbol = dlsym(library, "CoreDisplay_DisplayCreateInfoDictionary"),
              let info = unsafeBitCast(symbol, to: InfoFunction.self)(id)?.takeRetainedValue() as? [String: Any],
              let names = info["DisplayProductName"] as? [String: String] else { return nil }
        return names["en_US"] ?? names.first(where: { $0.key.hasPrefix("en") })?.value ?? names.values.first
    }


    // MARK: - Asking the monitor (DDC/CI)

    /// The power mode (VCP code D6: 1 on, 2–3 standby, 4–5 off) each monitor plugged straight into the Mac reports
    /// over DDC/CI. Apple silicon only (private `IOAVService` calls, looked up at run time); monitors on a
    /// DisplayLink dock can't be asked. Monitors that don't answer are left out.
    static func ddcPowerModes() -> [Int] {
        typealias Create = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
        typealias Transfer = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn
        guard let iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY),
              let c = dlsym(iokit, "IOAVServiceCreateWithService"), let w = dlsym(iokit, "IOAVServiceWriteI2C"),
              let r = dlsym(iokit, "IOAVServiceReadI2C") else { return [] }
        let create = unsafeBitCast(c, to: Create.self), write = unsafeBitCast(w, to: Transfer.self), read = unsafeBitCast(r, to: Transfer.self)

        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var modes: [Int] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            let location = IORegistryEntryCreateCFProperty(service, "Location" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
            guard location == "External", let av = create(kCFAllocatorDefault, service)?.takeRetainedValue() else { continue }
            var request = vcpRequest(0xD6)
            for _ in 0..<2 {
                guard write(av, 0x37, 0x51, &request, UInt32(request.count)) == kIOReturnSuccess else { break }
                usleep(50_000)
                var reply = [UInt8](repeating: 0, count: 11)
                if read(av, 0x37, 0x51, &reply, UInt32(reply.count)) == kIOReturnSuccess, let mode = parseVCPReply(reply, code: 0xD6) {
                    modes.append(mode)
                    break
                }
            }
        }
        return modes
    }

    /// A DDC/CI "get VCP feature" request: length, opcode, code, checksum.
    static func vcpRequest(_ code: UInt8) -> [UInt8] {
        [0x82, 0x01, code, 0x6E ^ 0x51 ^ 0x82 ^ 0x01 ^ code]
    }

    /// The current value in a DDC/CI "get VCP feature" reply (… 0x02, result 0, code, type, max, max, value, value …).
    static func parseVCPReply(_ reply: [UInt8], code: UInt8) -> Int? {
        guard reply.count >= 10, reply[2] == 0x02, reply[3] == 0x00, reply[4] == code else { return nil }
        return Int(reply[8]) << 8 | Int(reply[9])
    }

    /// Makers (EDID vendor numbers) of screens plugged into the Mac itself, from
    /// `ioreg -l -w0 -r -k DisplayAttributes`. Screens drawn by DisplayLink have no entry there.
    static func nativeVendors(inIORegistry text: String) -> [UInt32] {
        text.components(separatedBy: "\"LegacyManufacturerID\"=").dropFirst().compactMap { UInt32($0.prefix { $0.isNumber }) }
    }

    /// Monitors DisplayLink Manager has switched off (its `EnabledDisplays` setting, 0 = off). Reading its
    /// settings file makes macOS ask "Netfix would like to access data from other apps" once; nil if the user said
    /// no (the check is skipped, and the next scan asks again).
    static func turnedOffMonitors() -> [Monitor]? {
        let container = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Containers/\(displayLinkBundleID)/Data/Library/Preferences/\(displayLinkBundleID).plist")
        guard FileManager.default.fileExists(atPath: container.path) else {
            // Older, unsandboxed DisplayLink: its settings are in the usual place, no permission needed.
            return parseTurnedOff(UserDefaults(suiteName: displayLinkBundleID)?.dictionary(forKey: "EnabledDisplays") ?? [:])
        }
        do {
            let data = try Data(contentsOf: container)
            let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            return parseTurnedOff(plist?["EnabledDisplays"] as? [String: Any] ?? [:])
        } catch let error as CocoaError where error.code == .fileReadNoPermission {
            Permissions.noteDenied(.appData)
            return nil
        } catch {
            return []
        }
    }

    /// Marks monitors as on in DisplayLink Manager's settings. It only reads them when it starts.
    static func turnOn(_ keys: [String]) -> Bool {
        guard let settings = displayLinkSettings() else { return false }
        var enabled = settings.dictionary(forKey: "EnabledDisplays") ?? [:]
        keys.forEach { enabled[$0] = 1 }
        settings.set(enabled, forKey: "EnabledDisplays")
        return parseTurnedOff(settings.dictionary(forKey: "EnabledDisplays") ?? [:]).allSatisfy { !keys.contains($0.key) }
    }

    /// Values may be numbers or the strings "0"/"1", depending on what wrote them.
    static func parseTurnedOff(_ enabled: [String: Any]) -> [Monitor] {
        enabled.compactMap { key, value in
            let on = (value as? NSNumber)?.boolValue ?? (value as? String).map { $0 != "0" } ?? true
            return on ? nil : Monitor(key: key)
        }.sorted { $0.key < $1.key }
    }

    /// The name of a DisplayLink device in `ioreg -p IOUSB -l -w0` output, if one is plugged in.
    static func dock(inIORegistry text: String) -> String? {
        for device in text.components(separatedBy: "+-o ").dropFirst()
        where device.split(separator: "\n").contains(where: { $0.hasSuffix("\"idVendor\" = \(displayLinkVendorID)") }) {
            return capture(device, key: "USB Product Name") ?? "DisplayLink dock"
        }
        return nil
    }

    /// The quoted value of one `"key" = "value"` line in `ioreg` output.
    private static func capture(_ text: String, key: String) -> String? {
        guard let start = text.range(of: "\"\(key)\" = \"") else { return nil }
        return text[start.upperBound...].split(separator: "\"", maxSplits: 1).first.map(String.init)
    }
}

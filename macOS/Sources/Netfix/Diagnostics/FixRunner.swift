import AppKit
import CoreWLAN
import Foundation

/// Carries out one-click fixes. Only ever called in response to the user clicking a fix (in Netfix or
/// on a notification), except Restart Wi‑Fi after a drop when the user turned on "Restart Wi‑Fi by itself".
@MainActor
enum FixRunner {
    enum Outcome: Sendable {
        case done(String)
        case cancelled
        case failed(String)
    }

    static func perform(_ fix: Fix) async -> Outcome {
        switch fix {
        case .quitApp(let name, let bundleID):
            let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            guard !apps.isEmpty else { return .done("\(name) is already closed.") }
            apps.forEach { $0.terminate() }
            return .done("Asked \(name) to quit. It will ask you to save anything first.")

        case .turnWiFiOn:
            return setWiFiPower(true) ? .done("Wi‑Fi is on. If it doesn't join by itself, click the Wi‑Fi icon at the top of your screen and pick your network.")
                                      : .failed("Couldn't turn on Wi‑Fi. Click the Wi‑Fi icon at the top of your screen and turn it on.")

        case .restartWiFi:
            guard setWiFiPower(false) else { return .failed("Couldn't restart Wi‑Fi. Click the Wi‑Fi icon at the top of your screen, turn it off, then on.") }
            try? await Task.sleep(for: .seconds(3))
            _ = setWiFiPower(true)
            try? await Task.sleep(for: .seconds(5))
            return .done("Wi‑Fi restarted. Give it a few seconds to reconnect.")

        case .renewAddress(let interface):
            guard interface.allSatisfy({ $0.isLetter || $0.isNumber }) else { return .failed("Couldn't find your network connection. \(Support.contactStep)") }
            return await runAsAdmin("/usr/sbin/ipconfig set \(interface) DHCP",
                              reason: "Netfix needs your password to rejoin your network.",
                              success: "Rejoined the network. Give it a few seconds, then click Check again.")

        case .resetConnection(let interface):
            guard interface.allSatisfy({ $0.isLetter || $0.isNumber }) else { return .failed("Couldn't find your network connection. \(Support.contactStep)") }
            // DHCP runs last and after ";" so the connection is never left without a way to get an address.
            let reset = "/usr/sbin/ipconfig set \(interface) BOOTP; /usr/sbin/arp -d -a >/dev/null 2>&1; "
                + "/usr/bin/dscacheutil -flushcache; /usr/bin/killall -HUP mDNSResponder; /usr/sbin/ipconfig set \(interface) DHCP"
            let outcome = await runAsAdmin(reset, reason: "Netfix needs your password to reset your connection.",
                                           success: "Reset your connection. Give it a few seconds, then click Check again.")
            guard case .done = outcome, CWWiFiClient.shared().interface()?.interfaceName == interface else { return outcome }
            _ = setWiFiPower(false)
            try? await Task.sleep(for: .seconds(3))
            _ = setWiFiPower(true)
            try? await Task.sleep(for: .seconds(5))
            return .done("Reset your connection and restarted Wi‑Fi. Give it a few seconds, then click Check again.")

        case .disconnectVPN(let id, let name):
            return await disconnectVPN(id: id, name: name)

        case .restartVPNApp(let providerID, let name):
            return await restartVPNApp(providerID: providerID, name: name)

        case .resetNetworkPort(let interface):
            guard let service = await networkService(for: interface) else { return .failed("Couldn't find the settings for this connection. \(Support.contactStep)") }
            // "on" runs even if "off" fails, so the port is never left switched off.
            let off = "/usr/sbin/networksetup -setnetworkserviceenabled \(shellQuote(service)) off"
            let on = "/usr/sbin/networksetup -setnetworkserviceenabled \(shellQuote(service)) on"
            return await runAsAdmin("\(off); /bin/sleep 3; \(on)",
                              reason: "Netfix needs your password to reset your cable connection.",
                              success: "Reset your cable connection. Give it about 10 seconds, then click Check again.")

        case .useAutomaticAddress(let interface):
            guard let service = await networkService(for: interface) else { return .failed("Couldn't find the settings for this connection. \(Support.contactStep)") }
            // Keep the hand-typed settings so they can be put back.
            let before = await Shell.run("/usr/sbin/networksetup", ["-getinfo", service], timeout: 5).text
            let old = NetworkInfo.manualSettingsSummary(before)
            switch await runAsAdmin("/usr/sbin/networksetup -setdhcp \(shellQuote(service))",
                                   reason: "Netfix needs your password to fix your connection settings.", success: "") {
            case .done:
                return .done("Fixed: your router now sets up this connection for you." + (old.map { " (Old settings, in case you need them: \($0).)" } ?? ""))
            case let other:
                return other
            }

        case .clearBrowserData(let bundleID, _):
            return await SignIns.clearCookiesAndCache(bundleID: bundleID)

        case .clearSignIns(let bundleID, _):
            return await SignIns.clear(bundleID: bundleID)

        case .unblockSites(let names):
            guard let command = hostsUnblockCommand(names) else { return .failed("Couldn't change it. \(Support.contactStep)") }
            return await runAsAdmin(command,
                                    reason: "Netfix needs your password to remove the block.",
                                    success: "Removed the block. Those websites load again; the old lines stay in the hosts file, turned off.")

        case .removeLeftoverRoutes(let routes):
            guard !routes.isEmpty, routes.allSatisfy({ $0.allSatisfy { $0.isNumber || $0 == "." || $0 == "/" } }) else {
                return .failed("Couldn't change it. Restart your Mac.")
            }
            return await runAsAdmin(routes.map { "/sbin/route -n delete -net \($0)" }.joined(separator: "; "),
                                    reason: "Netfix needs your password to clear the old VPN settings.",
                                    success: "Cleared the old VPN settings. Your internet goes through your router again.")

        case .enableNetworkService(let service):
            return await runAsAdmin("/usr/sbin/networksetup -setnetworkserviceenabled \(shellQuote(service)) on",
                              reason: "Netfix needs your password to turn your connection back on.",
                              success: "Turned \(service) back on. Give it a few seconds, then click Check again.")

        case .unmuteSpeakers:
            guard let speakers = Calls.defaultDevice(input: false), Calls.turnUp(speakers, input: false, volume: 0.5) else {
                return .failed("Couldn't turn the sound on. Press the volume-up key, or use the sound icon at the top of your screen.")
            }
            return .done("Sound is on for \(speakers.name).")

        case .turnUpMicrophone:
            guard let mic = Calls.defaultDevice(input: true), Calls.turnUp(mic, input: true, volume: 0.75) else {
                return .failed("Couldn't turn the microphone up. Click Open Sound settings, then drag Input volume to the right.")
            }
            return .done("\(mic.name) is turned up. Check you aren't muted in the call app too.")

        case .useMacSpeakers:
            guard let speakers = Calls.builtInSpeakers(), Calls.makeDefaultOutput(speakers) else {
                return .failed("Couldn't switch speakers. Open Sound settings and pick your speakers under Output.")
            }
            return .done("Sound now plays through \(speakers.name). In a call, you may need to pick them in the call app too.")

        case .useCallPicks:
            let picks = CallPicks.load()
            let switched = picks.apply()
            let todo = picks.switches(outputs: Calls.devices(input: false), inputs: Calls.devices(input: true),
                                      defaultOutput: Calls.defaultDevice(input: false)?.uid, defaultInput: Calls.defaultDevice(input: true)?.uid)
            guard todo.output == nil, todo.input == nil else {
                return .failed("Couldn't switch. Check it's plugged in, then pick it in Sound settings.")
            }
            let names = switched.map(\.name).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            return .done((names.isEmpty ? "Your Mac already uses your picks." : "Your Mac now uses \(names.joined(separator: " and ")).")
                         + " In the call app, choose “Same as System” if it has it.")

        case .restartSound:
            // macOS starts the sound system again by itself straight away.
            return await runAsAdmin("/usr/bin/killall coreaudiod",
                                    reason: "Netfix needs your password to restart your Mac's sound.",
                                    success: "Restarted your Mac's sound. Give it a few seconds, then try your call again.")

        case .resetPermission(let service, let bundleID, let app):
            return await resetPermission(service: service, bundleID: bundleID, app: app)

        case .turnOnDockMonitors(let keys):
            DisplayWatch.ignore(for: 30)
            return await turnOnDockMonitors(keys: keys)

        case .restartDisplayLink:
            DisplayWatch.ignore(for: 30)
            return await turnOnDockMonitors(keys: [])

        case .monitorsUnpluggedOnPurpose(let dock, let monitors, let none):
            Dock.remember(dock, Dock.Seen(monitors: monitors, date: .now))
            return .done(none ? "Got it. Netfix won't ask about monitors on this dock again."
                              : "Got it. Netfix now expects \(monitors == 1 ? "1 monitor" : "\(monitors) monitors") on this dock, and counts any you add.")

        case .onlyOneMonitor(let dock):
            Dock.rememberOnlyOneMonitor(dock)
            return .done("Got it. Netfix won't ask about this again for this dock.")

        case .wakeScreens:
            // Tells macOS someone is using the Mac, which wakes the screens, then lets them sleep normally again.
            _ = await Shell.run("/usr/bin/caffeinate", ["-u", "-t", "2"], timeout: 5)
            let screens = await Displays.screens(nativeVendors: [], dockRunning: false)
            return screens.contains { !$0.drawn && $0.mirrorOf == nil }
                ? .failed("The monitor is still asleep. Press its power button. \(Support.stillNotWorking)")
                : .done("Your screens are awake.")

        case .stopMirroring:
            var config: CGDisplayConfigRef?
            guard CGBeginDisplayConfiguration(&config) == .success, let config else { return .failed("Couldn't change it. Open System Settings, click Displays, and turn off Mirror.") }
            var count: UInt32 = 0
            CGGetOnlineDisplayList(0, nil, &count)
            var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
            CGGetOnlineDisplayList(count, &ids, &count)
            ids.filter { CGDisplayMirrorsDisplay($0) != kCGNullDirectDisplay }
                .forEach { CGConfigureDisplayMirrorOfDisplay(config, $0, kCGNullDirectDisplay) }
            guard CGCompleteDisplayConfiguration(config, .permanently) == .success else {
                return .failed("Couldn't change it. Open System Settings, click Displays, and turn off Mirror.")
            }
            return .done("Each screen now shows its own picture. Drag windows onto the other screen to use it.")

        case .turnBluetoothOn:
            await Permissions.prepareBluetooth()
            if Permissions.bluetoothDenied { return .failed(bluetoothRefused) }
            return await Bluetooth.setPower(true)
                ? .done("Bluetooth is on. Your devices reconnect in a few seconds.")
                : .failed("Couldn't turn it on. Click Open Bluetooth settings and turn Bluetooth on.")

        case .restartBluetooth:
            await Permissions.prepareBluetooth()
            BluetoothWatch.ignore(for: 30)
            if await Bluetooth.setPower(false) {
                try? await Task.sleep(for: .seconds(2))
                if await Bluetooth.setPower(true) {
                    return .done("Restarted Bluetooth. Your devices reconnect in a few seconds.")
                }
            }
            // Fallback: restart the Bluetooth service; macOS starts it again at once.
            return await runAsAdmin("/usr/bin/pkill bluetoothd",
                                    reason: "Netfix needs your password to restart Bluetooth.",
                                    success: "Restarted Bluetooth. Your devices reconnect in a few seconds.")

        case .useMacMicrophone:
            guard let mic = Calls.devices(input: true).first(where: \.isBuiltIn), Calls.makeDefaultInput(mic) else {
                return .failed("Couldn't switch. Open Sound settings and pick your Mac's microphone under Input.")
            }
            // Keep it that way: "switch back to my picks" would otherwise put the headphones' mic back.
            var picks = CallPicks.load()
            picks.microphone = CallPicks.Pick(uid: mic.uid, name: mic.name)
            picks.save()
            return .done("Now using \(mic.name). Your headphones keep their full sound. In a call app, pick it if it asks.")

        case .useSpeaker(let uid, let name):
            guard let speaker = Calls.devices(input: false).first(where: { $0.uid == uid }), Calls.makeDefaultOutput(speaker) else {
                return .failed("Couldn't switch. Open Sound settings and pick \(name) under Output.")
            }
            return .done("Sound now plays through \(name). In a call app, pick it if it asks.")

        case .connectBluetooth(let address, let name):
            guard address.allSatisfy({ $0.isHexDigit || $0 == ":" || $0 == "-" }) else { return .failed("Unknown device.") }
            await Permissions.prepareBluetooth()
            guard let speaker = await Bluetooth.connect(address: address, name: name) else {
                if Permissions.bluetoothDenied { return .failed(bluetoothRefused) }
                return .failed("Couldn't connect \(name). Take them out of the case, then open Control Center, click Sound, and pick \(name).")
            }
            _ = Calls.makeDefaultOutput(speaker)
            return .done("\(name) \(name.hasSuffix("s") ? "are" : "is") connected, and sound plays through \(name.hasSuffix("s") ? "them" : "it").")

        case .resumePrinter(let queue, let name):
            guard Printers.isQueueName(queue) else { return .failed("Unknown printer.") }
            if await Shell.run("/usr/sbin/cupsenable", [queue], timeout: 10).succeeded {
                return .done("\(name) is printing again.")
            }
            return await runAsAdmin("/usr/sbin/cupsenable \(shellQuote(queue))",
                                    reason: "Netfix needs your password to resume the printer.",
                                    success: "\(name) is printing again.")

        case .clearPrintQueue(let queue, let name):
            guard Printers.isQueueName(queue) else { return .failed("Unknown printer.") }
            return await Shell.run("/usr/bin/cancel", ["-a", queue], timeout: 10).succeeded
                ? .done("Cancelled the waiting jobs on \(name). Print them again once the printer works.")
                : .failed("Couldn't cancel them. Open System Settings, click Printers & Scanners, click \(name), then Printer Queue.")

        case .removeSnapshots:
            // Works without a password for an admin user; ask for one only if macOS refuses.
            if await Shell.run("/usr/bin/tmutil", ["deletelocalsnapshots", "/"], timeout: 60).succeeded,
               MacHealth.parseSnapshots(await Shell.run("/usr/bin/tmutil", ["listlocalsnapshots", "/"], timeout: 10).text) == 0 {
                return .done("Removed Time Machine's extra copies. macOS may take a few minutes to show the free space.")
            }
            return await runAsAdmin("/usr/bin/tmutil deletelocalsnapshots /",
                                    reason: "Netfix needs your password to remove Time Machine's extra copies.",
                                    success: "Removed Time Machine's extra copies. macOS may take a few minutes to show the free space.")

        case .open(let destination):
            NSWorkspace.shared.open(url(for: destination))
            return .done("Opened.")
        }
    }

    /// Turns off a VPN with `scutil --nc stop`, the same as clicking Disconnect in the VPN app. No password needed.
    private static func disconnectVPN(id: String, name: String) async -> Outcome {
        guard id.allSatisfy({ $0.isHexDigit || $0 == "-" }) else { return .failed("Unknown VPN.") }
        _ = await Shell.run("/usr/sbin/scutil", ["--nc", "stop", id], timeout: 10)
        try? await Task.sleep(for: .seconds(3))
        switch await VPN.status(id: id) {
        case .disconnected:
            return .done("Turned off \(name). Turn it back on when you need it.")
        case .connecting, .connected:
            return .failed("\(name) turned itself back on. It's probably set to always stay on. Turn that off in the VPN's own app.")
        default:
            return .failed("Couldn't turn off \(name). Open the VPN app and click Disconnect.")
        }
    }

    /// Clears one call app's camera, microphone or screen permission (`tccutil reset`, no password),
    /// then asks the app to quit so it asks again next time it opens. Nothing else is touched.
    private static func resetPermission(service: String, bundleID: String, app: String) async -> Outcome {
        guard ["Camera", "Microphone", "ScreenCapture"].contains(service),
              bundleID.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }) else { return .failed("Unknown permission.") }
        guard await Shell.run("/usr/bin/tccutil", ["reset", service, bundleID], timeout: 10).succeeded else {
            return .failed("Couldn't reset it. Click Open Privacy settings and turn on \(app).")
        }
        Calls.noteReset(service: service, bundleID: bundleID)
        // The app and its helpers (e.g. Zoom's screen-sharing helper).
        NSWorkspace.shared.runningApplications
            .filter { $0.bundleIdentifier.flatMap(Calls.callApp) == app }
            .forEach { $0.terminate() }
        return .done("Done. Open \(app) again, and click Allow when it asks.")
    }

    /// Quits DisplayLink Manager, marks the monitors as on in its settings, then opens it again (even if
    /// the settings couldn't be changed, so it's never left closed) and waits for the monitors to appear.
    /// With no `keys` it's a plain restart, which makes DisplayLink look for the dock's monitors again.
    private static func turnOnDockMonitors(keys: [String]) async -> Outcome {
        let id = Displays.displayLinkBundleID
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else {
            return .failed("Couldn't find DisplayLink Manager. \(Support.contactStep)")
        }
        let before = Displays.screenCount()
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: id)
        running.forEach { $0.terminate() }
        for _ in 0..<10 where running.contains(where: { !$0.isTerminated }) {
            try? await Task.sleep(for: .milliseconds(500))
        }
        running.filter { !$0.isTerminated }.forEach { $0.forceTerminate() }

        let saved = keys.isEmpty || Displays.turnOn(keys)

        do {
            try await NSWorkspace.shared.openApplication(at: appURL, configuration: NSWorkspace.OpenConfiguration())
        } catch {
            return .failed("Turned the monitor on, but couldn't open DisplayLink Manager. Open it from your Applications folder.")
        }
        guard saved else {
            return .failed("Couldn't turn it on for you. Click the DisplayLink icon at the top of your screen and turn the monitor on.")
        }
        for _ in 0..<20 where Displays.screenCount() <= before {
            try? await Task.sleep(for: .milliseconds(500))
        }
        if keys.isEmpty {
            return Displays.screenCount() > before
                ? .done("Restarted DisplayLink. Your monitor is back.")
                : .failed("Restarted DisplayLink, but the monitor is still missing. Unplug its cable from the dock, wait 10 seconds, and plug it back in.")
        }
        return Displays.screenCount() > before
            ? .done("Your monitor is back on.")
            : .failed("Turned it on in DisplayLink, but the monitor didn't light up. Check it's switched on and its cable is plugged into the dock. \(Support.stillNotWorking)")
    }

    private static let bluetoothRefused = "Netfix isn't allowed to use Bluetooth, so nothing changed. Click again to be asked again."

    /// Quits the VPN's app (force-quitting it if it doesn't respond within 5 seconds), then opens it again.
    private static func restartVPNApp(providerID: String, name: String) async -> Outcome {
        let candidates = VPN.appBundleIDCandidates(providerID: providerID)
        let running = NSWorkspace.shared.runningApplications.filter { app in
            guard let id = app.bundleIdentifier, app.activationPolicy != .prohibited else { return false }
            return candidates.contains(id)
        }
        let appURL = running.first?.bundleURL
            ?? candidates.lazy.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }.first
        guard let appURL else { return .failed("Couldn't find the app for \(name). Quit it and open it again yourself.") }

        running.forEach { $0.terminate() }
        for _ in 0..<10 where running.contains(where: { !$0.isTerminated }) {
            try? await Task.sleep(for: .milliseconds(500))
        }
        running.filter { !$0.isTerminated }.forEach { $0.forceTerminate() }
        try? await Task.sleep(for: .seconds(1))

        do {
            try await NSWorkspace.shared.openApplication(at: appURL, configuration: NSWorkspace.OpenConfiguration())
            return .done("Restarted \(appURL.deletingPathExtension().lastPathComponent). Sign in again if it asks, then connect.")
        } catch {
            return .failed("Closed the app but couldn't reopen it. Open it from your Applications folder.")
        }
    }

    /// The network service name (e.g. "USB 10/100/1000 LAN") for a device such as en5.
    private static func networkService(for interface: String) async -> String? {
        NetworkInfo.parseServiceOrder(await Shell.run("/usr/sbin/networksetup", ["-listnetworkserviceorder"], timeout: 5).text)[interface]
    }

    /// The shell command that comments out every `/etc/hosts` line naming one of `names` (whole word), marked
    /// "Turned off by Netfix", then refreshes lookups. nil if a name has characters a host name can't have.
    nonisolated static func hostsUnblockCommand(_ names: [String]) -> String? {
        guard !names.isEmpty, names.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" } }) else { return nil }
        let edits = names.map { name in
            let escaped = name.replacingOccurrences(of: ".", with: "\\.")
            return "-e 's/^([^#].*[[:space:]]\(escaped)([[:space:]].*)?)$/# Turned off by Netfix: \\1/'"
        }
        return "/usr/bin/sed -i '' -E \(edits.joined(separator: " ")) /etc/hosts; /usr/bin/dscacheutil -flushcache; /usr/bin/killall -HUP mDNSResponder"
    }

    /// Single-quotes text for the shell.
    nonisolated static func shellQuote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func setWiFiPower(_ on: Bool) -> Bool {
        guard let wifi = CWWiFiClient.shared().interface() else { return false }
        do {
            try wifi.setPower(on)
            return true
        } catch {
            // Fall back to the command-line tool if CoreWLAN refuses.
            guard let name = wifi.interfaceName else { return false }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
            p.arguments = ["-setairportpower", name, on ? "on" : "off"]
            try? p.run()
            p.waitUntilExit()
            return p.terminationStatus == 0
        }
    }

    /// One at a time, off the main thread, so the window keeps working while the password prompt is up.
    private nonisolated static let adminQueue = DispatchQueue(label: "netfix.admin")

    /// Runs a fixed command with administrator rights. macOS shows its password prompt as coming from
    /// Netfix (run inside the app, never through `osascript`, which would show up as "osascript"),
    /// with `reason` as the message.
    nonisolated static func runAsAdmin(_ command: String, reason: String, success: String) async -> Outcome {
        func escape(_ text: String) -> String {
            text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        }
        #if DEBUG
        // Test bench only (macOS/scripts/testbench): the same command, authorized by the bench's sudo instead of the dialog.
        if ProcessInfo.processInfo.environment["NETFIX_BENCH_SUDO"] == "1" {
            let run = await Shell.run("/usr/bin/sudo", ["-n", "/bin/sh", "-c", command], timeout: 60)
            return run.status == 0 ? .done(success) : .failed(run.text)
        }
        #endif
        let source = "do shell script \"\(escape(command))\" with prompt \"\(escape(reason))\" with administrator privileges"
        return await withCheckedContinuation { done in
            adminQueue.async {
                var error: NSDictionary?
                NSAppleScript(source: source)?.executeAndReturnError(&error)
                guard let error else { return done.resume(returning: .done(success)) }
                if (error[NSAppleScript.errorNumber] as? Int) == -128 { return done.resume(returning: .cancelled) }
                done.resume(returning: .failed(error[NSAppleScript.errorMessage] as? String ?? "That didn't work."))
            }
        }
    }

    private static func url(for destination: Fix.Destination) -> URL {
        let settings = "x-apple.systempreferences:"
        switch destination {
        case .wifiSettings: return URL(string: settings + "com.apple.wifi-settings-extension")!
        case .networkSettings: return URL(string: settings + "com.apple.Network-Settings.extension")!
        case .storageSettings: return URL(string: settings + "com.apple.settings.Storage")!
        case .batterySettings: return URL(string: settings + "com.apple.Battery-Settings.extension")!
        case .activityMonitor: return URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app")
        // Visiting a plain-http page makes public Wi‑Fi show its sign-in page.
        case .soundSettings: return URL(string: settings + "com.apple.Sound-Settings.extension")!
        case .cameraPrivacy: return URL(string: settings + "com.apple.preference.security?Privacy_Camera")!
        case .microphonePrivacy: return URL(string: settings + "com.apple.preference.security?Privacy_Microphone")!
        case .screenRecordingPrivacy: return URL(string: settings + "com.apple.preference.security?Privacy_ScreenCapture")!
        case .bluetoothSettings: return URL(string: settings + "com.apple.BluetoothSettings")!
        case .localNetworkPrivacy: return URL(string: settings + "com.apple.preference.security?Privacy_LocalNetwork")!
        case .accessibilityDisplay: return URL(string: settings + "com.apple.Accessibility-Settings.extension?Display")!
        case .wallpaperSettings: return URL(string: settings + "com.apple.Wallpaper-Settings.extension")!
        case .displayLink: return NSWorkspace.shared.urlForApplication(withBundleIdentifier: Displays.displayLinkBundleID)
            ?? URL(fileURLWithPath: "/Applications/DisplayLink Manager.app")
        }
    }
}

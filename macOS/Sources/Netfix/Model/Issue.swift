import Foundation

/// What a plain-language result is about. Used to group results and to list what's healthy.
enum Topic: String, CaseIterable, Identifiable {
    // Network (ordered bottom-up, like the OSI layers they come from)
    case outside, connection, router, vpn, websites, incoming
    // This Mac
    case processor, memory, networkUsage, storage, temperature, battery, displays, dock, printers, upkeep
    // Calls (Teams, Zoom and other call apps), and Bluetooth
    case sound, microphone, callAudio, camera, screenSharing, bluetooth
    // Saved sign-ins in browsers (the Sign-in problems scan)
    case signIn

    var id: String { rawValue }

    /// Checks of this Mac itself (not the network), grouped under "This Mac" in the results.
    var isMac: Bool { [.processor, .memory, .networkUsage, .storage, .temperature, .battery, .displays, .dock, .printers, .upkeep,
                       .sound, .microphone, .callAudio, .camera, .screenSharing, .bluetooth, .signIn].contains(self) }

    var name: String {
        switch self {
        case .outside: "Outside your control"
        case .connection: "Wi‑Fi / cable"
        case .router: "Router"
        case .vpn: "VPN"
        case .incoming: "Connections from other devices"
        case .websites: "Websites"
        case .processor: "Processor"
        case .memory: "Memory"
        case .networkUsage: "Network use by apps"
        case .storage: "Storage"
        case .temperature: "Temperature"
        case .displays: "Monitors"
        case .dock: "Dock"
        case .upkeep: "Restarts"
        case .battery: "Battery & sleep"
        case .printers: "Printers"
        case .bluetooth: "Bluetooth"
        case .signIn: "Sign-ins"
        case .sound: "Sound"
        case .microphone: "Microphone"
        case .callAudio: "Call app speaker & microphone"
        case .camera: "Camera"
        case .screenSharing: "Call app permissions"
        }
    }

    var symbol: String {
        switch self {
        case .outside: "bolt.trianglebadge.exclamationmark"
        case .connection: "wifi"
        case .router: "wifi.router"
        case .vpn: "lock.shield"
        case .incoming: "shield.lefthalf.filled"
        case .websites: "safari"
        case .processor: "cpu"
        case .memory: "memorychip"
        case .networkUsage: "arrow.up.arrow.down"
        case .storage: "internaldrive"
        case .temperature: "thermometer.medium"
        case .displays: "display.2"
        case .dock: "dock.rectangle"
        case .upkeep: "arrow.clockwise"
        case .battery: "battery.75percent"
        case .printers: "printer"
        case .bluetooth: "dot.radiowaves.left.and.right"
        case .signIn: "person.badge.key"
        case .sound: "speaker.wave.2"
        case .microphone: "mic"
        case .callAudio: "headphones"
        case .camera: "video"
        case .screenSharing: "rectangle.on.rectangle"
        }
    }
}

/// A problem explained for a non-technical user, with ways to fix it.
struct Issue: Identifiable, Hashable {
    enum Severity: Int, Comparable {
        case warning, problem
        static func < (a: Severity, b: Severity) -> Bool { a.rawValue < b.rawValue }
    }

    let id: String
    var severity: Severity
    var topic: Topic
    var title: String
    var explanation: String
    /// One-click fixes, best first.
    var fixes: [Fix] = []
    /// Step-by-step instructions for things Netfix can't do for the user.
    var steps: [String] = []
    /// Jargon-y detail for the curious, hidden by default.
    var technical: String?
}

/// Something that's fine, shown in the "looks good" list.
struct HealthItem: Identifiable, Hashable {
    var id: Topic { topic }
    let topic: Topic
    let detail: String
}

/// A one-click fix. Anything that changes the Mac is only run after the user clicks it (or, with **Fix problems
/// automatically** on in Settings, the few safe ones in `runsAutomatically`), and quitting an app asks for confirmation first.
enum Fix: Hashable {
    case quitApp(name: String, bundleID: String)
    case turnWiFiOn
    case restartWiFi
    case renewAddress(interface: String)
    /// The usual release/renew/flush list: gives up the address, clears the address and
    /// website lookup caches, asks for a new address, and restarts Wi‑Fi when that's the connection.
    case resetConnection(interface: String)
    case disconnectVPN(serviceID: String, name: String)
    case restartVPNApp(providerID: String, name: String)
    case resetNetworkPort(interface: String)
    case useAutomaticAddress(interface: String)
    /// Turns off the `/etc/hosts` lines that block these sites (commented out, so they can be put back).
    case unblockSites(names: [String])
    /// Deletes wide routes a VPN left behind (e.g. "0.0.0.0/1").
    case removeLeftoverRoutes(routes: [String])
    /// Quits a browser, deletes its cookies for sign-in pages (`SignIns.signInSites`), and opens it again.
    case clearSignIns(bundleID: String, name: String)
    /// Quits a browser, deletes all its cookies and cached pages, and opens it again (an added check).
    case clearBrowserData(bundleID: String, name: String)
    case enableNetworkService(service: String)
    case unmuteSpeakers
    case turnUpMicrophone
    case useMacSpeakers
    /// Switches the Mac back to the speaker and/or microphone the user picked for calls (names shown on the button).
    case useCallPicks(speaker: String?, microphone: String?)
    case restartSound
    /// Clears a call app's camera, microphone or screen permission so it asks again (`tccutil reset`).
    case resetPermission(service: String, bundleID: String, app: String)
    /// Switches monitors back on in DisplayLink Manager (its `EnabledDisplays` setting) and restarts it.
    case turnOnDockMonitors(keys: [String])
    /// Quits and reopens DisplayLink Manager so it looks for the dock's monitors again.
    case restartDisplayLink
    /// The user's answer to "Did you unplug a monitor?": Netfix now expects `monitors` on this dock. `none`: they
    /// use the dock without monitors.
    case monitorsUnpluggedOnPurpose(dock: String, monitors: Int, none: Bool)
    /// The user's answer to "Trying to use two monitors?": they only use one with this dock.
    case onlyOneMonitor(dock: String)
    /// Wakes sleeping screens, like moving the mouse (`caffeinate -u`).
    case wakeScreens
    /// Turns off mirroring so each screen shows its own picture.
    case stopMirroring
    case turnBluetoothOn
    /// Turns Bluetooth off and on, which reconnects headphones, mice and keyboards.
    case restartBluetooth
    /// Makes the Mac's own microphone the one in use, so Bluetooth headphones keep their full sound.
    case useMacMicrophone
    /// Makes this speaker or pair of headphones the one sound plays from.
    case useSpeaker(uid: String, name: String)
    /// Connects paired Bluetooth headphones and plays sound through them.
    case connectBluetooth(address: String, name: String)
    /// Resumes a paused printer (`cupsenable`).
    case resumePrinter(queue: String, name: String)
    /// Cancels this user's waiting jobs on one printer (`cancel -a`).
    case clearPrintQueue(queue: String, name: String)
    /// Deletes Time Machine's local snapshots on this Mac (backups on the backup drive aren't touched).
    case removeSnapshots
    case open(Destination)

    enum Destination: Hashable {
        case wifiSettings, networkSettings, storageSettings, batterySettings
        case activityMonitor
        case soundSettings, cameraPrivacy, microphonePrivacy, screenRecordingPrivacy
        /// DisplayLink Manager, the app that runs monitors plugged into a DisplayLink dock.
        case displayLink
        case bluetoothSettings, localNetworkPrivacy, accessibilityDisplay, wallpaperSettings
    }

    var label: String {
        switch self {
        case .quitApp(let name, _): "Quit \(name)"
        case .turnWiFiOn: "Turn Wi‑Fi on"
        case .restartWiFi: "Restart Wi‑Fi"
        case .renewAddress: "Rejoin the network"
        case .resetConnection: "Reset the connection"
        case .disconnectVPN: "Turn off VPN"
        case .restartVPNApp: "Restart VPN app"
        case .resetNetworkPort: "Reset cable connection"
        case .useAutomaticAddress: "Fix network settings"
        case .unblockSites: "Remove the block"
        case .removeLeftoverRoutes: "Clear old VPN settings"
        case .clearSignIns: "Clear old sign-ins"
        case .clearBrowserData: "Clear cookies and cache"
        case .enableNetworkService: "Turn this connection back on"
        case .unmuteSpeakers: "Turn sound on"
        case .turnUpMicrophone: "Turn microphone up"
        case .useMacSpeakers: "Use Mac speakers"
        case .useCallPicks(let speaker, let microphone):
            switch (speaker, microphone) {
            case let (s?, m?) where s == m: "Switch to \(s)"
            case (_?, _?): "Switch to your speaker and microphone"
            case let (s?, nil): "Switch to \(s)"
            case let (nil, m?): "Switch to \(m)"
            case (nil, nil): "Switch to your picks"
            }
        case .restartSound: "Restart sound"
        case .resetPermission(_, _, let app): "Let \(app) ask again"
        case .turnOnDockMonitors(let keys): keys.count == 1 ? "Turn monitor back on" : "Turn monitors back on"
        case .restartDisplayLink: "Restart DisplayLink"
        case .monitorsUnpluggedOnPurpose(_, _, let none): none ? "No, I don't use monitors with it" : "Yes, I unplugged it"
        case .onlyOneMonitor: "I only use one monitor"
        case .turnBluetoothOn: "Turn Bluetooth on"
        case .restartBluetooth: "Restart Bluetooth"
        case .useMacMicrophone: "Use Mac microphone"
        case .useSpeaker(_, let name): "Use \(name)"
        case .connectBluetooth(_, let name): "Connect \(name)"
        case .resumePrinter: "Resume printer"
        case .clearPrintQueue: "Cancel stuck print jobs"
        case .removeSnapshots: "Remove Time Machine snapshots"
        case .wakeScreens: "Wake screens"
        case .stopMirroring: "Use as separate screen"
        case .open(.wifiSettings): "Open Wi‑Fi settings"
        case .open(.networkSettings): "Open Network settings"
        case .open(.storageSettings): "Open Storage settings"
        case .open(.batterySettings): "Open Battery settings"
        case .open(.activityMonitor): "Open Activity Monitor"
        case .open(.displayLink): "Open DisplayLink Manager"
        case .open(.bluetoothSettings): "Open Bluetooth settings"
        case .open(.localNetworkPrivacy): "Open Privacy settings"
        case .open(.accessibilityDisplay): "Open Accessibility settings"
        case .open(.wallpaperSettings): "Open Wallpaper settings"
        case .open(.soundSettings): "Open Sound settings"
        case .open(.cameraPrivacy), .open(.microphonePrivacy), .open(.screenRecordingPrivacy): "Open Privacy settings"
        }
    }

    var symbol: String {
        switch self {
        case .quitApp: "xmark.app"
        case .turnWiFiOn, .restartWiFi: "wifi"
        case .renewAddress: "arrow.triangle.2.circlepath"
        case .resetConnection: "arrow.counterclockwise"
        case .disconnectVPN: "lock.slash"
        case .restartVPNApp: "arrow.clockwise"
        case .resetNetworkPort: "cable.connector"
        case .useAutomaticAddress: "wand.and.stars"
        case .unblockSites: "lock.open"
        case .removeLeftoverRoutes: "lock.slash"
        case .clearSignIns: "person.badge.key"
        case .clearBrowserData: "arrow.clockwise.circle"
        case .enableNetworkService: "power"
        case .unmuteSpeakers, .useMacSpeakers: "speaker.wave.2"
        case .useCallPicks: "headphones"
        case .turnUpMicrophone: "mic"
        case .restartSound: "arrow.clockwise"
        case .resetPermission: "hand.raised"
        case .turnOnDockMonitors: "display"
        case .restartDisplayLink: "arrow.clockwise"
        case .monitorsUnpluggedOnPurpose, .onlyOneMonitor: "checkmark"
        case .turnBluetoothOn, .restartBluetooth: "dot.radiowaves.left.and.right"
        case .useMacMicrophone: "mic"
        case .useSpeaker, .connectBluetooth: "headphones"
        case .resumePrinter: "play.circle"
        case .clearPrintQueue: "xmark.circle"
        case .removeSnapshots: "externaldrive.badge.minus"
        case .wakeScreens: "sun.max"
        case .stopMirroring: "rectangle.split.2x1"
        case .open: "arrow.up.forward.app"
        }
    }

    /// Fix all runs it: it changes something to fix the problem. Buttons that only open settings, and answers to a
    /// question ("Yes, I unplugged it"), aren't run by Fix all.
    var runsInFixAll: Bool {
        switch self {
        case .open, .monitorsUnpluggedOnPurpose, .onlyOneMonitor: false
        default: true
        }
    }

    /// With **Fix problems automatically** on (`Preferences.fixAutomatically`), Netfix runs it by itself as soon as a
    /// scan finds the problem. Only fixes that put back what the user expects, ask nothing (no password, no
    /// confirmation) and can't lose work. Left out on purpose: anything with a password or confirmation, answers
    /// to a question, sound the user may have muted or moved on purpose (unmuting, switching speakers or
    /// microphones), mirroring (presentations), VPNs (often needed), and connecting headphones that
    /// are only paired.
    var runsAutomatically: Bool {
        switch self {
        case .turnWiFiOn, .restartWiFi, .turnBluetoothOn, .wakeScreens, .resumePrinter, .useCallPicks: true
        default: false
        }
    }

    /// Cuts sound or the connection for a moment, so it's never run automatically during a call.
    var interruptsCalls: Bool {
        switch self {
        case .restartWiFi, .useCallPicks: true
        default: false
        }
    }

    /// macOS will ask for an administrator password.
    var needsAdmin: Bool {
        switch self {
        case .renewAddress, .resetConnection, .resetNetworkPort, .useAutomaticAddress, .enableNetworkService, .restartSound,
             .unblockSites, .removeLeftoverRoutes: true
        default: false
        }
    }

    /// Text for an extra confirmation step, for fixes that could lose the user's work.
    var confirmation: String? {
        switch self {
        case .quitApp(let name, _):
            "\(name) will be asked to quit. If you have unsaved work, it will give you a chance to save it first."
        case .restartVPNApp(_, let name):
            "\(name) will quit and open again. The VPN disconnects for a moment."
        case .resetConnection:
            "You'll be offline for about 15 seconds. Netfix lets go of your network address, clears your Mac's saved addresses and website lookups, gets a new address and restarts Wi‑Fi. Calls and downloads in progress will drop."
        case .resetNetworkPort:
            "Your cable connection will switch off for a few seconds and come back, like unplugging the cable."
        case .restartSound:
            "Sound stops for a moment and comes back. In a call, you may need to pick your speakers and microphone again."
        case .restartBluetooth:
            "Bluetooth turns off for a few seconds. Headphones, mice and keyboards reconnect by themselves. In a call, your sound may switch to the Mac for a moment."
        case .clearPrintQueue(_, let name):
            "Your waiting print jobs on \(name) are cancelled. Print them again once the printer works."
        case .removeSnapshots:
            "Time Machine keeps copies of today's changes on your Mac, in case the backup drive isn't plugged in. Removing them frees space, but you won't be able to restore today's changes from them until your next backup. Your backups on the backup drive aren't touched."
        case .resetPermission(let service, _, let app):
            "\(app) will quit. Open it again, and click Allow when it asks to use your \(service == "ScreenCapture" ? "screen" : service.lowercased())."
        case .turnOnDockMonitors, .restartDisplayLink:
            "DisplayLink Manager will close and open again. Your other monitors may go dark for a few seconds."
        case .useAutomaticAddress:
            "This replaces network settings that were typed in by hand. Netfix shows you the old ones afterwards, in case you need them."
        case .clearBrowserData(_, let name):
            "Save anything you're working on in \(name) first. \(name) closes and opens again. Netfix clears all its cookies and cached pages, so websites load their newest version. You'll be signed out of websites and need to sign in again. Saved passwords, bookmarks and history stay."
        case .clearSignIns(_, let name):
            "\(name) closes and opens again. Netfix removes its saved sign-ins for sign-in pages (like Microsoft), so you sign in again there. Other websites stay as they are after any restart of \(name)."
        case .unblockSites(let names):
            "Netfix turns off the lines in your Mac's hosts file that block \(names.prefix(3).joined(separator: ", "))\(names.count > 3 ? " and \(names.count - 3) more" : ""). They stay in the file, marked “Turned off by Netfix”, so they can be put back."
        default:
            nil
        }
    }
}

struct CheckupResult {
    enum Kind { case checkup, connectionTest, calls }

    var issues: [Issue]
    var healthy: [HealthItem]
    /// Topics that couldn't be checked because a more basic problem got in the way.
    var blocked: [Topic]
    var kind: Kind = .checkup
    /// Which scan produced it: the full checkup or a custom scan (used for "Check again" and the summary).
    var scope: CheckScope = .full
    var date = Date.now
    /// Every printer and whether it answers (hardware scan and full checkup).
    var printers: [Printers.Status] = []
    /// Why a check in `blocked` was skipped, when it isn't "fix the problem above first" (e.g. a permission said no).
    var skipped: [Topic: String] = [:]

    var problemCount: Int { issues.filter { $0.severity == .problem }.count }

    var headline: String {
        switch (issues.count, problemCount) {
        case (0, _): kind == .connectionTest ? "Your connection held up" : "Everything looks good"
        case (1, 1): "We found a problem"
        case (1, _): "We found something worth a look"
        case (let n, _): "We found \(n) things to look at"
        }
    }
}

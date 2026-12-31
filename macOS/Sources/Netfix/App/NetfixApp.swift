import AppKit
import CoreAudio
import SwiftUI

/// Started by `NetfixLauncher` unless it was run as the `netfix` command line.
struct NetfixApp: App {
    static let mainWindowID = "main"

    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var state = AppState()
    @ObservedObject private var prefs = Preferences.shared

    var body: some Scene {
        // A single window: reopening it from the menu bar brings it back instead of opening another.
        Window("Netfix", id: Self.mainWindowID) {
            ContentView()
                .environmentObject(state)
                .environmentObject(state.connectivity)
                .environmentObject(prefs)
                .tint(prefs.accent.color)
                .frame(minWidth: 760, minHeight: 560)
                .background(WindowOpenerCapture())
                #if DEBUG
                .onAppear { DebugSnapshot.runIfRequested(state: state); DebugFixes.runIfRequested(); DebugBench.runIfRequested(state: state) }
                #endif
        }
        // Resizable down to the content's minimum size. (A `Window` otherwise tracks its content's size,
        // which keeps re-laying out the window and pins the CPU.)
        .windowResizability(.contentMinSize)
        .commands {
            CommandMenu("Diagnose") {
                Button("Run All Layers") { state.runInBackground(OSILayer.allCases) }
                    .keyboardShortcut("r", modifiers: [.command])
                    .disabled(state.isRunning)
            }
        }

        Settings {
            SettingsView()
                .environmentObject(state)
                .environmentObject(prefs)
                .tint(prefs.accent.color)
                .frame(width: 560, height: 520)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor
    func applicationDidFinishLaunching(_ notification: Notification) {
        let prefs = Preferences.shared
        prefs.applyAppearance()
        // The app bundle has its icon; a bare developer build borrows it from the project.
        if Bundle.main.bundleIdentifier == nil, let icon = NSImage(contentsOfFile: "macOS/assets/AppIcon-1024.png") {
            NSApp.applicationIconImage = icon
        }
        StatusBarController.shared.start()
        // Hide the Dock icon whenever the last window closes and Netfix stays in the menu bar.
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { note in
            MainActor.assumeIsolated {
                guard Preferences.shared.keepInMenuBar, let closing = note.object as? NSWindow, closing.canBecomeMain else { return }
                if !NSApp.windows.contains(where: { $0 !== closing && $0.isVisible && $0.canBecomeMain }) {
                    WindowPresence.hideDockIcon()
                }
            }
        }

        let isSnapshot = ProcessInfo.processInfo.environment["NETFIX_SNAPSHOT"] != nil
        if prefs.keepInMenuBar, prefs.startHidden, !isSnapshot {
            // Start in the menu bar only: close the window SwiftUI opened and hide the Dock icon.
            DispatchQueue.main.async {
                NSApp.windows.filter(\.canBecomeMain).forEach { $0.close() }
                WindowPresence.hideDockIcon()
            }
        } else {
            // Needed when launched as a bare SwiftPM executable (e.g. `swift run`).
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    /// Opening Netfix again (Finder, Spotlight, the Dock) while it runs in the menu bar brings the window
    /// back. Without this the Dock icon returns but the window doesn't, because a closed `Window` isn't reopened.
    @MainActor
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { WindowPresence.showMainWindow() }
        return true
    }

    /// Quit when the window closes, unless the user keeps Netfix in the menu bar.
    @MainActor
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !Preferences.shared.keepInMenuBar
    }
}

#if DEBUG
/// Debug-only: `NETFIX_SNAPSHOT=/path/prefix` saves PNGs of the window after exercising
/// the dashboard, for checking the UI without screen-recording permission.
@MainActor
enum DebugSnapshot {
    static func runIfRequested(state: AppState) {
        guard let prefix = ProcessInfo.processInfo.environment["NETFIX_SNAPSHOT"] else { return }
        Task {
            // NETFIX_SNAPSHOT_SIZE=760x560: check the layout at that window size (e.g. the smallest allowed).
            if let size = ProcessInfo.processInfo.environment["NETFIX_SNAPSHOT_SIZE"]?.split(separator: "x").compactMap({ Double($0) }),
               size.count == 2, let window = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }) {
                window.setContentSize(NSSize(width: size[0], height: size[1]))
            }
            try? await Task.sleep(for: .seconds(1))
            save("\(prefix)-start.png")
            state.showExtraChecks = true
            try? await Task.sleep(for: .seconds(1))
            save("\(prefix)-start-extras.png")
            state.showExtraChecks = false
            state.showDeviceInfo()
            while state.deviceInfo == nil { try? await Task.sleep(for: .milliseconds(200)) }
            state.showingDeviceInfo = false
            render(DeviceInfoView(scrolls: false), state: state, to: "\(prefix)-device-info.png")
            try? DeviceInfo.text(state.deviceInfo ?? []).write(toFile: "\(prefix)-device-info.txt", atomically: true, encoding: .utf8)
            state.screen = .customScans
            try? await Task.sleep(for: .seconds(1))
            save("\(prefix)-custom.png")
            let lists: Set<String> = ["Sound devices", "Hardware list", "Network list"]
            state.openHealthGroups.formUnion(lists)
            try? await Task.sleep(for: .seconds(6))   // the lists load (printers take a couple of seconds)
            save("\(prefix)-custom-open.png")
            state.openHealthGroups.subtract(lists)
            state.screen = .checkup
            state.runCheckup()
            while state.isCheckingUp { try? await Task.sleep(for: .milliseconds(200)) }
            try? await Task.sleep(for: .seconds(1))
            save("\(prefix)-checkup.png")
            // Check sound & camera: a real run on this Mac, then sample problems.
            state.runCallCheck()
            while state.isCheckingCalls { try? await Task.sleep(for: .milliseconds(200)) }
            render(CallCheckBox(), state: state, to: "\(prefix)-calls.png")
            let speakers = Calls.AudioDevice(id: 1, name: "DELL U2720Q", muted: false, volume: 0.6, transport: kAudioDeviceTransportTypeHDMI)
            let sample = Calls.evaluate(speakers: speakers, microphone: Calls.AudioDevice(id: 2, name: "MacBook Pro Microphone", muted: true, volume: 0.5, transport: kAudioDeviceTransportTypeBuiltIn),
                                        builtInSpeakers: speakers, cameras: ["FaceTime HD Camera"], soundRunning: true,
                                        denials: [Calls.Denial(permission: .microphone, bundleID: "us.zoom.xos", app: "Zoom")])
            state.showCallResult(CheckupResult(issues: sample.issues, healthy: sample.healthy, blocked: [], kind: .calls))
            render(CallCheckBox(), state: state, to: "\(prefix)-calls-demo.png")
            var demo = NetworkAdvisor.plainIssue(for: .weakSignal, interface: "en0")
            demo.severity = .warning
            state.showCheckupResult(CheckupResult(
                issues: [
                    OutsideCauseDetector.issue(for: .powerCut(since: Date().addingTimeInterval(-240), restored: nil)),
                    Issue(id: "cpu-demo", severity: .problem, topic: .processor,
                          title: "Google Chrome is working your Mac hard",
                          explanation: "It's using about 62% of your Mac's power, so everything else feels slow.",
                          fixes: [.quitApp(name: "Google Chrome", bundleID: "com.google.Chrome")],
                          steps: ["Close the tabs or windows you aren't using in Google Chrome.", "Still slow? Quit Google Chrome, then open it again."],
                          technical: "Google Chrome: 496% CPU (of 8 cores)"),
                    NetworkAdvisor.plainIssue(for: .localDNSDown, interface: "en0"),
                    demo,
                ],
                healthy: [HealthItem(topic: .memory, detail: "35% free"), HealthItem(topic: .storage, detail: "352 GB free")],
                blocked: [.printers]))
            try? await Task.sleep(for: .seconds(1))
            save("\(prefix)-demo.png")
            Preferences.shared.showMoreDetails = true
            state.screen = .dashboard
            state.selectedLayer = .physical
            try? await Task.sleep(for: .seconds(1))
            save("\(prefix)-dashboard.png")
            state.selectedLayer = nil
            Preferences.shared.showMoreDetails = false
            state.screen = .checkup
            state.showCheckupResult(CheckupResult(issues: [], healthy: [], blocked: []))
            state.runConnectionTest(seconds: 2)
            try? await Task.sleep(for: .seconds(4))
            save("\(prefix)-network.png")
            state.screen = .settings
            try? await Task.sleep(for: .seconds(1))
            save("\(prefix)-settings.png")
            state.settingsTab = .notifications
            try? await Task.sleep(for: .seconds(1))
            save("\(prefix)-settings-notifications.png")
            state.settingsTab = .appearance
            try? await Task.sleep(for: .seconds(1))
            save("\(prefix)-settings-appearance.png")
            NSApp.terminate(nil)
        }
    }

    /// Renders one view on its own (for parts of a screen that are below the fold).
    private static func render(_ view: some View, state: AppState, to path: String) {
        let renderer = ImageRenderer(content: view.environmentObject(state).environmentObject(Preferences.shared)
            .frame(width: 700).padding(20).background(Color(nsColor: .windowBackgroundColor)))
        renderer.scale = 2
        guard let image = renderer.nsImage, let tiff = image.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: URL(fileURLWithPath: path))
    }

    private static func save(_ path: String) {
        guard let view = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain })?.contentView?.superview,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}
/// Debug-only: `NETFIX_RUN_FIX=restartBluetooth` (or `turnBluetoothOn`, which first turns Bluetooth off, or
/// `connectBluetooth` with `NETFIX_FIX_ADDRESS` and `NETFIX_FIX_NAME`) runs that
/// fix inside the app, where macOS checks the app's own permissions, writes the outcome to `NETFIX_RUN_FIX_OUT`,
/// then quits. For testing fixes that need the .app bundle.
@MainActor
enum DebugFixes {
    /// Debug builds only: runs the fix named in NETFIX_RUN_FIX, writes the outcome to NETFIX_RUN_FIX_OUT, then quits.
    static func runIfRequested() {
        let env = ProcessInfo.processInfo.environment
        guard let name = env["NETFIX_RUN_FIX"], let out = env["NETFIX_RUN_FIX_OUT"] else { return }
        Task {
            var log = ""
            switch name {
            case "restartBluetooth":
                log = "outcome: \(await FixRunner.perform(.restartBluetooth))"
            case "turnBluetoothOn":
                log = "turned off first: \(await Bluetooth.setPower(false))\n"
                try? await Task.sleep(for: .seconds(2))
                log += "outcome: \(await FixRunner.perform(.turnBluetoothOn))"
            case "connectBluetooth":
                let address = env["NETFIX_FIX_ADDRESS"] ?? "", device = env["NETFIX_FIX_NAME"] ?? ""
                log = "outcome: \(await FixRunner.perform(.connectBluetooth(address: address, name: device)))\n"
                log += "output now: \(Calls.defaultDevice(input: false)?.name ?? "none")"
            default:
                log = "unknown fix \(name)"
            }
            try? log.write(toFile: out, atomically: true, encoding: .utf8)
            NSApp.terminate(nil)
        }
    }
}

/// Debug-only test bench hook (`macOS/scripts/testbench/run.sh`): `NETFIX_BENCH_OUT=<file>` runs a scan
/// (`NETFIX_BENCH_SCOPE`: network (default), local, performance, signin or full; no prompts; plus the speed test with `NETFIX_BENCH_SPEED=1`), writes every issue
/// with its fix buttons to the file, then, if `NETFIX_BENCH_FIX` names a button (e.g. "Turn Wi‑Fi on"), clicks
/// the first one with that label (or the first offered of "A|B"; "FIX ALL" runs Fix all's plan) and writes the outcome. Then quits. Admin fixes run the same command through
/// `sudo -n` when `NETFIX_BENCH_SUDO=1` (see `FixRunner.runAsAdmin`).
@MainActor
enum DebugBench {
    /// Debug builds only: runs the bench scan (and button) when NETFIX_BENCH_OUT is set, writes the report, then quits.
    static func runIfRequested(state: AppState) {
        let env = ProcessInfo.processInfo.environment
        guard let out = env["NETFIX_BENCH_OUT"] else { return }
        NSApp.windows.filter(\.canBecomeMain).forEach { $0.orderOut(nil) }
        Task {
            let scope: CheckScope = switch env["NETFIX_BENCH_SCOPE"] {
            case "local": .local
            case "performance": .performance
            case "signin": .signIn
            case "full": .full
            default: .network
            }
            let result = await state.diagnose(scope, interactive: false)
            var log = "issues: \(result.issues.count)\n"
            for issue in result.issues {
                log += "issue: [\(issue.severity == .problem ? "problem" : "warning")] \(issue.id) | \(issue.title)\n"
                for fix in issue.fixes { log += "  button: \(fix.label)\n" }
            }
            log += "blocked: \(result.blocked.map(\.rawValue).joined(separator: ", "))\n"
            let plan = AppState.fixAllPlan(result.issues)
            log += "fix all: \(plan.isEmpty ? "nothing" : plan.map { "\($0.fix.label) (\($0.issueID))" }.joined(separator: " · "))\n"
            // "FIX ALL": run Fix all's plan, like clicking Fix all and confirming.
            if env["NETFIX_BENCH_FIX"] == "FIX ALL" {
                for step in plan {
                    switch await FixRunner.perform(step.fix) {
                    case .done(let text): log += "ran: \(step.fix.label) → done | \(text)\n"
                    case .cancelled: log += "ran: \(step.fix.label) → cancelled\n"
                    case .failed(let text): log += "ran: \(step.fix.label) → failed | \(text)\n"
                    }
                }
            // "A|B": click the first of these buttons that's offered.
            } else if let list = env["NETFIX_BENCH_FIX"], !list.isEmpty {
                let offered = result.issues.flatMap(\.fixes)
                let wanted = list.split(separator: "|").map(String.init).first { label in offered.contains { $0.label == label } } ?? list
                if let fix = offered.first(where: { $0.label == wanted }) {
                    switch await FixRunner.perform(fix) {
                    case .done(let text): log += "clicked: \(wanted)\nresult: done | \(text)\n"
                    case .cancelled: log += "clicked: \(wanted)\nresult: cancelled\n"
                    case .failed(let text): log += "clicked: \(wanted)\nresult: failed | \(text)\n"
                    }
                } else {
                    log += "clicked: none (no \"\(wanted)\" button offered)\n"
                }
            }
            try? log.write(toFile: out, atomically: true, encoding: .utf8)
            NSApp.terminate(nil)
        }
    }
}

#endif

import AppKit
import Combine
import CoreWLAN
import Foundation

enum CheckupPhase {
    case idle
    case running(step: String, progress: Double)
    case done(CheckupResult)

    var isIdle: Bool { if case .idle = self { true } else { false } }
}

/// Which checks to run: the full checkup, a custom scan, or only layers 1–4 (the dropped-connection check);
/// the home screen offers the full checkup plus three quicker custom scans (performance, network, hardware).
enum CheckScope {
    /// This Mac's health, layers 1–4, and everything else the custom scans look at (the "Check My Device" button).
    case full
    /// Layers 1–4 and printers, no Mac health (the "Network" custom scan).
    case network
    /// Layers 1–4 only: works offline.
    case local
    /// This Mac's health only: works offline.
    case mac
    /// Apps hogging the processor, memory or network, and Low Power Mode: works offline.
    case performance
    /// Storage, temperature, monitors, the dock, battery and charger and restarts: works offline,
    /// takes about a second.
    case hardware
    /// Saved sign-ins for sign-in pages in the browsers this Mac uses (the Sign-in problems scan).
    case signIn

    /// Looks at what's running: processor, memory, network use by apps, Low Power Mode.
    var checksPerformance: Bool { [.full, .mac, .performance].contains(self) }
    /// Looks at this Mac itself: storage, temperature, restarts.
    var checksHardware: Bool { [.full, .mac, .hardware].contains(self) }
    /// Runs layers 1–4.
    var checksLocalNetwork: Bool { [.full, .network, .local].contains(self) }
    /// Sound, camera, call apps and Bluetooth (the full checkup; the Sound scan runs them on its own).
    var checksSound: Bool { self == .full }
}

/// Shared state behind the checkup and the network details view, so results from one show up in the other.
@MainActor
final class AppState: ObservableObject {
    @Published private(set) var reports: [OSILayer: LayerReport] = [:]
    @Published private(set) var running: Set<OSILayer> = []

    // UI state lives here rather than in SwiftUI `@State`: the Command Line Tools SDK
    // ships `@State` as a macro without its compiler plugin, so `@State` won't build there.
    @Published var screen: Screen? = .checkup
    @Published var settingsTab: SettingsView.Tab = .general
    /// What happened with the last diagnostic report (shown under the button).
    @Published private(set) var reportMessage: String?
    @Published private(set) var isMakingReport = false
    @Published var selectedLayer: OSILayer?

    // "Check My Device"
    @Published private(set) var checkup: CheckupPhase = .idle
    /// What the checkup showing (or running) covers: the full checkup or one custom scan.
    @Published private(set) var checkupScope: CheckScope = .full
    // The one-minute connection test, offered on Check My Device ("Still cutting out?")
    @Published private(set) var networkTest: CheckupPhase = .idle
    /// "Trouble with sound, camera or Bluetooth?": sound, microphone, camera and call-app permissions (see `Calls`).
    @Published private(set) var callCheck: CheckupPhase = .idle
    /// A fix waiting for the user to confirm (e.g. quitting an app).
    @Published var pendingFix: Fix?
    /// A permission the scan needs and macOS won't ask for again (Local Network): Netfix asks itself, before skipping.
    @Published private(set) var permissionPrompt: PermissionPrompt?
    private var permissionAnswer: CheckedContinuation<Bool, Never>?

    struct PermissionPrompt: Equatable {
        let title: String
        let message: String
    }
    @Published private(set) var fixesInProgress: Set<Fix> = []
    /// Result of the last fix the user ran, keyed by issue ID.
    @Published private(set) var fixMessages: [String: String] = [:]
    /// Problems shown in the results that went away by themselves or after a fix (found by `recheck`), shown as "Fixed".
    @Published private(set) var resolvedIssues: [Issue] = []
    /// The same for the Sound, camera & Bluetooth box.
    @Published private(set) var resolvedCallIssues: [Issue] = []
    /// Result groups ("Wi‑Fi & network", "This Mac") the user has opened to see each check.
    @Published var openHealthGroups: Set<String> = []

    let connectivity: ConnectivityMonitor
    /// Background check that notifies the user when the connection becomes unstable.
    let watcher: ConnectionWatcher
    /// Every speaker and microphone, with Play sound, Test mic and Use this (shown in Check sound & camera).
    let sound = SoundTester()
    /// Moves sound and the microphone back to the user's call picks when another device connects.
    let callKeeper = CallDeviceKeeper()
    private let engine: DiagnosticEngine

    /// `headless`: for the `netfix` command line (`MacCLI`): runs scans only. No watchers, background checks,
    /// live re-checks, sound device changes or menu bar icon.
    init(headless: Bool = false) {
        let monitor = ConnectivityMonitor()
        connectivity = monitor
        engine = .live()
        watcher = ConnectionWatcher(isOnline: { monitor.currentlyOnline }, autoStart: !headless)
        if headless { return }
        offerPermissionSetup()
        DisplayWatch.start()
        BluetoothWatch.start()
        watcher.onOpen = { [unowned self] in
            screen = .checkup
            runConnectionTest()
            WindowPresence.showMainWindow()
        }
        watcher.diagnoseDrop = { [unowned self] in
            guard !isCheckingUp else { return nil }
            var result = await diagnose(.local)
            result.scope = .local
            return result
        }
        watcher.onOpenDrop = { [unowned self] result, issue, fix in
            screen = .checkup
            if !isCheckingUp {
                fixMessages = [:]
                resolvedIssues = []
                checkupScope = result.scope
                checkup = .done(result)
            }
            if let fix { requestFix(fix, for: issue) }
            WindowPresence.showMainWindow()
        }
        callKeeper.onChange = { [unowned self] in
            sound.refresh()
            scheduleRecheck()
        }
        callKeeper.start()
        sound.onDefaultsChange = { [unowned self] in scheduleRecheck() }
        sound.watchDefaults()
        startLiveRechecks()
        StatusBarController.shared.state = self
    }

    var isRunning: Bool { !running.isEmpty || isCheckingUp }

    var isCheckingUp: Bool {
        if case .running = checkup { true } else { false }
    }

    var isTestingNetwork: Bool {
        if case .running = networkTest { true } else { false }
    }

    // MARK: - Check My Device

    /// One-click checkup: this Mac's health, then the local network bottom-up (layers 1–4).
    /// A custom scan (`.performance`, `.network`, `.hardware`) runs only its part, so it's quicker.
    func runCheckup(_ scope: CheckScope = .full) {
        guard !isCheckingUp else { return }
        fixMessages = [:]
        resolvedIssues = []
        // A new checkup replaces an earlier connection test result (a running one keeps going).
        if case .done = networkTest { networkTest = .idle }
        checkupScope = scope
        checkup = .running(step: Self.firstStep(scope), progress: 0.05)
        Task {
            // The user started a scan: anything they said no to last time gets asked again.
            await Permissions.askAgainForDenied()
            var result = await diagnose(scope, interactive: true) { [weak self] step, progress in
                self?.checkup = .running(step: step, progress: progress)
            }
            result.scope = scope
            checkup = .done(result)
            fixAutomatically(result.issues)
            // Added by the user: watch the connection for a minute after the full checkup.
            if scope == .full, Preferences.shared.extraChecks.contains(.connectionTest), !isTestingNetwork {
                runConnectionTest()
            }
        }
    }

    /// The first progress line a scan shows, matched to the part it checks first.
    private static func firstStep(_ scope: CheckScope) -> String {
        if scope.checksPerformance { return "Looking at what's running on your Mac…" }
        if scope.checksHardware { return "Checking your Mac's storage, temperature, monitors and restarts…" }
        if scope == .signIn { return "Looking at your browsers' saved sign-ins…" }
        return "Checking your Wi‑Fi and router…"
    }

    /// Whether the home screen (the start screen with the big button) is showing.
    var isHome: Bool {
        if screen == .checkup || screen == nil, case .idle = checkup { true } else { false }
    }

    /// Check My Device is showing a custom scan (running or finished), so the toolbar offers a way back to
    /// the other custom scans in case it was the wrong one.
    var showingCustomScan: Bool {
        guard screen == .checkup || screen == nil, [.performance, .network, .hardware, .signIn].contains(checkupScope) else { return false }
        if case .idle = checkup { return false }
        return true
    }

    /// Check My Device is showing the finished full checkup, so the toolbar offers a back button to the start
    /// screen (alongside Home, which works from anywhere).
    var showingCheckupResults: Bool {
        guard screen == .checkup || screen == nil, checkupScope == .full, case .done = checkup else { return false }
        return true
    }

    /// Back to the start screen: clears finished results (checks still running keep going).
    func goHome() {
        screen = .checkup
        if case .done = checkup { checkup = .idle }
        if case .done = networkTest { networkTest = .idle }
        if case .done = callCheck { callCheck = .idle }
        fixMessages = [:]
        resolvedIssues = []
        resolvedCallIssues = []
        openHealthGroups = []
    }

    /// Saves a diagnostic report to the Desktop: device information, what Netfix found and quick Wi‑Fi details
    /// (seconds). `full` also adds macOS's full Wi‑Fi diagnostics (5–10 minutes; asks for a password unless the
    /// installer's helper is there). See `DiagnosticReport`.
    func createDiagnosticReport(full: Bool = false) {
        guard !isMakingReport else { return }
        isMakingReport = true
        reportMessage = !full ? "Creating the report…"
            : PasswordFreeWiFiDiagnostics.canRunWithoutPassword
            ? "Creating the report with full Wi‑Fi diagnostics. This takes 5–10 minutes; you can keep working…"
            : "Creating the report with full Wi‑Fi diagnostics. macOS asks for your password, then this takes 5–10 minutes…"
        Task {
            reportMessage = await DiagnosticReport.create(from: self, full: full)
            isMakingReport = false
        }
    }

    /// Updates the "Still need help?" box's progress line while the report is being made or sent.
    func reportProgress(_ message: String) {
        if isMakingReport { reportMessage = message }
    }

    var isCheckingCalls: Bool {
        if case .running = callCheck { true } else { false }
    }

    /// Checks what Teams, Zoom and other call apps need: speakers, microphone, camera, and whether
    /// macOS blocked a call app in the last hour. Local, no password, a few seconds.
    func runCallCheck() {
        guard !isCheckingCalls else { return }
        for key in fixMessages.keys where Self.isCallIssue(key) { fixMessages[key] = nil }
        resolvedCallIssues = []
        callCheck = .running(step: "Checking your sound, microphone and camera…", progress: 0.3)
        sound.refresh()
        Task {
            let result = await Self.soundCheck()
            callCheck = .done(CheckupResult(issues: result.issues.sorted { $0.severity > $1.severity },
                                            healthy: result.healthy, blocked: [], kind: .calls))
            fixAutomatically(result.issues)
        }
    }

    /// Sound, camera, call apps and Bluetooth: the Sound, camera & Bluetooth scan, and part of the full checkup.
    static func soundCheck() async -> (issues: [Issue], healthy: [HealthItem]) {
        async let bluetooth = Bluetooth.check()
        let result = await Calls.check()
        let bt = await bluetooth
        // Sound on the Mac while headphones are connected: "Turn sound on" would make the Mac louder instead.
        // Headphones only paired: "Turn sound on" stays first, with Connect <headphones> as a second option.
        let callIssues = bt.issues.contains { $0.id == "headphonesNotUsed" } ? result.issues.filter { $0.id != "speakersOff" }
            : Bluetooth.offerHeadphones(result.issues, pair: bt.pairedHeadphones)
        return (callIssues + bt.issues, result.healthy + bt.healthy)
    }

    /// Issues that come from Check sound & camera (their fix results are cleared when it runs again).
    private static func isCallIssue(_ id: String) -> Bool {
        id.hasPrefix("bt") || id == "headphonesNotUsed" || id.hasPrefix("blocked-") || id.hasPrefix("appSpeaker-") || id.hasPrefix("appMicrophone-") || ["callPicks", "soundSystem", "speakersOff", "speakersElsewhere", "noSpeakers",
                                     "microphoneOff", "noMicrophone", "noCamera"].contains(id)
    }

    /// One-minute connection test for trains, ferries, hotspots and unstable Wi‑Fi (see `ConnectionQuality`).
    func runConnectionTest(seconds: Int = 60) {
        guard !isTestingNetwork else { return }
        networkTest = .running(step: "Testing your connection for a minute…", progress: 0)
        Task {
            let result = await ConnectionQuality.measure(seconds: seconds) { [weak self] second in
                Task { @MainActor in
                    self?.networkTest = .running(step: "Testing your connection… \(seconds - second) seconds left",
                                                 progress: Double(second) / Double(seconds))
                }
            }
            let verdict = ConnectionQuality.evaluate(result)
            networkTest = .done(CheckupResult(issues: verdict.issues, healthy: verdict.healthy,
                                              blocked: result.routerStats == nil ? [.router] : [], kind: .connectionTest))
        }
    }

    /// Runs the checks in `scope` and turns them into plain-language results.
    /// Only reports from this run are evaluated, so stale results from an earlier run never leak in.
    /// `interactive`: the user started this scan, so Netfix may ask them to allow a permission before skipping a check
    /// (never for background checks).
    func diagnose(_ scope: CheckScope, interactive: Bool = false,
                  progress: @escaping (String, Double) -> Void = { _, _ in }) async -> CheckupResult {
        var issues: [Issue] = []
        var healthy: [HealthItem] = []
        var blocked: [Topic] = []

        // Added by the user: a fresh start for the browsers (all cookies and the cache).
        if scope == .full && Preferences.shared.extraChecks.contains(.clearBrowserData) {
            let fresh = SignIns.freshStartCheck()
            issues += fresh.issues
            healthy += fresh.healthy
        }
        // Saved sign-ins for sign-in pages: the Sign-in problems custom scan.
        if scope == .signIn {
            progress("Looking at your browsers' saved sign-ins…", 0.3)
            let signIns = await SignIns.check()
            issues += signIns.issues
            healthy += signIns.healthy
        }

        if scope.checksPerformance || scope.checksHardware {
            progress(Self.firstStep(scope), 0.05)
            let mac = await MacHealth.check(performance: scope.checksPerformance, hardware: scope.checksHardware)
            issues += mac.issues
            healthy += mac.healthy
        }

        // Sound, camera, call apps and Bluetooth: the full checkup covers everything the custom scans do
        // (except the one-minute connection test, which watches for a whole minute).
        if scope.checksSound {
            progress("Checking your sound, camera and Bluetooth…", 0.3)
            let sound = await Self.soundCheck()
            issues += sound.issues
            healthy += sound.healthy
        }

        // macOS's Local Network permission: if the user said no, router and printer checks would all "fail".
        var localNetworkDenied = false
        if scope.checksLocalNetwork || scope.checksHardware, let gateway = await NetworkInfo.defaultRoute()?.gateway {
            localNetworkDenied = await LocalNetworkAccess.denied(gateway: gateway)
            // macOS won't ask again once it was refused, so Netfix asks, and waits while the user turns it on.
            if localNetworkDenied && interactive,
               await askToAllow(PermissionPrompt(title: "Let Netfix check your router and printers?",
                                                 message: "Netfix needs local network access for this. Click Open Settings, then turn on Netfix under Local Network. Netfix carries on by itself once it's on.")) {
                progress("Waiting for you to turn on Netfix under Local Network…", 0.2)
                openSettings(.localNetworkPrivacy)
                for _ in 0..<30 where localNetworkDenied {
                    try? await Task.sleep(for: .seconds(2))
                    localNetworkDenied = await LocalNetworkAccess.denied(gateway: gateway, timeout: 2)
                }
            }
        }
        var skipped: [Topic: String] = [:]

        if scope.checksLocalNetwork {
            progress("Checking your Wi‑Fi and router…", 0.35)
            let layerReports = await run(OSILayer.allCases)
            let network = NetworkAdvisor.evaluate(layerReports, interface: await primaryInterface())
            let privateAddressOn = await Self.privateWiFiAddressOn(await primaryInterface())
            if let cause = await outsideCause(networkIssues: network.issues) {
                issues.append(OutsideCauseDetector.issue(for: cause))
            }
            if localNetworkDenied {
                // Skip what needs the local network: the router (and the local DNS it serves).
                issues += network.issues.filter { $0.topic != .router && $0.id != "localDNSDown" }
                healthy += network.healthy.filter { $0.topic != .router }
                blocked += network.blocked.filter { $0 != .router } + [.router]
                skipped[.router] = LocalNetworkAccess.skippedReason
            } else {
                issues += network.issues.map { Self.withPrivateAddressHint($0, on: privateAddressOn) }
                healthy += network.healthy
                blocked += network.blocked
            }
        }

        // Printers: stuck and paused ones with the network scan; the full list with the hardware scan and full checkup.
        var printerList: [Printers.Status] = []
        if (scope.checksLocalNetwork || scope.checksHardware) && localNetworkDenied {
            blocked.append(.printers)
            skipped[.printers] = LocalNetworkAccess.skippedReason
        } else if scope.checksLocalNetwork || scope.checksHardware {
            progress("Checking your printers…", 0.75)
            let printers = await Printers.check(listAll: scope.checksHardware)
            issues += printers.issues
            healthy += printers.healthy
            printerList = printers.list
        }

        var result = CheckupResult(issues: issues, healthy: healthy, blocked: blocked)
        result.printers = printerList
        result.skipped = skipped
        Self.sort(&result)
        return result
    }

    /// Most serious first, then bottom-up by topic; what looks good in topic order.
    private static func sort(_ result: inout CheckupResult) {
        result.issues.sort { ($0.severity, -order($0.topic)) > ($1.severity, -order($1.topic)) }
        result.healthy.sort { order($0.topic) < order($1.topic) }
    }

    /// Shows Netfix's own "allow this?" prompt and waits. True: the user chose Open Settings; false: Skip.
    private func askToAllow(_ prompt: PermissionPrompt) async -> Bool {
        await withCheckedContinuation { continuation in
            permissionAnswer = continuation
            permissionPrompt = prompt
        }
    }

    /// The user answered Netfix's permission prompt.
    func answerPermissionPrompt(openSettings: Bool) {
        permissionPrompt = nil
        permissionAnswer?.resume(returning: openSettings)
        permissionAnswer = nil
    }

    private func openSettings(_ destination: Fix.Destination) {
        Task { _ = await FixRunner.perform(.open(destination)) }
    }

    /// Issues where a Private Wi‑Fi Address can be the cause: a router that only lets in known devices, or a
    /// sign-in page that remembers the old address. They get one more step when it's on.
    private static let privateAddressIssues: Set<String> = ["selfAssignedIP", "noIP", "routerUnreachable", "routerNoPing", "captivePortal"]

    /// When Private Wi‑Fi Address is on, adds a step (and an Open Wi‑Fi settings button) to set it to Fixed on the address and router problems it can cause.
    private static func withPrivateAddressHint(_ issue: Issue, on: Bool) -> Issue {
        guard on, privateAddressIssues.contains(issue.id) else { return issue }
        var issue = issue
        let step = "Still stuck? Click Open Wi‑Fi settings, click Details next to your network, and set Private Wi‑Fi Address to Fixed."
        issue.steps.insert(step, at: max(issue.steps.count - 1, 0))
        if !issue.fixes.contains(.open(.wifiSettings)) { issue.fixes.append(.open(.wifiSettings)) }
        issue.technical = (issue.technical.map { $0 + "; " } ?? "") + "Private Wi‑Fi Address on (address differs from the hardware address)"
        return issue
    }

    /// Wi‑Fi is using a private address: its current address (ifconfig) isn't the hardware one (networksetup).
    private static func privateWiFiAddressOn(_ interface: String) async -> Bool {
        guard CWWiFiClient.shared().interface()?.interfaceName == interface else { return false }
        let current = await Shell.run("/sbin/ifconfig", [interface], timeout: 5).text
            .split(separator: "\n").first { $0.contains("ether ") }?.split(separator: " ").last.map(String.init)
        let hardware = await Shell.run("/usr/sbin/networksetup", ["-getmacaddress", interface], timeout: 5).text
            .split(separator: " ").first { $0.filter { $0 == ":" }.count == 5 }.map(String.init)
        guard let current, let hardware else { return false }
        return current.lowercased() != hardware.lowercased()
    }

    /// A power cut or network equipment going off that explains the problems found. Uses the
    /// background watcher's record; if it wasn't running, checks macOS's power log for a recent
    /// switch from the charger to the battery while the network is down.
    private func outsideCause(networkIssues: [Issue]) async -> OutsideCause? {
        if let cause = watcher.outsideCause { return cause }
        let localFailure: Set<String> = ["noLink", "routerUnreachable", "routerNoPing", "noGateway", "noIP", "selfAssignedIP"]
        guard networkIssues.contains(where: { localFailure.contains($0.id) }), PowerSource.onAC() == false,
              let switched = await PowerSource.lastSwitchToBattery(),
              Date().timeIntervalSince(switched) <= 15 * 60 else { return nil }
        return .powerCut(since: switched, restored: nil)
    }

    #if DEBUG
    func showCheckupResult(_ result: CheckupResult) { checkup = .done(result) }
    /// Debug snapshots: shows a sample Check sound & camera result.
    func showCallResult(_ result: CheckupResult) { callCheck = .done(result) }
    #endif

    private static func order(_ topic: Topic) -> Int { Topic.allCases.firstIndex(of: topic) ?? 0 }

    /// The interface carrying traffic (Wi‑Fi or cable); under a VPN, the Wi‑Fi interface rather than the tunnel.
    func primaryInterface() async -> String {
        if let route = await NetworkInfo.defaultRoute(), !route.interface.hasPrefix("utun") { return route.interface }
        return CWWiFiClient.shared().interface()?.interfaceName ?? "en0"
    }

    // MARK: - Fixes

    /// Called when the user clicks a fix. Fixes with a confirmation wait for `confirmPendingFix`.
    func requestFix(_ fix: Fix, for issue: Issue) {
        if fix.confirmation != nil {
            pendingFix = fix
            pendingFixIssueID = issue.id
        } else {
            Task { await perform(fix, issueID: issue.id) }
        }
    }

    private var pendingFixIssueID: String?

    // MARK: - Fix all

    /// One step of Fix all: a fix, and the problem it's for (for its result message).
    struct FixAllStep: Hashable {
        let fix: Fix
        let issueID: String
        let issueTitle: String
    }

    /// What Fix all would run: each problem's first one-click fix, in the order shown, each fix once.
    /// Buttons that only open settings or answer a question aren't fixes, so they're left out.
    static func fixAllPlan(_ issues: [Issue]) -> [FixAllStep] {
        var steps: [FixAllStep] = []
        for issue in issues {
            guard let fix = issue.fixes.first(where: \.runsInFixAll), !steps.contains(where: { $0.fix == fix }) else { continue }
            steps.append(FixAllStep(fix: fix, issueID: issue.id, issueTitle: issue.title))
        }
        return steps
    }

    /// Fix all's steps waiting for the user to confirm (shown as one list).
    @Published var pendingFixAll: [FixAllStep] = []
    /// "More options" is open on the start screen.
    @Published var showExtraChecks = false
    /// Device information (under More options) is open, and what it read; nil while it's reading.
    @Published var showingDeviceInfo = false

    // MARK: - First-launch permission setup

    /// The one-time setup sheet (`PermissionSetupView`): asks for Local Network and Location Services back to back on
    /// first launch, so scans don't stop for macOS's questions later. The microphone is asked on Test mic only.
    @Published var showingPermissionSetup = false
    @Published private(set) var isAskingPermissions = false
    private static let permissionSetupKey = "permissionSetupDone"

    /// Shows the setup once per Mac, in the .app only (not headless, snapshots or a bare debug binary).
    private func offerPermissionSetup() {
        let env = ProcessInfo.processInfo.environment
        guard !UserDefaults.standard.bool(forKey: Self.permissionSetupKey), Bundle.main.bundleIdentifier != nil,
              env["NETFIX_SNAPSHOT"] == nil, env["NETFIX_RUN_FIX"] == nil else { return }
        showingPermissionSetup = true
    }

    /// Continue: macOS's Location Services question, then its Local Network question (a connection to the router
    /// brings it up; waits up to a minute for the answer). Not now: never shown again; a scan or report asks the
    /// one it needs.
    func finishPermissionSetup(allow: Bool) {
        UserDefaults.standard.set(true, forKey: Self.permissionSetupKey)
        guard allow else { showingPermissionSetup = false; return }
        isAskingPermissions = true
        Task {
            _ = await LocationAccess.shared.request()
            if let gateway = await NetworkInfo.defaultRoute()?.gateway {
                _ = await LocalNetworkAccess.denied(gateway: gateway, timeout: 60)
            }
            isAskingPermissions = false
            showingPermissionSetup = false
        }
    }
    @Published private(set) var deviceInfo: [DeviceInfo.Section]?

    /// Opens Device information and reads it again, so addresses are current.
    func showDeviceInfo() {
        deviceInfo = nil
        showingDeviceInfo = true
        Task { deviceInfo = await DeviceInfo.read() }
    }
    @Published private(set) var isFixingAll = false

    /// The confirmation text: every step, and what to expect.
    static func fixAllSummary(_ steps: [FixAllStep]) -> String {
        let lines = steps.map { "• \($0.fix.label): \($0.issueTitle)" }
        var notes: [String] = []
        if steps.contains(where: { $0.fix.needsAdmin }) { notes.append("Some of these ask for your password.") }
        if steps.contains(where: { if case .clearSignIns = $0.fix { true } else if case .quitApp = $0.fix { true } else if case .clearBrowserData = $0.fix { true } else { false } }) {
            notes.append("Apps that close get a chance to save your work; browsers open again.")
        }
        if steps.contains(where: { if case .clearBrowserData = $0.fix { true } else { false } }) {
            notes.append("Save anything you're working on in your browser first: clearing cookies signs you out of websites.")
        }
        return (lines + (notes.isEmpty ? [] : [""] + notes)).joined(separator: "\n")
    }

    /// Called by the Fix all button.
    func requestFixAll(_ issues: [Issue]) {
        pendingFixAll = Self.fixAllPlan(issues).filter { !fixesInProgress.contains($0.fix) }
    }

    /// Runs the confirmed steps one after another (each fix's own result shows on its card).
    func confirmFixAll() {
        let steps = pendingFixAll
        pendingFixAll = []
        guard !steps.isEmpty else { return }
        isFixingAll = true
        Task {
            for step in steps { await perform(step.fix, issueID: step.issueID) }
            isFixingAll = false
        }
    }

    /// Runs the fix the user confirmed in the confirmation dialog.
    func confirmPendingFix() {
        guard let fix = pendingFix, let id = pendingFixIssueID else { return }
        pendingFix = nil
        Task { await perform(fix, issueID: id) }
    }

    // MARK: - Fix problems automatically

    /// When each fix last ran by itself, so one that didn't help isn't run again and again by the re-checks.
    private var autoFixed: [Fix: Date] = [:]
    /// A fix that ran by itself waits this long before it runs by itself again.
    static let autoFixCooldown: TimeInterval = 10 * 60

    /// With "Fix problems automatically" on, runs the safe fixes (`Fix.runsAutomatically`) for these problems
    /// without waiting for a click. Each card says it was fixed automatically; the rest wait for the user as usual.
    private func fixAutomatically(_ issues: [Issue]) {
        guard Preferences.shared.fixAutomatically else { return }
        let now = Date()
        let steps = Self.autoFixPlan(issues, inCall: !Calls.callAppAudio().isEmpty, lastRun: autoFixed, now: now)
            .filter { !fixesInProgress.contains($0.fix) }
        guard !steps.isEmpty else { return }
        for step in steps { autoFixed[step.fix] = now }
        Task {
            for step in steps { await perform(step.fix, issueID: step.issueID, automatically: true) }
        }
    }

    /// What runs by itself: each problem's first one-click fix (as in Fix all) when it's safe to run unattended,
    /// not during a call if it would interrupt one, and not again within `autoFixCooldown`.
    static func autoFixPlan(_ issues: [Issue], inCall: Bool, lastRun: [Fix: Date], now: Date) -> [FixAllStep] {
        fixAllPlan(issues).filter { step in
            step.fix.runsAutomatically && !(inCall && step.fix.interruptsCalls)
                && lastRun[step.fix].map { now.timeIntervalSince($0) >= autoFixCooldown } ?? true
        }
    }

    private func perform(_ fix: Fix, issueID: String, automatically: Bool = false) async {
        fixesInProgress.insert(fix)
        defer { fixesInProgress.remove(fix) }
        switch await FixRunner.perform(fix) {
        case .done(let message):
            fixMessages[issueID] = "✓ " + (automatically ? "Netfix did this by itself: " : "") + message
            // Look again so the card turns into "Fixed" once it worked. Some fixes take a while to show
            // (Wi‑Fi joining a network, an address being handed out), so look a few times while it's still there.
            Task {
                for delay in [2, 6, 12] {
                    try? await Task.sleep(for: .seconds(delay))
                    guard isShowing(issueID) else { return }
                    await recheck()
                }
            }
        case .cancelled: break
        case .failed(let message): fixMessages[issueID] = "⚠️ " + message
        }
    }

    // MARK: - Live updates

    private var recheckTimer: Task<Void, Never>?
    /// A quiet re-check is running (shown as "Checking whether it worked…" under a fix result).
    @Published private(set) var isRechecking = false
    private var recheckAgain = false
    private var lastRecheck = Date.distantPast

    /// Whether finished results (the checkup or the Sound, camera & Bluetooth box) are on screen to keep current.
    private var hasLiveResults: Bool {
        if case .done(let result) = checkup, result.kind == .checkup { return true }
        if case .done = callCheck { return true }
        return false
    }

    /// Whether a problem with this ID is still among the results on screen.
    private func isShowing(_ issueID: String) -> Bool {
        if case .done(let result) = checkup, result.issues.contains(where: { $0.id == issueID }) { return true }
        if case .done(let result) = callCheck, result.issues.contains(where: { $0.id == issueID }) { return true }
        return false
    }

    /// Re-checks when something changes that can fix (or cause) a problem: the connection comes or goes, a
    /// speaker or microphone connects or is switched, or the user comes back to Netfix (from System Settings,
    /// the Wi‑Fi menu, another app). Event-driven, so it costs nothing while idle.
    private func startLiveRechecks() {
        connectivity.$isOnline.removeDuplicates().dropFirst()
            .sink { [weak self] _ in Task { @MainActor in self?.scheduleRecheck(after: .seconds(3)) } }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                Task { @MainActor in
                    guard let self, Date().timeIntervalSince(self.lastRecheck) > 15 else { return }
                    self.scheduleRecheck(after: .seconds(1))
                }
            }
            .store(in: &subscriptions)
    }
    private var subscriptions: Set<AnyCancellable> = []

    /// Re-checks a moment from now; several changes close together make one re-check.
    func scheduleRecheck(after delay: Duration = .seconds(2)) {
        guard hasLiveResults else { return }
        recheckTimer?.cancel()
        recheckTimer = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            // Its own task, so cancelling the timer never cuts a re-check short.
            Task { await self?.recheck() }
        }
    }

    /// Quietly runs the scan on screen again (no permission prompts) and updates the results:
    /// problems that are gone move to "Fixed", new ones appear.
    func recheck() async {
        guard !isRechecking else { recheckAgain = true; return }
        isRechecking = true
        repeat {
            recheckAgain = false
            lastRecheck = Date()
            await recheckCheckup()
            await recheckCalls()
        } while recheckAgain
        isRechecking = false
    }

    /// Re-runs the checkup or custom scan on screen.
    private func recheckCheckup() async {
        guard case .done(let old) = checkup, old.kind == .checkup, !isCheckingUp, permissionPrompt == nil else { return }
        var fresh = await diagnose(old.scope)
        // The user started another scan, or went home, meanwhile.
        guard case .done(let current) = checkup, current.date == old.date else { return }
        fresh.scope = old.scope
        resolvedIssues = Self.resolved(old: old, fresh: fresh, already: resolvedIssues)
        for issue in resolvedIssues { fixMessages[issue.id] = nil }
        checkup = .done(Self.keepingDate(of: old, fresh))
        fixAutomatically(fresh.issues)
    }

    /// Re-runs the Sound, camera & Bluetooth check on screen.
    private func recheckCalls() async {
        guard case .done(let old) = callCheck else { return }
        let sound = await Self.soundCheck()
        guard case .done(let current) = callCheck, current.date == old.date else { return }
        var fresh = CheckupResult(issues: sound.issues.sorted { $0.severity > $1.severity }, healthy: sound.healthy, blocked: [], kind: .calls)
        fresh.scope = old.scope
        resolvedCallIssues = Self.resolved(old: old, fresh: fresh, already: resolvedCallIssues)
        for issue in resolvedCallIssues { fixMessages[issue.id] = nil }
        callCheck = .done(Self.keepingDate(of: old, fresh))
        fixAutomatically(fresh.issues)
    }

    /// Problems in `old` that `fresh` no longer finds, added to the ones already fixed (minus any that came back).
    static func resolved(old: CheckupResult, fresh: CheckupResult, already: [Issue]) -> [Issue] {
        let freshIDs = Set(fresh.issues.map(\.id))
        let gone = old.issues.filter { !freshIDs.contains($0.id) }
        let kept = already.filter { !freshIDs.contains($0.id) && !gone.map(\.id).contains($0.id) }
        return kept + gone
    }

    /// The new result keeps the old date (which identifies the scan on screen) unless what it found changed,
    /// so the header only bounces when something was fixed or found.
    private static func keepingDate(of old: CheckupResult, _ fresh: CheckupResult) -> CheckupResult {
        var fresh = fresh
        if fresh.issues.map(\.id) == old.issues.map(\.id) { fresh.date = old.date }
        return fresh
    }

    // MARK: - Layer diagnostics

    /// Runs layers sequentially, bottom-up, so lower-layer results are available first.
    @discardableResult
    func run(_ layers: [OSILayer]) async -> [LayerReport] {
        var results: [LayerReport] = []
        for layer in Set(layers).sorted() {
            running.insert(layer)
            let report = await engine.run(layer)
            reports[layer] = report
            running.remove(layer)
            results.append(report)
        }
        return results
    }

    /// Runs layers without waiting for the result (used by the Network Details buttons).
    func runInBackground(_ layers: [OSILayer]) {
        Task { await run(layers) }
    }
}

import AppKit
import CoreWLAN
import Foundation
import UserNotifications

/// While Netfix is open, checks the connection to the router every few seconds and sends a macOS notification
/// when it becomes unstable, and again when it's stable. Clicking the notification opens Netfix and runs
/// the one-minute connection test. When a working connection drops for 20 seconds, it checks why (layers 1–4)
/// and notifies with the fix as a button. Local only: nothing beyond the router is contacted.
@MainActor
final class ConnectionWatcher: NSObject, ObservableObject {
    private static let enabledKey = "notifySpottyConnection"
    /// At most one "unstable" notification per this many seconds.
    static let cooldown: TimeInterval = 15 * 60

    @Published var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
            enabled ? start() : stop()
        }
    }
    /// Also say when the connection is stable again after it was unstable.
    @Published var notifyRecovery: Bool {
        didSet { UserDefaults.standard.set(notifyRecovery, forKey: "notifyRecovery") }
    }
    /// Play the notification sound.
    @Published var playSound: Bool {
        didSet { UserDefaults.standard.set(playSound, forKey: "notifySound") }
    }
    /// When the connection drops, check why and notify with the fix.
    @Published var checkDrops: Bool {
        didSet { UserDefaults.standard.set(checkDrops, forKey: "checkDrops") }
    }
    /// Restart Wi‑Fi without asking when that's the fix for a drop. Off unless the user turns it on.
    @Published var autoRestartWiFi: Bool {
        didSet { UserDefaults.standard.set(autoRestartWiFi, forKey: "autoRestartWiFi") }
    }
    /// True when macOS notifications are turned off for Netfix.
    @Published private(set) var notificationsDenied = false
    /// A power cut or network equipment outage seen in the last 30 minutes, if any.
    @Published private(set) var outsideCause: OutsideCause?

    /// Called when the user clicks a notification.
    var onOpen: () -> Void = {}
    /// Checks layers 1–4 after a drop; nil when a checkup is already running.
    var diagnoseDrop: () async -> CheckupResult? = { nil }
    /// Called when the user clicks a drop notification: shows the result, and runs `fix` if they clicked its button.
    var onOpenDrop: (_ result: CheckupResult, _ issue: Issue, _ fix: Fix?) -> Void = { _, _, _ in }

    private let isOnline: () -> Bool
    private var samples: [WatchSample] = []
    private var outsideSamples: [OutsideSample] = []
    /// The port the Mac was last using, remembered while the link is down.
    private var lastLink: String?
    /// Which outside causes the user has been told about (so each outage is announced once).
    private var announcer = OutsideAnnouncer()
    private var task: Task<Void, Never>?
    private var inEpisode = false
    private var lastNotified: Date?
    private var hotspot = false
    private var dropWatch = DropWatch()
    private var dropChecking = false
    /// The last drop notification's check, for when the user clicks it.
    private var lastDrop: (result: CheckupResult, alert: DropWatch.Alert)?

    /// Notifications only work when Netfix runs as an app bundle, not as a bare `swift run` binary.
    private var canNotify: Bool { Bundle.main.bundleIdentifier != nil }

    /// Starts watching straight away if the user left notifications on (they are on by default).
    /// `autoStart: false`: the `netfix` command line, which never runs background checks.
    init(isOnline: @escaping () -> Bool, autoStart: Bool = true) {
        self.isOnline = isOnline
        enabled = UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true
        notifyRecovery = UserDefaults.standard.object(forKey: "notifyRecovery") as? Bool ?? true
        playSound = UserDefaults.standard.object(forKey: "notifySound") as? Bool ?? true
        checkDrops = UserDefaults.standard.object(forKey: "checkDrops") as? Bool ?? true
        autoRestartWiFi = UserDefaults.standard.bool(forKey: "autoRestartWiFi")
        super.init()
        if canNotify { UNUserNotificationCenter.current().delegate = self }
        if enabled && autoStart { start() }
    }

    /// Starts the background checks and asks macOS for permission to notify.
    func start() {
        guard task == nil else { return }
        requestPermission()
        task = Task { [weak self] in
            while !Task.isCancelled {
                await self?.check()
                try? await Task.sleep(for: .seconds(SpottyDetector.interval))
            }
        }
    }

    /// Stops the background checks and forgets the recent results.
    func stop() {
        task?.cancel()
        task = nil
        samples = []
        dropWatch = DropWatch()
        inEpisode = false
    }

    /// Asks macOS to allow notifications; remembers if the user said no.
    private func requestPermission() {
        guard canNotify else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            Task { @MainActor [weak self] in self?.notificationsDenied = !granted }
        }
    }

    /// One background check: one ping to the router. Local only.
    private func check() async {
        let online = isOnline()
        async let routeLookup = NetworkInfo.defaultRoute()
        async let traits = PathTraits.current()
        let route = await routeLookup
        let gateway = route?.gateway.flatMap { NetworkInfo.isIPv4($0) && NetworkInfo.isLocalAddress($0) ? $0 : nil }

        async let routerReply = Self.pingRouter(gateway)
        async let interfaceList = NetworkInfo.interfaces()
        let (router, path, interfaces) = await (routerReply, traits, interfaceList)
        hotspot = NetworkInfo.isLikelyHotspot(kind: .ethernet, expensive: path.expensive, gateway: gateway)

        let now = Date()
        // After sleep or a long pause, old checks no longer describe this connection.
        if let last = samples.last, now.timeIntervalSince(last.date) > SpottyDetector.interval * 6 {
            samples = []
            dropWatch = DropWatch()
        }
        samples.append(WatchSample(date: now,
                                   routerOK: gateway == nil ? nil : (router?.received ?? 0) > 0,
                                   online: online))
        samples = Array(samples.suffix(SpottyDetector.window))

        // Outside causes: the charger, this Mac's own link, and the router.
        if let name = route?.interface, !name.hasPrefix("utun") { lastLink = name }
        let link = lastLink.flatMap { name in interfaces.first { $0.name == name } }
        let wifiName = CWWiFiClient.shared().interface()?.interfaceName
        outsideSamples.append(OutsideSample(date: now, onAC: PowerSource.onAC(), link: lastLink,
                                            wired: lastLink != nil && lastLink != wifiName,
                                            linkPresent: link != nil, linkUp: link?.isActive ?? false,
                                            routerOK: samples.last?.routerOK))
        outsideSamples.removeAll { now.timeIntervalSince($0.date) > OutsideCauseDetector.memory }
        let cause = OutsideCauseDetector.cause(outsideSamples, now: now)
        if cause != outsideCause { outsideCause = cause }
        announce(cause, now: now)
        if let sample = samples.last {
            let wifi = CWWiFiClient.shared().interface()
            watchDrop(sample, outsideCause: cause?.restored == nil ? cause : nil,
                      onWiFi: lastLink != nil && lastLink == wifiName, wifiOn: wifi?.powerOn() ?? false, now: now)
        }

        // An outside cause already explains the drop; don't also call it "unstable".
        if let cause, cause.restored == nil { inEpisode = true; return }
        react(to: SpottyDetector.verdict(samples), now: now)
    }

    /// Tells the user once when an outside cause starts, and once when it's over (`OutsideAnnouncer`
    /// keeps an outage that comes and goes from being announced again and again).
    private func announce(_ cause: OutsideCause?, now: Date) {
        guard let cause = announcer.next(cause, now: now) else { return }
        let message = OutsideCauseDetector.message(cause)
        if cause.restored == nil {
            notify(title: message.title, body: message.body)
            lastNotified = now
        } else {
            if notifyRecovery { notify(title: message.title, body: message.body) }
            inEpisode = false
        }
    }

    /// When a working connection has been down for `DropWatch.grace` seconds, checks layers 1–4 off the
    /// tick loop and notifies with the fix as a button (it replaces an "unstable" banner, being more specific).
    /// With "Restart Wi‑Fi by itself" (or "Fix problems automatically") on, restarts Wi‑Fi first when that's the fix and no call is going on.
    private func watchDrop(_ sample: WatchSample, outsideCause: OutsideCause?, onWiFi: Bool, wifiOn: Bool, now: Date) {
        guard dropWatch.shouldCheck(down: DropWatch.isDown(sample), now: now), checkDrops, !dropChecking,
              outsideCause == nil else { return }
        dropChecking = true
        Task { [weak self] in
            defer { self?.dropChecking = false }
            guard let self, let result = await self.diagnoseDrop(), self.dropWatch.isInDrop,
                  let alert = DropWatch.alert(for: result) else { return }
            self.lastDrop = (result, alert)
            if self.autoRestartWiFi || Preferences.shared.fixAutomatically,
               DropWatch.shouldRestartWiFi(alert, onWiFi: onWiFi, wifiOn: wifiOn, inCall: !Calls.callAppAudio().isEmpty) {
                let message = DropWatch.restartedMessage(alert, outcome: await FixRunner.perform(.restartWiFi))
                self.notify(title: message.title, body: message.body, category: Self.dropCategory)
                return
            }
            self.notify(title: alert.title, body: alert.body, category: Self.dropCategory, action: alert.fix?.label)
        }
        // This drop is now explained; don't follow it with an "unstable" alert.
        inEpisode = true
        lastNotified = now
    }

    /// One ping to the router, or nil when there is no local router.
    private static func pingRouter(_ gateway: String?) async -> PingStats? {
        guard let gateway else { return nil }
        return await NetworkInfo.ping(gateway, count: 1, timeout: 1)
    }

    /// Notifies once when the connection becomes unstable (at most every 15 minutes), and once when it is stable again.
    private func react(to verdict: SpottyDetector.Verdict?, now: Date) {
        switch verdict {
        case .spotty?:
            guard !inEpisode else { return }
            inEpisode = true
            if let lastNotified, now.timeIntervalSince(lastNotified) < Self.cooldown { return }
            if let verdict, let message = SpottyDetector.message(verdict, hotspot: hotspot) {
                notify(title: message.title, body: message.body)
                lastNotified = now
            }
        case .steady?:
            guard inEpisode else { return }
            inEpisode = false
            if lastNotified != nil, notifyRecovery {
                notify(title: "Your connection is stable again", body: "Everything has got through for the last minute.")
            }
        case nil:
            break
        }
    }

    /// Posts a macOS notification, or prints it when running without an app bundle.
    /// `action` adds a button with that name (the drop notification's fix).
    private func notify(title: String, body: String, id: String = "netfix.connection",
                        category: String = "", action: String? = nil) {
        guard canNotify else {
            print("Netfix notification: \(title) — \(body)" + (action.map { " [\($0)]" } ?? ""))
            return
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = playSound ? .default : nil
        content.categoryIdentifier = category
        if let action {
            // The button is named after the fix, so the category is replaced for each notification.
            let fix = UNNotificationAction(identifier: Self.fixAction, title: action, options: [.foreground])
            UNUserNotificationCenter.current().setNotificationCategories(
                [UNNotificationCategory(identifier: category, actions: [fix], intentIdentifiers: [])])
        }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }

    /// Sends a sample notification so the user can see what one looks like and check they're allowed.
    /// Each test gets its own ID: reusing one makes macOS quietly replace the last banner instead of showing a new one.
    func sendTestNotification() {
        requestPermission()
        notify(title: "Netfix notifications are working",
               body: "This is what you'll see when your connection becomes unstable.",
               id: "netfix.test.\(UUID().uuidString)")
    }

    /// Opens System Settings → Notifications so the user can allow Netfix.
    func openNotificationSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!)
    }
}

extension ConnectionWatcher: UNUserNotificationCenterDelegate {
    nonisolated static let dropCategory = "netfix.drop"
    nonisolated static let fixAction = "netfix.fix"

    /// Clicking a notification brings Netfix to the front and runs the one-minute connection test
    /// (a test notification just opens Netfix).
    /// A drop notification shows what its check found; its button also runs the fix.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let id = response.notification.request.identifier
        let category = response.notification.request.content.categoryIdentifier
        let clickedFix = response.actionIdentifier == Self.fixAction
        Task { @MainActor in
            NSApp.activate(ignoringOtherApps: true)
            if category == Self.dropCategory, let drop = self.lastDrop {
                self.onOpenDrop(drop.result, drop.alert.issue, clickedFix ? drop.alert.fix : nil)
            } else if !id.hasPrefix("netfix.test.") { self.onOpen() }
        }
        completionHandler()
    }

    /// Show the notification even when Netfix is in front.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}

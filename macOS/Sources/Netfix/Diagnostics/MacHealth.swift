import AppKit
import Foundation

/// Finds local reasons a Mac feels slow: apps hogging the processor, memory, or network,
/// a full disk, overheating, or a long time since the last restart. Entirely offline.
enum MacHealth {
    struct Process {
        let pid: Int32
        let cpu: Double      // percent of one core, as `ps` reports it
        let memoryKB: Int
        let path: String
    }

    /// Several processes grouped under the app (or system service) that owns them.
    struct Owner: Hashable {
        let key: String
        let name: String
        /// Set for apps the user can quit (regular apps, not Finder or system services).
        let quitBundleID: String?
        /// Plain explanation for well-known background services.
        let serviceNote: String?
    }

    struct Usage {
        let owner: Owner
        var cpu: Double = 0
        var memoryKB = 0
        var bytesPerSecond: Double = 0
    }

    /// `performance`: apps hogging the processor, memory or network, and Low Power Mode (takes ~2 s to sample).
    /// `hardware`: storage, temperature, monitors and restarts (instant).
    static func check(performance: Bool = true, hardware: Bool = true) async -> (issues: [Issue], healthy: [HealthItem]) {
        var issues: [Issue] = []
        var healthy: [HealthItem] = []
        func add(_ topic: Topic, issue: Issue?, healthy detail: String) {
            if let issue { issues.append(issue) } else { healthy.append(HealthItem(topic: topic, detail: detail)) }
        }

        if performance {
            let found = await performanceCheck()
            issues += found.issues
            healthy += found.healthy
        }
        if hardware {
            let disk = diskSpace()
            // What's holding space the user can't see: only looked at when space is short.
            var snapshots = 0, swap: Int64 = 0
            if storageIssue(disk) != nil {
                snapshots = parseSnapshots(await Shell.run("/usr/bin/tmutil", ["listlocalsnapshots", "/"], timeout: 10).text)
                swap = parseSwap(await Shell.run("/usr/sbin/sysctl", ["-n", "vm.swapusage"], timeout: 5).text)
            }
            add(.storage, issue: storageIssue(disk, snapshots: snapshots, swap: swap), healthy: disk.map { "\(formatBytes($0.free)) free" } ?? "OK")
            add(.temperature, issue: temperatureIssue(), healthy: "Normal")
            async let power = Power.check()
            let monitors = await Displays.check()
            issues += monitors.issues
            healthy += monitors.healthy
            let battery = await power
            issues += battery.issues
            healthy += battery.healthy
            if let upkeep = upkeepIssue() { issues.append(upkeep) }
        }
        return (issues, healthy)
    }

    /// Processor, memory and network use by apps, and Low Power Mode.
    private static func performanceCheck() async -> (issues: [Issue], healthy: [HealthItem]) {
        let processes = await sampleProcesses()
        async let network = networkRates()
        async let memoryFree = memoryFreePercent()

        let owners = Dictionary(processes.map { ($0.pid, owner(forPath: $0.path)) }, uniquingKeysWith: { a, _ in a })
        var usage: [String: Usage] = [:]
        for p in processes {
            guard let o = owners[p.pid] else { continue }
            usage[o.key, default: Usage(owner: o)].cpu += p.cpu
            usage[o.key, default: Usage(owner: o)].memoryKB += p.memoryKB
        }
        for (pid, rate) in await network {
            guard let o = owners[pid] else { continue }
            usage[o.key, default: Usage(owner: o)].bytesPerSecond += rate
        }
        let apps = Array(usage.values)

        var issues: [Issue] = []
        var healthy: [HealthItem] = []
        func add(_ topic: Topic, issue: Issue?, healthy detail: String) {
            if let issue { issues.append(issue) } else { healthy.append(HealthItem(topic: topic, detail: detail)) }
        }

        let cores = Double(ProcessInfo.processInfo.activeProcessorCount)
        let totalBusy = min(100, apps.reduce(0) { $0 + $1.cpu } / cores)
        add(.processor, issue: processorIssue(apps, cores: cores, totalBusy: totalBusy),
            healthy: "\(Int(totalBusy))% busy")

        let free = await memoryFree
        add(.memory, issue: memoryIssue(apps, freePercent: free),
            healthy: free.map { "\($0)% free" } ?? "OK")

        add(.networkUsage, issue: networkUsageIssue(apps), healthy: "No app is hogging your internet")

        issues += await outdatedElectronIssues()
        if let windowServer = processes.first(where: { $0.path.hasSuffix("/WindowServer") }),
           let issue = longUptimeIssue(days: Int(ProcessInfo.processInfo.systemUptime / 86_400), windowServerKB: windowServer.memoryKB) {
            issues.append(issue)
        }

        if ProcessInfo.processInfo.isLowPowerModeEnabled {
            issues.append(Issue(id: "lowPower", severity: .warning, topic: .processor,
                                title: "Low Power Mode is on",
                                explanation: "It saves battery by slowing your Mac down.",
                                fixes: [.open(.batterySettings)],
                                steps: ["Click Open Battery settings.", "Turn off Low Power Mode."]))
        }
        return (issues, healthy)
    }

    // MARK: - Individual checks

    /// After a few days on, the part that draws the screen (WindowServer) can grow on macOS 26 and slow everything;
    /// a restart resets it. Only when it's past 1.5 GB, so a busy screen alone doesn't count.
    static func longUptimeIssue(days: Int, windowServerKB: Int) -> Issue? {
        let bytes = Int64(windowServerKB) * 1024
        guard days >= 2, bytes >= 1_500_000_000 else { return nil }
        return Issue(id: "uptimeScreen", severity: .warning, topic: .upkeep,
                     title: "A restart would speed your Mac up",
                     explanation: "Your Mac has been on for \(days) days, and the part that draws your screen has grown to \(formatBytes(bytes)). That makes everything feel sluggish. A restart resets it.",
                     steps: ["Save your work.", "Click the Apple menu  at the top left, then Restart."],
                     technical: "WindowServer: \(formatBytes(bytes)) resident; uptime \(days) days")
    }

    /// Apps built on Electron versions that slow the whole Mac on macOS 26 (a GPU bug fixed in Electron 36.9.2,
    /// 37.6.0 and 38.2.0, Oct 2025): Slack, Discord, VS Code and others, while they're open.
    static func outdatedElectronIssues() async -> [Issue] {
        guard ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26 else { return [] }
        let apps = await MainActor.run {
            NSWorkspace.shared.runningApplications.compactMap { app -> (String, String, URL)? in
                guard app.activationPolicy == .regular, let id = app.bundleIdentifier, let url = app.bundleURL else { return nil }
                return (app.localizedName ?? url.deletingPathExtension().lastPathComponent, id, url)
            }
        }
        return apps.compactMap { name, id, url in
            let plist = url.appendingPathComponent("Contents/Frameworks/Electron Framework.framework/Resources/Info.plist")
            guard let version = NSDictionary(contentsOf: plist)?["CFBundleVersion"] as? String, electronIsAffected(version) else { return nil }
            return Issue(id: "electron-\(id)", severity: .warning, topic: .processor,
                         title: "\(name) is slowing down your whole Mac",
                         explanation: "This version of \(name) has a known problem with macOS 26 that makes everything lag, even other apps. Updating \(name) fixes it.",
                         fixes: quittable(id).map { [.quitApp(name: name, bundleID: $0)] } ?? [],
                         steps: ["Update \(name): open it and look for an update in its menu.", "Until then, quit it when you don't need it."],
                         technical: "Electron \(version) (affected below 36.9.2, 37.6.0, 38.2.0)")
        }
    }

    /// Whether an Electron version has the macOS 26 slowdown.
    static func electronIsAffected(_ version: String) -> Bool {
        let parts = version.split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }
        guard let major = parts.first else { return false }
        let minor = parts.count > 1 ? parts[1] : 0, patch = parts.count > 2 ? parts[2] : 0
        switch major {
        case ..<36: return true
        case 36: return (minor, patch) < (9, 2)
        case 37: return (minor, patch) < (6, 0)
        case 38: return (minor, patch) < (2, 0)
        default: return false
        }
    }

    private static func processorIssue(_ apps: [Usage], cores: Double, totalBusy: Double) -> Issue? {
        guard let top = apps.max(by: { $0.cpu < $1.cpu }) else { return nil }
        let share = top.cpu / cores   // percent of the whole Mac's processing power
        guard share >= 25 || (totalBusy >= 85 && share >= 10) else { return nil }

        let o = top.owner
        let severity: Issue.Severity = share >= 50 || totalBusy >= 85 ? .problem : .warning
        var issue = Issue(id: "cpu-\(o.key)", severity: severity, topic: .processor,
                          title: "\(o.name) is working your Mac hard",
                          explanation: "It's using about \(Int(share))% of your Mac's power, so everything else feels slow.",
                          technical: String(format: "%@: %.0f%% CPU (of %.0f cores); whole Mac %.0f%% busy", o.name, top.cpu, cores, totalBusy))
        if let note = o.serviceNote {
            issue.explanation = note
            if let help = serviceFixes[o.name] { issue.fixes = help.fix.map { [$0] } ?? []; issue.steps = [help.step] }
        }
        if let id = o.quitBundleID {
            issue.fixes = [.quitApp(name: o.name, bundleID: id)]
            issue.steps = ["Close the tabs or windows you aren't using in \(o.name).",
                           "Still slow? Quit \(o.name), then open it again."]
        } else if o.serviceNote == nil {
            issue.fixes = [.open(.activityMonitor)]
            issue.steps = ["Give it a few minutes; it usually finishes on its own.", "Still busy after an hour? Restart your Mac."]
        }
        return issue
    }

    private static func memoryIssue(_ apps: [Usage], freePercent: Int?) -> Issue? {
        guard let freePercent, freePercent < 20 else { return nil }
        let biggest = apps.sorted { $0.memoryKB > $1.memoryKB }.prefix(3)
        let list = biggest.map { "\($0.owner.name) (\(formatBytes(Int64($0.memoryKB) * 1024)))" }
            .joined(separator: ", ")
        var issue = Issue(id: "memory", severity: freePercent < 10 ? .problem : .warning, topic: .memory,
                          title: "Your Mac is running low on memory",
                          explanation: "Your Mac is short on memory, so it slows down. Using the most: \(list).",
                          steps: ["Quit apps you aren't using.",
                                  "Close browser tabs you don't need.",
                                  "Still slow? Restart your Mac."],
                          technical: "memory_pressure: \(freePercent)% free")
        if let quittable = biggest.first(where: { $0.owner.quitBundleID != nil }) {
            issue.fixes = [.quitApp(name: quittable.owner.name, bundleID: quittable.owner.quitBundleID!)]
        }
        if let top = biggest.first, let note = top.owner.serviceNote, let help = serviceFixes[top.owner.name] {
            issue.explanation += " " + note
            if let fix = help.fix { issue.fixes.insert(fix, at: 0) }
            issue.steps.insert(help.step, at: 0)
        }
        return issue
    }

    private static func networkUsageIssue(_ apps: [Usage]) -> Issue? {
        guard let top = apps.max(by: { $0.bytesPerSecond < $1.bytesPerSecond }),
              top.bytesPerSecond >= 1_500_000 else { return nil }
        let o = top.owner
        let rate = "\(formatBytes(Int64(top.bytesPerSecond)))/s"
        var issue = Issue(id: "net-\(o.key)", severity: .warning, topic: .networkUsage,
                          title: "\(o.name) is using a lot of your internet",
                          explanation: "It's using about \(rate) of your internet, so everything else online feels slow.",
                          technical: "\(o.name): \(rate) (nettop)")
        if let note = o.serviceNote { issue.explanation = "\(note) It's transferring about \(rate) right now." }
        if let id = o.quitBundleID {
            issue.fixes = [.quitApp(name: o.name, bundleID: id)]
            issue.steps = ["Pause any big download, upload or video in \(o.name) until you're done."]
        }
        return issue
    }

    /// Low storage, naming what macOS itself is holding when it can see it: Time Machine's local snapshots (often
    /// why deleting files gives no space back, or "System Data" looks huge) and memory overflow (swap), which a restart clears.
    static func storageIssue(_ disk: (free: Int64, total: Int64)?, snapshots: Int = 0, swap: Int64 = 0) -> Issue? {
        guard let disk, disk.total > 0 else { return nil }
        let percent = Double(disk.free) / Double(disk.total) * 100
        let gb = Double(disk.free) / 1_000_000_000
        guard percent < 10 || gb < 15 else { return nil }
        var issue = Issue(id: "storage", severity: percent < 5 || gb < 5 ? .problem : .warning, topic: .storage,
                          title: "Your Mac is almost out of storage",
                          explanation: "Only \(formatBytes(disk.free)) is free. Your Mac needs free space to run smoothly.",
                          fixes: [.open(.storageSettings)],
                          steps: ["Empty the Trash.",
                                  "Delete big files you don't need from your Downloads folder.",
                                  "Click Open Storage settings to see what's using space."],
                          technical: String(format: "%.1f%% free; %d local snapshot(s); swap %@", percent, snapshots, formatBytes(swap)))
        if snapshots > 0 {
            issue.explanation += " Time Machine is also keeping extra copies of recent changes on your Mac, which is often why deleting files doesn't free space."
            issue.fixes.insert(.removeSnapshots, at: 0)
            issue.steps.insert("Click Remove Time Machine snapshots.", at: 0)
        }
        if swap >= 8_000_000_000 {
            issue.steps.append("Restart your Mac. It frees \(formatBytes(swap)) macOS is using because memory ran short.")
        }
        return issue
    }

    /// `tmutil listlocalsnapshots /`: one "com.apple.TimeMachine.…" line per snapshot.
    static func parseSnapshots(_ text: String) -> Int {
        text.split(separator: "\n").filter { $0.contains("com.apple.TimeMachine.") }.count
    }

    /// `sysctl -n vm.swapusage`: "total = 4096.00M  used = 2820.25M …" → bytes in use.
    static func parseSwap(_ text: String) -> Int64 {
        guard let r = text.range(of: "used = ") else { return 0 }
        let value = text[r.upperBound...].prefix { $0.isNumber || $0 == "." }
        let unit = text[r.upperBound...].dropFirst(value.count).first
        guard let number = Double(value) else { return 0 }
        let scale: Double = unit == "G" ? 1_073_741_824 : unit == "K" ? 1024 : 1_048_576
        return Int64(number * scale)
    }

    private static func temperatureIssue() -> Issue? {
        switch ProcessInfo.processInfo.thermalState {
        case .serious, .critical:
            return Issue(id: "thermal", severity: .problem, topic: .temperature,
                         title: "Your Mac is too hot",
                         explanation: "When it gets too hot, your Mac slows itself down to cool off.",
                         steps: ["Quit apps you aren't using.",
                                 "Put your Mac on a hard, flat surface, not a bed or your lap.",
                                 "Keep it out of direct sunlight."],
                         technical: "Thermal state: \(ProcessInfo.processInfo.thermalState == .critical ? "critical" : "serious")")
        default:
            return nil
        }
    }

    private static func upkeepIssue() -> Issue? {
        let days = Int(ProcessInfo.processInfo.systemUptime / 86_400)
        guard days >= 14 else { return nil }
        return Issue(id: "uptime", severity: .warning, topic: .upkeep,
                     title: "Your Mac hasn't restarted in \(days) days",
                     explanation: "Restarting clears out stuck apps and finishes updates. It often fixes slowness by itself.",
                     steps: ["Save your work.", "Click the Apple menu  at the top left, then Restart."])
    }

    // MARK: - Sampling

    static func sampleProcesses() async -> [Process] {
        let text = await Shell.run("/bin/ps", ["-Aeo", "pid=,pcpu=,rss=,comm="]).text
        let ownPID = ProcessInfo.processInfo.processIdentifier
        return parsePS(text).filter { $0.pid != ownPID }
    }

    static func parsePS(_ text: String) -> [Process] {
        text.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard parts.count == 4, let pid = Int32(parts[0]), let cpu = Double(parts[1]), let rss = Int(parts[2])
            else { return nil }
            return Process(pid: pid, cpu: cpu, memoryKB: rss, path: String(parts[3]))
        }
    }

    /// Bytes per second each process sent + received, measured over two seconds.
    static func networkRates(interval: TimeInterval = 2) async -> [Int32: Double] {
        let first = parseNettop(await Shell.run("/usr/bin/nettop", ["-P", "-L", "1", "-x", "-J", "bytes_in,bytes_out"]).text)
        try? await Task.sleep(for: .seconds(interval))
        let second = parseNettop(await Shell.run("/usr/bin/nettop", ["-P", "-L", "1", "-x", "-J", "bytes_in,bytes_out"]).text)
        var rates: [Int32: Double] = [:]
        for (pid, bytes) in second {
            let delta = bytes - (first[pid] ?? bytes)
            if delta > 0 { rates[pid] = Double(delta) / interval }
        }
        return rates
    }

    /// Parses `nettop -x -J bytes_in,bytes_out` rows like `Safari.123,4567,890,`.
    static func parseNettop(_ text: String) -> [Int32: Int64] {
        var totals: [Int32: Int64] = [:]
        for line in text.split(separator: "\n").dropFirst() {
            let cols = line.split(separator: ",", omittingEmptySubsequences: false)
            guard cols.count >= 3, let dot = cols[0].lastIndex(of: "."),
                  let pid = Int32(cols[0][cols[0].index(after: dot)...]),
                  let bytesIn = Int64(cols[1]), let bytesOut = Int64(cols[2]) else { continue }
            totals[pid] = bytesIn + bytesOut
        }
        return totals
    }

    static func memoryFreePercent() async -> Int? {
        let text = await Shell.run("/usr/bin/memory_pressure", ["-Q"]).text
        guard let line = text.split(separator: "\n").first(where: { $0.contains("free percentage") }),
              let value = line.split(separator: ":").last?.trimmingCharacters(in: .whitespaces).dropLast() // "36%"
        else { return nil }
        return Int(value)
    }

    static func diskSpace() -> (free: Int64, total: Int64)? {
        let values = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey,
        ])
        guard let free = values?.volumeAvailableCapacityForImportantUsage,
              let total = values?.volumeTotalCapacity else { return nil }
        return (free, Int64(total))
    }

    // MARK: - Who owns a process

    /// Well-known macOS background services, explained in plain words.
    static let services: [(prefixes: [String], name: String, note: String)] = [
        (["kernel_task"], "macOS (cooling down)",
         "Your Mac is warm, so it's slowing itself down to cool off. Quit apps you aren't using and keep the air vents clear."),
        (["mds", "mdworker", "mds_stores", "corespotlightd"], "Spotlight",
         "Your Mac is getting your files ready for searching. This is normal after an update, and it finishes on its own."),
        (["backupd"], "Time Machine",
         "Time Machine is backing up your Mac. It finishes on its own."),
        (["photoanalysisd", "mediaanalysisd", "photolibraryd"], "Photos",
         "Photos is sorting your pictures (faces and places). It finishes on its own."),
        (["softwareupdated", "installd", "com.apple.MobileSoftwareUpdate"], "macOS updates",
         "macOS is downloading or installing an update."),
        (["bird", "cloudd", "fileproviderd", "nsurlsessiond"], "iCloud & background downloads",
         "iCloud or an app is syncing or downloading in the background. It finishes on its own."),
        (["WindowServer"], "Screen drawing",
         "Your Mac is working hard to draw your screen. Closing windows you aren't using helps, and so does turning on Reduce Transparency."),
        (["backgroundshortcutrunner"], "Shortcuts",
         "A Shortcuts helper is stuck in the background, even if you don't use Shortcuts. Restarting your Mac stops it."),
        (["WallpaperAgent"], "Wallpaper",
         "Your wallpaper is using a lot of memory, usually after a moving (aerial) wallpaper. Picking a still picture frees it."),
    ]

    /// One-click help for a busy background service, by its `services` name.
    static let serviceFixes: [String: (fix: Fix?, step: String)] = [
        "Screen drawing": (.open(.accessibilityDisplay), "Click Open Accessibility settings, then turn on Reduce Transparency."),
        "Wallpaper": (.open(.wallpaperSettings), "Click Open Wallpaper settings and pick a still picture."),
        "Shortcuts": (nil, "Save your work, then restart your Mac."),
    ]

    static func owner(forPath path: String) -> Owner {
        if let range = path.range(of: ".app/") ?? (path.hasSuffix(".app") ? path.range(of: ".app", options: .backwards) : nil) {
            let bundlePath = String(path[..<range.upperBound]).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let fullPath = path.hasPrefix("/") ? "/" + bundlePath : bundlePath
            let bundle = Bundle(path: fullPath)
            let name = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
                ?? URL(fileURLWithPath: fullPath).deletingPathExtension().lastPathComponent
            let bundleID = bundle?.bundleIdentifier
            return Owner(key: bundleID ?? fullPath, name: name, quitBundleID: quittable(bundleID), serviceNote: nil)
        }
        let processName = URL(fileURLWithPath: path).lastPathComponent
        if let service = services.first(where: { s in s.prefixes.contains { processName.hasPrefix($0) } }) {
            return Owner(key: "service-\(service.name)", name: service.name, quitBundleID: nil, serviceNote: service.note)
        }
        return Owner(key: "proc-\(processName)", name: processName, quitBundleID: nil, serviceNote: nil)
    }

    private static let neverQuit: Set<String> = [
        "com.apple.finder", "com.apple.dock", "com.apple.loginwindow", "com.apple.systemuiserver",
        "com.apple.controlcenter", "com.apple.WindowManager",
    ]

    /// Only regular, running, user-facing apps can be quit — never Netfix itself or core macOS apps.
    private static func quittable(_ bundleID: String?) -> String? {
        guard let bundleID, !neverQuit.contains(bundleID), bundleID != Bundle.main.bundleIdentifier else { return nil }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        return running.contains { $0.activationPolicy == .regular } ? bundleID : nil
    }

    static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

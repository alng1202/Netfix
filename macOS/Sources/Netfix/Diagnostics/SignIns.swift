import AppKit
import Foundation

/// "Sign-in problems" scan: saved sign-ins (cookies) for sign-in pages in the browsers this Mac uses. An old one
/// can send a sign-in page (Microsoft…) to the wrong account. Netfix clears only those sites' cookies,
/// so every other website stays signed in. Reads browsers' files only; nothing goes over the network.
enum SignIns {
    /// Sign-in pages (identity providers), and every site under them. Vendor-neutral. Not Google's
    /// accounts.google.com: Chrome signs itself back in there as soon as it opens (tested), so clearing it can't stick.
    static let signInSites = ["okta.com", "oktapreview.com", "okta-emea.com", "microsoftonline.com", "login.microsoft.com",
                              "login.live.com", "onelogin.com", "duosecurity.com", "auth0.com", "jumpcloud.com", "pingone.com"]

    /// How a browser keeps its cookies.
    enum Store: Equatable {
        /// Chrome-style: an SQLite `cookies` table (column `host_key`) in each profile folder under this folder.
        case chromium(folder: String)
        /// Firefox: `moz_cookies` (column `host`) in each profile's `cookies.sqlite`.
        case firefox
        /// Safari: protected by macOS (needs Full Disk Access), and not SQLite, so Netfix can't clear it.
        case safari
    }

    struct Browser: Equatable {
        let name: String
        let bundleID: String
        let store: Store
    }

    static let known: [Browser] = [
        Browser(name: "Safari", bundleID: "com.apple.Safari", store: .safari),
        Browser(name: "Google Chrome", bundleID: "com.google.Chrome", store: .chromium(folder: "Google/Chrome")),
        Browser(name: "Microsoft Edge", bundleID: "com.microsoft.edgemac", store: .chromium(folder: "Microsoft Edge")),
        Browser(name: "Brave", bundleID: "com.brave.Browser", store: .chromium(folder: "BraveSoftware/Brave-Browser")),
        Browser(name: "Arc", bundleID: "company.thebrowser.Browser", store: .chromium(folder: "Arc/User Data")),
        Browser(name: "Vivaldi", bundleID: "com.vivaldi.Vivaldi", store: .chromium(folder: "Vivaldi")),
        Browser(name: "Firefox", bundleID: "org.mozilla.firefox", store: .firefox),
    ]

    /// The browsers this Mac uses: the default one first, then any other known browser that's open.
    static func inUse() -> [Browser] {
        let defaultID = NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.com")!)
            .flatMap { Bundle(url: $0)?.bundleIdentifier }
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        return inUse(defaultID: defaultID, running: running)
    }

    /// The default browser (`defaultID`) first, then known browsers among `running` bundle IDs.
    static func inUse(defaultID: String?, running: Set<String>) -> [Browser] {
        let first = known.filter { $0.bundleID == defaultID }
        return first + known.filter { $0.bundleID != defaultID && running.contains($0.bundleID) }
    }

    /// Every cookie database a browser has (one per profile), under `support` (~/Library/Application Support).
    static func cookieFiles(_ browser: Browser, support: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]) -> [URL] {
        let fm = FileManager.default
        switch browser.store {
        case .safari:
            return []
        case .chromium(let folder):
            let base = support.appendingPathComponent(folder)
            let profiles = ((try? fm.contentsOfDirectory(atPath: base.path)) ?? [])
                .filter { $0 == "Default" || $0.hasPrefix("Profile ") }.sorted()
            return profiles.flatMap { profile in
                ["Cookies", "Network/Cookies"].map { base.appendingPathComponent(profile).appendingPathComponent($0) }
            }.filter { fm.fileExists(atPath: $0.path) }
        case .firefox:
            let base = support.appendingPathComponent("Firefox/Profiles")
            return ((try? fm.contentsOfDirectory(atPath: base.path)) ?? []).sorted()
                .map { base.appendingPathComponent($0).appendingPathComponent("cookies.sqlite") }
                .filter { fm.fileExists(atPath: $0.path) }
        }
    }

    /// The table and host column of a browser's cookie database.
    static func table(_ store: Store) -> (table: String, column: String)? {
        switch store {
        case .chromium: ("cookies", "host_key")
        case .firefox: ("moz_cookies", "host")
        case .safari: nil
        }
    }

    /// SQL condition matching cookies of `sites` and any site under them (a cookie's host may start with ".").
    static func whereClause(column: String, sites: [String] = signInSites) -> String {
        sites.filter { $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" } }
            .map { "\(column) = '\($0)' OR \(column) LIKE '%.\($0)'" }
            .joined(separator: " OR ")
    }

    /// The sign-in sites a cookie host belongs to, e.g. "example.okta.com" → "okta.com".
    static func signInSite(forHost host: String) -> String? {
        let h = host.hasPrefix(".") ? String(host.dropFirst()) : host
        return signInSites.first { h == $0 || h.hasSuffix("." + $0) }
    }

    /// The sign-in sites with saved cookies in one database. Read-only, without locking, so it works while the
    /// browser is open (`immutable=1`).
    static func savedSignIns(in file: URL) async -> [String] {
        guard let spec = table(file.lastPathComponent == "cookies.sqlite" ? .firefox : .chromium(folder: "")) else { return [] }
        let uri = "file:\(file.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? file.path)?mode=ro&immutable=1"
        let query = "SELECT DISTINCT \(spec.column) FROM \(spec.table) WHERE \(whereClause(column: spec.column));"
        let out = await Shell.run("/usr/bin/sqlite3", [uri, query], timeout: 10)
        guard out.succeeded else { return [] }
        return sites(fromHosts: out.text)
    }

    /// sqlite3's list of hosts (one per line) → the sign-in sites they belong to, in list order, once each.
    static func sites(fromHosts text: String) -> [String] {
        let found = Set(text.split(separator: "\n").compactMap { signInSite(forHost: String($0)) })
        return signInSites.filter(found.contains)
    }

    /// Readable names for sign-in sites: "okta.com" → "Okta".
    static func displayName(_ site: String) -> String {
        if site.contains("okta") { return "Okta" }
        if site.contains("microsoft") || site.contains("live.com") { return "Microsoft" }
        if site.contains("onelogin") { return "OneLogin" }
        if site.contains("duo") { return "Duo" }
        if site.contains("auth0") { return "Auth0" }
        if site.contains("jumpcloud") { return "JumpCloud" }
        if site.contains("pingone") { return "Ping" }
        return site
    }

    /// Readable names for sign-in sites, each once: ["okta.com", "oktapreview.com"] → ["Okta"].
    static func names(_ sites: [String]) -> [String] {
        sites.map(displayName).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
    }

    // MARK: - The scan

    /// One result per browser in use: saved sign-ins it can clear (with **Clear old sign-ins**), Safari's
    /// (steps only), or healthy when there are none.
    static func check() async -> (issues: [Issue], healthy: [HealthItem]) {
        var issues: [Issue] = []
        var clean: [String] = []
        for browser in inUse() {
            if browser.store == .safari {
                issues.append(safariIssue)
                continue
            }
            var sites: [String] = []
            for file in cookieFiles(browser) {
                for site in await savedSignIns(in: file) where !sites.contains(site) { sites.append(site) }
            }
            if sites.isEmpty { clean.append(browser.name) } else { issues.append(issue(browser, sites: sites)) }
        }
        let healthy = clean.isEmpty ? [] : [HealthItem(topic: .signIn, detail: "No saved sign-ins in \(clean.joined(separator: ", "))")]
        return (issues, healthy)
    }

    /// The card for a browser with saved sign-ins for `sites`, with **Clear old sign-ins**.
    static func issue(_ browser: Browser, sites: [String]) -> Issue {
        let list = names(sites)
        let joined = list.count > 1 ? list.dropLast().joined(separator: ", ") + " and " + list.last! : list.joined()
        return Issue(id: "signin-\(browser.bundleID)", severity: .warning, topic: .signIn,
                     title: "\(browser.name) has saved sign-ins for \(joined)",
                     explanation: "If a sign-in page keeps going to the wrong account, or won't let you in, an old saved sign-in is usually why. Clearing them only signs you out of these sign-in pages; other websites stay signed in.",
                     fixes: [.clearSignIns(bundleID: browser.bundleID, name: browser.name)],
                     steps: ["Click Clear old sign-ins above. \(browser.name) closes and opens again.",
                             "Sign in again, and check the account on the page is yours.",
                             "Still going to the wrong place? \(Support.contactStep)"],
                     technical: "Cookies for: \(sites.joined(separator: ", "))")
    }

    static var safariIssue: Issue {
        Issue(id: "signin-com.apple.Safari", severity: .warning, topic: .signIn,
              title: "Safari's sign-ins need to be cleared by hand",
              explanation: "If a sign-in page keeps going to the wrong account, clear its saved sign-in. macOS doesn't let other apps change Safari's, so here's how.",
              steps: ["Open Safari.",
                      "Click Safari at the top left, then Settings.",
                      "Click Privacy, then Manage Website Data.",
                      "Type microsoft (or the name of your sign-in page) in the search box.",
                      "Click Remove All, then Done.",
                      "Sign in again."])
    }

    // MARK: - The fix

    /// Quits the browser (it rewrites its cookies while open), deletes the sign-in sites' cookies from every
    /// profile, and opens it again.
    static func clear(bundleID: String) async -> FixRunner.Outcome {
        await withBrowserClosed(bundleID) { browser, spec in
            for file in cookieFiles(browser) {
                let out = await Shell.run("/usr/bin/sqlite3", [file.path, deleteSQL(spec)], timeout: 15)
                if !out.succeeded { return .failed("Couldn't clear them (\(out.text.trimmingCharacters(in: .whitespacesAndNewlines))). \(Support.contactStep)") }
            }
            return .done("Cleared the old sign-ins in \(browser.name). Sign in again on those pages.")
        }
    }

    /// Quits a browser Netfix can clear, runs `work`, then opens the browser again if it was open.
    static func withBrowserClosed(_ bundleID: String,
                                  _ work: (Browser, (table: String, column: String)) async -> FixRunner.Outcome) async -> FixRunner.Outcome {
        guard let browser = known.first(where: { $0.bundleID == bundleID }), let spec = table(browser.store) else {
            return .failed("Netfix can't clear this browser.")
        }
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        let wasOpen = !apps.isEmpty
        apps.forEach { $0.terminate() }
        for _ in 0..<20 where !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty {
            try? await Task.sleep(for: .milliseconds(500))
        }
        guard NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty else {
            return .failed("\(browser.name) didn't close. Quit it yourself (\(browser.name) menu → Quit), then click the button again.")
        }
        let outcome = await work(browser, spec)
        if wasOpen, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
        return outcome
    }

    // MARK: - Fresh start: all cookies and the cache ("More options")

    /// The browser's cached pages and web-app caches: what makes a site show an old version. Chrome-style:
    /// `~/Library/Caches/<browser>/<profile>/{Cache, Code Cache}` and each profile's `Service Worker` folder;
    /// Firefox: `~/Library/Caches/Firefox/Profiles/*/cache2`. Only folders that exist.
    static func cacheFolders(_ browser: Browser,
                             caches: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0],
                             support: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]) -> [URL] {
        let fm = FileManager.default
        func profiles(_ base: URL) -> [String] {
            ((try? fm.contentsOfDirectory(atPath: base.path)) ?? []).filter { $0 == "Default" || $0.hasPrefix("Profile ") }.sorted()
        }
        var folders: [URL] = []
        switch browser.store {
        case .safari:
            return []
        case .chromium(let folder):
            let cacheBase = caches.appendingPathComponent(folder)
            for profile in profiles(cacheBase) {
                folders += ["Cache", "Code Cache"].map { cacheBase.appendingPathComponent(profile).appendingPathComponent($0) }
            }
            let supportBase = support.appendingPathComponent(folder)
            folders += profiles(supportBase).map { supportBase.appendingPathComponent($0).appendingPathComponent("Service Worker") }
        case .firefox:
            let base = caches.appendingPathComponent("Firefox/Profiles")
            folders = ((try? fm.contentsOfDirectory(atPath: base.path)) ?? []).sorted()
                .map { base.appendingPathComponent($0).appendingPathComponent("cache2") }
        }
        return folders.filter { fm.fileExists(atPath: $0.path) }
    }

    /// When Netfix last cleared each browser's cookies and cache (bundle ID → date), so the card goes away once
    /// it's done and comes back on a later day.
    static let clearedKey = "browserDataClearedAt"
    static let clearedRecently: TimeInterval = 12 * 3600

    /// When Netfix last cleared this browser's cookies and cache, if ever.
    static func lastCleared(_ bundleID: String, defaults: UserDefaults = .standard) -> Date? {
        (defaults.dictionary(forKey: clearedKey)?[bundleID] as? Double).map { Date(timeIntervalSince1970: $0) }
    }

    /// Remembers that Netfix just cleared this browser's cookies and cache.
    static func recordCleared(_ bundleID: String, at date: Date = .now, defaults: UserDefaults = .standard) {
        var all = defaults.dictionary(forKey: clearedKey) ?? [:]
        all[bundleID] = date.timeIntervalSince1970
        defaults.set(all, forKey: clearedKey)
    }

    /// One card per browser in use, offering a fresh start, unless Netfix cleared it in the last 12 hours.
    static func freshStartCheck(now: Date = .now) -> (issues: [Issue], healthy: [HealthItem]) {
        var issues: [Issue] = []
        var done: [String] = []
        for browser in inUse() {
            if browser.store == .safari { issues.append(safariFreshStartIssue); continue }
            if let last = lastCleared(browser.bundleID), now.timeIntervalSince(last) < clearedRecently {
                done.append(browser.name)
            } else {
                issues.append(freshStartIssue(browser))
            }
        }
        return (issues, done.isEmpty ? [] : [HealthItem(topic: .signIn, detail: "Cookies and cache cleared today in \(done.joined(separator: ", "))")])
    }

    /// The card offering **Clear cookies and cache** for one browser.
    static func freshStartIssue(_ browser: Browser) -> Issue {
        Issue(id: "fresh-\(browser.bundleID)", severity: .warning, topic: .signIn,
              title: "Clear cookies and cache in \(browser.name)",
              explanation: "You added this to Check My Device. Websites then load their newest version instead of an old copy, and sign-in pages start fresh. You'll need to sign in to websites again. Saved passwords, bookmarks and history stay.",
              fixes: [.clearBrowserData(bundleID: browser.bundleID, name: browser.name)],
              steps: ["Save anything you're working on in \(browser.name), like a form or an email you're writing.",
                      "Click Clear cookies and cache above. \(browser.name) closes and opens again.",
                      "Sign in to the websites you use.",
                      "A page still looks wrong? \(Support.contactStep)"])
    }

    static var safariFreshStartIssue: Issue {
        Issue(id: "fresh-com.apple.Safari", severity: .warning, topic: .signIn,
              title: "Clear cookies and cache in Safari by hand",
              explanation: "macOS doesn't let other apps clear Safari's cookies and cache, so here's how. You'll need to sign in to websites again; saved passwords, bookmarks and history stay.",
              steps: ["Open Safari.",
                      "Click Safari at the top left, then Settings.",
                      "Click Privacy, then Manage Website Data.",
                      "Click Remove All, then Remove Now.",
                      "Quit Safari (⌘Q) and open it again."])
    }

    /// Quits the browser, deletes every cookie in every profile and its cached pages, then opens it again.
    static func clearCookiesAndCache(bundleID: String) async -> FixRunner.Outcome {
        await withBrowserClosed(bundleID) { browser, spec in
            for file in cookieFiles(browser) {
                let out = await Shell.run("/usr/bin/sqlite3", [file.path, "DELETE FROM \(spec.table);"], timeout: 15)
                if !out.succeeded { return .failed("Couldn't clear the cookies (\(out.text.trimmingCharacters(in: .whitespacesAndNewlines))). \(Support.contactStep)") }
            }
            for folder in cacheFolders(browser) { try? FileManager.default.removeItem(at: folder) }
            recordCleared(bundleID)
            return .done("Cleared the cookies and cache in \(browser.name). Websites load fresh; sign in to them again.")
        }
    }

    /// The SQL that deletes the sign-in sites' cookies from a cookie table.
    static func deleteSQL(_ spec: (table: String, column: String)) -> String {
        "DELETE FROM \(spec.table) WHERE \(whereClause(column: spec.column));"
    }
}

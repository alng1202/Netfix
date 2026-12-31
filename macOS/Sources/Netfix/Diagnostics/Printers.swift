import Foundation

/// Printers: a printer that's paused, print jobs stuck in the queue, and (in the hardware scan and the full checkup)
/// every printer with whether it answers right now, so people know a printer is down before they try to print.
/// Uses CUPS's own tools (`lpstat`); printers are only contacted on the local network or VPN (layer 1–4 rule: never
/// an internet host). A Mac can remember printers from other places, which never answer from here, so "isn't answering" is
/// only said for a printer that answered before on the network the Mac is on now. Entirely offline.
enum Printers {
    struct Printer: Equatable {
        /// The CUPS queue name, e.g. "Home_-_Study_-_Brother_HL".
        let queue: String
        var paused = false
        /// Address from its device URI (ipp://192.168.1.60/ipp → 192.168.1.60), for a reachability check.
        var host: String?
        /// The port its device URI prints on: 631 for IPP/HTTP, 9100 for socket, 515 for LPD, or the URI's own port.
        var port: UInt16 = 631
        /// Its description in macOS ("Home - Study - Brother HL"), if it has one.
        var description: String?
        /// The name people know it by: its description, or the queue name without underscores.
        var name: String { description ?? queue.replacingOccurrences(of: "_", with: " ") }
    }

    /// One printer in the list: its name and how it is right now.
    struct Status: Equatable, Identifiable {
        enum State: Equatable {
            case ready, printing, paused
            /// Didn't answer; `usual`: it answered before on this network, so it's probably down.
            case notAnswering(usual: Bool)
            /// USB or a printer found by name (Bonjour): not checked.
            case notChecked
        }
        let queue: String
        let name: String
        let state: State
        var id: String { queue }
    }

    struct Job: Equatable {
        let queue: String
        let date: Date
    }

    /// A job waiting longer than this is stuck.
    static let stuckAfter: TimeInterval = 10 * 60

    /// Reads the printers, their addresses and waiting jobs, checks the ones with stuck jobs can be reached, then evaluates.
    /// `listAll` (hardware scan, full checkup): checks every printer and returns the list; otherwise only printers
    /// with stuck jobs are contacted.
    static func check(listAll: Bool = false) async -> (issues: [Issue], healthy: [HealthItem], list: [Status]) {
        async let status = Shell.run("/usr/bin/lpstat", ["-l", "-p"], timeout: 5).text
        async let devices = Shell.run("/usr/bin/lpstat", ["-v"], timeout: 5).text
        async let queue = Shell.run("/usr/bin/lpstat", ["-o"], timeout: 5).text
        var printers = parsePrinters(await status)
        let hosts = parseHosts(await devices)
        for i in printers.indices {
            guard let endpoint = hosts[printers[i].queue] else { continue }
            printers[i].host = endpoint.host
            printers[i].port = endpoint.port
        }
        let jobs = parseJobs(await queue)
        let toCheck = printers.filter { p in
            guard let host = p.host, NetworkInfo.isLocalAddress(host) else { return false }
            return listAll || jobs.contains { $0.queue == p.queue }
        }
        // Each printer's own port (from its device URI), all at once; a printer that misses the quick check gets a
        // second, longer one before it counts as not answering (busy or waking printers answer late).
        func probe(_ printers: [Printer], timeout: TimeInterval) async -> Set<String> {
            await withTaskGroup(of: String?.self) { group -> Set<String> in
                for printer in printers {
                    group.addTask {
                        reachable(await TCPProbe.probe(host: printer.host!, port: printer.port, timeout: timeout)) ? nil : printer.queue
                    }
                }
                return Set(await group.compactMap { $0 }.reduce(into: []) { $0.append($1) })
            }
        }
        var unreachable = await probe(toCheck, timeout: 2)
        if !unreachable.isEmpty {
            unreachable = await probe(toCheck.filter { unreachable.contains($0.queue) }, timeout: 4)
        }
        guard listAll else {
            let result = evaluate(printers, jobs: jobs, unreachable: unreachable, now: Date())
            return (result.issues, result.healthy, [])
        }
        // "Isn't answering" is only for printers on this Mac's own network that answered here before. Printers
        // in other places are never called down.
        let route = await NetworkInfo.defaultRoute()
        let network = route?.gateway
        let mine = await NetworkInfo.interfaces().first { $0.name == route?.interface }
        let nearby = Set(printers.filter { p in
            guard let host = p.host, let ip = mine?.ipv4.first, let mask = mine?.ipv4Netmasks.first else { return false }
            return onSameNetwork(host, ip: ip, netmask: mask)
        }.map(\.queue))
        var seen = UserDefaults.standard.dictionary(forKey: seenKey) as? [String: String] ?? [:]
        let usual = Set(printers.filter { network != nil && nearby.contains($0.queue) && seen[$0.queue] == network }.map(\.queue))
        if let network { for p in toCheck where nearby.contains(p.queue) && !unreachable.contains(p.queue) { seen[p.queue] = network } }
        UserDefaults.standard.set(seen, forKey: seenKey)
        return evaluate(printers, jobs: jobs, unreachable: unreachable, checked: Set(toCheck.map(\.queue)), usual: usual, now: Date())
    }

    private static let seenKey = "printersAnswerOn"

    /// Whether a probe shows the printer can be printed to from here: only a connection that opened. A refused
    /// connection doesn't count — some routers and firewalls refuse connections on the
    /// printer's behalf, so "refused" doesn't mean the printer itself answered.
    static func reachable(_ outcome: TCPProbe.Outcome) -> Bool {
        if case .open = outcome { return true }
        return false
    }

    /// Whether `host` is on the same network as this Mac (`ip` with its `netmask`, ifconfig hex or dotted).
    static func onSameNetwork(_ host: String, ip: String, netmask: String) -> Bool {
        let mask = netmask.hasPrefix("0x") ? UInt32(netmask.dropFirst(2), radix: 16) : NetworkInfo.ipv4Value(netmask)
        guard let mask, let a = NetworkInfo.ipv4Value(host), let b = NetworkInfo.ipv4Value(ip) else { return false }
        return a & mask == b & mask
    }

    /// Each printer's state for the list: paused, printing (jobs waiting), not answering, or ready.
    static func statuses(_ printers: [Printer], jobs: [Job], unreachable: Set<String>, checked: Set<String>, usual: Set<String>) -> [Status] {
        printers.map { p in
            let state: Status.State = p.paused ? .paused
                : unreachable.contains(p.queue) ? .notAnswering(usual: usual.contains(p.queue))
                : !checked.contains(p.queue) ? .notChecked
                : jobs.contains { $0.queue == p.queue } ? .printing : .ready
            return Status(queue: p.queue, name: p.name, state: state)
        }.sorted { rank($0.state) < rank($1.state) || (rank($0.state) == rank($1.state) && $0.name < $1.name) }
    }

    /// List order: down here first, then paused, printing, ready, not checked, other places last.
    private static func rank(_ state: Status.State) -> Int {
        switch state {
        case .notAnswering(true): 0
        case .paused: 1
        case .printing: 2
        case .ready: 3
        case .notChecked: 4
        case .notAnswering(false): 5
        }
    }

    /// The list version: the paused and stuck-job issues, plus "isn't answering" for a printer that usually answers
    /// on this network, and a short summary.
    static func evaluate(_ printers: [Printer], jobs: [Job], unreachable: Set<String>, checked: Set<String>, usual: Set<String>,
                         now: Date) -> (issues: [Issue], healthy: [HealthItem], list: [Status]) {
        let list = statuses(printers, jobs: jobs, unreachable: unreachable, checked: checked, usual: usual)
        var result = evaluate(printers, jobs: jobs, unreachable: unreachable, now: now)
        for status in list where status.state == .notAnswering(usual: true) && !result.issues.contains(where: { $0.id.hasSuffix(status.queue) }) {
            result.issues.append(Issue(id: "printerDown-\(status.queue)", severity: .warning, topic: .printers,
                                       title: "\(status.name) isn't answering",
                                       explanation: "It usually works on this network, but it isn't answering now, so printing to it won't work. It may be off, or showing an error.",
                                       steps: ["Check the printer's screen for an error, like a paper jam.",
                                               "Print to a different printer for now.",
                                               Support.stillNotWorking],
                                       technical: "Port \(printers.first { $0.queue == status.queue }?.port ?? 631) didn't open; it answered before on this network (same router)"))
        }
        let ready = list.filter { [.ready, .printing].contains($0.state) }.count
        let away = list.filter { $0.state == .notAnswering(usual: false) }.count
        let detail = ready == 0 && away > 0 ? "None answering from here (\(away) in other places)"
            : "\(ready) ready" + (away > 0 ? ", \(away) not on this network" : "")
        return (result.issues, result.issues.isEmpty ? [HealthItem(topic: .printers, detail: detail)] : [], list)
    }

    /// Paused printers and jobs waiting 10 minutes or more; otherwise a "looks good" line.
    static func evaluate(_ printers: [Printer], jobs: [Job], unreachable: Set<String>, now: Date) -> (issues: [Issue], healthy: [HealthItem]) {
        guard !printers.isEmpty else { return ([], []) }
        var issues: [Issue] = []
        for printer in printers {
            let stuck = jobs.filter { $0.queue == printer.queue && now.timeIntervalSince($0.date) >= stuckAfter }
            if printer.paused {
                issues.append(Issue(id: "printerPaused-\(printer.queue)", severity: stuck.isEmpty ? .warning : .problem, topic: .printers,
                                    title: "\(printer.name) is paused",
                                    explanation: "Nothing prints on it until it's resumed\(stuck.isEmpty ? "." : ", and \(stuck.count) of your jobs are waiting.")",
                                    fixes: [.resumePrinter(queue: printer.queue, name: printer.name)],
                                    steps: ["Click Resume printer.", "Still stuck? Turn the printer off and on.", Support.stillNotWorking],
                                    technical: "lpstat -p: \(printer.queue) disabled"))
            } else if !stuck.isEmpty {
                let away = unreachable.contains(printer.queue)
                issues.append(Issue(id: "printerStuck-\(printer.queue)", severity: .problem, topic: .printers,
                                    title: "Your printing is stuck on \(printer.name)",
                                    explanation: away
                                        ? "Your Mac can't reach this printer. It may be off, or on a different network, like at someone else's home."
                                        : "\(stuck.count == 1 ? "A job has" : "\(stuck.count) jobs have") been waiting over 10 minutes.",
                                    fixes: [.clearPrintQueue(queue: printer.queue, name: printer.name), .open(.localNetworkPrivacy)],
                                    steps: (away ? ["Check you're printing to the printer near you, not one somewhere else.",
                                                    "Check the printer is on and isn't showing an error."]
                                                 : ["Check the printer is on and isn't showing an error, like no paper."])
                                        + ["Using the printer maker's app? Click Open Privacy settings, then Local Network, and turn that app on.",
                                           "Click Cancel stuck print jobs, then print again.",
                                           Support.stillNotWorking],
                                    technical: "\(stuck.count) job(s) older than 10 min" + (printer.host.map { "; \($0):\(printer.port) \(away ? "unreachable" : "reachable")" } ?? "")))
            }
        }
        guard issues.isEmpty else { return (issues, []) }
        return ([], [HealthItem(topic: .printers, detail: printers.count == 1 ? "1 printer, nothing stuck" : "\(printers.count) printers, nothing stuck")])
    }

    // MARK: - Parsers

    /// `lpstat -p` (or `-l -p`, which adds "Description: …" lines): "printer X is idle.  enabled since …" /
    /// "printer X disabled since …".
    static func parsePrinters(_ text: String) -> [Printer] {
        var printers: [Printer] = []
        for line in text.split(separator: "\n") {
            if line.hasPrefix("printer ") {
                let words = line.split(separator: " ")
                guard words.count >= 3 else { continue }
                printers.append(Printer(queue: String(words[1]), paused: words[2] == "disabled" || line.contains(" disabled since")))
            } else if let r = line.range(of: "Description: "), !printers.isEmpty {
                let text = line[r.upperBound...].trimmingCharacters(in: .whitespaces)
                if !text.isEmpty { printers[printers.count - 1].description = text }
            }
        }
        return printers
    }

    /// Where a network printer listens, from its device URI.
    struct Endpoint: Equatable {
        let host: String
        let port: UInt16
    }

    /// `lpstat -v`: "device for X: ipp://192.168.1.60/ipp" → X: 192.168.1.60 port 631. Only network URIs with a
    /// known port are included; Bonjour (dnssd://, mdns://), USB and anything else are left out (not checked).
    static func parseHosts(_ text: String) -> [String: Endpoint] {
        var hosts: [String: Endpoint] = [:]
        for line in text.split(separator: "\n") where line.hasPrefix("device for ") {
            let parts = line.dropFirst("device for ".count).split(separator: ":", maxSplits: 1)
            guard parts.count == 2, let endpoint = endpoint(uri: parts[1].trimmingCharacters(in: .whitespaces)) else { continue }
            hosts[String(parts[0])] = endpoint
        }
        return hosts
    }

    /// A device URI's host and port: ipp/ipps/http/https → 631, socket → 9100, lpd → 515, unless the URI names a
    /// port. nil for other schemes (dnssd, usb, …), which aren't checked rather than guessed at.
    static func endpoint(uri: String) -> Endpoint? {
        guard let url = URL(string: uri), let scheme = url.scheme?.lowercased(),
              let host = url.host, !host.isEmpty else { return nil }
        let standard: UInt16
        switch scheme {
        case "ipp", "ipps", "http", "https": standard = 631
        case "socket": standard = 9100
        case "lpd": standard = 515
        default: return nil
        }
        if let port = url.port {
            guard let explicit = UInt16(exactly: port), explicit > 0 else { return nil }
            return Endpoint(host: host, port: explicit)
        }
        return Endpoint(host: host, port: standard)
    }

    /// `lpstat -o`: "X-123  pat  1024  Mon Nov  3 09:12:44 2026" → queue X and when it was sent.
    static func parseJobs(_ text: String) -> [Job] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE MMM d HH:mm:ss yyyy"
        return text.split(separator: "\n").compactMap { line in
            let words = line.split(separator: " ", omittingEmptySubsequences: true)
            guard words.count >= 8, let dash = words[0].lastIndex(of: "-"),
                  let date = formatter.date(from: words.suffix(5).joined(separator: " ")) else { return nil }
            return Job(queue: String(words[0][..<dash]), date: date)
        }
    }

    /// A queue name from CUPS (no spaces or shell characters), before it's handed to a command.
    static func isQueueName(_ text: String) -> Bool {
        !text.isEmpty && text.allSatisfy { $0.isLetter || $0.isNumber || "_-.@".contains($0) }
    }
}

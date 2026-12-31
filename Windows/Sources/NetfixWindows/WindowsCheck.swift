import Foundation
import NetfixCLIKit

/// `netfix check` on Windows: the computer (processor, memory, storage, temperature, restarts), then the network layer
/// by layer (layers 1-4). Issue codes match the macOS app's (`connection.weak_signal`, `router.no_ip`…), so an agent
/// handles every OS the same way. Every check only touches this computer and the local network; nothing contacts
/// internet servers.
enum WindowsCheck {
    static let stillNotWorking = "Still not working? Ask someone you trust with computers for help."
    static let restartRouterSteps = [
        "Find your router. It's the box with blinking lights that gives you Wi-Fi.",
        "Unplug its power cord. If there's a second box for the internet, unplug that too.",
        "Wait 30 seconds.",
        "Plug everything back in.",
        "Wait 3 minutes, then run netfix check again.",
    ]

    static func run(_ scope: CheckScopeOption, platform: WindowsPlatform, network: LocalNetwork?, report: Report,
                    progress: @escaping (String) -> Void) async {
        if [.all, .performance, .hardware].contains(scope) {
            progress("checking processor, memory and storage…")
            let health = await platform.addHealth(report)
            healthIssues(health, performance: scope != .hardware, hardware: scope != .performance, report: report)
        }
        if [.all, .hardware].contains(scope) {
            progress("checking printers…")
            await platform.addPrinters(report, network: network)
        }
        if [.all, .sound].contains(scope) {
            progress("checking sound…")
            if let sound = await platform.addAudio(report), let speaker = sound.output {
                if sound.outputMuted == true || sound.outputVolume == 0 {
                    report.issues.append(ReportIssue(code: "sound.speakers_off", severity: "problem", topic: "sound",
                                                     title: "Your sound is turned off",
                                                     explanation: "This computer's sound is muted or all the way down, so you can't hear anyone.",
                                                     steps: ["Click the speaker icon at the bottom right of your screen.",
                                                             "Drag the volume up, or click the speaker to unmute it.",
                                                             "Still quiet? Check the volume in the call app too."],
                                                     fixIDs: ["unmute_speakers"], fixes: ["Turn sound on"],
                                                     technical: "\(speaker.name): muted=\(sound.outputMuted.map(String.init) ?? "?"), volume=\(sound.outputVolume.map { "\($0)%" } ?? "?")"))
                } else if sound.outputMuted != nil || sound.outputVolume != nil {
                    report.healthy.append(("sound", "Sound plays on \(speaker.name)"))
                }
            }
            if scope == .sound { await platform.addBluetooth(report) }
        }

        guard [.all, .network].contains(scope) else {
            report.add("check") { s in
                s["scope"] = .text(scope.rawValue)
                s["layers_checked"] = .list([])
                s["lowest_failing_layer"] = .notApplicable
                s["lowest_warning_layer"] = .notApplicable
            }
            return
        }
        progress("checking the connection and router…")
        var layers = LayerRun()
        await layers.local(platform: platform, network: network)
        // Bottom-up: problems above the lowest failing layer are only its consequences, so they're left out.
        let lowest = layers.results.filter { $0.status == "fail" }.map(\.layer).min()
        report.issues += layers.issues.filter { issue in lowest.map { (issue.layer ?? 0) <= $0 } ?? true }
        report.healthy += layers.healthy
        report.skipped += layers.skipped
        SharedCommands.addLayers(layers.results, scope: scope.rawValue, to: report)
    }

    // MARK: - This computer

    /// Windows' own processes that look busy but aren't apps a person can quit.
    static let systemProcesses = ["Idle", "System", "Registry", "Secure System", "Memory Compression", "smss", "csrss", "wininit",
                                  "services", "lsass", "dwm", "MsMpEng"]

    static func healthIssues(_ h: WindowsPlatform.Health, performance: Bool, hardware: Bool, report: Report) {
        if performance {
            let hogs = h.processes.filter { p in p.cpuPercent >= 80 && !systemProcesses.contains(p.name) }
                .sorted { $0.cpuPercent > $1.cpuPercent }.prefix(3)
            for p in hogs {
                report.issues.append(ReportIssue(code: "processor.cpu_\(ReportCode.snake(p.name))", severity: p.cpuPercent >= 150 ? "problem" : "warning",
                                                 topic: "processor", title: "\(p.name) is using a lot of the processor",
                                                 explanation: "\(p.name) is keeping the processor busy (\(Int(p.cpuPercent))% of one core), so everything else slows down.",
                                                 steps: ["Save your work in \(p.name), then close it and open it again.", "Still slow? Restart the computer."],
                                                 fixIDs: ["quit_app"], fixes: ["Quit \(p.name)"],
                                                 technical: "pid \(p.pid), \(String(format: "%.0f", p.cpuPercent))% CPU over 0.5 s"))
            }
            if hogs.isEmpty { report.healthy.append(("processor", h.cpuPercent.map { "\(Int($0.rounded()))% busy" } ?? "OK")) }
            if let free = h.memoryFreePercent, free < 10 {
                let biggest = h.processes.sorted { $0.memoryMB > $1.memoryMB }.prefix(3).map { "\($0.name) (\(Int($0.memoryMB)) MB)" }
                report.issues.append(ReportIssue(code: "memory.memory", severity: free < 5 ? "problem" : "warning", topic: "memory",
                                                 title: "This computer is running low on memory",
                                                 explanation: "This computer is short on memory, so it slows down. Using the most: \(biggest.joined(separator: ", ")).",
                                                 steps: ["Close apps you aren't using.", "Close browser tabs you don't need.", "Still slow? Restart the computer."],
                                                 technical: String(format: "Available memory: %.0f%%", free)))
            } else if let free = h.memoryFreePercent {
                report.healthy.append(("memory", "\(Int(free.rounded()))% free"))
            }
        }
        if hardware {
            if let gb = h.storageFreeGB, let pct = h.storageFreePercent, pct < 10 || gb < 5 {
                report.issues.append(ReportIssue(code: "storage.storage", severity: pct < 3 || gb < 1 ? "problem" : "warning", topic: "storage",
                                                 title: "This computer is almost full",
                                                 explanation: "Only \(Int(gb.rounded())) GB is free. The computer needs free space to run smoothly.",
                                                 steps: ["Empty the Recycle Bin.", "Delete big files you don't need, like old downloads.", stillNotWorking],
                                                 technical: String(format: "%.1f%% free on the system drive", pct)))
            } else if let gb = h.storageFreeGB {
                report.healthy.append(("storage", "\(Int(gb.rounded())) GB free"))
            }
            if let t = h.temperatureC, t >= 90 {
                report.issues.append(ReportIssue(code: "temperature.thermal", severity: t >= 100 ? "problem" : "warning", topic: "temperature",
                                                 title: "This computer is running hot",
                                                 explanation: "It's at \(Int(t)) °C, so it slows itself down to cool off.",
                                                 steps: ["Make sure nothing is blocking its air vents.", "Use it on a hard, flat surface, not a bed or lap.",
                                                         "Close apps that are working hard."],
                                                 technical: String(format: "Hottest thermal zone: %.0f °C", t)))
            } else if h.temperatureC != nil {
                report.healthy.append(("temperature", "Normal"))
            }
            if let days = h.uptimeDays, days >= 30 {
                // Windows' Fast Startup keeps the system running through "Shut down", so only Restart counts.
                report.issues.append(ReportIssue(code: "upkeep.uptime", severity: "warning", topic: "upkeep",
                                                 title: "This computer hasn't restarted in \(days) days",
                                                 explanation: "A restart clears out memory and finishes updates, which often fixes slowness. Shutting down isn't the same on Windows.",
                                                 steps: ["Save your work.", "Click Start, then the power button, then Restart."]))
            } else if let days = h.uptimeDays {
                report.healthy.append(("upkeep", "Restarted \(days == 0 ? "today" : "\(days) \(days == 1 ? "day" : "days") ago")"))
            }
        }
    }

    // MARK: - Layers

    struct LayerRun {
        var results: [LayerResult] = []
        var issues: [ReportIssue] = []
        var healthy: [(topic: String, detail: String)] = []
        var skipped: [(check: String, reason: String)] = []

        mutating func issue(_ code: String, _ severity: String, layer: Int, _ title: String, _ explanation: String,
                            steps: [String], fixIDs: [String] = [], fixes: [String] = [], technical: String? = nil) {
            let topic = String(code.split(separator: ".").first ?? "")
            guard !issues.contains(where: { $0.code == code }) else { return }
            issues.append(ReportIssue(code: code, severity: severity, layer: layer, topic: topic, title: title, explanation: explanation,
                                      steps: steps, fixIDs: fixIDs, fixes: fixes, technical: technical))
        }

        /// Layers 1-4: this computer and the local network only.
        mutating func local(platform: WindowsPlatform, network: LocalNetwork?) async {
            let n = await platform.networkState()
            let wifi = await platform.wifi()
            let cards = n.adapters.filter(\.isPhysical)
            let primary = n.adapters.first { $0.name == network?.interface }
            let gateway = network?.gateway

            // Layer 1: physical link and Wi-Fi signal.
            var l1: [LayerResult.Finding] = []
            let anyLink = cards.contains(where: \.isUp)
            for a in cards {
                let kind = a.type == "wifi" ? "Wi-Fi" : "Ethernet"
                l1.append(.init("\(kind) (\(a.name))", a.isUp ? "pass" : "info",
                                a.isUp ? "Link is active" : a.isDisabled ? "Turned off in settings" : "No link"))
            }
            let wifiOff = wifi?.radioOff == true
            if !anyLink, !cards.isEmpty, cards.allSatisfy({ $0.isDisabled || ($0.type == "wifi" && wifiOff) }), cards.contains(where: \.isDisabled) {
                l1.append(.init("Connections", "fail", "Turned off in settings"))
                issue("connection.service_disabled", "problem", layer: 1, "Your connection is turned off in settings",
                      "Wi-Fi or your network cable has been switched off in this computer's settings, so it can't connect.",
                      steps: ["Open Settings, then Network & internet.", "Click Advanced network settings.",
                              "Click Enable next to Wi-Fi or Ethernet.", "Still turned off? Ask someone you trust with computers for help."],
                      fixIDs: ["enable_network_service"], fixes: ["Turn this connection back on"])
            } else if wifiOff {
                l1.append(.init("Wi-Fi", anyLink ? "info" : "fail", "Wi-Fi is turned off"))
                if !anyLink {
                    issue("connection.wifi_off", "problem", layer: 1, "This computer isn't connected",
                          "Wi-Fi is turned off and no network cable is connected.",
                          steps: ["Click the network icon at the bottom right of your screen.", "Click Wi-Fi to turn it on.",
                                  "Pick your network and sign in if asked.", stillNotWorking],
                          fixIDs: ["turn_wifi_on"], fixes: ["Turn Wi-Fi on"])
                }
            } else if !anyLink && !cards.isEmpty {
                l1.append(.init("Link", "fail", "No Wi-Fi network joined and no cable connected"))
                issue("connection.no_link", "problem", layer: 1, "This computer isn't connected",
                      "It isn't joined to a Wi-Fi network and no network cable is connected.",
                      steps: ["Click the network icon at the bottom right of your screen.", "Pick your Wi-Fi network and sign in if asked.",
                              "Using a cable? Check both ends are plugged in.", stillNotWorking])
            }
            if primary?.type == "wifi", let w = wifi, w.connected, let rssi = w.signalDBm {
                let status = rssi >= -67 ? "pass" : "warning"
                l1.append(.init("Wi-Fi signal", status, "\(rssi >= -67 ? "Strong" : rssi >= -72 ? "Fair" : "Weak") · \(rssi) dBm"
                                + (w.rssi == nil ? " (from \(w.signalPercent ?? 0)%)" : "")))
                if rssi < -72 {
                    issue("connection.weak_signal", "warning", layer: 1, "Your Wi-Fi signal is weak",
                          "The signal from your router is weak (\(rssi) dBm), so the connection is slow and drops out.",
                          steps: ["Move closer to your router (the Wi-Fi box).", "Or use a network cable.", stillNotWorking],
                          fixIDs: ["restart_wifi"], fixes: ["Restart Wi-Fi"])
                }
                if let rate = w.receiveMbps { l1.append(.init("Wi-Fi link rate", "info", "\(Int(rate)) Mbps")) }
            }
            if wifi?.needsLocation == true {
                skipped.append(("wifi signal", "Windows only shares Wi-Fi details with apps that have Location turned on (Settings → Privacy & security → Location)."))
            }
            results.append(LayerResult(layer: 1, findings: l1.isEmpty ? [.init("Network hardware", "fail", "No network hardware found")] : l1))
            if l1.contains(where: { $0.status == "pass" }) { healthy.append(("connection", "Connected")) }

            // Layer 3 runs the ping that fills the ARP table layer 2 reads, so it goes first.
            var l3: [LayerResult.Finding] = []
            let ip = network?.ip
            var routerPing: Net.PingResult?
            let rejoinFixes = (ids: ["renew_address", "restart_wifi"], names: ["Rejoin the network", "Restart Wi-Fi"])
            if let ip {
                if ip.hasPrefix("169.254.") {
                    l3.append(.init("IP address", "fail", "\(ip) is self-assigned: the router didn't give this computer an address"))
                    issue("router.self_assigned_ip", "problem", layer: 3, "This computer couldn't join the network properly",
                          "The router didn't give this computer an address, so nothing can get through.",
                          steps: restartRouterSteps, fixIDs: rejoinFixes.ids, fixes: rejoinFixes.names)
                } else {
                    l3.append(.init("IP address", "pass", "\(ip)/\(network?.prefix ?? 0) on \(network?.interface ?? "")"))
                }
                let dhcp = primary.flatMap { n.dhcp[$0.index] }
                l3.append(.init("Address source", "info", dhcp == true ? "Assigned by the router (DHCP)" : dhcp == false ? "Set by hand (static)" : "Unknown"))
            } else if anyLink {
                l3.append(.init("IP address", "fail", "No IPv4 address"))
                issue("router.no_ip", "problem", layer: 3, "This computer couldn't join the network properly",
                      "It's connected but didn't get a network address from the router.",
                      steps: restartRouterSteps, fixIDs: rejoinFixes.ids, fixes: rejoinFixes.names)
            }
            if n.conflictEvents > 0 {
                l3.append(.init("Address conflict", "warning", "Windows saw another device using this address (\(n.conflictEvents)× in 30 min)"))
                issue("router.ip_conflict", "warning", layer: 3, "Another device is using this computer's address",
                      "Two devices on this network are sharing one address, so your connection keeps breaking.",
                      steps: ["Restart the computer.", "Still happening? Ask someone you trust with computers for help."],
                      fixIDs: ["renew_address"], fixes: ["Rejoin the network"], technical: "System event 4199 (Tcpip)")
            }
            if let gateway, let ip {
                if let prefix = network?.prefix, Net.isIPv4(gateway), !Net.sameSubnet(gateway, ip, prefix: prefix) {
                    l3.append(.init("Router address", "warning", "\(gateway) isn't on this computer's network (\(ip)/\(prefix))"))
                    issue("router.gateway_mismatch", "warning", layer: 3, "Your network settings don't match your router",
                          "The router address is set to \(gateway), which isn't on this computer's network.",
                          steps: ["Ask someone you trust with computers for help."], fixIDs: ["renew_address"], fixes: ["Rejoin the network"])
                }
                routerPing = await Net.ping(gateway, count: 4, interval: 0.2, wait: 1)
            } else if ip != nil, network?.online != true {
                l3.append(.init("Default gateway", "fail", "No router (default route) is set"))
                issue("router.no_gateway", "problem", layer: 3, "This computer doesn't know the way to the internet",
                      "It has an address but no router to send traffic through.",
                      steps: restartRouterSteps, fixIDs: ["renew_address"], fixes: ["Rejoin the network"])
            }

            // Layer 2: MAC address and the router answering ARP.
            var l2: [LayerResult.Finding] = []
            if let primary, let mac = primary.mac {
                l2.append(.init("MAC address", "pass", "\(primary.name) · \(mac)"))
            }
            let arp = await platform.neighbors()
            var routerAnswersARP = false
            if let gateway {
                if let mac = arp[gateway] {
                    routerAnswersARP = true
                    l2.append(.init("Router ARP", "pass", "\(gateway) is at \(mac)"))
                } else {
                    l2.append(.init("Router ARP", "fail", "\(gateway) didn't answer"))
                }
                l2.append(.init("Local neighbors", "info", "\(arp.count) device(s) in the ARP table"))
            }
            results.append(LayerResult(layer: 2, findings: l2.isEmpty ? [.init("Router ARP", "skipped", "Not connected to a network")] : l2))

            if let gateway, let ping = routerPing {
                if ping.received == 0 {
                    if routerAnswersARP {
                        l3.append(.init("Router ping", "info", "\(gateway) doesn't answer ping (some routers don't); it answers ARP"))
                    } else {
                        l3.append(.init("Router ping", "fail", "\(gateway) didn't answer"))
                        issue("router.router_unreachable", "problem", layer: 2, "This computer can't reach your router",
                              "Your router (\(gateway)) isn't answering, so nothing can get through.",
                              steps: restartRouterSteps, fixIDs: ["restart_wifi"], fixes: ["Restart Wi-Fi"])
                    }
                } else if ping.lossPercent >= 20 {
                    l3.append(.init("Router ping", "warning", "\(Int(ping.lossPercent))% lost, \(ping.avgMs.map { String(format: "%.0f ms", $0) } ?? "")"))
                    issue("router.packet_loss", "warning", layer: 3, "Your connection keeps dropping out",
                          "\(Int(ping.lossPercent))% of checks to your router got lost.",
                          steps: ["Move closer to your router, or use a network cable."] + restartRouterSteps,
                          fixIDs: ["restart_wifi"], fixes: ["Restart Wi-Fi"])
                } else {
                    l3.append(.init("Router ping", "pass", "\(gateway) answered in \(ping.avgMs.map { String(format: "%.0f ms", $0) } ?? "?")"))
                    healthy.append(("router", "Your router is responding"))
                }
            }
            results.append(LayerResult(layer: 3, findings: l3.isEmpty ? [.init("IP", "fail", "Not connected to a network")] : l3))

            // Layer 4: TCP with the router, and DNS servers on the local network (internet DNS servers are never asked).
            var l4: [LayerResult.Finding] = []
            if let gateway, Net.isIPv4(gateway) {
                var answered = false
                for port in [53, 80, 443] as [UInt16] where !answered {
                    answered = await Net.tcpConnect(gateway, port: port, timeout: 1.5).answered
                }
                l4.append(.init("TCP with router", answered ? "pass" : "info",
                                answered ? "Connections to \(gateway) work" : "\(gateway) didn't answer on ports 53, 80 or 443 (it may filter them)"))
            }
            let servers = n.dnsServers
            let localServers = servers.filter { Net.isIPv4($0) && Net.isLocal($0) && !$0.hasPrefix("127.") }
            var localDown: [String] = []
            for server in localServers {
                let ok = await Net.dnsQuery(server: server)
                if !ok { localDown.append(server) }
                l4.append(.init("Local DNS \(server)", ok ? "pass" : "warning", ok ? "Answers lookups" : "Doesn't answer lookups"))
            }
            if !localDown.isEmpty {
                let all = localDown.count == servers.filter { !$0.hasPrefix("127.") }.count
                issue("websites.local_dns_down", all ? "problem" : "warning", layer: 4, "Your router isn't helping this computer find websites",
                      "The website finder on your network (\(localDown.joined(separator: ", "))) doesn't answer, so websites may not load.",
                      steps: restartRouterSteps + [stillNotWorking], fixIDs: ["restart_wifi"], fixes: ["Restart Wi-Fi"])
            }
            results.append(LayerResult(layer: 4, findings: l4.isEmpty ? [.init("TCP", "skipped", "No router to test")] : l4))
        }
    }
}

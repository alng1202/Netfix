import Foundation

/// Turns technical layer reports into plain-language issues for everyday users.
///
/// Troubleshooting is bottom-up: once a basic problem is found (say, no Wi‑Fi), problems
/// further up (the router not answering) are just consequences, so they are hidden rather than piled on.
enum NetworkAdvisor {
    // Steps are written for someone who has never troubleshot anything: one short action each,
    // everyday words, and the exact names of buttons and menus they'll see.

    /// Restarting the router: one short action each.
    static var restartRouterSteps: [String] {
        ["Find your router. It's the box with blinking lights that gives you Wi‑Fi.",
         "Unplug its power cord. If there's a second box for the internet, unplug that too.",
         "Wait 30 seconds.",
         "Plug everything back in.",
         "Wait 3 minutes, then click Check again."]
    }

    static let manualAddressSteps = [
        "Click Open Network settings.",
        "Click Details next to the network you're using.",
        "Click TCP/IP on the left.",
        "Next to Configure IPv4, choose “Using DHCP”.",
        "Click OK, then click Check again.",
    ]

    static let cableSteps = [
        "Unplug the network cable from your computer, then push it back in until it clicks.",
        "Do the same at the other end of the cable.",
        "Try a different cable, if you have one.",
        "Try a different socket on the router.",
        "If the cable goes into a dock or adapter, try plugging it into a different one.",
    ]

    static var vpnSteps: [String] {
        ["Don't need the VPN right now? Turn it off.",
         "On hotel, train or café Wi‑Fi? Sign in to the Wi‑Fi first, then turn the VPN on.",
         "In the VPN app, pick a location near you" + (VPN.nearestRegion().map { " (\($0))" } ?? "") + ".",
         "Quit the VPN app, then open it again.",
         "Still stuck? Restart your Mac.",
         Support.stillNotWorking]
    }

    static func evaluate(_ reports: [LayerReport], interface: String) -> (issues: [Issue], healthy: [HealthItem], blocked: [Topic]) {
        let byLayer = Dictionary(uniqueKeysWithValues: reports.map { ($0.layer, $0) })
        var found: [(layer: OSILayer, finding: Finding)] = reports.flatMap { report in
            report.findings.compactMap { $0.code != nil ? (report.layer, $0) : nil }
        }

        let codes = Set(found.map(\.finding.code!))
        // Many routers ignore ping. If the router answered on the local link, a failed ping isn't a problem.
        if codes.contains(.routerNoPing), byLayer[.dataLink]?.findings.contains(where: { $0.title == "Router ARP" && $0.status == .pass }) == true {
            found.removeAll { $0.finding.code == .routerNoPing }
        }
        // A connection switched off in settings explains "not connected"; show that instead.
        if codes.contains(.serviceDisabled) { found.removeAll { $0.finding.code == .noLink } }
        // A fair signal works fine; it's only worth a card when it's weak.
        found.removeAll { $0.finding.code == .fairSignal }
        // A crowded channel is the specific cause of the interference; show it once.
        if !codes.isDisjoint(with: [.crowdedChannel2GHz, .crowdedChannel]) { found.removeAll { $0.finding.code == .interference } }
        // "Wi‑Fi is off" only matters when nothing else connects the Mac.
        if !codes.contains(.noLink) { found.removeAll { $0.finding.code == .wifiOff } }
        var relevant = found.filter { $0.finding.status >= .warning || $0.finding.code == .wifiOff }
        let lowestFailure = relevant.filter { $0.finding.status == .fail }.map(\.layer).min()

        // A VPN that's on is only worth mentioning when something from the router upward is failing,
        // and nothing more basic (no Wi‑Fi, no cable) explains it.
        if let vpn = found.first(where: { $0.finding.code == .vpnOn }),
           relevant.contains(where: { $0.layer >= .network && $0.finding.status == .fail && $0.finding.code != .vpnStuck }),
           lowestFailure.map({ $0 >= .network }) ?? true {
            relevant.insert((vpn.layer, Finding(vpn.finding.title, .warning, vpn.finding.detail, code: .vpnOn, fixes: vpn.finding.fixes)), at: 0)
        }
        // Fixes for the connection in use (e.g. resetting the cable port) help when the router can't be reached.
        let connectionFixes = byLayer[.physical]?.findings.first { $0.title == "Connection type" }?.fixes ?? []
        let manualAddress = codes.contains(.manualAddress)

        var issues: [Issue] = []
        for (layer, finding) in relevant {
            if let lowestFailure, layer > lowestFailure { continue }
            guard let code = finding.code, code != .wifiOff, !issues.contains(where: { $0.id == code.rawValue }) else { continue }
            var issue = plainIssue(for: code, interface: interface)
            for fix in finding.fixes.reversed() where !issue.fixes.contains(fix) { issue.fixes.insert(fix, at: 0) }
            if [.routerUnreachable, .routerNoPing, .selfAssignedIP, .noIP, .noGateway].contains(code) {
                issue.fixes += connectionFixes.filter { !issue.fixes.contains($0) }
            }
            if !manualAddress, resetCodes.contains(code) { addReset(to: &issue, interface: interface) }
            // Settings typed in by hand: switch to automatic for good, not just for this connection.
            if manualAddress, let i = issue.fixes.firstIndex(of: .renewAddress(interface: interface)) {
                issue.fixes[i] = .useAutomaticAddress(interface: interface)
            }
            issue.severity = finding.status == .fail ? .problem : .warning
            issue.technical = "\(layer.title) — \(finding.title): \(finding.detail)"
            if code == .noLink, codes.contains(.wifiOff) { issue.fixes.insert(.turnWiFiOn, at: 0) }
            issues.append(issue)
        }

        // Topics above the lowest failure couldn't really be tested.
        let networkTopics: [(Topic, OSILayer)] = [(.connection, .physical), (.router, .network)]
        var healthy: [HealthItem] = []
        var blocked: [Topic] = []
        for (topic, layer) in networkTopics where !issues.contains(where: { $0.topic == topic }) {
            guard let report = byLayer[layer] else { continue }
            if let lowestFailure, layer > lowestFailure { blocked.append(topic); continue }
            if report.status == .skipped { blocked.append(topic); continue }
            healthy.append(HealthItem(topic: topic, detail: healthyDetail(topic, report: report)))
        }
        return (issues, healthy, blocked)
    }

    private static func healthyDetail(_ topic: Topic, report: LayerReport) -> String {
        switch topic {
        case .connection:
            if report.findings.contains(where: { $0.title == "Cable speed" && $0.status == .pass }),
               !report.findings.contains(where: { $0.title == "Cable errors" && $0.status != .pass }) {
                return "Connected by cable, at full speed"
            }
            if report.findings.contains(where: { $0.title == "Connection type" && $0.detail.contains("hotspot") }) {
                return "Connected through a phone hotspot"
            }
            if let signal = report.findings.first(where: { $0.title == "Wi‑Fi signal" }), signal.status == .pass {
                return "Connected, strong Wi‑Fi signal"
            }
            return "Connected"
        case .router: return "Your router is responding"
        default: return "OK"
        }
    }

    /// Address, router and lookup problems that **Reset the connection** can clear (not with settings typed in by hand,
    /// which it would replace).
    static let resetCodes: Set<IssueCode> = [.routerUnreachable, .routerNoPing, .selfAssignedIP, .noIP, .noGateway,
                                             .ipConflict, .noDNS, .localDNSDown, .packetLoss]

    /// Adds **Reset the connection** after the card's own fixes (before buttons that only open settings), with a step
    /// before the card's first "ask someone" step.
    static func addReset(to issue: inout Issue, interface: String) {
        let reset = Fix.resetConnection(interface: interface)
        guard !issue.fixes.contains(reset) else { return }
        issue.fixes.insert(reset, at: issue.fixes.firstIndex { !$0.runsInFixAll } ?? issue.fixes.endIndex)
        let escalation = issue.steps.firstIndex {
            $0.contains(Support.contactStep) || $0.hasPrefix("Find your router") || $0.hasPrefix("Still")
        }
        issue.steps.insert("Still not working? Click Reset the connection above.", at: escalation ?? issue.steps.endIndex)
    }

    static func plainIssue(for code: IssueCode, interface: String) -> Issue {
        func issue(_ topic: Topic, _ title: String, _ explanation: String,
                   fixes: [Fix] = [], steps: [String] = []) -> Issue {
            Issue(id: code.rawValue, severity: .problem, topic: topic, title: title,
                  explanation: explanation, fixes: fixes, steps: steps)
        }

        switch code {
        case .noLink, .wifiOff:
            return issue(.connection, "Your Mac isn't connected",
                         "Wi‑Fi isn't connected and no network cable is plugged in.",
                         fixes: [.open(.wifiSettings)],
                         steps: ["Click the Wi‑Fi icon at the top of your screen.",
                                 "Choose your network from the list.",
                                 "Using a cable? Push it in firmly at both ends.",
                                 "Using your phone's hotspot? Keep the hotspot screen open on your phone while you connect.",
                                 "Still not connecting to the hotspot? Connect your phone to your Mac with its charging cable."])
        case .wifiOffOnCable:
            return issue(.connection, "You'll lose internet when you unplug",
                         "Your Mac is online through its cable or dock, but Wi‑Fi is off. Unplug it and you're offline.",
                         steps: ["Click Turn on Wi‑Fi.",
                                 "Click the Wi‑Fi icon at the top of your screen.",
                                 "Choose your network.",
                                 "Leave Wi‑Fi on, even at your desk. The cable is still used first."])
        case .wifiNotJoinedOnCable:
            return issue(.connection, "You'll lose internet when you unplug",
                         "Your Mac is online through its cable or dock, but Wi‑Fi hasn't joined a network. Unplug it and you're offline.",
                         steps: ["Click the Wi‑Fi icon at the top of your screen.",
                                 "Choose your network.",
                                 "Click Open Wi‑Fi settings.",
                                 "Click Details… next to your network.",
                                 "Turn on “Automatically join this network”, then click OK."])
        case .weakSignal:
            return issue(.connection, "Your Wi‑Fi signal is weak",
                         "You're too far from the Wi‑Fi, or something is in the way. That makes everything slow.",
                         steps: ["Move closer to your router (the Wi‑Fi box).",
                                 "Move the router somewhere open and high, not in a cupboard.",
                                 "Keep it away from microwaves and thick walls."])
        case .fairSignal:
            return issue(.connection, "Your Wi‑Fi signal could be stronger",
                         "It works, but it may be slow now and then.",
                         steps: ["Move a little closer to your router (the Wi‑Fi box).",
                                 "Keep the router away from microwaves and thick walls."])
        case .interference:
            return issue(.connection, "Other Wi‑Fi nearby is getting in the way",
                         "Lots of Wi‑Fi networks or gadgets nearby are crowding yours, which slows it down.",
                         steps: restartRouterSteps)
        case .crowdedChannel2GHz:
            return issue(.connection, "Your Wi‑Fi is crowded",
                         "Lots of Wi‑Fi networks nearby use the same channel as yours, so they take turns and everything slows down.",
                         fixes: [.open(.wifiSettings)],
                         steps: ["Click the Wi‑Fi icon at the top of your screen.",
                                 "If you see your network's name with “5G” or “5GHz” on the end, choose it."]
                                + restartRouterSteps)
        case .crowdedChannel:
            return issue(.connection, "Your Wi‑Fi is crowded",
                         "Lots of Wi‑Fi networks nearby use the same channel as yours, so they take turns and everything slows down.",
                         steps: restartRouterSteps)
        case .vpnLocalOverlap:
            return issue(.vpn, "Your VPN blocks devices on this network",
                         "While your VPN is on, your Mac can't reach printers and other devices here. This network and your VPN use the same addresses.",
                         steps: ["Need to print or reach a device here? Click Turn off VPN above.",
                                 "Turn the VPN back on when you're done.",
                                 "Happens every day? \(Support.contactStep) Say your VPN blocks your home network."])
        case .cableSlow:
            return issue(.connection, "Your network cable is slow",
                         "The cable is working, but slower than it should. An old or damaged cable, or a loose plug, usually causes this.",
                         steps: cableSteps)
        case .cableHalfDuplex:
            return issue(.connection, "Your network cable isn't set up right",
                         "A setting or a faulty cable is making the cable connection slow and choppy.",
                         fixes: [.open(.networkSettings)],
                         steps: ["Click Open Network settings.",
                                 "Click Details next to your cable connection.",
                                 "Click Hardware on the left.",
                                 "Next to Configure, choose “Automatically”, then click OK."] + cableSteps)
        case .cableErrors:
            return issue(.connection, "Your network cable is faulty",
                         "Some of the data going through the cable gets damaged, which makes things slow and choppy. It's almost always the cable or a loose plug.",
                         steps: cableSteps)
        case .vpnOn:
            return issue(.vpn, "Your VPN may be causing this",
                         "Your VPN is on, and something isn't working. VPNs often cause trouble on public Wi‑Fi.",
                         steps: vpnSteps)
        case .vpnStaysOn:
            // Information only; shown inside other VPN issues, never on its own.
            return issue(.vpn, "Your VPN is set to always stay on",
                         "It turns itself back on, even after you turn it off.",
                         steps: ["Need it off? \(Support.contactStep)"])
        case .vpnStuck:
            return issue(.vpn, "Your VPN is stuck connecting",
                         "It keeps trying and failing, and that can slow down or block everything else.",
                         steps: vpnSteps)
        case .serviceDisabled:
            return issue(.connection, "Your connection is turned off in settings",
                         "Wi‑Fi or your network cable has been switched off in your Mac's settings, so it can't connect.",
                         steps: ["Click Turn this connection back on above.",
                                 "Type your password if your Mac asks.",
                                 "Wait a few seconds, then click Check again.",
                                 "Still turned off? \(Support.contactStep)"])
        case .ipConflict:
            return issue(.router, "Another device is using your Mac's address",
                         "Two devices on this network are sharing one address, so your connection keeps breaking.",
                         fixes: [.renewAddress(interface: interface)],
                         steps: ["Click Rejoin the network above.",
                                 "Type your password if your Mac asks.",
                                 "Still happening? \(Support.contactStep)"])
        case .firewallBlocksIncoming:
            return issue(.incoming, "Your Mac is blocking connections from other devices",
                         "Screen sharing, file sharing and AirDrop to this Mac won't work. Your internet isn't affected.",
                         steps: ["Don't use screen or file sharing? Leave it on.",
                                 "Need it? Open System Settings, then Network, then Firewall."])
        case .routerUnreachable, .routerNoPing:
            return issue(.router, "Your Mac can't reach your router",
                         "You're connected, but the router (the Wi‑Fi box) isn't answering.",
                         fixes: [.restartWiFi],
                         steps: restartRouterSteps)
        case .selfAssignedIP, .noIP:
            return issue(.router, "Your Mac couldn't join the network properly",
                         "The router (the Wi‑Fi box) didn't let your Mac in all the way, so nothing can get online.",
                         fixes: [.renewAddress(interface: interface), .restartWiFi],
                         steps: restartRouterSteps)
        case .invalidIP, .manualAddress:
            return issue(.router, "Your network settings have a mistake",
                         "Your Mac's network settings were typed in by hand, and they don't work. The fix is to let your router set them for you.",
                         fixes: [.renewAddress(interface: interface), .open(.networkSettings)],
                         steps: manualAddressSteps)
        case .gatewayMismatch:
            return issue(.router, "Your network settings don't match your router",
                         "Your Mac's network settings were typed in by hand, and they don't fit this router. The fix is to let your router set them for you.",
                         fixes: [.renewAddress(interface: interface), .open(.networkSettings)],
                         steps: manualAddressSteps)
        case .badDNSServer:
            return issue(.websites, "A setting for finding websites has a mistake",
                         "Your Mac uses this setting to find websites, and one entry in it is wrong.",
                         fixes: [.open(.networkSettings)],
                         steps: ["Click Open Network settings.",
                                 "Click Details next to the network you're using.",
                                 "Click DNS on the left.",
                                 "Select each address in the list and click the minus (−) button.",
                                 "Click OK, then click Check again."])
        case .networkDNSDown:
            return issue(.websites, "Your network's website finders aren't answering",
                         "This network has its own servers that find websites for your Mac, and they've stopped answering. Your Mac is fine.",
                         steps: ["Tell whoever looks after this network that websites can't be found.",
                                 "Need it now? Use your phone's hotspot."])
        case .localDNSDown:
            return issue(.websites, "Your router isn't helping your Mac find websites",
                         "Your router normally finds websites for your Mac, but it has stopped. Websites won't load until it works again.",
                         fixes: [.restartWiFi, .open(.networkSettings)],
                         steps: restartRouterSteps + [Support.stillNotWorking])
        case .noGateway:
            return issue(.router, "Your Mac doesn't know the way to the internet",
                         "Your Mac is connected, but it isn't set up to reach the internet through your router.",
                         fixes: [.renewAddress(interface: interface), .open(.networkSettings)],
                         steps: restartRouterSteps)
        case .packetLoss:
            return issue(.router, "Your connection keeps dropping out",
                         "Some of what your Mac sends never reaches the router. That causes stutters and slow pages, usually because the Wi‑Fi is weak.",
                         fixes: [.restartWiFi],
                         steps: ["Move closer to your router (the Wi‑Fi box).",
                                 "Click Restart Wi‑Fi above.",
                                 "Still dropping? Restart your router."])
        case .slowLocal:
            return issue(.router, "Your router is slow to answer",
                         "The router (the Wi‑Fi box) is taking a while to respond. Weak Wi‑Fi or a big download can cause this.",
                         steps: ["Ask if someone nearby is downloading or streaming something big.",
                                 "Move closer to your router.",
                                 "At home? Restart your router."])
        case .tcpStackBroken:
            return issue(.router, "Your Mac's networking is stuck",
                         "Part of your Mac that handles internet connections has stopped working properly.",
                         steps: ["Save your work.",
                                 "Click the Apple menu  at the top left, then Restart.",
                                 "Still happening? \(Support.contactStep)"])
        case .noDNS:
            return issue(.websites, "Your Mac can't look up websites",
                         "A setting your Mac uses to find websites is missing, so no websites will load.",
                         fixes: [.renewAddress(interface: interface), .open(.networkSettings)],
                         steps: ["Click Rejoin the network above.",
                                 "Type your password if your Mac asks.",
                                 "Click Check again."])
        case .hostsFileBlocks:
            return issue(.websites, "A setting on your Mac is blocking websites",
                         "A hidden list on your Mac (the hosts file) blocks some websites you need. Old software or an ad blocker usually leaves this behind.",
                         steps: ["Click Remove the block above, and type your password if asked.",
                                 "Not sure? \(Support.contactStep)"])
        case .vpnLeftoverRoutes:
            return issue(.vpn, "An old VPN connection is blocking your internet",
                         "A VPN that closed or crashed left its settings behind, so your Mac still sends internet traffic to it.",
                         steps: ["Click Clear old VPN settings above, and type your password if asked.",
                                 "Happens again after using the VPN? Restart your Mac.",
                                 "Still happening? \(Support.contactStep)"])
        }
    }
}

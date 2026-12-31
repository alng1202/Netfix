import CoreAudio
import Foundation
import Testing
@testable import Netfix

// MARK: - The local-only rule

@Test func onlyLayers1to4Exist() {
    #expect(OSILayer.allCases == [.physical, .dataLink, .network, .transport])
    #expect(OSILayer.allCases.map(\.rawValue) == [1, 2, 3, 4])
}

private struct StubCheck: LayerCheck {
    let layer: OSILayer
    func run() async -> [Finding] { [Finding("stub", .pass, "ran")] }
}

@Test func engineRunsEveryLayerWithoutAskingAboutTheInternet() async {
    let engine = DiagnosticEngine(checks: Dictionary(uniqueKeysWithValues: OSILayer.allCases.map { ($0, StubCheck(layer: $0) as any LayerCheck) }))
    for layer in OSILayer.allCases {
        #expect(await engine.run(layer).status == .pass, "layer \(layer.rawValue)")
    }
    // A layer without a check is skipped, never reported as a failure.
    #expect(await DiagnosticEngine(checks: [:]).run(.transport).status == .skipped)
}

@Test func liveEngineHasOneLocalCheckPerLayer() {
    let checks = DiagnosticEngine.live().checks
    #expect(Set(checks.keys) == Set(OSILayer.allCases))
    for (layer, check) in checks { #expect(check.layer == layer) }
}

/// Netfix never contacts a server on the internet: no web requests anywhere in the app and public DNS addresses only appear in advice text,
/// never as something to connect to.
@Test func noCodeContactsTheInternet() throws {
    let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Sources/Netfix")
    let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)!
        .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
    #expect(files.count > 10)
    for file in files {
        let text = try String(contentsOf: file, encoding: .utf8)
        for (i, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let code = line.trimmingCharacters(in: .whitespaces)
            if code.hasPrefix("//") { continue }
            let place = "\(file.lastPathComponent):\(i + 1)"
            #expect(!code.contains("URLSession") && !code.contains("URLRequest"),
                    "web request at \(place)")
            for ip in ["1.1.1.1", "8.8.8.8", "9.9.9.9", "1.0.0.1", "8.8.4.4"] where code.contains("\"\(ip)\"") {
                Issue.record("public server address used at \(place)")
            }
        }
    }
}

// MARK: - Reports and diagnosis

@Test func reportStatusIsWorstNonInfoFinding() {
    let report = LayerReport(layer: .network, findings: [
        Finding("a", .info, ""), Finding("b", .pass, ""), Finding("c", .warning, "", advice: "fix c"),
    ])
    #expect(report.status == .warning)
    #expect(report.advice == ["fix c"])
}

@Test func diagnosisPointsAtLowestFailingLayer() {
    let text = Diagnosis.summarize([
        LayerReport(layer: .transport, findings: [Finding("dns", .fail, "x")]),
        LayerReport(layer: .network, findings: [Finding("ip", .fail, "169.254", advice: "renew")]),
    ])
    #expect(text.contains("Layer 3"))
    #expect(text.contains("renew"))
}

// MARK: - Parsers

@Test func parsesIfconfig() {
    let text = """
    lo0: flags=8049<UP,LOOPBACK,RUNNING,MULTICAST> mtu 16384
    \tinet 127.0.0.1 netmask 0xff000000
    en0: flags=8863<UP,BROADCAST,SMART,RUNNING,SIMPLEX,MULTICAST> mtu 1500
    \tether aa:bb:cc:dd:ee:ff
    \tinet6 fe80::1%en0 prefixlen 64 secured scopeid 0xb
    \tinet 192.168.1.20 netmask 0xffffff00 broadcast 192.168.1.255
    \tmedia: autoselect
    \tstatus: active
    """
    let ifaces = NetworkInfo.parseIfconfig(text)
    #expect(ifaces.count == 2)
    #expect(ifaces[0].isLoopback)
    #expect(ifaces[1].mac == "aa:bb:cc:dd:ee:ff")
    #expect(ifaces[1].ipv4 == ["192.168.1.20"])
    #expect(ifaces[1].isActive)
    #expect(NetworkInfo.prefixLength(hexNetmask: "0xffffff00") == 24)
}

@Test func parsesEthernetMediaAndCounters() {
    let media = """
    en5: flags=8863<UP,BROADCAST,SMART,RUNNING,SIMPLEX,MULTICAST> mtu 1500
    \tether 02:00:00:00:00:41
    \tmedia: autoselect (100baseTX <full-duplex,flow-control>)
    \tstatus: active
    \tsupported media:
    \t\tmedia autoselect
    \t\tmedia 10baseT/UTP <half-duplex>
    \t\tmedia 100baseTX <full-duplex>
    \t\tmedia 1000baseT <full-duplex>
    """
    let current = NetworkInfo.parseMedia(NetworkInfo.parseIfconfig(media)[0].media!)
    #expect(current.mbps == 100)
    #expect(current.fullDuplex == true)
    #expect(NetworkInfo.parseSupportedMedia(media).max() == 1000)
    #expect(NetworkInfo.parseMedia("10baseT/UTP <half-duplex>").fullDuplex == false)
    #expect(NetworkInfo.parseMedia("autoselect (none)").mbps == nil)
    #expect(NetworkInfo.mediaSpeed("2500Base-T <full-duplex>") == 2500)
    #expect(NetworkInfo.mediaSpeed("10Gbase-T <full-duplex>") == 10000)

    let netstat = """
    Name       Mtu   Network       Address            Ipkts Ierrs    Opkts Oerrs  Coll
    en5        1500  <Link#10>   02:00:00:00:00:41    50000   120    40000     5     0
    en5        1500  192.168.1     192.168.1.20       50000     -    40000     -     -
    """
    let counters = NetworkInfo.parseInterfaceCounters(netstat, interface: "en5")
    #expect(counters == InterfaceCounters(inPackets: 50000, inErrors: 120, outPackets: 40000, outErrors: 5, collisions: 0))
    #expect(NetworkInfo.parseInterfaceCounters("en5  1500  <Link#10>  0 0 0 0 0", interface: "en5")?.packets == 0)

    #expect(NetworkInfo.linkKind(port: "Wi-Fi") == .wifi)
    #expect(NetworkInfo.linkKind(port: "Example DS100") == .ethernet)
    #expect(NetworkInfo.linkKind(port: "iPhone USB") == .iPhone)
}

@Test func cableFindingsSpotSlowHalfDuplexAndErroringLinks() {
    let check = PhysicalCheck()
    let healthy = check.ethernetFindings(EthernetLink(speedMbps: 1000, fullDuplex: true, maxMbps: 1000,
                                                      counters: InterfaceCounters(inPackets: 9000, inErrors: 2, outPackets: 1000, outErrors: 0, collisions: 0)),
                                         port: "Dock (en5)", interface: "en5")
    #expect(healthy.allSatisfy { $0.status == .pass })

    let bad = check.ethernetFindings(EthernetLink(speedMbps: 100, fullDuplex: false, maxMbps: 1000,
                                                  counters: InterfaceCounters(inPackets: 50000, inErrors: 120, outPackets: 40000, outErrors: 5, collisions: 30)),
                                     port: "Dock (en5)", interface: "en5")
    #expect(Set(bad.compactMap(\.code)) == [.cableSlow, .cableHalfDuplex, .cableErrors])
    #expect(bad.allSatisfy { $0.status != .fail })

    // A 100 Mbps-only adapter isn't a cable fault.
    let slowAdapter = check.ethernetFindings(EthernetLink(speedMbps: 100, fullDuplex: true, maxMbps: 100), port: "USB (en7)", interface: "en7")
    #expect(slowAdapter.compactMap(\.code).isEmpty)
}

@Test func connectionTypeSaysWiFiOrCable() {
    let check = PhysicalCheck()
    let cable = check.connectionTypeFinding(kind: .ethernet, port: "Dock (en5)", wifiNetwork: nil, vpn: nil, otherActive: [.wifi])
    #expect(cable.detail.hasPrefix("Using a network cable"))
    #expect(cable.detail.contains("Wi‑Fi is also connected"))
    let wifi = check.connectionTypeFinding(kind: .wifi, port: "Wi-Fi (en0)", wifiNetwork: "Home", vpn: "utun3", otherActive: [])
    #expect(wifi.detail == "Using Wi‑Fi · network “Home” · through a VPN (utun3)")
}

@Test func laptopOnCableNeedsWiFiAsBackup() {
    let check = PhysicalCheck()
    let off = check.wifiBackupFinding(laptop: true, wifiOn: false, wifiJoined: false)
    #expect(off?.code == .wifiOffOnCable)
    #expect(off?.fixes == [.turnWiFiOn])
    let notJoined = check.wifiBackupFinding(laptop: true, wifiOn: true, wifiJoined: false)
    #expect(notJoined?.code == .wifiNotJoinedOnCable)
    #expect(notJoined?.fixes == [.open(.wifiSettings)])
    #expect(check.wifiBackupFinding(laptop: true, wifiOn: true, wifiJoined: true) == nil)
    // Desktops aren't unplugged from their cable.
    #expect(check.wifiBackupFinding(laptop: false, wifiOn: false, wifiJoined: false) == nil)

    // The advisor shows it with the one-click fix first, while the cable itself still works.
    let result = NetworkAdvisor.evaluate([report(.physical, [Finding("Wi‑Fi radio", .info, "Wi‑Fi is turned off.", code: .wifiOff), off!])], interface: "en5")
    #expect(result.issues.map(\.id) == ["wifiOffOnCable"])
    #expect(result.issues.first?.severity == .warning)
    #expect(result.issues.first?.fixes.first == .turnWiFiOn)
}

@Test func advisorReportsCableProblemsAndHealthyCable() {
    let bad = NetworkAdvisor.evaluate([report(.physical, [Finding("Cable errors", .warning, "x", code: .cableErrors)])], interface: "en5")
    #expect(bad.issues.map(\.id) == ["cableErrors"])
    #expect(bad.issues.first?.topic == .connection)

    let good = NetworkAdvisor.evaluate([report(.physical, [Finding("Cable speed", .pass, "1 Gbps"),
                                                           Finding("Cable errors", .pass, "0 errors"),
                                                           Finding("Wi‑Fi signal", .info, "Weak (not in use)")])], interface: "en5")
    #expect(good.issues.isEmpty)
    #expect(good.healthy.first { $0.topic == .connection }?.detail == "Connected by cable, at full speed")
}

@Test func parsesRoutePingAndARP() {
    let route = NetworkInfo.parseRoute("   route to: default\n    gateway: 192.168.1.1\n  interface: en0\n")
    #expect(route == DefaultRoute(gateway: "192.168.1.1", interface: "en0"))

    let ping = NetworkInfo.parsePing("""
    4 packets transmitted, 3 packets received, 25.0% packet loss
    round-trip min/avg/max/stddev = 1.1/2.5/4.0/0.9 ms
    """)
    #expect(ping?.received == 3)
    #expect(ping?.avgMs == 2.5)
    #expect(ping?.lossPercent == 25)

    #expect(NetworkInfo.parseARPEntry("? (192.168.1.1) at 11:22:33:44:55:66 on en0 ifscope [ethernet]") == "11:22:33:44:55:66")
    #expect(NetworkInfo.parseARPEntry("? (192.168.1.1) at (incomplete) on en0") == nil)
}

@Test func classifiesLocalAddresses() {
    #expect(NetworkInfo.isLocalAddress("192.168.0.1"))
    #expect(NetworkInfo.isLocalAddress("172.20.0.1"))
    #expect(!NetworkInfo.isLocalAddress("1.1.1.1"))
    #expect(!NetworkInfo.isLocalAddress("172.32.0.1"))
}

// MARK: - Live smoke test (opt-in: NETFIX_LIVE=1 swift test --filter liveDiagnosis)

@Test(.enabled(if: ProcessInfo.processInfo.environment["NETFIX_LIVE"] == "1"))
func liveDiagnosis() async {
    let engine = DiagnosticEngine.live()
    for layer in OSILayer.allCases {
        let report = await engine.run(layer)
        print("== \(layer.title): \(report.status.label)")
        for f in report.findings { print("   [\(f.status.label)] \(f.title): \(f.detail)") }
    }
}

// MARK: - Check my Mac

@Test func parsesProcessesAndGroupsHelpersUnderTheirApp() {
    let ps = """
      402  47.0  75296 /System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer
     3690  38.9 427744 /Applications/Google Chrome.app/Contents/Frameworks/Helpers/Google Chrome Helper (Renderer).app/Contents/MacOS/Google Chrome Helper (Renderer)
      812   5.0  10000 /System/Library/Frameworks/CoreServices.framework/Frameworks/Metadata.framework/Versions/A/Support/mds_stores
    """
    let procs = MacHealth.parsePS(ps)
    #expect(procs.count == 3)
    #expect(procs[1].cpu == 38.9)
    #expect(procs[1].path.hasSuffix("Google Chrome Helper (Renderer)"))

    let chrome = MacHealth.owner(forPath: procs[1].path)
    #expect(chrome.key.contains("Google Chrome.app") || chrome.key == "com.google.Chrome")
    #expect(MacHealth.owner(forPath: procs[2].path).name == "Spotlight")
    #expect(MacHealth.owner(forPath: procs[0].path).serviceNote != nil)
}

@Test func parsesNettop() {
    let text = ",bytes_in,bytes_out,\nlaunchd.1,0,0,\nGoogle Chrome H.3690,5000,250,\n"
    let totals = MacHealth.parseNettop(text)
    #expect(totals[3690] == 5250)
    #expect(totals[1] == 0)
}

// MARK: - Monitors

@Test func findsDisplayLinkDockInIORegistry() {
    let ioreg = """
    +-o Example DS100@00200000  <class IOUSBHostDevice, id 0x1>
      | |   "USB Product Name" = "Example DS100"
      | |   "idVendor" = 1149
    +-o Example DS100@00210000  <class IOUSBHostDevice, id 0x2>
      | |   "USB Product Name" = "Example DS100"
      | |   "USB Vendor Name" = "DisplayLink"
      | |   "idVendor" = 6121
    """
    #expect(Displays.dock(inIORegistry: ioreg) == "Example DS100")
    #expect(Displays.dock(inIORegistry: "+-o Hub\n  \"idVendor\" = 61210\n") == nil)
    #expect(Displays.dock(inIORegistry: "") == nil)
}

@Test func namesEachScreenAndHowItsConnected() {
    #expect(Displays.nativeVendors(inIORegistry: #""DisplayAttributes" = {"ProductAttributes"={"ManufacturerID"="00-10-fa","LegacyManufacturerID"=1552}}"#) == [1552])
    #expect(Displays.nativeVendors(inIORegistry: "") == [])
    let laptop = Displays.Screen(name: "Built-in Retina Display", builtIn: true)
    #expect(Displays.summary([laptop]) == "Built-in screen")
    #expect(Displays.summary([laptop, .init(name: "DELL U2720Q")]) == "Built-in screen, plus DELL U2720Q")
    #expect(Displays.summary([.init(name: "DELL U2720Q"), .init(name: "HP 24mh", viaDock: true)]) == "DELL U2720Q, plus HP 24mh through your dock")
    #expect(Displays.summary([]) == "No screens in use")
}

@Test func findsTheDockAndWhatsPluggedIntoIt() {
    let ioreg = """
    +-o Root  <class IORegistryEntry, id 0x100000100, retain 536>
      +-o AppleT8122USBXHCI@00000000  <class AppleT8122USBXHCI, id 0x1000003ba, registered>
      | +-o Example DS100@00200000  <class IOUSBHostDevice, id 0x1000099ac, registered>
      | | |   "UsbLinkSpeed" = 10000000000
      | | |   "idVendor" = 1149
      | | +-o Example DS100@00210000  <class IOUSBHostDevice, id 0x1000099ec, registered>
      | | |     "UsbLinkSpeed" = 5000000000
      | | |     "idVendor" = 6121
      | | |     "USB Serial Number" = "DOCK00000001"
      | +-o Example DS100@00100000  <class IOUSBHostDevice, id 0x1000099c2, registered>
      |   |   "UsbLinkSpeed" = 480000000
      |   |   "idVendor" = 1149
      |   +-o Example DS100@00120000  <class IOUSBHostDevice, id 0x100009a15, registered>
      |   | |   "idVendor" = 1149
      |   | +-o Logitech Webcam C925e@00124000  <class IOUSBHostDevice, id 0x100009a31, registered>
      |   |       "UsbLinkSpeed" = 480000000
      |   |       "idVendor" = 1133
      |   +-o USB Billboard Device@00150000  <class IOUSBHostDevice, id 0x100009a6d, registered>
      |         "idVendor" = 8457
      +-o AppleT8122USBXHCI@01000000  <class AppleT8122USBXHCI, id 0x1000003ed, registered>
        +-o  SanDisk 3.2Gen1@01200000  <class IOUSBHostDevice, id 0x10000b923, registered>
              "UsbLinkSpeed" = 5000000000
    """
    let nodes = Dock.parseUSBTree(ioreg)
    #expect(nodes.count == 7)
    #expect(nodes.last?.name == "SanDisk 3.2Gen1" && nodes.last?.parent == nil)
    #expect(nodes.first(where: { $0.name.hasPrefix("Logitech") })?.vendor == 1133)

    var dock = Dock.find(in: nodes)
    #expect(dock?.name == "Example DS100")
    #expect(dock?.devices == ["Logitech Webcam C925e"])   // not the SanDisk, plugged into the Mac
    #expect(dock?.speed == 10_000_000_000)
    #expect(dock?.hasDisplayLink == true)
    #expect(dock?.id == "DOCK00000001")
    #expect(Dock.find(in: Dock.parseUSBTree("+-o Root  <class IORegistryEntry>\n")) == nil)

    dock?.monitors = ["HP 24mh (1)", "HP 24mh (2)"]
    dock?.hasSound = true
    dock?.networkConnected = false
    #expect(Dock.summary(dock!) == "Example DS100: HP 24mh (1), HP 24mh (2), Logitech Webcam C925e, and sound; network port: no cable")
    #expect(Dock.evaluate(dock!).healthy.first?.topic == .dock)

    dock?.speed = 480_000_000
    #expect(Dock.evaluate(dock!).issues.first?.id == "dockSlow")

    #expect(Dock.sameModel("DS100 Audio", as: "Example DS100"))
    #expect(!Dock.sameModel("MacBook Pro Speakers", as: "Example DS100"))
    let ports = Dock.parseHardwarePorts("Hardware Port: Example DS100\nDevice: en5\nEthernet Address: 34:99\n\nHardware Port: Wi-Fi\nDevice: en0\n")
    #expect(ports.map(\.device) == ["en5", "en0"])
}

@Test func monitorThatDroppedOffTheDockIsCaught() {
    let now = Date()
    var dock = Dock.Info(name: "Example DS100", id: "DOCK00000001", hasDisplayLink: true)
    dock.monitors = ["HP 24mh (1)"]
    let twoYesterday = Dock.Seen(monitors: 2, date: now.addingTimeInterval(-86_400))

    let issue = Dock.missingMonitorsIssue(dock, before: twoYesterday, now: now)
    // Asks before assuming something's wrong: the user may have unplugged it on purpose.
    #expect(issue?.title == "Did you unplug a monitor from your dock?")
    #expect(issue?.severity == .warning)
    #expect(issue?.fixes == [.monitorsUnpluggedOnPurpose(dock: "DOCK00000001", monitors: 1, none: false), .restartDisplayLink])
    #expect(issue?.fixes.first?.label == "Yes, I unplugged it" && issue?.fixes.first?.confirmation == nil)
    #expect(issue?.fixes.last?.confirmation != nil)
    // Answering yes: Netfix expects 1 from now on, so nothing is missing.
    #expect(Dock.missingMonitorsIssue(dock, before: Dock.Seen(monitors: 1, date: now), now: now) == nil)
    // A monitor added on top: the number goes up.
    #expect(Dock.update(Dock.Seen(monitors: 1, date: now), monitors: 3, now: now)?.monitors == 3)
    #expect(issue?.steps.contains("Unplug the monitor's cable from the dock.") == true)
    #expect(issue?.steps.last == Support.stillNotWorking)
    // The high-water mark stays until it's a week old, then the lower number is normal.
    #expect(Dock.update(twoYesterday, monitors: 1, now: now) == twoYesterday)
    let stale = Dock.Seen(monitors: 2, date: now.addingTimeInterval(-8 * 86_400))
    #expect(Dock.missingMonitorsIssue(dock, before: stale, now: now) == nil)
    #expect(Dock.update(stale, monitors: 1, now: now)?.monitors == 1)
    #expect(Dock.update(nil, monitors: 2, now: now) == Dock.Seen(monitors: 2, date: now))

    // None at all on a DisplayLink dock that has run monitors before (DisplayLink: "No DisplayLink monitors connected").
    dock.monitors = []
    #expect(Dock.missingMonitorsIssue(dock, before: twoYesterday, now: now)?.title == "Did you unplug 2 monitors from your dock?")
    let unsure = Dock.missingMonitorsIssue(dock, before: nil, now: now)   // never seen any: maybe there are none
    #expect(unsure?.title == "Do you have monitors plugged into your dock?" && unsure?.severity == .warning)
    #expect(unsure?.fixes.first?.label == "No, I don't use monitors with it")
    // Once they've said so, Netfix stops asking.
    #expect(Dock.missingMonitorsIssue(dock, before: Dock.Seen(monitors: 0, date: now), now: now) == nil)
    dock.monitors = ["HP 24mh (1)", "HP 24mh (2)"]
    #expect(Dock.missingMonitorsIssue(dock, before: twoYesterday, now: now) == nil)
}

@Test func screensThatAreConnectedButDarkAreCaught() {
    let laptop = Displays.Screen(name: "Built-in Retina Display", builtIn: true)
    var hp = Displays.Screen(name: "HP 24mh")
    #expect(Displays.evaluate(screens: [laptop, hp], displayLink: .init()).issues.isEmpty)

    hp.drawn = false
    let asleep = Displays.evaluate(screens: [laptop, hp], displayLink: .init())
    #expect(asleep.issues.first?.title == "HP 24mh is connected but showing nothing")
    #expect(asleep.issues.first?.fixes == [.wakeScreens] && asleep.healthy.isEmpty)

    // Every screen asleep: the Mac is idle, not broken. The Mac's own screen asleep: same.
    let idle = Displays.Screen(name: "Built-in Retina Display", builtIn: true, drawn: false)
    #expect(Displays.evaluate(screens: [idle, hp], displayLink: .init()).issues.isEmpty)
    #expect(Displays.evaluate(screens: [idle], displayLink: .init()).issues.isEmpty)

    hp.drawn = true
    hp.mirrorOf = "Built-in Retina Display"
    let mirrored = Displays.evaluate(screens: [laptop, hp], displayLink: .init()).issues.first
    #expect(mirrored?.id == "screenMirrored" && mirrored?.severity == .warning && mirrored?.fixes == [.stopMirroring])

    hp.mirrorOf = nil
    let standby = Displays.evaluate(screens: [laptop, hp], displayLink: .init(), standby: ["HP 24mh"]).issues.first
    #expect(standby?.title == "HP 24mh is switched off or in standby")
    #expect(standby?.steps.first == "Press the monitor's power button.")

    // DDC/CI: the request's checksum, and the value in a reply (power mode 4 = off).
    let checksum: UInt8 = 0x6E ^ 0x51 ^ 0x82 ^ 0x01 ^ 0xD6
    let request: [UInt8] = [0x82, 0x01, 0xD6, checksum]
    #expect(Displays.vcpRequest(0xD6) == request)
    #expect(Displays.parseVCPReply([0x6E, 0x88, 0x02, 0x00, 0xD6, 0x00, 0x00, 0x05, 0x00, 0x04, 0x00], code: 0xD6) == 4)
    #expect(Displays.parseVCPReply([0x6E, 0x88, 0x02, 0x01, 0xD6, 0x00, 0x00, 0x05, 0x00, 0x04, 0x00], code: 0xD6) == nil)   // unsupported
    #expect(Displays.parseVCPReply([], code: 0xD6) == nil)
}

@Test func docksThatCanOnlyRunOneMonitorAreExplained() {
    // Which Macs run only one extra monitor by themselves.
    #expect(Dock.externalLimit(chip: "Apple M3", model: "Mac15,3")?.monitors == 1)          // 14" MacBook Pro M3
    #expect(Dock.externalLimit(chip: "Apple M3", model: "Mac15,12")?.twoWithLidClosed == true) // MacBook Air M3
    #expect(Dock.externalLimit(chip: "Apple M2", model: "Mac14,3") == nil)                    // Mac mini M2: two
    #expect(Dock.externalLimit(chip: "Apple M3 Pro", model: "Mac15,6") == nil)
    #expect(Dock.externalLimit(chip: "Apple M4", model: "Mac16,12") == nil)

    let usbC = Dock.Info(name: "USB-C Dock", id: "USB-C Dock")
    let limited = Dock.oneMonitorIssue(usbC, directMonitors: 1, chip: "Apple M3", limit: (1, false))
    #expect(limited?.title == "Your Mac can only use one monitor through this dock")
    #expect(limited?.explanation.hasPrefix("Macs with the M3 chip can run only 1 extra monitor") == true)
    #expect(limited?.fixes == [.onlyOneMonitor(dock: "USB-C Dock")] && limited?.severity == .warning)
    #expect(Dock.oneMonitorIssue(usbC, directMonitors: 1, chip: "Apple M3", limit: (1, true))?.steps.count == 2)

    let capable = Dock.oneMonitorIssue(usbC, directMonitors: 1, chip: "Apple M4", limit: nil)
    #expect(capable?.title == "Trying to use two monitors on this dock?")
    #expect(capable?.fixes.first?.label == "I only use one monitor")
    // DisplayLink docks run two whatever the Mac; no monitor, or two already: nothing to say.
    #expect(Dock.oneMonitorIssue(Dock.Info(name: "Example DS100", hasDisplayLink: true), directMonitors: 1, chip: "Apple M3", limit: (1, false)) == nil)
    #expect(Dock.oneMonitorIssue(usbC, directMonitors: 0, chip: "Apple M3", limit: (1, false)) == nil)
    #expect(Dock.oneMonitorIssue(usbC, directMonitors: 2, chip: "Apple M4", limit: nil) == nil)

    // A USB-C hub with video (a billboard inside) counts as a dock; a plain video adapter doesn't.
    let hub = Dock.parseUSBTree("""
    +-o AppleT8122USBXHCI@00000000  <class AppleT8122USBXHCI, id 0x1>
      +-o USB3.1 Hub@00100000  <class IOUSBHostDevice, id 0x2>
      | +-o USB Billboard Device@00110000  <class IOUSBHostDevice, id 0x3>
      +-o USB Billboard Device@00200000  <class IOUSBHostDevice, id 0x4>
    """)
    #expect(Dock.find(in: hub)?.name == "USB3.1 Hub")
    #expect(Dock.find(in: Array(hub.suffix(1))) == nil)
}

@Test func flickeringScreensGetCausesAndSteps() {
    // Dropouts: gone and back within 30 seconds, twice or more in 15 minutes.
    let t = Date()
    func e(_ removed: Bool, _ secondsAgo: Double, key: String = "8718-13932-16843009") -> DisplayWatch.Event {
        DisplayWatch.Event(key: key, name: "HP 24mh", removed: removed, date: t.addingTimeInterval(-secondsAgo))
    }
    #expect(DisplayWatch.dropouts(in: [e(true, 300), e(false, 295), e(true, 100), e(false, 98)], now: t).first?.count == 2)
    #expect(DisplayWatch.dropouts(in: [e(true, 300), e(false, 295)], now: t).isEmpty)                   // once is nothing
    #expect(DisplayWatch.dropouts(in: [e(true, 300), e(false, 200), e(true, 100), e(false, 0)], now: t).isEmpty) // unplugged, not a blip
    #expect(DisplayWatch.dropouts(in: [e(true, 2000), e(false, 1998), e(true, 1900), e(false, 1899)], now: t).isEmpty) // too long ago

    let hp = Displays.Screen(name: "HP 24mh (1)", viaDock: true, width: 1920, height: 1080, hertz: 75, id: 27)
    let dropout = Displays.evaluate(screens: [hp], displayLink: .init(dock: "Example DS100", installed: true, running: true),
                                    dropouts: [("HP 24mh", 3)]).issues.first
    // The refresh rate is never the problem: a monitor that cuts out gets cable steps, never a refresh-rate change,
    // and one that doesn't drop out is never warned about.
    #expect(dropout?.title == "HP 24mh keeps cutting out" && dropout?.fixes == [.restartDisplayLink])
    #expect(dropout?.steps.first?.hasPrefix("Push the monitor's cable firmly") == true)
    #expect(Displays.evaluate(screens: [hp], displayLink: .init(dock: "Example DS100", installed: true, running: true)).issues.isEmpty)
}

@Test func readsMonitorsTurnedOffInDisplayLink() {
    let off = Displays.parseTurnedOff(["HP 24mh (16843009#3CM53502XX)": 0, "Dell P2422H (1#ABC)": NSNumber(value: 1), "LG (2#X)": "0"])
    #expect(off.map(\.name) == ["HP 24mh", "LG"])
    #expect(off.first?.key == "HP 24mh (16843009#3CM53502XX)")
}

@Test func monitorTurnedOffInDisplayLinkGetsOneClickFix() {
    let key = "HP 24mh (16843009#3CM53502XX)"
    var state = Displays.DisplayLinkState(dock: "Example DS100", installed: true, running: true,
                                          turnedOff: [Displays.Monitor(key: key)])
    let laptop = Displays.Screen(name: "Built-in Retina Display", builtIn: true, vendor: 1552)
    let off = Displays.evaluate(screens: [laptop], displayLink: state)
    #expect(off.issues.first?.id == "displayLinkMonitorOff")
    #expect(off.issues.first?.title == "Your HP 24mh monitor is turned off")
    #expect(off.issues.first?.fixes == [.turnOnDockMonitors(keys: [key])])
    #expect(off.issues.first?.fixes.first?.confirmation != nil)
    #expect(off.issues.first?.topic.isMac == true)

    state.running = false
    #expect(Displays.evaluate(screens: [laptop], displayLink: state).issues.first?.fixes == [.open(.displayLink)])
    state.installed = false
    let missing = Displays.evaluate(screens: [laptop], displayLink: state).issues.first
    #expect(missing?.id == "displayLinkMissing")
    #expect(missing?.steps.contains { $0.contains(Support.contactStep) } == true)

    let hp1 = Displays.Screen(name: "HP 24mh (1)", viaDock: true), hp2 = Displays.Screen(name: "HP 24mh (2)", viaDock: true)
    let healthy = Displays.evaluate(screens: [laptop, hp1, hp2], displayLink: .init(dock: "Example DS100", installed: true, running: true))
    #expect(healthy.issues.isEmpty && healthy.healthy.first?.topic == .displays)
    #expect(healthy.healthy.first?.detail == "Built-in screen, plus HP 24mh (1) and HP 24mh (2) through your dock")
    // Without a DisplayLink dock, a switched-off entry is about a dock that isn't here: nothing to fix.
    #expect(Displays.evaluate(screens: [laptop], displayLink: .init(turnedOff: [Displays.Monitor(key: key)])).issues.isEmpty)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["NETFIX_LIVE"] == "1"))
func liveMonitors() async {
    let result = await Displays.check()
    for issue in result.issues { print("ISSUE", issue.title, "|", issue.explanation, "|", issue.fixes.map(\.label), "|", issue.technical ?? "") }
    for item in result.healthy { print("OK", item.topic.name, "—", item.detail) }
    #expect(result.healthy.contains { $0.topic == .displays } || result.issues.contains { $0.topic == .displays })
}

private func report(_ layer: OSILayer, _ findings: [Finding]) -> LayerReport { LayerReport(layer: layer, findings: findings) }

@Test func advisorShowsOnlyTheRootCause() {
    // No link at layer 1 means the router and local DNS failing above it are just consequences.
    let reports = [
        report(.physical, [Finding("Network link", .fail, "none", code: .noLink),
                           Finding("Wi‑Fi radio", .info, "off", code: .wifiOff)]),
        report(.network, [Finding("Ping router", .fail, "no replies", code: .routerNoPing)]),
        report(.transport, [Finding("Local DNS server", .fail, "x", code: .localDNSDown)]),
    ]
    let result = NetworkAdvisor.evaluate(reports, interface: "en0")
    #expect(result.issues.map(\.id) == ["noLink"])
    #expect(result.issues.first?.fixes.first == .turnWiFiOn)
    #expect(result.blocked.contains(.router))
}

@Test func advisorIgnoresRouterThatOnlyBlocksPing() {
    let reports = [
        report(.dataLink, [Finding("Router ARP", .pass, "ok")]),
        report(.network, [Finding("Ping router", .fail, "no replies", code: .routerNoPing)]),
        report(.transport, [Finding("Local DNS server", .fail, "x", code: .localDNSDown)]),
    ]
    let result = NetworkAdvisor.evaluate(reports, interface: "en0")
    #expect(result.issues.map(\.id) == ["localDNSDown"])
    #expect(result.healthy.contains { $0.topic == .router })
}

@Test func uninstallRemovesEveryLeftover() {
    let library = URL(fileURLWithPath: "/Users/someone/Library")
    let paths = Uninstaller.leftovers(bundleID: "com.netfix.Netfix", library: library).map(\.path)
    #expect(paths.contains("/Users/someone/Library/Preferences/com.netfix.Netfix.plist"))
    #expect(paths.contains("/Users/someone/Library/Saved Application State/com.netfix.Netfix.savedState"))
    #expect(paths.allSatisfy { $0.hasPrefix("/Users/someone/Library/") })   // never outside the Library
}

// MARK: - Valid IP address and DNS checks

@Test func validatesIPv4Configurations() {
    let ok = NetworkInfo.validateIPv4(address: "192.168.1.20", netmask: "0xffffff00", gateway: "192.168.1.1")
    #expect(ok.isEmpty)
    #expect(NetworkInfo.validateIPv4(address: "192.168.1.20", netmask: "255.255.255.0", gateway: "192.168.1.1").isEmpty)
    #expect(NetworkInfo.validateIPv4(address: "192.168.4.120", netmask: "0xfffffc00", gateway: "192.168.4.1").isEmpty)

    #expect(NetworkInfo.validateIPv4(address: "169.254.3.4", netmask: "0xffff0000", gateway: nil) == [.selfAssigned])
    #expect(NetworkInfo.validateIPv4(address: "0.0.0.0", netmask: nil, gateway: nil) == [.unspecified])
    #expect(NetworkInfo.validateIPv4(address: "192.168.1.300", netmask: nil, gateway: nil) == [.invalidFormat])
    #expect(NetworkInfo.validateIPv4(address: "224.0.0.5", netmask: nil, gateway: nil) == [.reserved])
    #expect(NetworkInfo.validateIPv4(address: "192.168.1.20", netmask: "0xff00ff00", gateway: nil) == [.invalidNetmask])
    #expect(NetworkInfo.validateIPv4(address: "192.168.1.0", netmask: "0xffffff00", gateway: "192.168.1.1") == [.networkAddress])
    #expect(NetworkInfo.validateIPv4(address: "192.168.1.255", netmask: "0xffffff00", gateway: "192.168.1.1") == [.broadcastAddress])
    // The classic typo: Mac on 192.168.1.x, router on 192.168.0.1.
    #expect(NetworkInfo.validateIPv4(address: "192.168.1.20", netmask: "0xffffff00", gateway: "192.168.0.1") == [.gatewayOutsideSubnet])
    #expect(NetworkInfo.validateIPv4(address: "192.168.1.1", netmask: "0xffffff00", gateway: "192.168.1.1") == [.gatewayIsSelf])
}

@Test func validatesDNSServerEntries() {
    let result = NetworkInfo.validateDNSServers(["192.168.1.1", "fe80::1%en0", "2606:4700:4700::1111", "0.0.0.0", "1.1.1", "dns.example"])
    #expect(result.valid == ["192.168.1.1", "fe80::1%en0", "2606:4700:4700::1111"])
    #expect(result.invalid == ["0.0.0.0", "1.1.1", "dns.example"])
}

@Test func buildsDNSQueriesAndRecognizesResponses() {
    #expect(DNSServerProbe.queryName(for: "192.168.1.1") == "1.1.168.192.in-addr.arpa")
    let packet = DNSServerProbe.buildQuery(id: 0xBEEF, name: "a.bc", type: 12)
    #expect([UInt8](packet) == [0xBE, 0xEF, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0,
                                1, 0x61, 2, 0x62, 0x63, 0, 0, 12, 0, 1])
    #expect(DNSServerProbe.isResponse(Data([0xBE, 0xEF, 0x81, 0x83]), to: 0xBEEF))   // NXDOMAIN still counts
    #expect(!DNSServerProbe.isResponse(Data([0xBE, 0xEF, 0x01, 0x00]), to: 0xBEEF))  // a query, not a reply
    #expect(!DNSServerProbe.isResponse(Data([0x12, 0x34, 0x81, 0x80]), to: 0xBEEF))  // wrong ID
}

@Test func advisorExplainsIPAndDNSProblems() {
    let mismatch = NetworkAdvisor.evaluate([
        report(.network, [Finding("IP address", .fail, "x", code: .gatewayMismatch)]),
        report(.transport, [Finding("Local DNS server", .fail, "x", code: .localDNSDown)]),
    ], interface: "en0")
    #expect(mismatch.issues.map(\.id) == ["gatewayMismatch"])
    #expect(mismatch.issues.first?.fixes.first == .renewAddress(interface: "en0"))
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["NETFIX_DNS_SERVER"] != nil))
func liveLocalDNSProbe() async {
    let server = ProcessInfo.processInfo.environment["NETFIX_DNS_SERVER"]!
    let port = UInt16(ProcessInfo.processInfo.environment["NETFIX_DNS_PORT"] ?? "53") ?? 53
    print("== DNS probe \(server):\(port): \(await DNSServerProbe.query(server: server, port: port))")
}

@Test func stabilityIssueThresholds() {
    let clean = ConnectionStability.Result(router: "192.168.1.1", stats: PingStats(transmitted: 40, received: 40, avgMs: 3))
    #expect(ConnectionStability.issue(for: clean) == nil)
    let lossy = ConnectionStability.Result(router: "192.168.1.1", stats: PingStats(transmitted: 40, received: 36, avgMs: 3))
    #expect(ConnectionStability.issue(for: lossy)?.severity == .problem)
    #expect(ConnectionStability.issue(for: lossy)?.title == "Your connection dropped 10% of the time")
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["NETFIX_LIVE"] == "1"))
func liveStability() async {
    print("== stability: \(String(describing: await ConnectionStability.measure(count: 12, interval: 0.25)))")
}

// MARK: - VPN and automatic fixes

private let exampleVPN = VPNService(id: "2B3C4D5E-0000-1111-2222-333344445555", name: "Example VPN",
                                status: .connected, providerID: "com.example.endpoint.network")

@Test func parsesVPNServices() {
    let text = """
    Available network connection services in the current set (*=enabled):
    * (Connected)      2B3C4D5E-0000-1111-2222-333344445555 VPN (com.example.endpoint.network) "Example VPN"   [VPN:com.example.endpoint.network]
    * (Disconnected)   1A2B3C4D-0000-1111-2222-333344445555 PPP --> L2TP       "Home L2TP"     [PPP:L2TP]
    """
    let services = VPN.parseServices(text)
    #expect(services == [exampleVPN, VPNService(id: "1A2B3C4D-0000-1111-2222-333344445555", name: "Home L2TP", status: .disconnected, providerID: nil)])
    #expect(VPN.appBundleIDCandidates(providerID: "com.example.vpn.tunnel") == ["com.example.vpn.tunnel", "com.example.vpn", "com.example"])
    #expect(VPN.nearestRegion(timeZone: "America/Los_Angeles") == "North or South America")
    #expect(VPN.nearestRegion(timeZone: "Europe/Warsaw") == "Europe")
    #expect(VPN.nearestRegion(timeZone: "Asia/Hong_Kong") == "Asia‑Pacific")
    #expect(VPN.nearestRegion(timeZone: "UTC") == nil)
}

@Test func parsesNetworkServicesAndManualSettings() {
    let order = """
    An asterisk (*) denotes that a network service is disabled.
    (1) Example DS100
    (Hardware Port: Example DS100, Device: en5)

    (*) Wi-Fi
    (Hardware Port: Wi-Fi, Device: en0)

    (3) Example VPN
    (Hardware Port: com.example.endpoint.network, Device: )
    """
    #expect(NetworkInfo.parseServiceOrder(order) == ["en5": "Example DS100", "en0": "Wi-Fi"])
    let manual = "Manual Configuration\nIP address: 192.168.1.50\nSubnet mask: 255.255.255.0\nRouter: 192.168.1.1\n"
    #expect(NetworkInfo.manualSettingsSummary(manual) == "192.168.1.50, mask 255.255.255.0, router 192.168.1.1")
    #expect(NetworkInfo.manualSettingsSummary("DHCP Configuration\nIP address: 10.0.0.2\n") == nil)
    #expect(FixRunner.shellQuote("Bob's LAN") == "'Bob'\\''s LAN'")
}

@Test func vpnFindingFlagsAStuckVPN() {
    var stuck = exampleVPN
    stuck.status = .connecting
    let finding = NetworkCheck().vpnFinding(stuck, routedThroughTunnel: nil)
    #expect(finding.code == .vpnStuck)
    #expect(finding.fixes == [.disconnectVPN(serviceID: exampleVPN.id, name: "Example VPN"),
                              .restartVPNApp(providerID: "com.example.endpoint.network", name: "Example VPN")])
    #expect(NetworkCheck().vpnFinding(exampleVPN, routedThroughTunnel: "utun4").status == .info)
    #expect(NetworkCheck().vpnFinding(nil, routedThroughTunnel: nil).code == nil)
}

@Test func advisorBlamesAVPNOnlyWhenSomethingFails() {
    let vpn = NetworkCheck().vpnFinding(exampleVPN, routedThroughTunnel: "utun4")
    let quiet = NetworkAdvisor.evaluate([report(.network, [vpn])], interface: "en0")
    #expect(quiet.issues.isEmpty)

    let failing = NetworkAdvisor.evaluate([report(.network, [vpn]),
                                           report(.transport, [Finding("Local DNS server", .fail, "x", code: .localDNSDown)])], interface: "en0")
    #expect(failing.issues.map(\.id) == ["vpnOn", "localDNSDown"])
    #expect(failing.issues.first?.fixes.first == .disconnectVPN(serviceID: exampleVPN.id, name: "Example VPN"))

    // No Wi‑Fi or cable explains everything; the VPN isn't the cause.
    let offline = NetworkAdvisor.evaluate([report(.physical, [Finding("Network link", .fail, "none", code: .noLink)]),
                                           report(.network, [vpn])], interface: "en0")
    #expect(offline.issues.map(\.id) == ["noLink"])
}

@Test func toldWhenTheVPNIsSetToStayOn() {
    #expect(VPN.parseStaysOn("VPN <dictionary> {\n  OnDemandEnabled : TRUE\n  RemoteAddress : x\n}"))
    #expect(VPN.parseStaysOn("  OnDemandEnabled : 1"))
    #expect(!VPN.parseStaysOn("  OnDemandEnabled : FALSE\n  fromMDM : 1"))

    let vpn = NetworkCheck().vpnFinding(exampleVPN, routedThroughTunnel: "utun4")
    let staysOn = Finding("VPN stays on", .info, "x", code: .vpnStaysOn)
    // Information only: never an issue on its own.
    #expect(NetworkAdvisor.evaluate([report(.network, [vpn, staysOn])], interface: "en0").issues.isEmpty)
}

@Test func dropWatchWaitsThenChecksOncePerDrop() {
    var watch = DropWatch()
    let t0 = Date(timeIntervalSince1970: 0)
    func check(_ down: Bool, _ seconds: TimeInterval) -> Bool { watch.shouldCheck(down: down, now: t0 + seconds) }
    #expect(!check(true, 0))    // offline from the start: not a drop
    #expect(!check(true, 60))
    #expect(!check(false, 65))  // working
    #expect(!check(true, 70))   // dropped: give macOS time to rejoin
    #expect(!check(true, 85))
    #expect(check(true, 90))    // still down after 20 seconds
    #expect(!check(true, 95))   // once per drop
    #expect(watch.isInDrop)
    #expect(!check(false, 100))
    #expect(!watch.isInDrop)
    _ = check(true, 105)
    #expect(!check(true, 130))  // a second drop soon after: no nagging
    _ = check(false, 800)
    _ = check(true, 805)
    #expect(check(true, 825))   // 10 minutes later it counts again

    #expect(DropWatch.isDown(WatchSample(date: t0, routerOK: false, online: true)))
    #expect(DropWatch.isDown(WatchSample(date: t0, routerOK: nil, online: false)))
    #expect(!DropWatch.isDown(WatchSample(date: t0, routerOK: true, online: true)))
    #expect(!DropWatch.isDown(WatchSample(date: t0, routerOK: nil, online: true)))
}

@Test func dropAlertOffersTheFixAsItsButton() {
    let router = NetworkAdvisor.plainIssue(for: .routerUnreachable, interface: "en0")
    let alert = DropWatch.alert(for: CheckupResult(issues: [router], healthy: [], blocked: []))
    #expect(alert?.fix == .restartWiFi)
    #expect(alert?.title == router.title)
    #expect(alert?.body.hasSuffix("Click Restart Wi‑Fi to fix it.") == true)

    // Back already, explained by an outside cause, or Wi‑Fi turned off: no alert.
    #expect(DropWatch.alert(for: CheckupResult(issues: [], healthy: [], blocked: [])) == nil)
    let outside = OutsideCauseDetector.issue(for: .powerCut(since: Date(), restored: nil))
    #expect(DropWatch.alert(for: CheckupResult(issues: [outside, router], healthy: [], blocked: [])) == nil)
    var wifiOff = router
    wifiOff.fixes = [.turnWiFiOn]
    #expect(DropWatch.alert(for: CheckupResult(issues: [wifiOff], healthy: [], blocked: [])) == nil)

    // Restart Wi‑Fi by itself: only on Wi‑Fi, with it on, and never during a call.
    let a = alert!
    #expect(DropWatch.shouldRestartWiFi(a, onWiFi: true, wifiOn: true, inCall: false))
    #expect(!DropWatch.shouldRestartWiFi(a, onWiFi: true, wifiOn: true, inCall: true))
    #expect(!DropWatch.shouldRestartWiFi(a, onWiFi: false, wifiOn: true, inCall: false))
    let address = DropWatch.alert(for: CheckupResult(issues: [NetworkAdvisor.plainIssue(for: .selfAssignedIP, interface: "en0")],
                                                     healthy: [], blocked: []))!
    #expect(address.fix == .renewAddress(interface: "en0"))
    #expect(!DropWatch.shouldRestartWiFi(address, onWiFi: true, wifiOn: true, inCall: false))  // needs a password: ask
    #expect(DropWatch.restartedMessage(a, outcome: .done("")).title == "Netfix restarted your Wi‑Fi")
}

@Test func advisorOffersCableAndAutomaticAddressFixes() {
    let cable = NetworkAdvisor.evaluate([report(.physical, [Finding("Cable errors", .warning, "x", code: .cableErrors,
                                                                    fixes: [.resetNetworkPort(interface: "en5")])])], interface: "en5")
    #expect(cable.issues.first?.fixes == [.resetNetworkPort(interface: "en5")])

    let router = NetworkAdvisor.evaluate([
        report(.physical, [Finding("Connection type", .info, "Using a network cable", fixes: [.resetNetworkPort(interface: "en5")])]),
        report(.dataLink, [Finding("Router ARP", .fail, "x", code: .routerUnreachable)]),
    ], interface: "en5")
    #expect(router.issues.first?.fixes.contains(.resetNetworkPort(interface: "en5")) == true)

    let manual = NetworkAdvisor.evaluate([report(.network, [Finding("IP address", .fail, "x", code: .gatewayMismatch),
                                                            Finding("Address source", .info, "Set manually", code: .manualAddress)])], interface: "en5")
    #expect(manual.issues.first?.fixes.first == .useAutomaticAddress(interface: "en5"))
    #expect(manual.issues.first?.fixes.contains(.renewAddress(interface: "en5")) == false)
}

@Test func offersResetConnectionOnAddressAndLookupProblems() {
    let reset = Fix.resetConnection(interface: "en0")
    let noAddress = NetworkAdvisor.evaluate([report(.network, [Finding("IP address", .fail, "x", code: .selfAssignedIP)])],
                                            interface: "en0").issues.first
    // After the card's own fixes, so Fix all and the drop notification still use the quicker fix.
    #expect(noAddress?.fixes == [.renewAddress(interface: "en0"), .restartWiFi, reset])
    #expect(noAddress?.steps.first == "Still not working? Click Reset the connection above.")

    let lookups = NetworkAdvisor.evaluate([report(.transport, [Finding("Local DNS server", .fail, "x", code: .localDNSDown)])],
                                          interface: "en0").issues.first
    #expect(lookups?.fixes == [.restartWiFi, reset, .open(.networkSettings)])   // before buttons that only open settings

    // Settings typed in by hand: reset would replace them, so only Fix network settings is offered.
    let manual = NetworkAdvisor.evaluate([report(.network, [Finding("IP address", .fail, "x", code: .noGateway),
                                                            Finding("Address source", .info, "Set manually", code: .manualAddress)])],
                                         interface: "en0").issues.first
    #expect(manual?.fixes.contains(reset) == false)

    // Not for problems it can't fix, like a cable fault.
    let cable = NetworkAdvisor.evaluate([report(.physical, [Finding("Cable errors", .warning, "x", code: .cableErrors)])],
                                        interface: "en0").issues.first
    #expect(cable?.fixes.contains(reset) == false)
    #expect(reset.needsAdmin && reset.runsInFixAll && reset.confirmation != nil)
}

// MARK: - On the move: hotspots, the one-minute test, unstable-connection notifications

@Test func recognizesPhoneHotspots() {
    #expect(NetworkInfo.isLikelyHotspot(kind: .iPhone, expensive: false, gateway: "192.168.2.1"))
    #expect(NetworkInfo.isLikelyHotspot(kind: .wifi, expensive: true, gateway: "10.0.0.1"))
    #expect(NetworkInfo.isLikelyHotspot(kind: .wifi, expensive: false, gateway: "172.20.10.1"))
    #expect(!NetworkInfo.isLikelyHotspot(kind: .wifi, expensive: false, gateway: "172.20.11.1"))
    #expect(!NetworkInfo.isLikelyHotspot(kind: .wifi, expensive: false, gateway: "192.168.1.1"))
    let finding = PhysicalCheck().connectionTypeFinding(kind: .wifi, port: "Wi-Fi (en0)", wifiNetwork: nil, vpn: nil,
                                                        otherActive: [], hotspot: true)
    #expect(finding.detail.contains("phone hotspot"))
}

@Test func parsesPingRepliesAndFindsOutages() {
    let text = """
    PING 1.1.1.1 (1.1.1.1): 56 data bytes
    64 bytes from 1.1.1.1: icmp_seq=0 ttl=54 time=18.361 ms
    Request timeout for icmp_seq 1
    Request timeout for icmp_seq 2
    Request timeout for icmp_seq 3
    64 bytes from 1.1.1.1: icmp_seq=4 ttl=54 time=27.854 ms
    64 bytes from 1.1.1.1: icmp_seq=5 ttl=54 time=20.000 ms
    """
    let replies = ConnectionQuality.parseReplies(text, count: 8)
    #expect(replies[0] == 18.361 && replies[1] == nil && replies[4] == 27.854)
    let stats = ConnectionQuality.stats(replies)
    #expect(stats.lost == 5)
    #expect(stats.outages == [3])          // seconds 1–3; the 2 missing at the end are too short to count
    #expect(stats.medianMs == 20.0)
}

private func link(lost: Int, outages: [Int] = [], median: Double = 40, jitter: Double = 5) -> ConnectionQuality.LinkStats {
    ConnectionQuality.LinkStats(sent: 60, lost: lost, medianMs: median, jitterMs: jitter, outages: outages)
}

@Test func connectionTestWatchesTheRouter() {
    // Steady: says so, with the time it took.
    var r = ConnectionQuality.Result(seconds: 60, router: "172.20.10.1", routerStats: link(lost: 0), hotspot: true)
    var verdict = ConnectionQuality.evaluate(r)
    #expect(verdict.issues.isEmpty)
    #expect(verdict.healthy.first?.topic == .router)
    #expect(verdict.healthy.first?.detail == "Steady for 60 seconds (40 ms)")

    // The hotspot's Wi‑Fi link drops: a problem, with hotspot steps.
    r.routerStats = link(lost: 10, outages: [4])
    verdict = ConnectionQuality.evaluate(r)
    #expect(verdict.issues.map(\.id) == ["quality-wifi"])
    #expect(verdict.issues.first?.title == "The Wi‑Fi link to your hotspot keeps dropping")
    #expect(verdict.issues.first?.severity == .problem)
    #expect(verdict.issues.first?.steps == ConnectionQuality.hotspotWiFiSteps)
    #expect(verdict.healthy.isEmpty)

    // Ordinary Wi‑Fi losing a few replies: a warning with Restart Wi‑Fi.
    r = ConnectionQuality.Result(seconds: 60, router: "10.0.0.1", routerStats: link(lost: 3), hotspot: false)
    verdict = ConnectionQuality.evaluate(r)
    #expect(verdict.issues.first?.title == "Your Wi‑Fi keeps dropping")
    #expect(verdict.issues.first?.severity == .warning)
    #expect(verdict.issues.first?.fixes == [.restartWiFi])

    // No router to ping: nothing to judge.
    r.routerStats = nil
    verdict = ConnectionQuality.evaluate(r)
    #expect(verdict.issues.isEmpty && verdict.healthy.isEmpty)
}

private func samples(_ pattern: String, router: Bool? = true) -> [WatchSample] {
    // "." = the router answered, "w" = the router didn't answer, "o" = offline
    pattern.enumerated().map { i, c in
        WatchSample(date: Date(timeIntervalSince1970: Double(i) * 5),
                    routerOK: c == "w" ? false : (c == "o" ? nil : router),
                    online: c != "o")
    }
}

@Test func detectsSpottyConnections() {
    #expect(SpottyDetector.verdict(samples("..........")) == nil)                    // not enough yet
    #expect(SpottyDetector.verdict(samples("............")) == .steady)
    #expect(SpottyDetector.verdict(samples("....o....o..o...")) == .spotty(failed: 3, of: 16, allDown: false))
    #expect(SpottyDetector.verdict(samples("..w..w...w..")) == .spotty(failed: 3, of: 12, allDown: false))
    #expect(SpottyDetector.verdict(samples("oooooooooooo")) == .spotty(failed: 12, of: 12, allDown: true))
    #expect(SpottyDetector.verdict(samples("..w.........")) == nil)                  // one blip: in between
    // A router that never answers ping isn't counted against the Wi‑Fi.
    #expect(SpottyDetector.verdict(samples("............", router: false)) == .steady)

    let message = SpottyDetector.message(.spotty(failed: 4, of: 24, allDown: false), hotspot: true)
    #expect(message?.title == "Your connection is unstable")
    #expect(message?.body.hasPrefix("The Wi‑Fi link to your hotspot keeps dropping.") == true)
    #expect(message?.body.contains("4 of the last 24 checks failed.") == true)
    let down = SpottyDetector.message(.spotty(failed: 24, of: 24, allDown: true), hotspot: false)
    #expect(down?.title == "Your connection is down")
    #expect(down?.body.hasPrefix("Your Mac hasn't reached the router for about 2 minutes.") == true)
    #expect(SpottyDetector.message(.steady, hotspot: false) == nil)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["NETFIX_LIVE"] == "1"))
func liveConnectionTest() async {
    let result = await ConnectionQuality.measure(seconds: 10)
    let verdict = ConnectionQuality.evaluate(result)
    print("Connection test:", result)
    print("Issues:", verdict.issues.map(\.title), "Healthy:", verdict.healthy.map(\.detail))
    #expect(result.routerStats != nil || result.router == nil)
}

// MARK: - Outside causes: power cuts, network equipment

private func outside(_ pattern: String, wired: Bool = false, start: Double = 0) -> [OutsideSample] {
    // Per 5-second sample:  "." all fine on AC   "b" fine on battery   "P" on battery, link down (power cut)
    // "U" on battery, port gone (dock unplugged)   "L" on AC, cable signal lost   "R" on AC, router silent
    pattern.enumerated().map { i, c in
        OutsideSample(date: Date(timeIntervalSince1970: start + Double(i) * 5),
                      onAC: !"bPU".contains(c), link: wired ? "en5" : "en0", wired: wired,
                      linkPresent: c != "U", linkUp: !"PUL".contains(c),
                      routerOK: "R".contains(c) ? false : ("PUL".contains(c) ? nil : true))
    }
}

@Test func detectsPowerCuts() {
    let samples = outside("......PPPPPP", wired: true)
    let now = samples.last!.date
    guard case .powerCut(let since, let restored)? = OutsideCauseDetector.cause(samples, now: now) else {
        Issue.record("expected a power cut"); return
    }
    #expect(since == samples[6].date && restored == nil)

    // Charger first, network a few seconds later, then back: still a power cut, now restored.
    let later = outside("....bbPPPPP....", wired: false)
    guard case .powerCut(_, let back)? = OutsideCauseDetector.cause(later, now: later.last!.date) else {
        Issue.record("expected a restored power cut"); return
    }
    #expect(back == later[11].date)

    // Unplugging a dock cuts the charger and the cable together, but the port disappears: not a power cut.
    #expect(OutsideCauseDetector.cause(outside("......UUUUUU", wired: true), now: Date(timeIntervalSince1970: 55)) == nil)
}

@Test func detectsNetworkEquipmentOutages() {
    let cable = outside("....LLLLLLLL", wired: true)
    guard case .networkEquipment(_, let wired, nil)? = OutsideCauseDetector.cause(cable, now: cable.last!.date) else {
        Issue.record("expected equipment"); return
    }
    #expect(wired)
    let wifi = outside("....RRRRRRRR")
    #expect(OutsideCauseDetector.cause(wifi, now: wifi.last!.date)?.kind == "equipment")
    // A short blip isn't blamed on anything.
    #expect(OutsideCauseDetector.cause(outside("....RR....", wired: false), now: Date(timeIntervalSince1970: 45)) == nil)
    // Nothing went down: no cause.
    let fine = outside("............")
    #expect(OutsideCauseDetector.cause(fine, now: fine.last!.date) == nil)
}

@Test func outsideAnnouncerTellsOncePerOutage() {
    var announcer = OutsideAnnouncer()
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    func equipment(_ since: Double, restored: Double? = nil) -> OutsideCause {
        .networkEquipment(since: t0.addingTimeInterval(since), wired: false, restored: restored.map { t0.addingTimeInterval($0) })
    }
    let down = equipment(0)
    #expect(announcer.next(down, now: t0) == down)
    #expect(announcer.next(down, now: t0.addingTimeInterval(5)) == nil)

    // The same outage restarting a few minutes later (new start time) isn't announced again.
    #expect(announcer.next(equipment(180), now: t0.addingTimeInterval(300)) == nil)

    // It ends: one "back" message.
    let back = equipment(180, restored: 400)
    #expect(announcer.next(back, now: t0.addingTimeInterval(400)) == back)
    #expect(announcer.next(back, now: t0.addingTimeInterval(405)) == nil)

    // Down and back again soon after: quiet, no second "down" or "back".
    #expect(announcer.next(equipment(500), now: t0.addingTimeInterval(500)) == nil)
    #expect(announcer.next(equipment(500, restored: 700), now: t0.addingTimeInterval(700)) == nil)

    // A new outage well after the last one was seen is announced.
    let later = equipment(3000)
    #expect(announcer.next(later, now: t0.addingTimeInterval(3000)) == later)

    // A different kind of cause is its own announcement; one that's already over is never announced.
    var fresh = OutsideAnnouncer()
    #expect(fresh.next(equipment(0, restored: 200), now: t0.addingTimeInterval(200)) == nil)
    let cut = OutsideCause.powerCut(since: t0, restored: nil)
    #expect(fresh.next(cut, now: t0) == cut)
}

@Test func outsideCauseWording() {
    let since = Date(timeIntervalSince1970: 1_800_000_000)
    let issue = OutsideCauseDetector.issue(for: .powerCut(since: since, restored: nil))
    #expect(issue.title == "Looks like a power cut" && issue.topic == .outside && issue.severity == .problem)
    #expect(issue.explanation.contains("Your Mac is fine"))
    #expect(OutsideCauseDetector.message(.networkEquipment(since: since, wired: false, restored: since)).title == "The network equipment is back")
    #expect(OutsideCauseDetector.message(.powerCut(since: since, restored: since)).title == "The network is back after the power cut")
}

@Test func parsesPowerLog() {
    let log = """
    2026-10-26 18:56:07 -0700 Assertions   Summary- [System: PrevIdle] Using AC(Charge: 100)
    2026-10-26 19:30:00 -0700 Assertions   Summary- [System: PrevIdle] Using Batt(Charge: 100)
    2026-10-26 19:35:00 -0700 Assertions   Summary- [System: PrevIdle] Using Batt(Charge: 99)
    """
    let switched = PowerSource.parseLastSwitchToBattery(log)
    #expect(switched == ISO8601DateFormatter().date(from: "2026-10-27T02:30:00Z"))
    #expect(PowerSource.parseLastSwitchToBattery(log + "\n2026-10-26 19:40:00 -0700 Assertions Summary- Using AC(Charge: 99)") == nil)
}

@Test func helpStepsStayShort() {
    // Written for home users.
    #expect(Support.contactStep.hasPrefix("Ask someone"))
    #expect(NetworkAdvisor.restartRouterSteps.first?.hasPrefix("Find your router.") == true)
    let codes: [IssueCode] = [.noLink, .weakSignal, .fairSignal, .interference, .crowdedChannel2GHz, .crowdedChannel, .vpnLocalOverlap, .cableSlow, .cableHalfDuplex, .cableErrors,
                              .vpnOn, .vpnStuck, .routerUnreachable, .selfAssignedIP, .invalidIP, .gatewayMismatch, .badDNSServer,
                              .localDNSDown, .networkDNSDown, .noGateway, .packetLoss, .slowLocal, .tcpStackBroken, .noDNS,
                              .hostsFileBlocks, .vpnLeftoverRoutes]
    for code in codes {
        let issue = NetworkAdvisor.plainIssue(for: code, interface: "en0")
        for step in issue.steps {
            #expect(step.split(separator: " ").count <= 22, "Too long: \(step)")
            #expect(!step.contains("Apple Support") && !step.contains("Ask IT") && !step.contains("DHCP lease"), "\(code): \(step)")
        }
    }
}

// MARK: - Windows-troubleshooter checks: proxy, connection turned off, address conflict, firewall

@Test func parsesProxySettings() {
    let text = """
    <dictionary> {
      HTTPEnable : 1
      HTTPPort : 8080
      HTTPProxy : proxy.example.com
      HTTPSEnable : 0
      HTTPSProxy : unused.example.com
      ProxyAutoConfigEnable : 1
      ProxyAutoConfigURLString : http://wpad.example.com/proxy.pac
    }
    """
    let settings = SystemChecks.parseProxySettings(text)
    #expect(settings.httpHost == "proxy.example.com" && settings.httpPort == 8080)
    #expect(settings.httpsHost == nil)
    #expect(settings.pacURL == "http://wpad.example.com/proxy.pac")
    #expect(settings.servers.count == 1)
    #expect(SystemChecks.parseProxySettings("<dictionary> {\n}").isEmpty)
}

@Test func findsConnectionsTurnedOff() {
    let text = """
    An asterisk (*) denotes that a network service is disabled.
    (1) Example DS100
    (Hardware Port: Example DS100, Device: en5)

    (*) Wi-Fi
    (Hardware Port: Wi-Fi, Device: en0)
    """
    #expect(SystemChecks.parseDisabledServices(text) == ["en0": "Wi-Fi"])

    let reports = [report(.physical, [Finding("Connection turned off", .fail, "Wi-Fi is off", code: .serviceDisabled,
                                              fixes: [.enableNetworkService(service: "Wi-Fi")]),
                                      Finding("Network link", .fail, "none", code: .noLink)])]
    let result = NetworkAdvisor.evaluate(reports, interface: "en0")
    #expect(result.issues.map(\.id) == ["serviceDisabled"])        // explains "not connected", so that one is hidden
    #expect(result.issues.first?.fixes.first == .enableNetworkService(service: "Wi-Fi"))
    #expect(Fix.enableNetworkService(service: "Wi-Fi").needsAdmin)
}

@Test func findsAddressConflicts() {
    let log = """
    2026-10-27 09:12:01.123 E  kernel[0:1a2b] arp: 0:11:22:33:44:55 is using my IP address 192.168.1.20 on en0!
    2026-10-27 09:12:05.456 E  kernel[0:1a2b] arp: 0:11:22:33:44:55 is using my IP address 192.168.1.20 on en0!
    """
    let conflicts = SystemChecks.parseAddressConflicts(log)
    #expect(conflicts == [SystemChecks.AddressConflict(otherDevice: "0:11:22:33:44:55", address: "192.168.1.20", interface: "en0")])
    #expect(NetworkCheck().addressConflictFinding(conflicts, ip: "192.168.1.20", interface: "en0").code == .ipConflict)
    #expect(NetworkCheck().addressConflictFinding(conflicts, ip: "192.168.1.21", interface: "en0").status == .pass)
    #expect(NetworkAdvisor.plainIssue(for: .ipConflict, interface: "en0").fixes == [.renewAddress(interface: "en0")])
}

@Test func readsFirewallState() {
    let on = SystemChecks.parseFirewall(global: "Firewall is enabled. (State = 1)",
                                        blockAll: "Firewall has block all state set to disabled.",
                                        stealth: "Firewall stealth mode is on")
    #expect(on == SystemChecks.FirewallState(enabled: true, blockAll: false, stealth: true))
    #expect(TransportCheck().firewallFinding(on).status == .pass)
    let blocking = SystemChecks.parseFirewall(global: "Firewall is blocking all non-essential incoming connections. (State = 2)",
                                              blockAll: "", stealth: "Firewall stealth mode is off")
    #expect(blocking.blockAll)
    #expect(TransportCheck().firewallFinding(blocking).code == .firewallBlocksIncoming)
    #expect(!SystemChecks.parseFirewall(global: "Firewall is disabled. (State = 0)", blockAll: "", stealth: "").enabled)
}

// MARK: - Calls: sound, microphone, camera and call-app permissions

private func audio(_ name: String, muted: Bool? = false, volume: Float? = 0.6, transport: UInt32 = kAudioDeviceTransportTypeBuiltIn) -> Calls.AudioDevice {
    Calls.AudioDevice(id: 1, name: name, muted: muted, volume: volume, transport: transport)
}

@Test func findsCallAppsBlockedInThePrivacyLog() {
    // The real line format: the request, the app, then the answer, joined by daemon and msgID.
    let log = """
    2026-10-27 12:31:20.488 Df tccd[719:9cc55] [com.apple.TCC:access] AUTHREQ_CTX: msgID=6298.3, function=<private>, service=kTCCServiceMicrophone, preflight=no, query=1, client_dict=(null), daemon_dict=<private>
    2026-10-27 12:31:20.489 Df tccd[719:9cc55] [com.apple.TCC:access] AUTHREQ_ATTRIBUTION: msgID=6298.3, attribution={accessing={TCCDProcess: identifier=us.zoom.xos, pid=6298, auid=502, euid=502, binary_path=/Applications/zoom.us.app/Contents/MacOS/zoom.us}, },
    2026-10-27 12:31:20.490 Df tccd[719:9cc55] [com.apple.TCC:access] AUTHREQ_RESULT: msgID=6298.3, authValue=0, authReason=4, authVersion=1, desired_auth=0, error=(null),
    2026-10-27 12:31:21.000 Df tccd[457:1] [com.apple.TCC:access] AUTHREQ_CTX: msgID=6298.3, function=<private>, service=kTCCServiceCamera, preflight=no, query=1, client_dict=(null), daemon_dict=<private>
    2026-10-27 12:31:21.001 Df tccd[457:1] [com.apple.TCC:access] AUTHREQ_ATTRIBUTION: msgID=6298.3, attribution={accessing={TCCDProcess: identifier=us.zoom.xos, pid=6298}, },
    2026-10-27 12:31:21.002 Df tccd[457:1] [com.apple.TCC:access] AUTHREQ_RESULT: msgID=6298.3, authValue=2, authReason=4, authVersion=1, desired_auth=0, error=(null),
    2026-10-27 12:32:00.000 Df tccd[457:2] [com.apple.TCC:access] AUTHREQ_CTX: msgID=812.9, function=<private>, service=kTCCServiceScreenCapture, preflight=yes, query=1, client_dict=(null), daemon_dict=<private>
    2026-10-27 12:32:00.001 Df tccd[457:2] [com.apple.TCC:access] AUTHREQ_ATTRIBUTION: msgID=812.9, attribution={accessing={TCCDProcess: identifier=com.microsoft.teams2, pid=812}, requesting={TCCDProcess: identifier=com.apple.replayd, pid=5}, },
    2026-10-27 12:32:00.002 Df tccd[457:2] [com.apple.TCC:access] AUTHREQ_RESULT: msgID=812.9, authValue=0, authReason=5, authVersion=1, desired_auth=0, error=(null),
    2026-10-27 12:33:00.000 Df tccd[719:3] [com.apple.TCC:access] AUTHREQ_CTX: msgID=99.1, function=<private>, service=kTCCServiceMicrophone, preflight=no, query=1, client_dict=(null), daemon_dict=<private>
    2026-10-27 12:33:00.001 Df tccd[719:3] [com.apple.TCC:access] AUTHREQ_ATTRIBUTION: msgID=99.1, attribution={accessing={TCCDProcess: identifier=com.example.notacallapp, pid=99}, },
    2026-10-27 12:33:00.002 Df tccd[719:3] [com.apple.TCC:access] AUTHREQ_RESULT: msgID=99.1, authValue=0, authReason=4, authVersion=1, desired_auth=0, error=(null),
    """
    #expect(Calls.parseDenials(log) == [Calls.Denial(permission: .microphone, bundleID: "us.zoom.xos", app: "Zoom"),
                                         Calls.Denial(permission: .screen, bundleID: "com.microsoft.teams2", app: "Microsoft Teams")])
    // After Let Zoom ask again, the older denial in the log no longer counts.
    var reset = DateComponents(); reset.year = 2026; reset.month = 10; reset.day = 27; reset.hour = 12; reset.minute = 31; reset.second = 30
    let resets = [Calls.resetKey(.microphone, "us.zoom.xos"): Calendar.current.date(from: reset)!]
    #expect(Calls.parseDenials(log, resets: resets) == [Calls.Denial(permission: .screen, bundleID: "com.microsoft.teams2", app: "Microsoft Teams")])
    // Allowed later (the person clicked Allow): only the latest answer counts.
    let allowed = log + """

    2026-10-27 12:40:00.000 Df tccd[719:7] [com.apple.TCC:access] AUTHREQ_CTX: msgID=7000.1, function=<private>, service=kTCCServiceMicrophone, preflight=no, query=1, client_dict=(null), daemon_dict=<private>
    2026-10-27 12:40:00.001 Df tccd[719:7] [com.apple.TCC:access] AUTHREQ_ATTRIBUTION: msgID=7000.1, attribution={accessing={TCCDProcess: identifier=us.zoom.xos, pid=7000}, },
    2026-10-27 12:40:00.002 Df tccd[719:7] [com.apple.TCC:access] AUTHREQ_RESULT: msgID=7000.1, authValue=2, authReason=2, authVersion=1, desired_auth=0, error=(null),
    """
    #expect(Calls.parseDenials(allowed) == [Calls.Denial(permission: .screen, bundleID: "com.microsoft.teams2", app: "Microsoft Teams")])
    #expect(Calls.callApp("us.zoom.CptHost") == "Zoom")
    #expect(Calls.callApp("com.microsoft.teams2.helper") == "Microsoft Teams")
    #expect(Calls.callApp("com.google.Chrome.helper") == "Google Chrome")
    #expect(Calls.callApp("com.google.Chromecast") == nil)
}

@Test func callCheckFindsSoundMicCameraAndPermissionProblems() {
    let mac = audio("MacBook Pro Speakers")
    let mic = audio("MacBook Pro Microphone")
    let fine = Calls.evaluate(speakers: mac, microphone: mic, builtInSpeakers: mac, cameras: ["FaceTime HD Camera"],
                              soundRunning: true, denials: [])
    #expect(fine.issues.isEmpty)
    #expect(fine.healthy.map(\.topic) == [.sound, .microphone, .camera, .screenSharing])

    let muted = Calls.evaluate(speakers: audio("Speakers", muted: true), microphone: audio("Mic", volume: 0), builtInSpeakers: mac,
                               cameras: [], soundRunning: true, denials: [])
    #expect(muted.issues.map(\.id) == ["speakersOff", "microphoneOff", "noCamera"])
    #expect(muted.issues[0].fixes == [.unmuteSpeakers])
    #expect(muted.issues[1].fixes == [.turnUpMicrophone])

    let monitor = Calls.evaluate(speakers: audio("DELL U2720Q", transport: kAudioDeviceTransportTypeDisplayPort), microphone: mic,
                                 builtInSpeakers: mac, cameras: ["Camera"], soundRunning: true, denials: [])
    #expect(monitor.issues.first?.title == "Your sound is going to your monitor")
    #expect(monitor.issues.first?.fixes == [.useMacSpeakers, .open(.soundSettings)])

    let down = Calls.evaluate(speakers: nil, microphone: nil, builtInSpeakers: nil, cameras: ["Camera"], soundRunning: false, denials: [])
    #expect(down.issues.map(\.id) == ["soundSystem"])
    #expect(down.issues[0].fixes == [.restartSound])

    let zoom = Calls.Denial(permission: .microphone, bundleID: "us.zoom.xos", app: "Zoom")
    let blocked = Calls.evaluate(speakers: mac, microphone: mic, builtInSpeakers: mac, cameras: ["Camera"],
                                 soundRunning: true, denials: [zoom, zoom])
    #expect(blocked.issues.map(\.title) == ["Zoom isn't allowed to use your microphone"])
    #expect(blocked.issues[0].fixes == [.resetPermission(service: "Microphone", bundleID: "us.zoom.xos", app: "Zoom"), .open(.microphonePrivacy)])
    #expect(Fix.resetPermission(service: "Microphone", bundleID: "us.zoom.xos", app: "Zoom").label == "Let Zoom ask again")
    #expect(Fix.restartSound.needsAdmin)

    // Steps stay short.
    for issue in muted.issues + monitor.issues + down.issues + blocked.issues {
        for step in issue.steps { #expect(step.split(separator: " ").count <= 22, "Too long: \(step)") }
    }
    #expect(blocked.issues[0].steps.last?.contains(Support.contactStep) == true)
}

// Opt-in: NETFIX_LIVE=1 ./macOS/scripts/test.sh --filter liveCallCheck
@Test(.enabled(if: ProcessInfo.processInfo.environment["NETFIX_LIVE"] == "1"))
func liveCallCheck() async {
    let result = await Calls.check()
    for issue in result.issues { print("ISSUE \(issue.title) — \(issue.technical ?? "")") }
    for item in result.healthy { print("OK \(item.topic.name): \(item.detail)") }
    for d in Calls.devices(input: false) { print("SPEAKER \(d.name) [\(d.connection)] uid=\(d.uid.isEmpty ? "none" : "ok")") }
    for d in Calls.devices(input: true) { print("MIC \(d.name) [\(d.connection)] uid=\(d.uid.isEmpty ? "none" : "ok")") }
    for app in Calls.callAppAudio() { print("IN CALL \(app.app): out \(app.outputs.map(\.name)) in \(app.inputs.map(\.name))") }
    let bluetooth = await Bluetooth.check()
    for issue in bluetooth.issues { print("BT ISSUE \(issue.title) | \(issue.explanation) | fixes: \(issue.fixes.map(\.label))") }
}

@Test func callCheckSpotsCallAppsOnTheWrongSpeakerOrMicrophone() {
    let airpods = Calls.AudioDevice(id: 10, name: "AirPods", muted: false, volume: 0.5, transport: kAudioDeviceTransportTypeBluetooth)
    let airpodsMic = Calls.AudioDevice(id: 11, name: "AirPods", muted: false, volume: 0.5, transport: kAudioDeviceTransportTypeBluetooth)
    func check(_ apps: [Calls.AppAudio]) -> (issues: [Netfix.Issue], healthy: [HealthItem]) {
        Calls.evaluate(speakers: airpods, microphone: airpodsMic, builtInSpeakers: nil, cameras: ["Camera"],
                       soundRunning: true, denials: [], callAudio: apps)
    }

    // Zoom plays to the monitor and listens to the laptop mic while the Mac uses AirPods.
    let wrong = check([Calls.AppAudio(app: "Zoom", playing: true, recording: true,
                                      outputs: [(id: 20, name: "DELL U2720Q")], inputs: [(id: 21, name: "MacBook Pro Microphone")])])
    #expect(wrong.issues.map(\.id) == ["appSpeaker-Zoom", "appMicrophone-Zoom"])
    #expect(wrong.issues[0].title == "Zoom is using a different speaker")
    #expect(wrong.issues[0].explanation.contains("“DELL U2720Q”") && wrong.issues[0].explanation.contains("“AirPods”"))
    #expect(wrong.issues[0].steps.contains("Under Select a Speaker, click “Same as System”."))
    #expect(!wrong.healthy.contains { $0.topic == .callAudio })

    // Same devices as the Mac: fine, and says so. Not in a call: nothing to say.
    let right = check([Calls.AppAudio(app: "Microsoft Teams", playing: true, recording: true,
                                      outputs: [(id: 10, name: "AirPods")], inputs: [(id: 11, name: "AirPods")])])
    #expect(right.issues.isEmpty)
    #expect(right.healthy.first { $0.topic == .callAudio }?.detail == "Microsoft Teams: sound through AirPods, microphone AirPods")
    #expect(check([]).healthy.first { $0.topic == .callAudio } == nil)

    for issue in wrong.issues { for step in issue.steps { #expect(step.split(separator: " ").count <= 22, "Too long: \(step)") } }
    for step in Calls.deviceSteps(for: "Microsoft Teams") + Calls.deviceSteps(for: "Webex") {
        #expect(step.split(separator: " ").count <= 22, "Too long: \(step)")
    }
}

@Test func soundDeviceListShowsRealDevicesInEverydayWords() {
    let zoom = Calls.AudioDevice(id: 1, name: "ZoomAudioDevice", muted: nil, volume: nil, transport: kAudioDeviceTransportTypeVirtual)
    let airpods = Calls.AudioDevice(id: 2, name: "AirPods", muted: false, volume: 0.5, transport: kAudioDeviceTransportTypeBluetooth)
    let dock = Calls.AudioDevice(id: 3, name: "DS100 Audio", muted: nil, volume: nil, transport: kAudioDeviceTransportTypeUSB)
    #expect(!zoom.isPickable && airpods.isPickable && dock.isPickable)
    #expect(airpods.connection == "Bluetooth" && dock.connection == "USB")
    #expect(Calls.AudioDevice(id: 4, name: "DELL", muted: nil, volume: nil, transport: kAudioDeviceTransportTypeHDMI).connection == "Monitor")
    // The mic meter: quiet rooms show empty, speaking shows clearly, and "heard" sits between.
    #expect(SoundTester.meter(-160) == 0 && SoundTester.meter(0) == 1)
    #expect(SoundTester.meter(-70) == 0)
    #expect(SoundTester.meter(SoundTester.heardLevel) > 0.25 && SoundTester.meter(SoundTester.heardLevel) < 0.5)
}

// MARK: - Custom scans

@Test func customScansRunOnlyTheirPart() {
    // The full checkup runs everything.
    let full = CheckScope.full
    #expect(full.checksPerformance && full.checksHardware && full.checksLocalNetwork)
    #expect(full.checksSound)   // the full checkup covers sound, camera and Bluetooth too
    for scope in [CheckScope.performance, .network, .hardware, .local] { #expect(!scope.checksSound) }
    // Custom scans run one part each, so they finish faster.
    #expect(CheckScope.performance.checksPerformance && !CheckScope.performance.checksHardware && !CheckScope.performance.checksLocalNetwork)
    #expect(CheckScope.hardware.checksHardware && !CheckScope.hardware.checksPerformance && !CheckScope.hardware.checksLocalNetwork)
    #expect(CheckScope.network.checksLocalNetwork && !CheckScope.network.checksPerformance && !CheckScope.network.checksHardware)
    #expect(CheckScope.local.checksLocalNetwork && !CheckScope.local.checksPerformance && !CheckScope.local.checksHardware)
    #expect(!CheckScope.mac.checksLocalNetwork && !CheckScope.signIn.checksLocalNetwork)
}

@Test func callPicksKeepTheSpeakerAndMicrophoneTheUserChose() {
    // Wired earbuds for sound, a USB desk mic for the voice; a monitor and AirPods took over.
    let earbuds = Calls.AudioDevice(id: 30, name: "External Headphones", muted: false, volume: 0.5, transport: kAudioDeviceTransportTypeBuiltIn, uid: "earbuds")
    let deskMic = Calls.AudioDevice(id: 31, name: "Yeti Stereo Microphone", muted: false, volume: 0.8, transport: kAudioDeviceTransportTypeUSB, uid: "yeti")
    let monitor = Calls.AudioDevice(id: 32, name: "DELL U2720Q", muted: false, volume: 0.5, transport: kAudioDeviceTransportTypeDisplayPort, uid: "dell")
    let airpodsMic = Calls.AudioDevice(id: 33, name: "AirPods", muted: false, volume: 0.5, transport: kAudioDeviceTransportTypeBluetooth, uid: "airpods")
    let picks = CallPicks(speaker: .init(uid: "earbuds", name: "External Headphones"), microphone: .init(uid: "yeti", name: "Yeti Stereo Microphone"))

    // What to switch: only picks that are plugged in and not already used.
    let todo = picks.switches(outputs: [monitor, earbuds], inputs: [airpodsMic, deskMic], defaultOutput: "dell", defaultInput: "airpods")
    #expect(todo.output == earbuds && todo.input == deskMic)
    let done = picks.switches(outputs: [monitor, earbuds], inputs: [deskMic], defaultOutput: "earbuds", defaultInput: "yeti")
    #expect(done.output == nil && done.input == nil)
    let unplugged = picks.switches(outputs: [monitor], inputs: [airpodsMic], defaultOutput: "dell", defaultInput: "airpods")
    #expect(unplugged.output == nil && unplugged.input == nil)

    func check(speakers: Calls.AudioDevice, microphone: Calls.AudioDevice, apps: [Calls.AppAudio] = []) -> (issues: [Netfix.Issue], healthy: [HealthItem]) {
        Calls.evaluate(speakers: speakers, microphone: microphone, builtInSpeakers: nil, cameras: ["Camera"], soundRunning: true,
                       denials: [], callAudio: apps, picks: picks, outputs: [monitor, earbuds], inputs: [airpodsMic, deskMic])
    }

    // The Mac moved to the monitor and AirPods: one problem, one click, and no "use Mac speakers" advice.
    let wrong = check(speakers: monitor, microphone: airpodsMic)
    #expect(wrong.issues.map(\.id) == ["callPicks"])
    #expect(wrong.issues[0].title == "Your Mac isn't using the speaker and microphone you picked")
    #expect(wrong.issues[0].fixes == [.useCallPicks(speaker: "External Headphones", microphone: "Yeti Stereo Microphone")])
    #expect(wrong.issues[0].steps.first == "Click Switch to your speaker and microphone above.")

    // Only the mic is wrong.
    let mic = check(speakers: earbuds, microphone: airpodsMic)
    #expect(mic.issues.map(\.title) == ["Your Mac isn't listening to “Yeti Stereo Microphone”"])
    #expect(Fix.useCallPicks(speaker: nil, microphone: "Yeti").label == "Switch to Yeti")
    #expect(Fix.useCallPicks(speaker: "Jabra", microphone: "Jabra").label == "Switch to Jabra")

    // A picked monitor in use is the user's choice, not a problem.
    let monitorPick = Calls.evaluate(speakers: monitor, microphone: deskMic, builtInSpeakers: nil, cameras: ["Camera"], soundRunning: true, denials: [],
                                     picks: CallPicks(speaker: .init(uid: "dell", name: "DELL U2720Q")), outputs: [monitor, earbuds], inputs: [deskMic])
    #expect(monitorPick.issues.isEmpty)

    // Zoom set to its own device: compared with the picks, and the steps name them.
    let zoom = check(speakers: earbuds, microphone: deskMic,
                     apps: [Calls.AppAudio(app: "Microsoft Teams", playing: true, recording: true,
                                           outputs: [(id: 32, name: "DELL U2720Q")], inputs: [(id: 31, name: "Yeti Stereo Microphone")])])
    #expect(zoom.issues.map(\.id) == ["appSpeaker-Microsoft Teams"])
    #expect(zoom.issues[0].explanation.contains("you picked “External Headphones”"))
    #expect(zoom.issues[0].steps.contains("Pick “External Headphones” as the speaker and “Yeti Stereo Microphone” as the microphone."))

    // An app that just follows the Mac to the wrong device is covered by the one fix, not a second issue.
    let follows = check(speakers: monitor, microphone: deskMic,
                        apps: [Calls.AppAudio(app: "Zoom", playing: true, recording: false, outputs: [(id: 32, name: "DELL U2720Q")], inputs: [])])
    #expect(follows.issues.map(\.id) == ["callPicks"])

    for issue in wrong.issues + mic.issues + zoom.issues { for step in issue.steps { #expect(step.split(separator: " ").count <= 22, "Too long: \(step)") } }
    for app in ["Slack", "FaceTime", "Google Chrome", "Webex"] {
        for step in Calls.deviceSteps(for: app, speaker: "AirPods Pro", microphone: "Yeti Stereo Microphone") {
            #expect(step.split(separator: " ").count <= 22, "Too long: \(step)")
        }
    }
}

@Test func callPicksAreSavedAndForgotten() {
    let defaults = UserDefaults(suiteName: "netfix-test-picks")!
    defaults.removePersistentDomain(forName: "netfix-test-picks")
    #expect(CallPicks.load(defaults).isEmpty)
    let picks = CallPicks(speaker: .init(uid: "a", name: "Earbuds"), microphone: .init(uid: "b", name: "Desk mic"))
    picks.save(defaults)
    #expect(CallPicks.load(defaults) == picks)
    CallPicks().save(defaults)
    #expect(CallPicks.load(defaults).isEmpty)
}

@Test @MainActor func customScanResultsOfferAWayBackToTheOtherScans() {
    let state = AppState()
    #expect(!state.showingCustomScan)
    state.runCheckup(.hardware)
    #expect(state.showingCustomScan)
    state.screen = .customScans
    #expect(!state.showingCustomScan)   // already there: no back arrow
    state.screen = .checkup
    state.goHome()
    #expect(state.isHome || state.isCheckingUp)
}

/// Live: the full Check My Device on this Mac, printed as the user would read it.
@Test(.enabled(if: ProcessInfo.processInfo.environment["NETFIX_LIVE"] == "1")) @MainActor
func liveCheckup() async {
    let result = await AppState().diagnose(.full)
    print("HEADLINE", result.headline)
    for issue in result.issues {
        print("ISSUE [\(issue.severity == .problem ? "problem" : "warning")] \(issue.topic.name): \(issue.title) | \(issue.explanation) | fixes: \(issue.fixes.map(\.label)) | \(issue.technical ?? "")")
    }
    for item in result.healthy { print("OK \(item.topic.name): \(item.detail)") }
    for topic in result.blocked { print("BLOCKED \(topic.name)") }
    for printer in result.printers { print("PRINTER \(printer.name): \(printer.state)") }
    let bluetooth = await Bluetooth.check()
    for issue in bluetooth.issues { print("ISSUE [bluetooth] \(issue.title) | \(issue.explanation) | fixes: \(issue.fixes.map(\.label))") }
    for item in bluetooth.healthy { print("OK \(item.topic.name): \(item.detail)") }
}

// MARK: - Bluetooth, battery & sleep, printers, storage, busy Mac (from the November 2026 issue survey)

@Test func bluetoothStateDropoutsAndCallMode() {
    let json = #"{"SPBluetoothDataType":[{"controller_properties":{"controller_state":"attrib_on"},"device_connected":[{"AirPods":{"device_batteryLevelLeft":"72%","device_batteryLevelRight":"86%","device_minorType":"Headphones"}}],"device_not_connected":[{"MX Master 3":{"device_minorType":"Mouse"}}]}]}"#
    let state = Bluetooth.parse(Data(json.utf8))
    #expect(state?.on == true && state?.connected.map(\.name) == ["AirPods"] && state?.connected.first?.battery == 72)
    #expect(state?.devices.count == 2)

    let healthy = Bluetooth.evaluate(state, dropouts: [], headsetMicrophone: nil, macHasMicrophone: true)
    #expect(healthy.healthy.first?.detail == "On · AirPods (72%)")

    // AirPods as the microphone: their sound drops to call quality.
    let callMode = Bluetooth.evaluate(state, dropouts: [], headsetMicrophone: "AirPods", macHasMicrophone: true).issues.first
    #expect(callMode?.title == "AirPods sound worse while their microphone is on" && callMode?.fixes == [.useMacMicrophone])
    #expect(Bluetooth.evaluate(state, dropouts: [], headsetMicrophone: "AirPods", macHasMicrophone: false).issues.isEmpty)   // Mac mini: no other mic

    let dropping = Bluetooth.evaluate(state, dropouts: [("AirPods", 3)], headsetMicrophone: nil, macHasMicrophone: true).issues.first
    #expect(dropping?.title == "AirPods keeps disconnecting" && dropping?.fixes.first == .restartBluetooth)
    #expect(Fix.restartBluetooth.confirmation != nil)

    var off = state!
    off.on = false
    #expect(Bluetooth.evaluate(off, dropouts: [], headsetMicrophone: nil, macHasMicrophone: true).issues.first?.fixes == [.turnBluetoothOn])
    #expect(Bluetooth.evaluate(Bluetooth.State(on: false, devices: []), dropouts: [], headsetMicrophone: nil, macHasMicrophone: true).issues.isEmpty)

    var low = state!
    low.devices[0].battery = 8
    #expect(Bluetooth.evaluate(low, dropouts: [], headsetMicrophone: nil, macHasMicrophone: true).issues.first?.title == "AirPods are almost out of battery")

    let t = Date()
    let events = [BluetoothWatch.Event(name: "AirPods", removed: true, date: t.addingTimeInterval(-200)),
                  BluetoothWatch.Event(name: "AirPods", removed: false, date: t.addingTimeInterval(-195)),
                  BluetoothWatch.Event(name: "AirPods", removed: true, date: t.addingTimeInterval(-100)),
                  BluetoothWatch.Event(name: "AirPods", removed: false, date: t.addingTimeInterval(-90))]
    #expect(BluetoothWatch.dropouts(in: events, now: t).first?.count == 2)
    #expect(BluetoothWatch.dropouts(in: Array(events.prefix(2)), now: t).isEmpty)
}

@Test func soundOnTheMacWhileHeadphonesAreThere() {
    let mac = Calls.AudioDevice(id: 1, name: "MacBook Pro Speakers", muted: true, volume: 0.19, transport: kAudioDeviceTransportTypeBuiltIn, uid: "mac")
    let dock = Calls.AudioDevice(id: 2, name: "DS100 Audio", muted: false, volume: 0.5, transport: kAudioDeviceTransportTypeUSB, uid: "dock")
    let pods = Calls.AudioDevice(id: 3, name: "AirPods", muted: false, volume: 0.5, transport: kAudioDeviceTransportTypeBluetooth, uid: "pods")
    let paired = Bluetooth.State(on: true, devices: [Bluetooth.Device(name: "AirPods", kind: "Headphones", connected: false, address: "D0-DA-D7-2E-FE-C3")])
    let connected = Bluetooth.State(on: true, devices: [Bluetooth.Device(name: "AirPods", kind: "Headphones", connected: true, address: "D0-DA-D7-2E-FE-C3")])

    // AirPods only paired: using the Mac's speakers is a choice, muted or not, so no AirPods card.
    #expect(Bluetooth.headphonesIssue(paired, output: mac, outputs: [dock, mac]) == nil)
    var loud = mac; loud.muted = false; loud.volume = 0.5
    #expect(Bluetooth.headphonesIssue(paired, output: loud, outputs: [dock, loud]) == nil)
    // Muted Mac speakers: "Your sound is turned off" keeps Turn sound on first and offers Connect AirPods second.
    let pair = Bluetooth.pairedHeadphones(paired)
    #expect(pair?.name == "AirPods")
    #expect(Bluetooth.pairedHeadphones(connected) == nil)
    let off = Issue(id: "speakersOff", severity: .problem, topic: .sound, title: "Your sound is turned off", explanation: "",
                    fixes: [.unmuteSpeakers], steps: ["Click Turn sound on above.", "Still quiet?"])
    let offered = Bluetooth.offerHeadphones([off], pair: pair)
    #expect(offered.first?.fixes == [.unmuteSpeakers, .connectBluetooth(address: "D0-DA-D7-2E-FE-C3", name: "AirPods")])
    #expect(offered.first?.fixes.last?.label == "Connect AirPods")
    #expect(Bluetooth.offerHeadphones([off], pair: nil) == [off])

    // Connected but the Mac kept its own speakers.
    let unused = Bluetooth.headphonesIssue(connected, output: mac, outputs: [dock, mac, pods])
    #expect(unused?.title == "Your sound is playing from your Mac, not AirPods" && unused?.fixes == [.useSpeaker(uid: "pods", name: "AirPods")])
    // Wired headphones in the jack count too.
    let jack = Calls.AudioDevice(id: 4, name: "External Headphones", muted: false, volume: 0.5, transport: kAudioDeviceTransportTypeBuiltIn, uid: "jack")
    #expect(Bluetooth.headphonesIssue(nil, output: mac, outputs: [mac, jack])?.fixes == [.useSpeaker(uid: "jack", name: "External Headphones")])

    // Nothing to say: sound already in the headphones, no headphones around, or only a dock's audio jack.
    #expect(Bluetooth.headphonesIssue(connected, output: pods, outputs: [mac, pods]) == nil)
    #expect(Bluetooth.headphonesIssue(Bluetooth.State(on: true, devices: []), output: mac, outputs: [dock, mac]) == nil)
    #expect(Bluetooth.parse(Data(#"{"SPBluetoothDataType":[{"controller_properties":{"controller_state":"attrib_on"},"device_not_connected":[{"AirPods":{"device_address":"D0:DA:D7:00:00:C3","device_minorType":"Headphones"}}]}]}"#.utf8))?
        .devices.first?.address == "D0:DA:D7:00:00:C3")
}

@Test func listeningLiveDependsOnTheMicAndSpeaker() {
    func device(_ name: String, _ transport: UInt32) -> Calls.AudioDevice {
        Calls.AudioDevice(id: 1, name: name, muted: false, volume: 0.5, transport: transport, uid: name)
    }
    let macSpeakers = device("MacBook Pro Speakers", kAudioDeviceTransportTypeBuiltIn), macMic = device("MacBook Pro Microphone", kAudioDeviceTransportTypeBuiltIn)
    let airpods = device("AirPods", kAudioDeviceTransportTypeBluetooth), webcam = device("Logitech Webcam C925e", kAudioDeviceTransportTypeUSB)
    let monitor = device("HP 24mh", kAudioDeviceTransportTypeHDMI), jack = device("External Headphones", kAudioDeviceTransportTypeBuiltIn)
    // Squeals: room speakers + a room microphone.
    #expect(SoundTester.liveWouldSqueal(input: macMic, output: macSpeakers))
    #expect(SoundTester.liveWouldSqueal(input: webcam, output: monitor))
    #expect(SoundTester.liveWouldSqueal(input: nil, output: macSpeakers))
    // Fine: headphones with any mic, or a headset's mic with room speakers.
    #expect(!SoundTester.liveWouldSqueal(input: macMic, output: airpods))
    #expect(!SoundTester.liveWouldSqueal(input: macMic, output: jack))
    #expect(!SoundTester.liveWouldSqueal(input: airpods, output: macSpeakers))
    #expect(!SoundTester.liveWouldSqueal(input: webcam, output: device("DS100 Audio", kAudioDeviceTransportTypeUSB)))
}

@Test func deniedPermissionsAreAskedAgainNextScan() async {
    UserDefaults.standard.removeObject(forKey: "permissionsDenied")
    Permissions.noteDenied(.appData)
    Permissions.noteDenied(.microphone)
    #expect(Set(UserDefaults.standard.stringArray(forKey: "permissionsDenied") ?? []) == ["SystemPolicyAppData", "Microphone"])
    await Permissions.askAgainForDenied()   // clears Netfix's "no" (no bundle in tests, so tccutil isn't run)
    #expect(UserDefaults.standard.stringArray(forKey: "permissionsDenied") == nil)
    #expect(LocalNetworkAccess.skippedReason.hasPrefix("Skipped:"))
}

@Test func batteryAndSleep() {
    let assertions = """
    Listed by owning process:
       pid 48369(zoom.us): [0x000048d300058c52] 00:14:16 NoDisplaySleepAssertion named: "Describe Activity Type"
       pid 450(coreaudiod): [0x000048d400018ced] 02:14:16 PreventUserIdleSystemSleep named: "com.apple.audio.output.context.preventuseridlesleep"
    \tCreated for PID: 48369.
       pid 358(powerd): [0x0000201e0001a1c5] 03:07:58 PreventUserIdleSystemSleep named: "Powerd - Prevent sleep while display is on"
    """
    let blockers = Power.parseAssertions(assertions)
    #expect(blockers.count == 3)
    #expect(blockers[1] == Power.Blocker(pid: 450, process: "coreaudiod", kind: "PreventUserIdleSystemSleep", seconds: 8056, forPID: 48369))

    #expect(Power.parseBattery(" -InternalBattery-0 (id=23461987)\t100%; charged; 0:00 remaining present: true\nNow drawing from 'AC Power'")
            == Power.Battery(percent: 100, onPower: true, paused: false))
    #expect(Power.parseBattery("Now drawing from 'AC Power'\n -InternalBattery-0 (id=1)\t80%; AC attached; not charging present: true")?.paused == true)
    #expect(Power.parseCondition("      Condition: Service Recommended\n") == "Service Recommended")

    let log = """
    2026-11-02 23:00:00 -0800 Sleep               \tEntering Sleep state due to 'Clamshell Sleep' Using Batt (Charge:80%) 100 secs
    2026-11-03 01:04:00 -0800 DarkWake            \tDarkWake from Deep Idle [CDNP] : due to rtc/Maintenance Using BATT (Charge:75%) 41 secs
    2026-11-03 03:04:00 -0800 DarkWake            \tDarkWake from Deep Idle [CDNP] : due to wifibt Using BATT (Charge:70%) 45 secs
    2026-11-03 08:00:00 -0800 Wake                \tWake from Deep Idle [CDNVA] : due to lid Using BATT (Charge:60%)
    """
    let sleep = Power.lastSleepOnBattery(log)
    #expect(sleep?.drop == 20 && sleep?.darkWakes == 2 && sleep?.hours == 9)

    let battery = Power.Battery(percent: 60, onPower: false, paused: false, condition: "Normal")
    let drained = Power.evaluate(battery: battery, awake: [], sleep: sleep).issues.first
    #expect(drained?.title == "Your battery drained 20% while your Mac was asleep" && drained?.fixes == [.open(.batterySettings)])
    let awake = Power.evaluate(battery: battery, awake: [("VLC", "org.videolan.vlc", 7200)], sleep: nil).issues.first
    #expect(awake?.title == "VLC is keeping your Mac awake")
    #expect(Power.evaluate(battery: battery, awake: [("VLC", nil, 1200)], sleep: nil).issues.isEmpty)   // 20 minutes is fine
    #expect(Power.evaluate(battery: Power.Battery(percent: 80, onPower: true, paused: true, condition: "Normal"), awake: [], sleep: nil)
            .healthy.first?.detail == "80%, charging paused to protect the battery (normal)")
    #expect(Power.evaluate(battery: Power.Battery(percent: 90, onPower: true, paused: false, condition: "Service Recommended"), awake: [], sleep: nil)
            .issues.first?.id == "batteryService")
}

@Test func printersPausedAndStuck() {
    let printers = Printers.parsePrinters("""
    printer Home_-_Study_-_Brother_HL is idle.  enabled since Fri Jul 10 14:36:06 2026
    printer Den_-_Laser disabled since Mon Nov  3 09:00:00 2026 -
    """)
    #expect(printers.map(\.paused) == [false, true])
    #expect(printers.first?.name == "Home - Study - Brother HL")
    #expect(Printers.parseHosts("device for Home_-_1st_Floor: ipp://192.168.1.60/ipp\n")["Home_-_1st_Floor"]?.host == "192.168.1.60")
    let jobs = Printers.parseJobs("Home_-_Study_-_Brother_HL-42  pat  1024  Mon Nov  3 09:00:00 2026\n")
    #expect(jobs.first?.queue == "Home_-_Study_-_Brother_HL")

    let now = jobs.first!.date.addingTimeInterval(20 * 60)
    let result = Printers.evaluate(printers, jobs: jobs, unreachable: [printers[0].queue], now: now).issues
    #expect(result.map(\.id) == ["printerStuck-Home_-_Study_-_Brother_HL", "printerPaused-Den_-_Laser"])
    #expect(result[0].explanation.contains("can't reach this printer") && result[0].fixes.first == .clearPrintQueue(queue: printers[0].queue, name: printers[0].name))
    #expect(result[1].fixes == [.resumePrinter(queue: "Den_-_Laser", name: "Den - Laser")])
    #expect(Printers.evaluate([printers[0]], jobs: [], unreachable: [], now: now).healthy.first?.detail == "1 printer, nothing stuck")
    #expect(Printers.isQueueName("Home_-_1st_Floor") && !Printers.isQueueName("a; rm -rf /"))
}

@Test func printerListShowsWhichAnswer() {
    let printers = Printers.parsePrinters("""
    printer Home_-_1st is idle.  enabled since Fri Jul 10 14:36:06 2026
    	Description: Home - Study
    printer Attic_-_11th is idle.  enabled since Mon Jun 29 10:03:29 2026
    	Description: Attic - Upstairs
    printer Den_-_Copy is idle.  enabled since Mon Jun 29 10:03:29 2026
    """)
    #expect(printers.map(\.name) == ["Home - Study", "Attic - Upstairs", "Den - Copy"])
    let all = Set(printers.map(\.queue))
    // At home: Home answers; Attic and Den don't. Den answered here before, so it's probably down.
    let result = Printers.evaluate(printers, jobs: [], unreachable: ["Attic_-_11th", "Den_-_Copy"], checked: all, usual: ["Den_-_Copy", "Home_-_1st"], now: Date())
    #expect(result.list.map(\.state) == [.notAnswering(usual: true), .ready, .notAnswering(usual: false)])
    #expect(result.issues.map(\.title) == ["Den - Copy isn't answering"])
    #expect(result.issues.first?.steps.last == Support.stillNotWorking)
    // Away from home: nothing is "down", just listed.
    let away = Printers.evaluate(printers, jobs: [], unreachable: all, checked: all, usual: [], now: Date())
    #expect(away.issues.isEmpty && away.healthy.first?.detail == "None answering from here (3 in other places)")
    #expect(Printers.evaluate(printers, jobs: [], unreachable: ["Attic_-_11th"], checked: all, usual: [], now: Date()).healthy.first?.detail
            == "2 ready, 1 not on this network")
}

@Test func printerDeviceURIsGiveHostAndPort() {
    #expect(Printers.endpoint(uri: "ipp://192.168.4.10/ipp") == .init(host: "192.168.4.10", port: 631))
    #expect(Printers.endpoint(uri: "ipps://printer.example.lan/ipp/print") == .init(host: "printer.example.lan", port: 631))
    #expect(Printers.endpoint(uri: "socket://192.168.1.60") == .init(host: "192.168.1.60", port: 9100))
    #expect(Printers.endpoint(uri: "lpd://192.168.1.61/queue") == .init(host: "192.168.1.61", port: 515))
    #expect(Printers.endpoint(uri: "ipp://10.0.0.5:8631/ipp") == .init(host: "10.0.0.5", port: 8631))
    #expect(Printers.endpoint(uri: "socket://10.0.0.6:9101") == .init(host: "10.0.0.6", port: 9101))
    #expect(Printers.endpoint(uri: "dnssd://Brother%20HL._ipp._tcp.local./?uuid=abc") == nil)
    #expect(Printers.endpoint(uri: "usb://Brother/HL-L2350DW?serial=X123") == nil)
    let hosts = Printers.parseHosts("""
    device for Den: ipp://192.168.4.10/ipp
    device for Raw: socket://192.168.4.20
    device for Bonjour: dnssd://Brother._ipp._tcp.local./
    device for Desk: usb://Brother/HL?serial=1
    """)
    #expect(hosts == ["Den": .init(host: "192.168.4.10", port: 631), "Raw": .init(host: "192.168.4.20", port: 9100)])
    // Not checked, rather than guessed: no host means not probed, so the list says "not checked".
    let printers = Printers.parsePrinters("printer Bonjour is idle.  enabled since Fri Jul 10 14:36:06 2026\n")
    #expect(Printers.statuses(printers, jobs: [], unreachable: [], checked: [], usual: []).map(\.state) == [.notChecked])
}

@Test func refusedPrinterIsNotReachable() {
    // A firewall can refuse for the printer, so refused isn't an answer.
    #expect(Printers.reachable(.open(ms: 4)))
    #expect(!Printers.reachable(.refused))
    #expect(!Printers.reachable(.timedOut))
    #expect(!Printers.reachable(.failed("no route")))
    #expect(TCPProbe.Outcome.refused.answered)  // other callers keep "refused = the host answered"
}

@Test func onlyPrintersOnThisNetworkCanBeDown() {
    // A /22 network: the first two are on it, the third isn't.
    #expect(Printers.onSameNetwork("192.168.4.10", ip: "192.168.4.120", netmask: "0xfffffc00"))
    #expect(Printers.onSameNetwork("192.168.7.200", ip: "192.168.4.120", netmask: "255.255.252.0"))
    #expect(!Printers.onSameNetwork("192.168.20.10", ip: "192.168.4.120", netmask: "0xfffffc00"))
    #expect(!Printers.onSameNetwork("printer.local", ip: "192.168.4.120", netmask: "0xfffffc00"))
}

@Test func storageNamesSnapshotsAndSwap() {
    let low: (free: Int64, total: Int64) = (8_000_000_000, 500_000_000_000)
    let issue = MacHealth.storageIssue(low, snapshots: 3, swap: 9_000_000_000)
    #expect(issue?.fixes.first == .removeSnapshots && !Fix.removeSnapshots.needsAdmin && Fix.removeSnapshots.confirmation != nil)
    #expect(issue?.steps.last?.hasPrefix("Restart your Mac.") == true)
    #expect(MacHealth.storageIssue(low)?.fixes == [.open(.storageSettings)])
    #expect(MacHealth.parseSnapshots("Snapshots for disk /:\ncom.apple.TimeMachine.2026-11-03-080000.local\ncom.apple.TimeMachine.2026-11-03-090000.local\n") == 2)
    #expect(MacHealth.parseSwap("total = 4096.00M  used = 2820.25M  free = 1275.75M  (encrypted)") == Int64(2820.25 * 1_048_576))
}

@Test func busyMacAnswers() {
    #expect(MacHealth.owner(forPath: "/System/Library/Frameworks/CoreSpotlight.framework/corespotlightd").name == "Spotlight")
    #expect(MacHealth.owner(forPath: "/System/Library/CoreServices/WallpaperAgent.app/Contents/MacOS/WallpaperAgent").name != "")
    #expect(MacHealth.owner(forPath: "/usr/libexec/backgroundshortcutrunner").name == "Shortcuts")
    #expect(MacHealth.serviceFixes["Screen drawing"]?.fix == .open(.accessibilityDisplay))

    #expect(MacHealth.electronIsAffected("35.1.0") && MacHealth.electronIsAffected("37.5.9") && MacHealth.electronIsAffected("38.1.0"))
    #expect(!MacHealth.electronIsAffected("36.9.2") && !MacHealth.electronIsAffected("38.2.0") && !MacHealth.electronIsAffected("44.3.0"))

    #expect(MacHealth.longUptimeIssue(days: 3, windowServerKB: 2_000_000)?.title == "A restart would speed your Mac up")
    #expect(MacHealth.longUptimeIssue(days: 1, windowServerKB: 2_000_000) == nil)
    #expect(MacHealth.longUptimeIssue(days: 5, windowServerKB: 200_000) == nil)
}

/// Live, changes this Mac (then puts it back): runs the snapshot, printer and microphone fixes for real.
/// NETFIX_LIVE_FIXES=1 NETFIX_TEST_PRINTER=<queue> ./macOS/scripts/test.sh --filter liveFixes
@Test(.enabled(if: ProcessInfo.processInfo.environment["NETFIX_LIVE_FIXES"] == "1")) @MainActor
func liveFixes() async {
    // Remove Time Machine snapshots: make one, remove it with the fix.
    _ = await Shell.run("/usr/bin/tmutil", ["localsnapshot"], timeout: 60)
    let before = MacHealth.parseSnapshots(await Shell.run("/usr/bin/tmutil", ["listlocalsnapshots", "/"]).text)
    print("SNAPSHOTS before:", before, "fix:", await FixRunner.perform(.removeSnapshots),
          "after:", MacHealth.parseSnapshots(await Shell.run("/usr/bin/tmutil", ["listlocalsnapshots", "/"]).text))

    // Printer: pause it, queue a tiny job while paused (so nothing prints), then the two fixes.
    if let queue = ProcessInfo.processInfo.environment["NETFIX_TEST_PRINTER"], Printers.isQueueName(queue) {
        let name = queue.replacingOccurrences(of: "_", with: " ")
        guard await Shell.run("/usr/sbin/cupsdisable", [queue]).succeeded,
              Printers.parsePrinters(await Shell.run("/usr/bin/lpstat", ["-p", queue]).text).first?.paused == true else {
            print("PRINTER could not pause \(queue); skipped (nothing sent)"); return
        }
        let paused = await Printers.check()
        print("PRINTER check while paused:", paused.issues.map(\.title))
        _ = await Shell.run("/usr/bin/lp", ["-d", queue, "-t", "Netfix test (cancelled before printing)", "/dev/null"])
        print("PRINTER jobs queued:", Printers.parseJobs(await Shell.run("/usr/bin/lpstat", ["-o", queue]).text).count)
        print("PRINTER clear:", await FixRunner.perform(.clearPrintQueue(queue: queue, name: name)),
              "jobs left:", Printers.parseJobs(await Shell.run("/usr/bin/lpstat", ["-o", queue]).text).count)
        print("PRINTER resume:", await FixRunner.perform(.resumePrinter(queue: queue, name: name)),
              "paused now:", Printers.parsePrinters(await Shell.run("/usr/bin/lpstat", ["-p", queue]).text).first?.paused as Any)
    }

    // Use Mac microphone, then put the old microphone and call picks back.
    let oldMic = Calls.defaultDevice(input: true)
    let oldPicks = CallPicks.load()
    print("MIC before:", oldMic?.name as Any, "fix:", await FixRunner.perform(.useMacMicrophone),
          "now:", Calls.defaultDevice(input: true)?.name as Any, "pick:", CallPicks.load().microphone?.name as Any)
    if let oldMic, let device = Calls.devices(input: true).first(where: { $0.uid == oldMic.uid }) { _ = Calls.makeDefaultInput(device) }
    oldPicks.save()
    print("MIC restored:", Calls.defaultDevice(input: true)?.name as Any, "pick:", CallPicks.load().microphone?.name as Any)
}

@Test func additionalInformationLists() {
    // Monitors
    let laptop = Displays.Screen(name: "Built-in Retina Display", builtIn: true, width: 3024, height: 1964, hertz: 120)
    let hp = Displays.Screen(name: "HP 24mh (1)", viaDock: true, width: 1920, height: 1080, hertz: 75)
    var asleep = Displays.Screen(name: "DELL U2720Q", width: 3840, height: 2160, hertz: 60)
    asleep.drawn = false
    let monitors = Inventory.monitorItems([laptop, hp, asleep])
    #expect(monitors.map(\.detail) == ["Built in · 3024 × 1964 at 120 Hz", "Through your dock · 1920 × 1080 at 75 Hz",
                                       "Plugged into your Mac · 3840 × 2160 at 60 Hz · asleep"])
    #expect(monitors.map(\.ok) == [true, true, false])

    // Dock and USB: the dock, what's in it, then things plugged straight into the Mac.
    let nodes = Dock.parseUSBTree("""
    +-o AppleT8122USBXHCI@00000000  <class AppleT8122USBXHCI, id 0x1>
      +-o Example DS100@00200000  <class IOUSBHostDevice, id 0x2>
      | |   "UsbLinkSpeed" = 10000000000
      | |   "idVendor" = 1149
      | +-o Example DS100@00210000  <class IOUSBHostDevice, id 0x3>
      |     "idVendor" = 6121
      | +-o Logitech Webcam C925e@00220000  <class IOUSBHostDevice, id 0x4>
      +-o SanDisk 3.2Gen1@01200000  <class IOUSBHostDevice, id 0x5>
            "UsbLinkSpeed" = 5000000000
    """)
    let usb = Inventory.dockItems(Dock.find(in: nodes), nodes: nodes)
    #expect(usb.map(\.name) == ["Example DS100", "Logitech Webcam C925e", "SanDisk 3.2Gen1"])
    #expect(usb.first?.detail == "Connected at 10 Gb/s" && usb.last?.detail == "Plugged into your Mac (5 Gb/s)")

    // Printers
    #expect(Inventory.printerItems([Printers.Status(queue: "a", name: "Den - Laser", state: .ready),
                                    Printers.Status(queue: "b", name: "Attic - 11th", state: .notAnswering(usual: false))]).map(\.detail)
            == ["Ready", "Not on this network"])

    // Wi‑Fi: the name only when macOS shares it.
    #expect(Inventory.wifiItem(powerOn: true, joined: true, name: nil, rssi: -61, rate: 720).detail == "Connected · signal strong (-61 dBm) · 720 Mbps link")
    #expect(Inventory.wifiItem(powerOn: true, joined: true, name: "Home", rssi: -78, rate: 0).name == "Wi‑Fi “Home”")
    #expect(Inventory.wifiItem(powerOn: false, joined: false, name: nil, rssi: 0, rate: 0).detail == "Off")

    // Wired: real ports only (no "media: none" virtual adapters, no Thunderbolt bridge).
    let interfaces = [InterfaceInfo(name: "en5", flags: ["UP", "RUNNING"], status: "inactive", media: "autoselect (none)"),
                      InterfaceInfo(name: "en3", flags: ["UP"], status: "inactive", media: "none"),
                      InterfaceInfo(name: "en7", flags: ["UP", "RUNNING"], ipv4: ["192.168.4.50"], status: "active", media: "autoselect (1000baseT <full-duplex>)")]
    let wired = Inventory.wiredItems(ports: ["en5": "Example DS100", "en3": "Ethernet Adapter (en3)", "en7": "USB 10/100/1000 LAN", "bridge0": "Thunderbolt Bridge"],
                                     interfaces: interfaces)
    #expect(wired.map(\.detail) == ["No cable plugged in", "Connected · 1 Gb/s · 192.168.4.50"])

    // VPN and Bluetooth
    #expect(Inventory.vpnItems([VPNService(id: "1", name: "Example VPN", status: .disconnected)]).first?.detail == "Off")
    let bt = Inventory.bluetoothItems(Bluetooth.State(on: true, devices: [Bluetooth.Device(name: "MX Master 3", kind: "Mouse"),
                                                                          Bluetooth.Device(name: "AirPods", kind: "Headphones", connected: true, battery: 72)]))
    #expect(bt.map(\.name) == ["AirPods", "MX Master 3"] && bt.first?.detail == "Connected · battery 72%")
}

// MARK: - CCNA checks: VPN over the local network, DHCP server, crowded Wi‑Fi channel

@Test func parsesNetstatRouteDestinations() {
    #expect(NetworkInfo.parseRouteDestination("default")! == (0, 0))
    #expect(NetworkInfo.parseRouteDestination("10/24")! == (0x0A00_0000, 24))
    #expect(NetworkInfo.parseRouteDestination("192.168.1")! == (0xC0A8_0100, 24))
    #expect(NetworkInfo.parseRouteDestination("169.254")! == (0xA9FE_0000, 16))
    #expect(NetworkInfo.parseRouteDestination("10.0.0.1")! == (0x0A00_0001, 32))
    #expect(NetworkInfo.parseRouteDestination("Destination") == nil)
}

@Test func findsVPNRoutesOverTheLocalNetwork() {
    let netstat = """
    Routing tables

    Internet:
    Destination        Gateway            Flags               Netif Expire
    default            link#22            UCSg                utun4
    0/1                link#22            UCSg                utun4
    192.168.1          link#22            UCS                 utun4
    192.168.1          link#11            UCS                 en0      !
    192.168.1.1        40:f:c1:0:0:33   UHLWIir             en0   1194
    203.0.113.9        192.168.1.1        UGHS                en0
    203.0.113.9/32     link#22            UCS                 utun4
    10/8               link#22            UCS                 utun4
    """
    let routes = NetworkInfo.parseRoutes(netstat)
    #expect(routes.count == 8)
    let overlap = NetworkInfo.tunnelRoutesOverLAN(lanIP: "192.168.1.20", lanMask: "0xffffff00", routes: routes)
    #expect(overlap.map(\.cidr) == ["192.168.1.0/24"])   // not default, 0/1, the VPN server or 10/8

    let check = NetworkCheck()
    let finding = check.vpnOverlapFinding(lanIP: "192.168.1.20", lanMask: "0xffffff00", lanInterface: "en0", routes: routes,
                                          vpnFixes: [.disconnectVPN(serviceID: "A", name: "Work VPN")])
    #expect(finding?.code == .vpnLocalOverlap && finding?.status == .warning && finding?.fixes.count == 1)
    // A VPN that only routes other networks leaves the home network alone.
    #expect(check.vpnOverlapFinding(lanIP: "10.20.0.5", lanMask: "0xffffff00", lanInterface: "en0",
                                    routes: NetworkInfo.parseRoutes("10/8  link#22  UCS  utun4"), vpnFixes: []) == nil)
    // …unless it is as specific as the home network's own range.
    #expect(check.vpnOverlapFinding(lanIP: "10.20.0.5", lanMask: "255.255.255.0", lanInterface: "en0",
                                    routes: NetworkInfo.parseRoutes("10.20/16  link#22  UCS  utun4"), vpnFixes: []) == nil)
    #expect(check.vpnOverlapFinding(lanIP: "10.20.0.5", lanMask: "255.255.0.0", lanInterface: "en0",
                                    routes: NetworkInfo.parseRoutes("10.20/16  link#22  UCS  utun4"), vpnFixes: []) != nil)
}

@Test func readsTheDHCPServerAndFlagsASecondRouter() {
    let packet = """
    op = BOOTREPLY
    ciaddr = 10.0.0.188
    server_identifier (ip): 10.0.0.1
    subnet_mask (ip): 255.255.255.0
    router (ip_mult): {10.0.0.1}
    """
    #expect(NetworkInfo.parseDHCPLease(packet) == DHCPLease(server: "10.0.0.1", routers: ["10.0.0.1"]))
    #expect(NetworkInfo.parseDHCPLease("") == nil)

    let check = NetworkCheck()
    func status(server: String) -> CheckStatus {
        check.dhcpServerFinding(DHCPLease(server: server, routers: ["10.0.0.1"]), ip: "10.0.0.188", netmask: "0xffffff00", gateway: "10.0.0.1").status
    }
    #expect(status(server: "10.0.0.1") == .pass)          // the router
    #expect(status(server: "172.16.5.10") == .info)       // a server through a relay
    #expect(status(server: "10.0.0.77") == .warning)      // another device on this network
    #expect(check.dhcpServerFinding(DHCPLease(server: "10.0.0.77"), ip: "10.0.0.188", netmask: nil, gateway: "10.0.0.1").code == nil)
}

@Test func crowdedWiFiChannel() {
    let check = PhysicalCheck()
    let own = WiFiNeighbor(channel: 6, band: .ghz2, rssi: -50)
    let five = (0..<5).map { WiFiNeighbor(channel: [4, 6, 8, 6, 9][$0], band: .ghz2, rssi: -70) }
    let crowded = check.channelFinding(channel: 6, band: .ghz2, widthMHz: 20, rssi: -52, neighbors: [own] + five)
    #expect(crowded.status == .warning && crowded.code == .crowdedChannel2GHz)
    #expect(crowded.detail.contains("5 other network(s)"))
    // Channels 1 and 11 don't overlap channel 6; weak and other-band networks don't compete.
    let quiet = check.channelFinding(channel: 6, band: .ghz2, widthMHz: 20, rssi: -52, neighbors: [own,
        WiFiNeighbor(channel: 1, band: .ghz2, rssi: -60), WiFiNeighbor(channel: 11, band: .ghz2, rssi: -60),
        WiFiNeighbor(channel: 6, band: .ghz2, rssi: -85), WiFiNeighbor(channel: 6, band: .ghz5, rssi: -60)])
    #expect(quiet.status == .pass && quiet.detail.contains("0 other network(s)"))
    // 5 GHz: only the same channel counts.
    let fiveGHz = (0..<4).map { _ in WiFiNeighbor(channel: 36, band: .ghz5, rssi: -65) }
    #expect(check.channelFinding(channel: 36, band: .ghz5, widthMHz: 80, rssi: -40, neighbors: fiveGHz).code == .crowdedChannel)
    #expect(check.channelFinding(channel: 40, band: .ghz5, widthMHz: 80, rssi: -40, neighbors: fiveGHz).status == .pass)
}

@Test func crowdedChannelReplacesInterference() {
    let result = NetworkAdvisor.evaluate([LayerReport(layer: .physical, findings: [
        Finding("Wi‑Fi interference", .warning, "SNR 15", code: .interference),
        Finding("Wi‑Fi channel", .warning, "Crowded", code: .crowdedChannel2GHz)])], interface: "en0")
    #expect(result.issues.map(\.id) == [IssueCode.crowdedChannel2GHz.rawValue])
}

// MARK: - Live re-check

@Test func recheckMovesGoneProblemsToFixed() async {
    func issue(_ id: String) -> Netfix.Issue { Netfix.Issue(id: id, severity: .problem, topic: .connection, title: id, explanation: "") }
    let old = CheckupResult(issues: [issue("noLink"), issue("speakersOff")], healthy: [], blocked: [])
    let fresh = CheckupResult(issues: [issue("speakersOff"), issue("noInternet")], healthy: [], blocked: [])
    let fixed = await AppState.resolved(old: old, fresh: fresh, already: [issue("lowStorage")])
    #expect(fixed.map(\.id) == ["lowStorage", "noLink"])
    // A problem that comes back leaves the "Fixed" list.
    let back = CheckupResult(issues: [issue("noLink")], healthy: [], blocked: [])
    #expect(await AppState.resolved(old: fresh, fresh: back, already: fixed).map(\.id) == ["lowStorage", "speakersOff", "noInternet"])
}

// MARK: - Test bench gaps (Nov 2026): hosts file, proxy, old VPN routes

@Test func findsWellKnownSitesBlockedInTheHostsFile() {
    let hosts = """
    127.0.0.1	localhost
    255.255.255.255	broadcasthost
    ::1             localhost
    0.0.0.0 www.apple.com   # left by old software
    127.0.0.1 zoom.us us02web.zoom.us
    0.0.0.0 ads.tracker.net
    # 0.0.0.0 www.google.com
    10.0.0.5 intranet.example.com
    192.168.1.9 myapp.test
    """
    // Blocks of work sites count; ad blocks, comments, redirects and local names don't.
    #expect(SystemChecks.blockedSites(hosts: hosts) == ["www.apple.com", "zoom.us", "us02web.zoom.us"])
    #expect(SystemChecks.blockedSites(hosts: "127.0.0.1 localhost\n::1 localhost").isEmpty)

    let finding = TransportCheck.hostsFinding(["www.apple.com"])
    #expect(finding.code == .hostsFileBlocks && finding.status == .fail)
    #expect(finding.fixes == [.unblockSites(names: ["www.apple.com"])])
    #expect(TransportCheck.hostsFinding([]).status == .pass)
}

@Test func hostsUnblockCommandCommentsOutOnlyThoseNames() {
    let command = FixRunner.hostsUnblockCommand(["www.apple.com"])!
    #expect(command.contains("/usr/bin/sed -i '' -E -e 's/^([^#].*[[:space:]]www\\.apple\\.com([[:space:]].*)?)$/# Turned off by Netfix: \\1/' /etc/hosts"))
    #expect(command.hasSuffix("killall -HUP mDNSResponder"))
    #expect(FixRunner.hostsUnblockCommand(["evil.com; rm -rf /"]) == nil)
    #expect(FixRunner.hostsUnblockCommand([]) == nil)
}

@Test func parsesTypedInDNSServers() {
    #expect(NetworkInfo.parseDNSList("There aren't any DNS Servers set on Wi-Fi.").isEmpty)
    #expect(NetworkInfo.parseDNSList("192.0.2.53\n2001:db8::1\n") == ["192.0.2.53", "2001:db8::1"])
}

@Test func proxyIsReadFromSettingsAndOnlyReported() {
    let set = SystemChecks.parseProxySettings("""
    <dictionary> {
      HTTPSEnable : 1
      HTTPSPort : 3128
      HTTPSProxy : proxy.example.com
      ProxyAutoConfigEnable : 1
      ProxyAutoConfigURLString : http://wpad.example.com/proxy.pac
    }
    """)
    let findings = TransportCheck.proxyFindings(set)
    #expect(findings.allSatisfy { $0.status == .info && $0.code == nil && $0.fixes.isEmpty })
    #expect(findings.contains { $0.detail == "Websites go through proxy.example.com:3128" })
    #expect(findings.contains { $0.detail == "Proxy settings come from http://wpad.example.com/proxy.pac" })
    #expect(TransportCheck.proxyFindings(SystemChecks.parseProxySettings("<dictionary> {\n}")).map(\.detail) == ["None set"])
}

@Test func findsRoutesLeftByAVPN() {
    let netstat = """
    Destination        Gateway            Flags               Netif Expire
    default            10.0.0.1           UGScg                 en0
    0/1                10.0.0.250         UGSc                  en0
    10/24              link#11            UCS                   en0      !
    128.0/1            10.0.0.250         UGSc                  en0
    203.0.113.9        10.0.0.1           UGHS                  en0
    """
    let routes = NetworkInfo.parseRoutes(netstat)
    #expect(NetworkInfo.leftoverVPNRoutes(routes, router: "10.0.0.1").map(\.cidr) == ["0.0.0.0/1", "128.0.0.0/1"])
    // A VPN that's on routes 0/1 through its tunnel: not leftovers.
    let live = NetworkInfo.parseRoutes("0/1                link#22            UCSg                utun4\n")
    #expect(NetworkInfo.leftoverVPNRoutes(live, router: "10.0.0.1").isEmpty)

    let issue = NetworkAdvisor.evaluate([report(.network, [
        Finding("Old VPN routes", .fail, "x", code: .vpnLeftoverRoutes, fixes: [.removeLeftoverRoutes(routes: ["0.0.0.0/1", "128.0.0.0/1"])]),
    ]), report(.transport, [Finding("Local DNS server", .fail, "x", code: .localDNSDown)])], interface: "en0").issues
    #expect(issue.map(\.id) == ["vpnLeftoverRoutes"])   // the lower layer explains the failures above it
    #expect(issue.first?.fixes.first?.label == "Clear old VPN settings")
}

@Test func networkLookupServersAreNotTheRouter() {
    // The router itself serves DNS: restarting it may help.
    #expect(TransportCheck.localDNSDownFinding(detail: "x", servers: ["192.168.1.1"], gateway: "192.168.1.1").code == .localDNSDown)
    // A network's own DNS servers: only the network's owner can fix them, so no router or Wi‑Fi restart.
    let other = TransportCheck.localDNSDownFinding(detail: "x", servers: ["10.0.0.53", "10.0.0.54"], gateway: "10.0.0.1")
    #expect(other.code == .networkDNSDown)
    let issue = NetworkAdvisor.plainIssue(for: .networkDNSDown, interface: "en0")
    #expect(issue.fixes.isEmpty && !issue.steps.contains { $0.contains("router") })
}

// MARK: - Sign-in problems scan

@Test func findsTheBrowsersInUse() {
    let used = SignIns.inUse(defaultID: "com.google.Chrome", running: ["com.apple.Safari", "com.apple.finder", "com.google.Chrome"])
    #expect(used.map(\.name) == ["Google Chrome", "Safari"])   // default first, each once, only browsers
    #expect(SignIns.inUse(defaultID: nil, running: []).isEmpty)
    // Safari can't be cleared by another app; Chrome-style browsers and Firefox can.
    #expect(SignIns.table(.safari) == nil)
    #expect(SignIns.table(.chromium(folder: "x"))! == ("cookies", "host_key"))
    #expect(SignIns.table(.firefox)! == ("moz_cookies", "host"))
}

@Test func matchesOnlySignInSites() {
    #expect(SignIns.signInSite(forHost: ".okta.com") == "okta.com")
    #expect(SignIns.signInSite(forHost: "example.okta.com") == "okta.com")
    #expect(SignIns.signInSite(forHost: "login.microsoftonline.com") == "microsoftonline.com")
    #expect(SignIns.signInSite(forHost: "notokta.com") == nil)
    #expect(SignIns.signInSite(forHost: "accounts.google.com") == nil)   // Chrome signs back in there by itself
    #expect(SignIns.sites(fromHosts: "accounts.google.com\n.okta.com\nx.okta.com\nlogin.microsoftonline.com\n") == ["okta.com", "microsoftonline.com"])
    #expect(SignIns.names(["okta.com", "oktapreview.com", "microsoftonline.com"]) == ["Okta", "Microsoft"])
    #expect(SignIns.whereClause(column: "host", sites: ["okta.com", "bad'site"]) == "host = 'okta.com' OR host LIKE '%.okta.com'")
}

@Test func findsEveryProfilesCookies() throws {
    let support = FileManager.default.temporaryDirectory.appendingPathComponent("netfix-signin-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: support) }
    for path in ["Google/Chrome/Default/Cookies", "Google/Chrome/Profile 2/Network/Cookies", "Google/Chrome/Guest Profile/Cookies",
                 "Firefox/Profiles/abc.default/cookies.sqlite"] {
        let url = support.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: Data())
    }
    let chrome = SignIns.known.first { $0.name == "Google Chrome" }!
    #expect(SignIns.cookieFiles(chrome, support: support).map { $0.path.replacingOccurrences(of: support.path + "/", with: "") }
            == ["Google/Chrome/Default/Cookies", "Google/Chrome/Profile 2/Network/Cookies"])
    let firefox = SignIns.known.first { $0.name == "Firefox" }!
    #expect(SignIns.cookieFiles(firefox, support: support).count == 1)
    #expect(SignIns.cookieFiles(SignIns.known.first { $0.name == "Safari" }!, support: support).isEmpty)
}

@Test func clearsOnlySignInCookies() async throws {
    let db = FileManager.default.temporaryDirectory.appendingPathComponent("netfix-cookies-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: db) }
    let setup = "CREATE TABLE cookies(host_key TEXT, name TEXT); INSERT INTO cookies VALUES ('.okta.com','sid'),('example.okta.com','dt'),('accounts.google.com','LSID'),('mail.google.com','x'),('notokta.com','y'),('www.apple.com','z');"
    #expect(await Shell.run("/usr/bin/sqlite3", [db.path, setup]).succeeded)
    #expect(await SignIns.savedSignIns(in: db) == ["okta.com"])
    #expect(await Shell.run("/usr/bin/sqlite3", [db.path, SignIns.deleteSQL(("cookies", "host_key"))]).succeeded)
    #expect(await SignIns.savedSignIns(in: db).isEmpty)
    let left = await Shell.run("/usr/bin/sqlite3", [db.path, "SELECT host_key FROM cookies ORDER BY host_key;"]).text
    #expect(left.split(separator: "\n") == ["accounts.google.com", "mail.google.com", "notokta.com", "www.apple.com"])
}

@Test func signInIssuesOfferTheRightHelp() {
    let chrome = SignIns.known.first { $0.name == "Google Chrome" }!
    let issue = SignIns.issue(chrome, sites: ["okta.com", "microsoftonline.com"])
    #expect(issue.title == "Google Chrome has saved sign-ins for Okta and Microsoft")
    #expect(issue.fixes == [.clearSignIns(bundleID: "com.google.Chrome", name: "Google Chrome")])
    #expect(issue.fixes.first?.label == "Clear old sign-ins")
    #expect(issue.fixes.first?.confirmation != nil && issue.fixes.first?.needsAdmin == false)
    #expect(SignIns.safariIssue.fixes.isEmpty && SignIns.safariIssue.steps.contains { $0.contains("Manage Website Data") })
}

// MARK: - Fix all, and checks added to Check My Device

@MainActor @Test func fixAllRunsEachProblemsFixOnce() {
    let issues = [
        Issue(id: "noGateway", severity: .problem, topic: .router, title: "Your Mac doesn't know the way to the internet", explanation: "",
              fixes: [.useAutomaticAddress(interface: "en0"), .open(.networkSettings)]),
        Issue(id: "noDNS", severity: .problem, topic: .websites, title: "Your Mac can't look up websites", explanation: "",
              fixes: [.useAutomaticAddress(interface: "en0"), .open(.networkSettings)]),    // same fix: once
        Issue(id: "proxy", severity: .problem, topic: .websites, title: "A proxy setting is stopping websites", explanation: "",
              fixes: [.open(.networkSettings)]),                                            // only opens settings: skipped
        Issue(id: "dock", severity: .warning, topic: .dock, title: "Did you unplug a monitor?", explanation: "",
              fixes: [.monitorsUnpluggedOnPurpose(dock: "d", monitors: 1, none: false)]),   // a question: skipped
        SignIns.issue(SignIns.known.first { $0.name == "Google Chrome" }!, sites: ["okta.com"]),
    ]
    let plan = AppState.fixAllPlan(issues)
    #expect(plan.map(\.fix) == [.useAutomaticAddress(interface: "en0"), .clearSignIns(bundleID: "com.google.Chrome", name: "Google Chrome")])
    #expect(plan.map(\.issueID) == ["noGateway", "signin-com.google.Chrome"])
    let summary = AppState.fixAllSummary(plan)
    #expect(summary.contains("• Fix network settings: Your Mac doesn't know the way to the internet"))
    #expect(summary.contains("• Clear old sign-ins: Google Chrome has saved sign-ins for Okta"))
    #expect(summary.contains("ask for your password") && summary.contains("browsers open again"))
    #expect(AppState.fixAllPlan([]).isEmpty)
}

@Test func extraChecksHaveWordingForTheList() {
    #expect(Preferences.ExtraCheck.allCases == [.clearBrowserData, .connectionTest])
    #expect(Preferences.ExtraCheck.allCases.allSatisfy { !$0.title.isEmpty && !$0.detail.isEmpty })
    #expect(Preferences.ExtraCheck(rawValue: "clearBrowserData") == .clearBrowserData)   // what's saved in UserDefaults
    #expect(Preferences.ExtraCheck.clearBrowserData.detail.contains("Signs you out"))     // says what it really does
    #expect(Preferences.ExtraCheck.clearBrowserData.beforeRunning?.hasPrefix("Save anything you're working on") == true)   // shown once ticked
    #expect(Preferences.ExtraCheck.connectionTest.beforeRunning == nil)
}

// MARK: - Clear cookies and cache (added check)

@Test func findsEachBrowsersCacheFolders() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("netfix-cache-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let caches = root.appendingPathComponent("Caches"), support = root.appendingPathComponent("Support")
    for path in ["Caches/Google/Chrome/Default/Cache", "Caches/Google/Chrome/Default/Code Cache", "Caches/Google/Chrome/Profile 2/Cache",
                 "Caches/Google/Chrome/System Profile/Cache", "Support/Google/Chrome/Default/Service Worker",
                 "Caches/Firefox/Profiles/abc.default/cache2"] {
        try FileManager.default.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: true)
    }
    let chrome = SignIns.known.first { $0.name == "Google Chrome" }!
    let folders = SignIns.cacheFolders(chrome, caches: caches, support: support).map { $0.path.replacingOccurrences(of: root.path + "/", with: "") }
    #expect(folders == ["Caches/Google/Chrome/Default/Cache", "Caches/Google/Chrome/Default/Code Cache",
                        "Caches/Google/Chrome/Profile 2/Cache", "Support/Google/Chrome/Default/Service Worker"])   // not "System Profile"
    #expect(SignIns.cacheFolders(SignIns.known.first { $0.name == "Firefox" }!, caches: caches, support: support).count == 1)
    #expect(SignIns.cacheFolders(SignIns.known.first { $0.name == "Safari" }!, caches: caches, support: support).isEmpty)
}

@MainActor @Test func freshStartCardGoesAwayOnceCleared() throws {
    let defaults = try #require(UserDefaults(suiteName: "netfix-test-fresh"))
    defer { defaults.removePersistentDomain(forName: "netfix-test-fresh") }
    #expect(SignIns.lastCleared("com.google.Chrome", defaults: defaults) == nil)
    let when = Date(timeIntervalSince1970: 1_800_000_000)
    SignIns.recordCleared("com.google.Chrome", at: when, defaults: defaults)
    #expect(SignIns.lastCleared("com.google.Chrome", defaults: defaults) == when)

    let chrome = SignIns.known.first { $0.name == "Google Chrome" }!
    let issue = SignIns.freshStartIssue(chrome)
    #expect(issue.fixes == [.clearBrowserData(bundleID: "com.google.Chrome", name: "Google Chrome")])
    #expect(issue.fixes.first?.label == "Clear cookies and cache")
    #expect(issue.fixes.first?.confirmation?.contains("signed out of websites") == true)
    #expect(issue.fixes.first?.confirmation?.hasPrefix("Save anything you're working on in Google Chrome first.") == true)
    #expect(issue.steps.first?.hasPrefix("Save anything") == true)
    #expect(issue.fixes.first?.runsInFixAll == true && issue.fixes.first?.needsAdmin == false)
    #expect(SignIns.safariFreshStartIssue.fixes.isEmpty)
    let summary = AppState.fixAllSummary([AppState.FixAllStep(fix: issue.fixes[0], issueID: issue.id, issueTitle: issue.title)])
    #expect(summary.contains("Save anything you're working on in your browser first"))
}

@Test func clearingAllCookiesEmptiesTheTable() async throws {
    let db = FileManager.default.temporaryDirectory.appendingPathComponent("netfix-allcookies-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: db) }
    #expect(await Shell.run("/usr/bin/sqlite3", [db.path, "CREATE TABLE cookies(host_key TEXT); INSERT INTO cookies VALUES ('.okta.com'),('www.apple.com');"]).succeeded)
    #expect(await Shell.run("/usr/bin/sqlite3", [db.path, "DELETE FROM cookies;"]).succeeded)
    #expect(await Shell.run("/usr/bin/sqlite3", [db.path, "SELECT count(*) FROM cookies;"]).text.trimmingCharacters(in: .whitespacesAndNewlines) == "0")
}

// MARK: - Fix problems automatically

@MainActor @Test func autoFixRunsOnlySafeFixesOutsideCallsAndNotOverAndOver() {
    func issue(_ id: String, _ fixes: [Fix]) -> Netfix.Issue {
        Netfix.Issue(id: id, severity: .problem, topic: .connection, title: id, explanation: "", fixes: fixes)
    }
    let issues = [
        issue("wifiOff", [.turnWiFiOn]),
        issue("wifiStuck", [.restartWiFi]),
        issue("muted", [.unmuteSpeakers]),                              // may be muted on purpose: waits
        issue("address", [.renewAddress(interface: "en0")]),            // needs a password: waits
        issue("hog", [.quitApp(name: "Zoom", bundleID: "us.zoom.xos")]),  // could lose work: waits
        issue("vpn", [.disconnectVPN(serviceID: "x", name: "VPN")]),    // often needed: waits
        issue("printer", [.resumePrinter(queue: "q", name: "Printer")]),
    ]
    let now = Date()
    #expect(AppState.autoFixPlan(issues, inCall: false, lastRun: [:], now: now).map(\.issueID) == ["wifiOff", "wifiStuck", "printer"])
    // During a call, nothing that drops the connection or switches sound.
    #expect(AppState.autoFixPlan(issues, inCall: true, lastRun: [:], now: now).map(\.issueID) == ["wifiOff", "printer"])
    // A fix that ran by itself a minute ago doesn't run again; after the cooldown it may.
    let ranRecently: [Fix: Date] = [.restartWiFi: now.addingTimeInterval(-60)]
    #expect(AppState.autoFixPlan(issues, inCall: false, lastRun: ranRecently, now: now).map(\.issueID) == ["wifiOff", "printer"])
    let ranLongAgo: [Fix: Date] = [.restartWiFi: now.addingTimeInterval(-AppState.autoFixCooldown)]
    #expect(AppState.autoFixPlan(issues, inCall: false, lastRun: ranLongAgo, now: now).count == 3)
    // Only fixes that ask nothing: no password, no confirmation, and real fixes (not settings or questions).
    let safe: [Fix] = [.turnWiFiOn, .restartWiFi, .turnBluetoothOn, .wakeScreens,
                       .resumePrinter(queue: "q", name: "P"), .useCallPicks(speaker: "S", microphone: nil)]
    #expect(safe.filter { !($0.runsAutomatically && !$0.needsAdmin && $0.confirmation == nil && $0.runsInFixAll) }.isEmpty)
    let waits: [Fix] = [.stopMirroring, .useMacMicrophone, .restartBluetooth, .restartDisplayLink, .open(.networkSettings)]
    #expect(waits.filter { $0.runsAutomatically }.isEmpty)
}

// MARK: - Dock power

@Test func dockPowerIsFlaggedFromItsSigns() {
    let weak = Dock.Info(name: "Kensington SD4750P", id: "1", hasDisplayLink: true)
    let other = Dock.Info(name: "Example DS100", id: "2", hasDisplayLink: true)
    #expect(Dock.isUnderpowered("Kensington SD4750P") && !Dock.isUnderpowered(other.name))

    // An older dock with no signs of trouble isn't a problem; any dock with an over-current is.
    #expect(Dock.powerIssue(weak, overCurrent: 0, monitorDropouts: [], monitorsMissing: false) == nil)
    #expect(Dock.powerIssue(other, overCurrent: 0, monitorDropouts: ["HP 24mh"], monitorsMissing: true) == nil)
    let overCurrent = Dock.powerIssue(other, overCurrent: 2, monitorDropouts: [], monitorsMissing: false)
    #expect(overCurrent?.title == "Something on your dock needs too much power")
    #expect(overCurrent?.explanation.hasPrefix("Your Mac switched off a USB port 2 times") == true)

    let flicker = Dock.powerIssue(weak, overCurrent: 0, monitorDropouts: ["HP 24mh"], monitorsMissing: false)
    #expect(flicker?.id == Dock.powerIssueID && flicker?.severity == .problem)
    #expect(flicker?.title == "Your dock isn't getting enough power")
    #expect(flicker?.explanation.contains("HP 24mh keeps cutting out") == true)
    #expect(flicker?.fixes.isEmpty == true)   // hardware: steps only
    #expect(flicker?.steps.last?.contains(Support.contactStep) == true)
    #expect(Dock.powerIssue(weak, overCurrent: 0, monitorDropouts: [], monitorsMissing: true)?.explanation.contains("a monitor stopped showing up") == true)

    // The power card replaces the dock monitor's own "keeps cutting out" card and comes first.
    let dropout = Netfix.Issue(id: "screenDropouts-HP 24mh", severity: .problem, topic: .displays, title: "HP 24mh keeps cutting out", explanation: "")
    let direct = Netfix.Issue(id: "screenDropouts-LG", severity: .problem, topic: .displays, title: "LG keeps cutting out", explanation: "")
    #expect(Displays.merge([dropout, direct], dock: [flicker!], dockDropouts: ["HP 24mh"]).map(\.id) == [Dock.powerIssueID, "screenDropouts-LG"])
    #expect(Displays.merge([dropout], dock: [], dockDropouts: ["HP 24mh"]).map(\.id) == ["screenDropouts-HP 24mh"])

    let log = """
    Timestamp               Ty Process[PID:TID]
    2026-11-12 09:10:01.000 E  kernel[0:1a2b] (IOUSBHostFamily) AppleUSB20HubPort@00214000: overcurrent detected
    2026-11-12 09:10:02.000 E  kernel[0:1a2b] USB port 2: Over-current change
    2026-11-12 09:10:03.000 Df kernel[0:1a2b] AppleUSB20HubPort@00214000: port enabled
    """
    #expect(Dock.countOverCurrent(log) == 2)
    #expect(Dock.countOverCurrent("") == 0)
}

// MARK: - Charger wattage

@Test func knowsHowManyWattsEachMacNeeds() {
    #expect(Power.neededWatts(product: "MacBook Air (13-inch, M3, 2024)", chip: "Apple M3")! == (30, 30))
    #expect(Power.neededWatts(product: "MacBook Air (15-inch, M2, 2023)", chip: "Apple M2")! == (30, 35))
    #expect(Power.neededWatts(product: "MacBook Pro (14-inch, Nov 2023)", chip: "Apple M3")! == (60, 70))
    #expect(Power.neededWatts(product: "MacBook Pro (14-inch, Nov 2023)", chip: "Apple M3 Max")! == (90, 96))
    #expect(Power.neededWatts(product: "MacBook Pro (16-inch, 2021)", chip: "Apple M1 Pro")! == (90, 140))
    #expect(Power.neededWatts(product: "MacBookPro16,1", chip: "Intel(R) Core(TM) i9")! == (60, 70))
    #expect(Power.neededWatts(product: "Mac mini (2023)", chip: "Apple M2") == nil)
}

@Test func flagsAChargerOrDockTooWeakForTheMac() {
    let pro14 = (minimum: 60, recommended: 70)
    // Apple's own charger, battery charging: fine.
    #expect(Power.chargerIssue(.init(watts: 70, name: "70W USB-C Power Adapter", manufacturer: "Apple Inc."), need: pro14) == nil)
    // A 30 W phone charger: warning, with the watts.
    let phone = Power.chargerIssue(.init(watts: 30, name: nil, manufacturer: "Anker"), need: pro14)
    #expect(phone?.title == "Your charger isn't strong enough for your Mac" && phone?.severity == .warning)
    #expect(phone?.explanation.hasPrefix("It gives 30 W. Your Mac needs about 70 W.") == true)
    // A 60 W dock while the battery runs down: a problem, blamed on the dock, with the Mac's own charger as the fix.
    let dock = Power.chargerIssue(.init(watts: 60, dock: "Kensington SD4750", draining: true), need: (90, 140))
    #expect(dock?.title == "Your dock isn't giving your Mac enough power" && dock?.severity == .problem)
    #expect(dock?.steps.first == "Plug your Mac's own charger straight into your Mac.")
    #expect(dock?.fixes.isEmpty == true)
    // Running down while plugged in counts even when the watts are enough on paper or unknown.
    #expect(Power.chargerIssue(.init(watts: nil, draining: true), need: nil)?.severity == .problem)
    // Unknown Mac and no drain: nothing to say.
    #expect(Power.chargerIssue(.init(watts: 20), need: nil) == nil)
}

// MARK: - Device information

@Test func readsEachConnectionsAddresses() {
    let ports = """
    Hardware Port: Wi-Fi
    Device: en0
    Ethernet Address: a4:83:e7:00:11:22

    Hardware Port: USB 10/100/1000 LAN
    Device: en7
    Ethernet Address: 00:e0:4c:68:01:02

    Hardware Port: Thunderbolt Bridge
    Device: bridge0
    Ethernet Address: 02:00:00:00:00:40

    Hardware Port: Ethernet Adapter (en3)
    Device: en3
    Ethernet Address: N/A
    """
    #expect(DeviceInfo.parseHardwareAddresses(ports).map(\.device) == ["en0", "en7", "bridge0", "en3"])
    #expect(DeviceInfo.parseHardwareAddresses(ports).last?.mac == nil)
    let ifconfig = """
    en0: flags=8863<UP,BROADCAST,SMART,RUNNING,SIMPLEX,MULTICAST> mtu 1500
    \tether 6e:1a:2b:3c:4d:5e
    \tinet 192.168.1.23 netmask 0xffffff00 broadcast 192.168.1.255
    \tstatus: active
    en7: flags=8863<UP,BROADCAST,SMART,RUNNING,SIMPLEX,MULTICAST> mtu 1500
    \tether 00:e0:4c:68:01:02
    \tstatus: inactive
    """
    let rows = DeviceInfo.networkRows(ifconfig: ifconfig, ports: ports, router: "192.168.1.1")
    // Wi‑Fi with its hardware MAC and the private one the network sees; the unplugged cable and the bridge are left out.
    #expect(rows.map(\.label) == ["Wi‑Fi IP address", "Wi‑Fi MAC address", "Wi‑Fi private address", "Router"])
    #expect(rows[0].value == "192.168.1.23" && rows[1].value == "a4:83:e7:00:11:22")
    // Wi‑Fi is listed even when it isn't connected, since some networks ask for its MAC address.
    #expect(DeviceInfo.networkRows(ifconfig: "", ports: ports, router: nil).first?.value == "Not connected")
    let text = DeviceInfo.text([.init(title: "Network", rows: rows)])
    #expect(text.hasPrefix("Network\nWi‑Fi IP address: 192.168.1.23\n"))
    #expect(DeviceInfo.size(494_384_795_648) == "494 GB" && DeviceInfo.size(1_995_000_000_000) == "2.0 TB")
}

// MARK: - Diagnostic report: Wi‑Fi network section

@Test func wifiNetworkReportListsSameNetworkAccessPointsAndSumsUpTheRest() {
    typealias AP = WiFiNetworkReport.AccessPoint
    let current = AP(name: "Home", bssid: "0c:00:00:00:00:01", channel: 100, band: "5 GHz", widthMHz: 80, rssi: -70)
    let nearby = [current,
                  AP(name: "Home", bssid: "0c:00:00:00:00:02", channel: 36, band: "5 GHz", widthMHz: 80, rssi: -55),
                  AP(name: "Guest", bssid: "0e:00:00:00:00:02", channel: 36, band: "5 GHz", widthMHz: 80, rssi: -55),
                  AP(name: "Cafe", bssid: "aa:bb:cc:dd:ee:ff", channel: 6, band: "2.4 GHz", widthMHz: 20, rssi: -80)]
    let lines = WiFiNetworkReport.format(current: current, noise: -94, nearby: nearby, namesHidden: false)
    #expect(lines.contains("Access point (BSSID): 0c:00:00:00:00:01"))
    #expect(lines.contains("Channel: 100 (5 GHz, 80 MHz)"))
    #expect(lines.contains("Signal: -70 dBm, noise -94 dBm, SNR 24 dB"))
    // The access point the Mac is on isn't repeated; the stronger one on the same network is listed.
    #expect(lines.contains("Other access points on this network (1, strongest first):"))
    #expect(lines.contains("  -55 dBm · 0c:00:00:00:00:02 · channel 36 (5 GHz, 80 MHz)"))
    #expect(lines.last == "Other networks nearby: 2 access points (Guest, Cafe); strongest -55 dBm on channel 36 (5 GHz, 80 MHz)")
}

@Test func wifiNetworkReportSaysWhenMacOSHidesNames() {
    let current = WiFiNetworkReport.AccessPoint(name: nil, bssid: nil, channel: 100, band: "5 GHz", widthMHz: 80, rssi: -70)
    let lines = WiFiNetworkReport.format(current: current, noise: -94, nearby: [], namesHidden: true)
    #expect(lines.first?.contains("Location Services") == true)
    #expect(lines.contains("Network: (hidden)"))
}

// MARK: - Diagnostic report: trimmed text

@Test func reportSummaryPointsAtLowestFailingLayer() {
    let reports: [OSILayer: LayerReport] = [
        .physical: LayerReport(layer: .physical, findings: [Finding("Wi‑Fi signal", .fail, "Weak · RSSI -74 dBm")]),
        .network: LayerReport(layer: .network, findings: [Finding("Ping router", .fail, "0/4 replies")]),
    ]
    #expect(ReportText.summary(reports) == "Summary: Problem at \(OSILayer.physical.title): Wi‑Fi signal: Weak · RSSI -74 dBm")
    let fine: [OSILayer: LayerReport] = [.physical: LayerReport(layer: .physical, findings: [Finding("Wi‑Fi signal", .pass, "Strong")])]
    #expect(ReportText.summary(fine).contains("past the router"))
}

@Test func reportLeavesOutFindingsThatReadTheSameEverywhere() {
    #expect(!ReportText.keep(Finding("Ethernet Adapter (en3)", .info, "No link")))
    #expect(!ReportText.keep(Finding("Local TCP stack", .pass, "This Mac can open TCP connections to itself (127.0.0.1).")))
    #expect(!ReportText.keep(Finding("Open connections", .info, "74 established TCP connection(s) on this Mac")))
    #expect(ReportText.keep(Finding("Local TCP stack", .fail, "Can't open TCP connections to itself")))
    #expect(ReportText.keep(Finding("Wi‑Fi signal", .pass, "Strong")))
}

@Test func reportKeepsTheUsefulWdutilLines() {
    let wdutil = """
    ————————————————————————————————————
    NETWORK
    ————————————————————————————————————
        Primary IPv4         : en0
    ————————————————————————————————————
    WIFI
    ————————————————————————————————————
        SSID                 : <redacted>
        RSSI                 : -65 dBm
        CCA                  : 18 %
        Noise                : -94 dBm
        Tx Rate              : 648.0 Mbps
        MCS Index            : 6
        Channel              : 5g100/80
        Supported Channels   : 2g1/20,2g2/20
    ————————————————————————————————————
    BLUETOOTH
    ————————————————————————————————————
        Power                : On
    ————————————————————————————————————
    WIFI FAULTS LAST HOUR
    ————————————————————————————————————
        None
    ————————————————————————————————————
    WIFI RECOVERIES LAST HOUR
    ————————————————————————————————————
        12:01 Reset: firmware
        12:05 Reset: link
    """
    let lines = ReportText.radio(wdutil: wdutil)
    #expect(lines == ["Signal (RSSI): -65 dBm", "Noise: -94 dBm", "Channel busy (CCA): 18 %", "Link rate: 648.0 Mbps",
                      "MCS index: 6", "Channel: 5g100/80", "Wi‑Fi faults, last hour: None",
                      "Wi‑Fi recoveries, last hour:", "  12:01 Reset: firmware", "  12:05 Reset: link"])
    let profiler = """
    Wi-Fi:
          Interfaces:
            en0:
              Card Type: Wi-Fi  (0x14E4, 0x4388)
              Firmware Version: wl0: Jul 10 2026 version 23.50
    """
    #expect(ReportText.card(systemProfiler: profiler) == ["Wi‑Fi card: Wi-Fi  (0x14E4, 0x4388)", "Firmware: wl0: Jul 10 2026 version 23.50"])
}

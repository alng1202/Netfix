import Foundation
import Testing
@testable import NetfixCLIKit

// MARK: - Where printers are on the network (made-up printers; no network)

@Test func classifiesPrinterAddresses() {
    #expect(PrinterAddress.classify(uri: "ipp://192.168.4.10/ipp") == ("fixed_ip", "192.168.4.10"))
    #expect(PrinterAddress.classify(uri: "socket://10.0.0.5:9100") == ("fixed_ip", "10.0.0.5"))
    #expect(PrinterAddress.classify(uri: "lpd://printer.example.example/queue") == ("name", "printer.example.example"))
    #expect(PrinterAddress.classify(uri: "ipp://PRN00001.local:631/ipp/print") == ("name", "PRN00001.local"))
    #expect(PrinterAddress.classify(uri: "dnssd://Den%20-%20Laser%20-%20Brother._ipp._tcp.local./?uuid=1234") == ("bonjour", "Den - Laser - Brother"))
    #expect(PrinterAddress.classify(uri: "usb://HP/LaserJet?serial=1").type == "usb")
    #expect(PrinterAddress.classify(uri: "nonsense").type == "other")
}

@Test func parsesLpstatAndAnnouncedPrinters() {
    let uris = PrinterAddress.lpstatURIs("device for Den_Copy: ipp://192.168.4.10/ipp\ndevice for Home: usb://HP/x\n")
    #expect(uris == ["Den_Copy": "ipp://192.168.4.10/ipp", "Home": "usb://HP/x"])

    let zone = """
    ; To direct clients to browse a different domain, substitute that domain in place of '@'
    Den\\032-\\032Laser\\032-\\032Brother._ipp._tcp SRV     0 0 631 PRN00001-2.local. ; Replace with unicast FQDN
    HP\\032Color\\032@\\032HOME-PC._ipp._tcp SRV 0 0 631 HOME-PC.local. ; Replace
    """
    #expect(PrinterAddress.parseDNSSDZone(zone) == [.init(instance: "Den - Laser - Brother", host: "PRN00001-2.local"),
                                                   .init(instance: "HP Color @ HOME-PC", host: "HOME-PC.local")])
    let avahi = "+;eth0;IPv4;Den\\032Copy;_ipp._tcp;local\n=;eth0;IPv4;Den\\032Copy;_ipp._tcp;local;PRN00001.local;10.0.0.7;631;\"rp=ipp\"\n"
    #expect(PrinterAddress.parseAvahi(avahi) == [.init(instance: "Den Copy", host: "PRN00001.local", ip: "10.0.0.7")])
}

@Test func printerDetailsFollowTheNameAndFindTheCurrentAddress() async {
    let announced = [PrinterAddress.Announced(instance: "Den - Laser - Brother", host: "PRN00001-2.local", ip: "192.168.4.23")]
    // Fixed address: the printer's network name when it's announcing from that address.
    let fixed = await PrinterAddress.details(uri: "ipp://192.168.4.23/ipp", announced: announced)
    #expect(fixed == .init(inSettings: .text("192.168.4.23"), type: "fixed_ip", ip: .text("192.168.4.23"), networkName: .text("PRN00001-2.local")))
    // Bonjour: always where the printer is now.
    let bonjour = await PrinterAddress.details(uri: "dnssd://Den%20-%20Laser%20-%20Brother._ipp._tcp.local./", announced: announced)
    #expect(bonjour.ip == .text("192.168.4.23") && bonjour.networkName == .text("PRN00001-2.local"))
    // A name: looked up now.
    let named = await PrinterAddress.details(uri: "ipp://PRN00001-2.local/ipp", announced: [], resolve: { _ in "192.168.4.23" })
    #expect(named.ip == .text("192.168.4.23") && named.networkName == .text("PRN00001-2.local"))
    let usb = await PrinterAddress.details(uri: "usb://HP/x", announced: announced)
    #expect(usb.ip == .notApplicable && usb.networkName == .notApplicable)
}

@Test func printerThatMovedIsFoundByItsName() async throws {
    let defaults = try #require(UserDefaults(suiteName: "netfix-test-\(UUID().uuidString)"))
    // The printer was at .10 last time, and Netfix remembered its name.
    defaults.set(["Den_Copy": "PRN00001-2.local"], forKey: PrinterAddress.memoryKey)
    // No printers announcing (somewhere else): nothing changes, and nothing is forgotten.
    let uris = ["Den_Copy": "ipp://192.168.4.10/ipp"]
    let away = await PrinterAddress.lookUp(queues: ["Den_Copy"], uris: uris, defaults: defaults, announce: { [] })
    #expect(away["Den_Copy"]?.movedTo == nil)
    #expect((defaults.dictionary(forKey: PrinterAddress.memoryKey) as? [String: String])?["Den_Copy"] == "PRN00001-2.local")

    // Back home after the router restarted: the printer is announcing from .23 now.
    let moved = await PrinterAddress.lookUp(queues: ["Den_Copy"], uris: uris, defaults: defaults, announce: {
        [.init(instance: "Den - Laser - Brother", host: "PRN00001-2.local", ip: "192.168.4.23")]
    })
    #expect(moved["Den_Copy"]?.movedTo == "192.168.4.23" && moved["Den_Copy"]?.ip == .text("192.168.4.23"))

    // Something else took the old address: still the remembered printer that moved, not the newcomer.
    let taken = await PrinterAddress.lookUp(queues: ["Den_Copy"], uris: uris, defaults: defaults, announce: {
        [.init(instance: "Other", host: "OTHER.local", ip: "192.168.4.10"), .init(instance: "Den", host: "PRN00001-2.local", ip: "192.168.4.23")]
    })
    #expect(taken["Den_Copy"]?.movedTo == "192.168.4.23")
    #expect((defaults.dictionary(forKey: PrinterAddress.memoryKey) as? [String: String])?["Den_Copy"] == "PRN00001-2.local")

    // First run while it's at its address: its name is remembered.
    let fresh = try #require(UserDefaults(suiteName: "netfix-test-\(UUID().uuidString)"))
    _ = await PrinterAddress.lookUp(queues: ["Den_Copy"], uris: uris, defaults: fresh, announce: {
        [.init(instance: "Den", host: "PRN00001-2.local", ip: "192.168.4.10")]
    })
    #expect((fresh.dictionary(forKey: PrinterAddress.memoryKey) as? [String: String])?["Den_Copy"] == "PRN00001-2.local")

    // Pure check of the moved problem's wording.
    var d = PrinterAddress.Details(inSettings: .text("192.168.4.10"), type: "fixed_ip", ip: .text("192.168.4.23"), networkName: .text("PRN00001-2.local"))
    #expect(PrinterAddress.movedIssue(name: "Den Copy", queue: "Den_Copy", d) == nil)
    d.movedTo = "192.168.4.23"
    let issue = try #require(PrinterAddress.movedIssue(name: "Den Copy", queue: "Den_Copy", d))
    #expect(issue.code == "printers.printer_moved_den_copy" && issue.title == "Den Copy's IP address moved")
    #expect(issue.explanation == "It moved from 192.168.4.10 to 192.168.4.23." && issue.steps.isEmpty)
}

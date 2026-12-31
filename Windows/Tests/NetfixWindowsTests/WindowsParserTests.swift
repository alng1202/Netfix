import Foundation
import Testing
@testable import NetfixCLIKit
@testable import NetfixWindows

// Sample output from Windows 10 22H2 and Windows 11 23H2/24H2 tools, so the Windows parsers are checked on macOS.

private func wrap(_ json: String) -> String {
    "#< CLIXML\r\n<Objs Version=\"1.1.0.1\"></Objs>\r\n\(WindowsParse.beginMarker)\r\n\(json)\r\n\(WindowsParse.endMarker)\r\n"
}

@Test func windowsJSONBetweenMarkers() {
    let v = WindowsParse.json(wrap(#"{"a":1,"b":[1,2]}"#)) as? [String: Any]
    #expect(v?["a"] as? Int == 1)
    #expect(WindowsParse.json("no markers") == nil)
    #expect(WindowsParse.json(wrap("null")) == nil)
    // PowerShell 5.1 writes a one-item list as the item itself.
    #expect(WindowsParse.list(["x": 1]).count == 1)
    #expect(WindowsParse.list(nil).isEmpty)
}

@Test func windowsEncodedCommand() {
    // -EncodedCommand is Base64 of UTF-16LE: "a" → 61 00.
    #expect(PowerShell.encode("a") == "YQA=")
    let args = PowerShell.command("Get-Date")
    #expect(args.contains("-EncodedCommand") && args.contains("-NoProfile"))
}

@Test func windowsSystem() {
    let json = WindowsParse.json(wrap("""
    {"caption":"Microsoft Windows 11 Pro","version":"10.0.22631","build":"22631","displayVersion":"23H2","architecture":"AMD64",
     "lastBoot":"2026-12-01T08:15:30.1234567Z","memoryTotalKB":16613332,"memoryFreeKB":6123456,"manufacturer":"LENOVO",
     "model":"20XW00A1US","productVersion":"ThinkPad X1 Carbon Gen 9","computerName":"LAPTOP-7Q2","hostname":"LAPTOP-7Q2",
     "user":"pat","serial":"PF2ABCDE","machineGuid":"0b9c3f6e-1111-2222-3333-444455556666","uuid":"4C4C4544-0042-3510-8051-B4C04F4E4C32",
     "cpuName":"11th Gen Intel(R) Core(TM) i7-1185G7 @ 3.00GHz","cpuLoad":12,"diskSize":511101108224,"diskFree":120034123776,
     "drive":"C:","batteries":{"percent":87,"status":2},"pageFileMB":512,"thermalTenthsK":[3132,3252]}
    """))
    let s = WindowsParse.system(json)
    #expect(s.osName == "Windows 11 Pro")
    #expect(s.osVersion == "23H2 (build 22631)")
    #expect(s.friendlyModel == "Lenovo ThinkPad X1 Carbon Gen 9")
    #expect(s.serialNumber.value == "PF2ABCDE" && s.serialNumber.source == "hardware")
    #expect(s.lastBoot != nil)
    #expect(s.battery.present && s.battery.percent == 87 && s.battery.charging == true && s.battery.source == "ac")
    #expect(Int(s.temperatureC ?? 0) == 52)
    #expect(WindowsParse.architecture(s.architecture) == "x86_64")
}

@Test func windowsSerialFallbackAndModels() {
    var s = WindowsParse.System()
    s.serial = "To be filled by O.E.M."
    s.machineGuid = "guid-1"
    #expect(s.serialNumber.value == "guid-1" && s.serialNumber.source == "machine_id")
    s.manufacturer = "Dell Inc."
    s.model = "Latitude 5420"
    #expect(s.friendlyModel == "Dell Latitude 5420")
    s.manufacturer = "HP"
    s.model = "HP EliteBook 840 G8 Notebook PC"
    #expect(s.friendlyModel == "HP EliteBook 840 G8 Notebook PC")
    s.batteries = [(42, 1)]
    #expect(s.battery.source == "battery" && s.battery.charging == false)
    #expect(WindowsParse.isPlaceholder("Default string") && WindowsParse.isPlaceholder("0") && !WindowsParse.isPlaceholder("5CG1234XYZ"))
}

@Test func windowsProcesses() {
    let json = WindowsParse.json(wrap("""
    {"seconds":0.5,"processes":[{"pid":0,"name":"Idle","cpu0":null,"cpu1":null,"mb":0},
     {"pid":4120,"name":"chrome","cpu0":100.0,"cpu1":100.45,"mb":812.4},
     {"pid":900,"name":"Teams","cpu0":5,"cpu1":5.05,"mb":420}]}
    """))
    let p = WindowsParse.processes(json)
    #expect(p.count == 2)
    #expect(p.first { $0.name == "chrome" }.map { Int($0.cpuPercent.rounded()) } == 90)
    #expect(p.first { $0.name == "Teams" }?.memoryMB == 420)
}

private let networkJSON = """
{"adapters":[
  {"index":12,"name":"Wi-Fi","description":"Intel(R) Wi-Fi 6 AX201 160MHz","status":"Up","mac":"7A-11-22-33-44-55","permanent":"A4B1C1D2E3F4","speed":866700000,"media":"Native 802.11","hardware":true,"virtual":false},
  {"index":7,"name":"Ethernet","description":"Intel(R) Ethernet Connection (13) I219-LM","status":"Disconnected","mac":"00-1C-42-AA-BB-CC","permanent":"001C42AABBCC","speed":0,"media":"802.3","hardware":true,"virtual":false},
  {"index":30,"name":"Example VPN","description":"Example VPN Wintun Adapter","status":"Up","mac":null,"permanent":null,"speed":100000000,"media":"Unspecified","hardware":false,"virtual":true},
  {"index":25,"name":"vEthernet (Default Switch)","description":"Hyper-V Virtual Ethernet Adapter","status":"Up","mac":"00-15-5D-01-02-03","permanent":"","speed":10000000000,"media":"Unspecified","hardware":false,"virtual":true}],
 "ipv4":[{"index":12,"ip":"192.168.1.50","prefix":24,"origin":"Dhcp"},{"index":30,"ip":"10.8.0.7","prefix":32,"origin":"Manual"},
         {"index":1,"ip":"127.0.0.1","prefix":8,"origin":"WellKnown"},{"index":25,"ip":"172.20.48.1","prefix":20,"origin":"Manual"}],
 "ipv6":{"index":12,"ip":"2600:1700:abcd::50"},
 "routes":[{"index":12,"nextHop":"192.168.1.1","metric":0},{"index":30,"nextHop":"0.0.0.0","metric":5000}],
 "interfaces":[{"index":12,"dhcp":"Enabled","metric":35},{"index":30,"dhcp":"Disabled","metric":1},{"index":7,"dhcp":"Enabled","metric":25}],
 "dns":[{"index":12,"servers":["192.168.1.1"]},{"index":30,"servers":["10.8.0.1","10.8.0.2"]},{"index":7,"servers":[]}],
 "proxy":{"enabled":true,"server":"http=proxy.example.lan:8080;https=proxy.example.lan:8443","pac":null},
 "vpns":{"name":"Home VPN","status":"Disconnected","tunnel":"Ikev2","autoTrigger":false},
 "conflicts":0,"firewall":[{"name":"Domain","enabled":true},{"name":"Private","enabled":false},{"name":"Public","enabled":true}]}
"""

@Test func windowsNetwork() {
    let n = WindowsParse.network(WindowsParse.json(wrap(networkJSON)))
    #expect(n.adapters.count == 4)
    let wifi = n.adapter(12)
    #expect(wifi?.type == "wifi" && wifi?.isPhysical == true)
    #expect(wifi?.mac == "7a:11:22:33:44:55" && wifi?.permanentMac == "a4:b1:c1:d2:e3:f4")
    #expect(n.adapter(7)?.type == "ethernet")
    #expect(n.adapter(30)?.type == "vpn" && n.adapter(30)?.isPhysical == false)
    #expect(n.adapter(25)?.type == "other")
    // Route 0 + interface 35 beats the VPN's 5000 + 1.
    let primary = n.primary
    #expect(primary?.interface == "Wi-Fi" && primary?.gateway == "192.168.1.1" && primary?.ip == "192.168.1.50" && primary?.prefix == 24)
    #expect(primary?.online == true)
    #expect(n.dnsServers == ["192.168.1.1", "10.8.0.1", "10.8.0.2"])
    #expect(n.dhcp[12] == true && n.dhcp[30] == false)
    #expect(n.proxies == ["HTTP proxy.example.lan:8080", "HTTPS proxy.example.lan:8443"])
    #expect(n.vpns.count == 1 && n.vpns[0].status == "off")
    #expect(n.ipv6.count == 1)
    #expect(n.firewallOff == ["Private"])
}

@Test func windowsOfflineAndVPNOnly() {
    var n = WindowsParse.network(WindowsParse.json(wrap(networkJSON)))
    n.routes = []
    let p = n.primary
    #expect(p?.interface == "Wi-Fi" && p?.online == false && p?.gateway == nil)
    // A VPN whose default route is on-link (next hop 0.0.0.0) has no router address.
    n.routes = [.init(index: 30, nextHop: "0.0.0.0", metric: 0)]
    #expect(n.primary?.interface == "Example VPN" && n.primary?.gateway == nil && n.primary?.online == true)
    #expect(WindowsParse.vpnStatus("Connected") == "on" && WindowsParse.vpnStatus("Connecting") == "connecting")
}

@Test func windowsARP() {
    let t = WindowsParse.arp("""

    Interface: 192.168.1.50 --- 0xc
      Internet Address      Physical Address      Type
      192.168.1.1           f4-92-bf-12-34-56     dynamic
      192.168.1.23          3c-22-fb-aa-bb-cc     dynamic
      192.168.1.255         ff-ff-ff-ff-ff-ff     static
      224.0.0.22            01-00-5e-00-00-16     static
      239.255.255.250       01-00-5e-7f-ff-fa     static
      255.255.255.255       ff-ff-ff-ff-ff-ff     static

    Schnittstelle: 10.8.0.7 --- 0x1e
      Internetadresse       Physische Adresse     Typ
      10.8.0.1            00-00-00-00-00-00     statisch
    """)
    #expect(t == ["192.168.1.1": "f4:92:bf:12:34:56", "192.168.1.23": "3c:22:fb:aa:bb:cc"])
}

@Test func windowsNetshWLAN() {
    let w = WindowsParse.netshWLAN("""

    There is 1 interface on the system:

        Name                   : Wi-Fi
        Description            : Intel(R) Wi-Fi 6 AX201 160MHz
        GUID                   : 5f1e2a3b-1111-2222-3333-444455556666
        Physical address       : 7a:11:22:33:44:55
        Interface type         : Primary
        State                  : connected
        SSID                   : Cafe Guest
        AP BSSID               : f4:92:bf:12:34:57
        Band                   : 5 GHz
        Channel                : 36
        Network type           : Infrastructure
        Radio type             : 802.11ax
        Authentication         : WPA2-Personal
        Cipher                 : CCMP
        Connection mode        : Auto Connect
        Receive rate (Mbps)    : 866.7
        Transmit rate (Mbps)   : 866.7
        Signal                 : 84%
        Rssi                   : -58
        Profile                : Cafe Guest

        Hosted network status  : Not available
    """)
    #expect(w?.connected == true && w?.ssid == "Cafe Guest" && w?.channel == 36 && w?.bandGHz == 5)
    #expect(w?.signalDBm == -58 && w?.receiveMbps == 866.7 && w?.radioOff == false)
    #expect(w?.mac == "7a:11:22:33:44:55")

    // Windows 10: no Rssi line, so dBm comes from the signal %; 2.4 GHz from the channel.
    let old = WindowsParse.netshWLAN("""
        Name                   : Wi-Fi
        State                  : connected
        SSID                   : Home
        Channel                : 6
        Receive rate (Mbps)    : 144.4
        Signal                 : 40%
    """)
    #expect(old?.signalDBm == -80 && old?.bandGHz == 2.4)

    let off = WindowsParse.netshWLAN("""
        Name                   : Wi-Fi
        Description            : Intel(R) Wi-Fi 6 AX201 160MHz
        State                  : disconnected
        Radio status           : Hardware On
                                 Software Off
    """)
    #expect(off?.radioOff == true && off?.connected == false)

    let location = WindowsParse.netshWLAN("Network shell commands need location permission to access WLAN information.")
    #expect(location?.needsLocation == true)
    #expect(WindowsParse.netshWLAN("The Wireless AutoConfig Service (wlansvc) is not running.") == nil)
}

@Test func windowsPing() {
    let p = Net.parseWindowsPing("""

    Pinging 192.168.1.1 with 32 bytes of data:
    Reply from 192.168.1.1: bytes=32 time=3ms TTL=64
    Reply from 192.168.1.1: bytes=32 time<1ms TTL=64
    Request timed out.
    Reply from 192.168.1.50: Destination host unreachable.

    Ping statistics for 192.168.1.1:
        Packets: Sent = 4, Received = 3, Lost = 1 (25% loss),
    Approximate round trip times in milli-seconds:
        Minimum = 0ms, Maximum = 3ms, Average = 1ms
    """)
    #expect(p?.sent == 4 && p?.received == 2)
    #expect(p?.replies[1] == 3 && p?.replies[2] == 0.5 && p?.replies[3] == nil)
    #expect(p?.lossPercent == 50)
    // German: the words change, the layout doesn't.
    let de = Net.parseWindowsPing("""

    Ping wird ausgeführt für 8.8.8.8 mit 32 Bytes Daten:
    Antwort von 8.8.8.8: Bytes=32 Zeit=14ms TTL=117
    Zeitüberschreitung der Anforderung.

    Ping-Statistik für 8.8.8.8:
    """)
    #expect(de?.sent == 2 && de?.received == 1 && de?.replies[1] == 14)
    #expect(Net.parsePing("Pinging 1.1.1.1 with 32 bytes of data:\nReply from 1.1.1.1: bytes=32 time=9ms TTL=57\n")?.received == 1)
    #expect(Net.parseWindowsPing("Ping request could not find host nowhere.invalid. Please check the name and try again.") == nil)
}

@Test func windowsPrinters() {
    let p = WindowsParse.printers(WindowsParse.json(wrap("""
    {"printers":[{"name":"HP LaserJet 4th Floor","status":"Normal","port":"IP_192.168.1.40","host":"192.168.1.40","portNumber":9100},
                 {"name":"Microsoft Print to PDF","status":"Normal","port":"PORTPROMPT:","host":null,"portNumber":null},
                 {"name":"Canon Lobby","status":"Paused","port":"WSD-1234","host":null,"portNumber":null}]}
    """)))
    #expect(p.count == 3)
    #expect(p[0].host == "192.168.1.40" && p[0].portNumber == 9100 && p[0].state == "ready")
    #expect(p[2].state == "paused")
    #expect(WindowsParse.Printer(name: "x", status: "PaperJam").state == "paper_jam")
}

@Test func windowsDisplays() {
    let d = WindowsParse.displays(WindowsParse.json(wrap("""
    {"monitors":[{"instance":"DISPLAY\\\\LEN40BA\\\\4&1","name":[0],"active":true,"tech":-2147483648},
                 {"instance":"DISPLAY\\\\DELA0F4\\\\5&2","name":[68,69,76,76,32,80,50,55,50,51,81,69,0,0,0],"active":true,"tech":10},
                 {"instance":"DISPLAY\\\\GSM5B7F\\\\6&3","name":[76,71,32,72,68,82,0],"active":false,"tech":16}],
     "controllers":[{"name":"Intel(R) Iris(R) Xe Graphics","width":1920,"height":1200,"hz":60}],"displayLink":true}
    """)))
    #expect(d.displays.map(\.name) == ["Built-in display", "DELL P2723QE", "LG HDR"])
    #expect(d.displays.map(\.connection) == ["built_in", "direct", "dock"])
    #expect(d.displays[2].active == false)
    #expect(d.controllers.first?.width == 1920)
}

@Test func windowsBluetooth() {
    let b = WindowsParse.bluetooth(WindowsParse.json(wrap("""
    {"radios":{"name":"Intel(R) Wireless Bluetooth(R)","status":"OK"},"serviceRunning":true,
     "devices":[{"name":"WH-1000XM4","id":"BTHENUM\\\\DEV_38184C1A2B3C\\\\7&2A1&0&BLUETOOTHDEVICE_38184C1A2B3C","connected":true},
                {"name":"WH-1000XM4","id":"BTHLE\\\\DEV_38184C1A2B3C\\\\7&3B2&0&38184C1A2B3C","connected":false},
                {"name":"MX Master 3","id":"BTHLE\\\\DEV_D2C1A0B9F8E7\\\\7&1&0&D2C1A0B9F8E7","connected":false}]}
    """)))
    #expect(b.present && b.on == true)
    #expect(b.devices.count == 2)
    #expect(b.devices[0].address == "38:18:4c:1a:2b:3c" && b.devices[0].connected == true)
    #expect(b.devices[1].connected == false)
    #expect(WindowsParse.bluetooth(WindowsParse.json(wrap(#"{"radios":[],"serviceRunning":false,"devices":[]}"#))).present == false)
}

@Test func windowsAudio() {
    let a = WindowsParse.audio(WindowsParse.json(wrap("""
    {"endpoints":[{"id":"SWD\\\\MMDEVAPI\\\\{0.0.0.00000000}.{AAAA-1}","name":"Speakers (Realtek(R) Audio)","enabled":true},
                  {"id":"SWD\\\\MMDEVAPI\\\\{0.0.0.00000000}.{BBBB-2}","name":"Headphones (WH-1000XM4 Stereo)","enabled":true},
                  {"id":"SWD\\\\MMDEVAPI\\\\{0.0.1.00000000}.{CCCC-3}","name":"Microphone Array (Realtek(R) Audio)","enabled":true},
                  {"id":"SWD\\\\MMDEVAPI\\\\{0.0.1.00000000}.{DDDD-4}","name":"Old USB Mic","enabled":false}],
     "defaultOutput":"{0.0.0.00000000}.{aaaa-1}","outputVolume":0.0,"outputMuted":false,
     "defaultInput":"{0.0.1.00000000}.{CCCC-3}","inputVolume":0.72,"inputMuted":false}
    """)))
    #expect(a.outputs.count == 2 && a.inputs.count == 1)
    #expect(a.output?.name == "Speakers (Realtek(R) Audio)" && a.outputVolume == 0)
    #expect(a.input?.name == "Microphone Array (Realtek(R) Audio)" && a.inputVolume == 72)
    #expect(WindowsParse.audioConnection("Headphones (WH-1000XM4 Stereo)") == "bluetooth")
    #expect(WindowsParse.audioConnection("Speakers (Realtek(R) Audio)") == "built in")
    #expect(WindowsParse.audioConnection("Jabra Evolve 40 USB") == "usb")
}

@Test func windowsMacAndBluetoothAddress() {
    #expect(WindowsParse.mac("A4-B1-C1-D2-E3-F4") == "a4:b1:c1:d2:e3:f4")
    #expect(WindowsParse.mac("A4B1C1D2E3F4") == "a4:b1:c1:d2:e3:f4")
    #expect(WindowsParse.bluetoothAddress(#"BTHENUM\DEV_001A7DDA7113\8&1"#) == "00:1a:7d:da:71:13")
    #expect(WindowsParse.displayConnection(11) == "built_in" && WindowsParse.displayConnection(5) == "direct")
}

@Test func windowsPlatformHelp() {
    let p = WindowsPlatform()
    #expect(p.os == "windows")
    let help = CLIHelp.text(os: p.os, version: p.version, programPath: p.programPath)
    #expect(help.contains("(windows)"))
}

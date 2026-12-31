import AppKit
import CoreWLAN
import Foundation

/// One line in an "Additional information" list on Custom Scans: something connected to this Mac and how it is.
struct InventoryItem: Identifiable, Equatable {
    /// "Monitors", "Printers", "Wi‑Fi"…: the list is shown in these groups.
    let group: String
    let name: String
    let detail: String
    /// true: working (green dot), false: needs a look (orange), nil: just information (grey).
    var ok: Bool?
    var id: String { group + "/" + name }
}

/// The live lists under "Additional information" in Custom Scans: what's connected, without running a scan.
/// Hardware: monitors, the dock and USB devices, printers. Network: Wi‑Fi, wired ports, VPNs. Bluetooth: devices.
/// Everything is read from this Mac; printers are contacted on the local network only.
enum Inventory {
    // MARK: - Hardware

    /// Monitors, the dock and USB devices, and printers.
    static func hardware() async -> [InventoryItem] {
        async let usbText = Shell.run("/usr/sbin/ioreg", ["-p", "IOUSB", "-l", "-w0"], timeout: 5).text
        async let nativeText = Shell.run("/usr/sbin/ioreg", ["-l", "-w0", "-r", "-k", "DisplayAttributes"], timeout: 5).text
        async let printers = Printers.check(listAll: true).list
        let usb = await usbText
        let dockRunning = Displays.dock(inIORegistry: usb) != nil
            && !NSRunningApplication.runningApplications(withBundleIdentifier: Displays.displayLinkBundleID).isEmpty
        let screens = await Displays.screens(nativeVendors: Displays.nativeVendors(inIORegistry: await nativeText), dockRunning: dockRunning)
        let nodes = Dock.parseUSBTree(usb)
        return monitorItems(screens) + dockItems(Dock.find(in: nodes), nodes: nodes) + printerItems(await printers)
    }

    /// Each screen: how it's connected, its size and refresh rate, and whether it's asleep or mirroring.
    static func monitorItems(_ screens: [Displays.Screen]) -> [InventoryItem] {
        screens.map { s in
            let how = s.builtIn ? "Built in" : s.viaDock ? "Through your dock" : "Plugged into your Mac"
            let size = s.width > 0 ? "\(s.width) × \(s.height)" + (s.hertz > 0 ? " at \(s.hertz) Hz" : "") : nil
            let state = !s.drawn ? "asleep" : s.mirrorOf.map { "showing the same as \($0)" }
            return InventoryItem(group: "Monitors", name: s.name, detail: [how, size, state].compactMap { $0 }.joined(separator: " · "),
                                 ok: s.drawn && s.mirrorOf == nil)
        }
    }

    /// The dock (with what's plugged into it), then USB devices plugged straight into the Mac.
    static func dockItems(_ dock: Dock.Info?, nodes: [Dock.USBNode]) -> [InventoryItem] {
        var items: [InventoryItem] = []
        if let dock {
            let slow = dock.speed > 0 && dock.speed <= 480_000_000
            items.append(InventoryItem(group: "Dock & USB", name: dock.name,
                                       detail: "Connected at \(Dock.speedText(dock.speed))" + (slow ? " (slow: old USB 2 speed)" : ""),
                                       ok: !slow))
            items += dock.devices.map { InventoryItem(group: "Dock & USB", name: $0, detail: "Plugged into your dock", ok: nil) }
        }
        let dockParts = Set(nodes.filter { $0.name == dock?.name }.map(\.name))
        for node in nodes where node.parent == nil && !dockParts.contains(node.name)
            && !node.name.localizedCaseInsensitiveContains("billboard") && !node.name.localizedCaseInsensitiveContains("hub") {
            items.append(InventoryItem(group: "Dock & USB", name: node.name, detail: "Plugged into your Mac (\(Dock.speedText(node.speed)))", ok: nil))
        }
        return items
    }

    /// Each printer and whether it answers from here.
    static func printerItems(_ printers: [Printers.Status]) -> [InventoryItem] {
        printers.map { p in
            let (detail, ok): (String, Bool?) = switch p.state {
            case .ready: ("Ready", true)
            case .printing: ("Printing", true)
            case .paused: ("Paused", false)
            case .notAnswering(true): ("Not answering", false)
            case .notAnswering(false): ("Not on this network", nil)
            case .notChecked: ("Not checked", nil)
            }
            return InventoryItem(group: "Printers", name: p.name, detail: detail, ok: ok)
        }
    }

    // MARK: - Network

    /// Wi‑Fi, ports that take a network cable, and VPNs.
    static func network() async -> [InventoryItem] {
        async let ports = NetworkInfo.hardwarePorts()
        async let interfaces = NetworkInfo.interfaces()
        async let vpns = VPN.services()
        let wifi = CWWiFiClient.shared().interface()
        let wifiItem = wifiItem(powerOn: wifi?.powerOn() ?? false, joined: (wifi?.rssiValue() ?? 0) != 0,
                                name: wifi?.ssid(), rssi: wifi?.rssiValue() ?? 0, rate: wifi?.transmitRate() ?? 0)
        return [wifiItem] + wiredItems(ports: await ports, interfaces: await interfaces) + vpnItems(await vpns)
    }

    /// Wi‑Fi: off, on but not connected, or connected with its signal and link speed (the name only if macOS shares it).
    static func wifiItem(powerOn: Bool, joined: Bool, name: String?, rssi: Int, rate: Double) -> InventoryItem {
        guard powerOn else { return InventoryItem(group: "Wi‑Fi", name: "Wi‑Fi", detail: "Off", ok: nil) }
        guard joined else { return InventoryItem(group: "Wi‑Fi", name: "Wi‑Fi", detail: "On, not connected to a network", ok: nil) }
        let signal = rssi >= -67 ? "strong" : rssi >= -72 ? "fair" : "weak"
        return InventoryItem(group: "Wi‑Fi", name: name.map { "Wi‑Fi “\($0)”" } ?? "Wi‑Fi",
                             detail: "Connected · signal \(signal) (\(rssi) dBm)" + (rate > 0 ? String(format: " · %.0f Mbps link", rate) : ""),
                             ok: rssi >= -72)
    }

    /// Ports that can take a network cable (built in, adapter or dock). Virtual ones (no real port: "media: none"),
    /// Thunderbolt bridges, Wi‑Fi, iPhone and Bluetooth are left out.
    static func wiredItems(ports: [String: String], interfaces: [InterfaceInfo]) -> [InventoryItem] {
        ports.sorted { $0.key < $1.key }.compactMap { device, port in
            guard NetworkInfo.linkKind(port: port) == .ethernet, !port.hasPrefix("Thunderbolt"),
                  let interface = interfaces.first(where: { $0.name == device }),
                  let media = interface.media, media.contains("autoselect") || interface.isActive else { return nil }
            guard interface.isActive else {
                return InventoryItem(group: "Wired network", name: port, detail: "No cable plugged in", ok: nil)
            }
            let speed = NetworkInfo.parseMedia(media).mbps.map { $0 >= 1000 ? "\($0 / 1000) Gb/s" : "\($0) Mb/s" }
            return InventoryItem(group: "Wired network", name: port,
                                 detail: "Connected" + (speed.map { " · \($0)" } ?? "") + (interface.ipv4.first.map { " · \($0)" } ?? ""),
                                 ok: true)
        }
    }

    /// Each VPN macOS knows about and whether it's on.
    static func vpnItems(_ vpns: [VPNService]) -> [InventoryItem] {
        vpns.map { vpn in
            let detail: String = switch vpn.status {
            case .connected: "On"
            case .connecting: "Connecting…"
            case .disconnecting: "Turning off…"
            case .disconnected: "Off"
            case .invalid, .unknown: "Not set up"
            }
            return InventoryItem(group: "VPN", name: vpn.name, detail: detail, ok: vpn.isBusy ? false : nil)
        }
    }

    // MARK: - Bluetooth

    /// Bluetooth devices, read without needing Bluetooth permission.
    static func bluetooth() async -> [InventoryItem] {
        let state = Bluetooth.parse(Data(await Shell.run("/usr/sbin/system_profiler", ["SPBluetoothDataType", "-json"], timeout: 15).text.utf8))
        return bluetoothItems(state)
    }

    /// Bluetooth off, or each paired device: connected (with battery) or not.
    static func bluetoothItems(_ state: Bluetooth.State?) -> [InventoryItem] {
        guard let state else { return [] }
        guard state.on else { return [InventoryItem(group: "Bluetooth", name: "Bluetooth", detail: "Off", ok: state.devices.isEmpty ? nil : false)] }
        let devices = state.devices.sorted { ($0.connected ? 0 : 1, $0.name) < ($1.connected ? 0 : 1, $1.name) }.map { d in
            InventoryItem(group: "Bluetooth", name: d.name,
                          detail: d.connected ? "Connected" + (d.battery.map { " · battery \($0)%" } ?? "") : "Not connected",
                          ok: d.connected ? (d.battery.map { $0 >= Bluetooth.lowBattery } ?? true) : nil)
        }
        return devices.isEmpty ? [InventoryItem(group: "Bluetooth", name: "Bluetooth", detail: "On, nothing paired", ok: nil)] : devices
    }
}

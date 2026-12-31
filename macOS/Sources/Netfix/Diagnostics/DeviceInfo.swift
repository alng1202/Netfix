import Foundation
import IOKit

/// The facts about this Mac people ask for when helping: its name, model, chip, memory, storage, macOS version, serial
/// number, and each connection's IP and MAC addresses. Shown by **Device information** under More options,
/// with **Copy all**. Everything is read on this Mac (IOKit, sysctl, `ifconfig`, `networksetup`); nothing is sent
/// anywhere, so it works offline.
enum DeviceInfo {
    struct Row: Hashable, Identifiable {
        let label: String
        let value: String
        var id: String { label }
    }

    struct Section: Hashable, Identifiable {
        let title: String
        let rows: [Row]
        var id: String { title }
    }

    /// Reads everything, in two sections: This Mac and Network.
    static func read() async -> [Section] {
        async let computerName = Shell.run("/usr/sbin/scutil", ["--get", "ComputerName"], timeout: 5).text
        async let ifconfig = Shell.run("/sbin/ifconfig", [], timeout: 5).text
        async let ports = Shell.run("/usr/sbin/networksetup", ["-listallhardwareports"], timeout: 5).text
        async let route = NetworkInfo.defaultRoute()

        var mac: [Row] = []
        let name = await computerName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { mac.append(Row(label: "Computer name", value: name)) }
        let model = Dock.sysctl("hw.model")
        let product = Power.productName()
        mac.append(Row(label: "Model", value: product == model ? model : "\(product) (\(model))"))
        mac.append(Row(label: "Chip", value: Dock.sysctl("machdep.cpu.brand_string")))
        mac.append(Row(label: "Memory", value: "\(ProcessInfo.processInfo.physicalMemory >> 30) GB"))
        if let storage = storage() { mac.append(Row(label: "Storage", value: storage)) }
        mac.append(Row(label: "macOS", value: macOSVersion()))
        if let serial = platformValue(kIOPlatformSerialNumberKey) { mac.append(Row(label: "Serial number", value: serial)) }
        if let uuid = platformValue(kIOPlatformUUIDKey) { mac.append(Row(label: "Hardware UUID", value: uuid)) }
        if let boot = lastRestart() {
            mac.append(Row(label: "Last restart", value: boot.formatted(date: .abbreviated, time: .shortened)))
        }

        let network = networkRows(ifconfig: await ifconfig, ports: await ports, router: await route?.gateway)
        return [Section(title: "This Mac", rows: mac), Section(title: "Network", rows: network)]
    }

    /// Each connection's rows: Wi‑Fi always (some networks ask for its MAC address), other ports only while
    /// they're connected. The MAC address is the hardware one; when Wi‑Fi uses a private address instead, that's
    /// listed too, since it's the one the network sees. Pure, unit-tested.
    static func networkRows(ifconfig: String, ports: String, router: String?) -> [Row] {
        let interfaces = Dictionary(NetworkInfo.parseIfconfig(ifconfig).map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        let hardware = parseHardwareAddresses(ports)
        var rows: [Row] = []
        for port in hardware {
            let info = interfaces[port.device]
            let isWiFi = NetworkInfo.linkKind(port: port.name) == .wifi
            let connected = info.map { $0.isActive && !$0.ipv4.isEmpty } ?? false
            guard isWiFi || connected, !port.device.hasPrefix("bridge") else { continue }
            let name = port.name.replacingOccurrences(of: "Wi-Fi", with: "Wi‑Fi")
            rows.append(Row(label: "\(name) IP address", value: connected ? info!.ipv4.joined(separator: ", ") : "Not connected"))
            if let address = port.mac {
                rows.append(Row(label: "\(name) MAC address", value: address))
                if let seen = info?.mac, seen.lowercased() != address.lowercased(), connected {
                    rows.append(Row(label: "\(name) private address", value: "\(seen) (what this network sees)"))
                }
            }
        }
        if let router { rows.append(Row(label: "Router", value: router)) }
        return rows
    }

    /// Every hardware port with its device and MAC address, from `networksetup -listallhardwareports`. Pure, unit-tested.
    static func parseHardwareAddresses(_ text: String) -> [(name: String, device: String, mac: String?)] {
        var ports: [(name: String, device: String, mac: String?)] = []
        for line in text.split(separator: "\n") {
            if line.hasPrefix("Hardware Port: ") {
                ports.append((String(line.dropFirst("Hardware Port: ".count)), "", nil))
            } else if line.hasPrefix("Device: "), !ports.isEmpty {
                ports[ports.count - 1].device = String(line.dropFirst("Device: ".count))
            } else if line.hasPrefix("Ethernet Address: "), !ports.isEmpty {
                let value = String(line.dropFirst("Ethernet Address: ".count))
                ports[ports.count - 1].mac = value.contains(":") ? value : nil
            }
        }
        return ports.filter { !$0.device.isEmpty }
    }

    /// Every row as "Label: value" lines under each section's title, for Copy all.
    static func text(_ sections: [Section]) -> String {
        sections.map { section in
            ([section.title] + section.rows.map { "\($0.label): \($0.value)" }).joined(separator: "\n")
        }.joined(separator: "\n\n") + "\n"
    }

    /// "494 GB (331 GB free)" for the startup disk.
    private static func storage() -> String? {
        let values = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey])
        guard let total = values?.volumeTotalCapacity else { return nil }
        let free = values?.volumeAvailableCapacityForImportantUsage.map { " (\(size(Int64($0))) free)" } ?? ""
        return size(Int64(total)) + free
    }

    /// Whole gigabytes, or terabytes with one decimal from 1,000 GB: "494 GB", "1.8 TB". Pure, unit-tested.
    static func size(_ bytes: Int64) -> String {
        let gb = Double(bytes) / 1e9
        return gb >= 1000 ? String(format: "%.1f TB", gb / 1000) : "\(Int(gb.rounded())) GB"
    }

    /// "26.1 (25B78)".
    static func macOSVersion() -> String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let number = "\(v.majorVersion).\(v.minorVersion)" + (v.patchVersion > 0 ? ".\(v.patchVersion)" : "")
        let build = Dock.sysctl("kern.osversion")
        return build.isEmpty ? number : "\(number) (\(build))"
    }

    /// A text property of the Mac's platform device, e.g. its serial number.
    static func platformValue(_ key: String) -> String? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        return IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
    }

    /// When the Mac last started up (`kern.boottime`).
    static func lastRestart() -> Date? {
        var boot = timeval()
        var size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &boot, &size, nil, 0) == 0, boot.tv_sec > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(boot.tv_sec))
    }
}

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Network helpers that work the same on macOS and Windows (Winsock, in `WinSock.swift`): TCP connects, name lookups,
/// IPv4 math, ping output. The commands use them only on this computer's local network.
public enum Net {
    // MARK: - TCP

    public enum TCPResult: Equatable {
        /// Connected (something listens on the port).
        case open(ms: Double)
        /// The host answered "nothing here" (RST): it's up and its network stack works.
        case refused(ms: Double)
        /// No answer in time (filtered, or the host is down).
        case timeout
        case error(String)

        /// The host answered at all (open or refused).
        public var answered: Bool {
            switch self { case .open, .refused: true; default: false }
        }
        public var isOpen: Bool { if case .open = self { true } else { false } }
    }

    /// One TCP handshake to an IPv4 address, with a timeout. Never sends data.
    public static func tcpConnect(_ ip: String, port: UInt16, timeout: TimeInterval = 2) async -> TCPResult {
        await withCheckedContinuation { c in
            DispatchQueue.global(qos: .userInitiated).async { c.resume(returning: tcpConnectSync(ip, port: port, timeout: timeout)) }
        }
    }

    public static func tcpConnectSync(_ ip: String, port: UInt16, timeout: TimeInterval) -> TCPResult {
        #if os(Windows)
        return WinSock.tcpConnect(ip, port: port, timeout: timeout)
        #else
        #if canImport(Darwin)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #else
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard fd >= 0 else { return .error("socket failed") }
        defer { close(fd) }
        #if canImport(Darwin)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        #endif
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var addr = sockaddr_in()
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1 else { return .error("not an IPv4 address") }

        let start = Date()
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        func ms() -> Double { Date().timeIntervalSince(start) * 1000 }
        if rc == 0 { return .open(ms: ms()) }
        if errno == ECONNREFUSED { return .refused(ms: ms()) }
        guard errno == EINPROGRESS else { return .error(String(cString: strerror(errno))) }

        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let ready = poll(&pfd, 1, Int32(timeout * 1000))
        guard ready > 0 else { return .timeout }
        var err: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
        switch err {
        case 0: return .open(ms: ms())
        case ECONNREFUSED: return .refused(ms: ms())
        case ETIMEDOUT, EHOSTUNREACH, ENETUNREACH, EHOSTDOWN: return .timeout
        default: return .error(String(cString: strerror(err)))
        }
        #endif
    }

    // MARK: - Names

    /// The IPv4 addresses a name resolves to (the system's resolver), and how long it took. Empty = lookup failed.
    public static func resolve(_ host: String, timeout: TimeInterval = 5) async -> (addresses: [String], ms: Double) {
        let start = Date()
        let addresses: [String] = await withCheckedContinuation { c in
            DispatchQueue.global(qos: .userInitiated).async {
                #if os(Windows)
                c.resume(returning: WinSock.resolve(host))
                #else
                var hints = addrinfo()
                hints.ai_family = AF_INET
                #if canImport(Darwin)
                hints.ai_socktype = SOCK_STREAM
                #else
                hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
                #endif
                var result: UnsafeMutablePointer<addrinfo>?
                guard getaddrinfo(host, nil, &hints, &result) == 0 else { c.resume(returning: []); return }
                defer { freeaddrinfo(result) }
                var out: [String] = []
                var p = result
                while let info = p {
                    if let sa = info.pointee.ai_addr, info.pointee.ai_family == AF_INET {
                        let text = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin -> String in
                            var a = sin.pointee.sin_addr
                            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                            inet_ntop(AF_INET, &a, &buf, socklen_t(INET_ADDRSTRLEN))
                            return String(cString: buf)
                        }
                        if !out.contains(text) { out.append(text) }
                    }
                    p = info.pointee.ai_next
                }
                c.resume(returning: out)
                #endif
            }
        }
        return (addresses, Date().timeIntervalSince(start) * 1000)
    }

    /// The name an IPv4 address has on the network (reverse DNS, mDNS on macOS), or nil.
    public static func reverseName(_ ip: String) async -> String? {
        await withCheckedContinuation { c in
            DispatchQueue.global(qos: .userInitiated).async {
                #if os(Windows)
                c.resume(returning: WinSock.reverseName(ip))
                #else
                var addr = sockaddr_in()
                #if canImport(Darwin)
                addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                #endif
                addr.sin_family = sa_family_t(AF_INET)
                guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1 else { c.resume(returning: nil); return }
                var host = [CChar](repeating: 0, count: 1025)
                let rc = withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        getnameinfo($0, socklen_t(MemoryLayout<sockaddr_in>.size), &host, socklen_t(host.count), nil, 0, NI_NAMEREQD)
                    }
                }
                let name = rc == 0 ? String(cString: host) : nil
                c.resume(returning: name == ip ? nil : name)
                #endif
            }
        }
    }

    // MARK: - IPv4

    public static func ipv4Value(_ s: String) -> UInt32? {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var value: UInt32 = 0
        for p in parts {
            guard let n = UInt32(p), n <= 255, !p.isEmpty, p.allSatisfy(\.isNumber) else { return nil }
            value = value << 8 | n
        }
        return value
    }

    public static func ipv4String(_ v: UInt32) -> String {
        "\(v >> 24 & 255).\(v >> 16 & 255).\(v >> 8 & 255).\(v & 255)"
    }

    public static func isIPv4(_ s: String) -> Bool { ipv4Value(s) != nil }

    /// Private, link-local or loopback: an address on a local network, not on the internet.
    public static func isLocal(_ ip: String) -> Bool {
        guard let v = ipv4Value(ip) else { return false }
        let a = v >> 24, b = v >> 16 & 255
        return a == 10 || a == 127 || (a == 172 && (16...31).contains(b)) || (a == 192 && b == 168) || (a == 169 && b == 254)
            || (a == 100 && (64...127).contains(b))
    }

    /// The other host addresses on `ip`'s subnet, at most `limit` (a /22 or smaller is scanned whole).
    public static func subnetHosts(ip: String, prefix: Int, limit: Int = 1024) -> [String] {
        guard let v = ipv4Value(ip), (1...30).contains(prefix) else { return [] }
        let mask: UInt32 = prefix == 0 ? 0 : ~UInt32(0) << (32 - prefix)
        let network = v & mask
        let size = (~mask) &+ 1
        guard size > 2, Int(size) - 2 <= limit else { return [] }
        return (1..<size - 1).map { network + $0 }.filter { $0 != v }.map(ipv4String)
    }

    /// "255.255.255.0" or "0xffffff00" → 24.
    public static func prefixLength(netmask: String) -> Int? {
        if netmask.hasPrefix("0x"), let v = UInt32(netmask.dropFirst(2), radix: 16) { return v.nonzeroBitCount }
        return ipv4Value(netmask)?.nonzeroBitCount
    }

    public static func sameSubnet(_ a: String, _ b: String, prefix: Int) -> Bool {
        guard let x = ipv4Value(a), let y = ipv4Value(b), (0...32).contains(prefix) else { return false }
        let mask: UInt32 = prefix == 0 ? 0 : ~UInt32(0) << (32 - prefix)
        return x & mask == y & mask
    }

    // MARK: - Ping

    public struct PingResult: Equatable {
        public var sent: Int
        public var received: Int
        public var avgMs: Double?
        /// Each reply's time, by sequence number (missing = lost).
        public var replies: [Int: Double] = [:]
        public var lossPercent: Double { sent == 0 ? 100 : Double(sent - received) / Double(sent) * 100 }
        public init(sent: Int, received: Int, avgMs: Double?, replies: [Int: Double] = [:]) {
            self.sent = sent
            self.received = received
            self.avgMs = avgMs
            self.replies = replies
        }
    }

    /// Parses `ping` output from macOS, Linux (iputils and busybox) or Windows.
    public static func parsePing(_ text: String) -> PingResult? {
        if !text.contains("icmp_seq"), !text.contains("packets transmitted"), text.contains("TTL=") || text.contains("Pinging ") {
            return parseWindowsPing(text)
        }
        var replies: [Int: Double] = [:]
        var sent: Int?, received: Int?, avg: Double?
        for line in text.split(separator: "\n") {
            let l = String(line)
            if let seqRange = l.range(of: "icmp_seq="), let timeRange = l.range(of: "time=") {
                let seq = Int(l[seqRange.upperBound...].prefix { $0.isNumber })
                let time = Double(l[timeRange.upperBound...].prefix { $0.isNumber || $0 == "." })
                if let seq, let time { replies[seq] = time }
            }
            if l.contains("packets transmitted") {
                let numbers = l.split(whereSeparator: { $0 == " " || $0 == "," }).compactMap { Int($0) }
                if numbers.count >= 2 { sent = numbers[0]; received = numbers[1] }
            }
            if l.contains("min/avg/max"), let eq = l.range(of: "= ") {
                let parts = l[eq.upperBound...].split(separator: "/")
                if parts.count >= 2 { avg = Double(parts[1]) }
            }
        }
        guard let sent, let received else { return nil }
        return PingResult(sent: sent, received: received, avgMs: avg, replies: replies)
    }

    /// Parses Windows `ping -n` output. Windows translates its words, so this relies on the layout instead: one line
    /// per ping between the "Pinging …" line and the first blank line; a reply is a line with `TTL=` (Windows'
    /// "Destination host unreachable" lines count as received in its own totals, but aren't replies). Numbered from 1.
    ///
    ///     Pinging 192.168.1.1 with 32 bytes of data:
    ///     Reply from 192.168.1.1: bytes=32 time=3ms TTL=64
    ///     Reply from 192.168.1.1: bytes=32 time<1ms TTL=64
    ///     Request timed out.
    public static func parseWindowsPing(_ text: String) -> PingResult? {
        let lines = text.replacingOccurrences(of: "\r", with: "").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let start = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return nil }
        var replies: [Int: Double] = [:]
        var seq = 0
        for line in lines[(start + 1)...] {
            if line.trimmingCharacters(in: .whitespaces).isEmpty { break }
            seq += 1
            guard line.contains("TTL=") else { continue }
            // "time=3ms", "time<1ms", "Zeit=3ms", "temps=3 ms": the number before "ms".
            var time = 0.5
            if let ms = line.range(of: "ms", options: .backwards) {
                let digits = line[..<ms.lowerBound].reversed().drop { $0 == " " }.prefix { $0.isNumber }
                if let v = Double(String(digits.reversed())) { time = line[..<ms.lowerBound].hasSuffix("<1") ? 0.5 : v }
            }
            replies[seq] = time
        }
        guard seq > 0 else { return nil }
        let avg = replies.isEmpty ? nil : replies.values.reduce(0, +) / Double(replies.count)
        return PingResult(sent: seq, received: replies.count, avgMs: avg, replies: replies)
    }

    /// Pings `host` `count` times, `interval` seconds apart, waiting up to `wait` seconds for each reply.
    /// macOS and Linux spell the options differently; Windows always waits a second between pings.
    public static func ping(_ host: String, count: Int = 3, interval: Double = 0.2, wait: Int = 1) async -> PingResult? {
        #if os(Windows)
        let args = ["-n", "\(count)", "-w", "\(wait * 1000)", "-4", host]
        let out = await Exec.run("ping", args, timeout: Double(count) * 1.0 + Double(wait) + 5)
        return parseWindowsPing(out.text)
        #elseif os(macOS)
        let args = ["-c", "\(count)", "-i", String(format: "%.1f", max(interval, 0.1)), "-W", "\(wait * 1000)", "-t", "\(count * max(1, Int(interval.rounded(.up))) + wait + 1)", "-n", host]
        let out = await Exec.run("/sbin/ping", args, timeout: Double(count) * max(interval, 0.1) + Double(wait) + 5)
        #else
        let args = ["-c", "\(count)", "-i", String(format: "%.1f", max(interval, 0.2)), "-W", "\(wait)", "-n", host]
        let out = await Exec.run("ping", args, timeout: Double(count) * max(interval, 0.2) + Double(wait) + 5)
        #endif
        return parsePing(out.text)
    }

    // MARK: - Processes

    public struct ProcessUse: Equatable {
        public var pid: Int
        public var cpuPercent: Double
        public var memoryMB: Double
        public var name: String
        public init(pid: Int, cpuPercent: Double, memoryMB: Double, name: String) {
            self.pid = pid
            self.cpuPercent = cpuPercent
            self.memoryMB = memoryMB
            self.name = name
        }
    }

    /// Parses `ps -A -o pid=,pcpu=,rss=,comm=` (no header): pid, %CPU, resident KB, command.
    public static func parsePS(_ text: String) -> [ProcessUse] {
        text.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard parts.count == 4, let pid = Int(parts[0]), let cpu = Double(parts[1].replacingOccurrences(of: ",", with: ".")),
                  let rss = Double(parts[2]) else { return nil }
            let command = String(parts[3]).trimmingCharacters(in: .whitespaces)
            let name = (command as NSString).lastPathComponent
            return ProcessUse(pid: pid, cpuPercent: cpu, memoryMB: rss / 1024, name: name.isEmpty ? command : name)
        }
    }

    /// Every process's processor and memory use (macOS and Linux `ps`).
    public static func processes() async -> [ProcessUse] {
        #if os(Windows)
        return []   // Windows reads processes with Get-Process (NetfixWindows).
        #else
        #if os(macOS)
        let out = await Exec.run("/bin/ps", ["-A", "-c", "-o", "pid=,pcpu=,rss=,comm="], timeout: 10)
        #else
        let out = await Exec.run("ps", ["-A", "-o", "pid=,pcpu=,rss=,comm="], timeout: 10)
        #endif
        return parsePS(out.text).filter { $0.pid != Int(ProcessInfo.processInfo.processIdentifier) }
        #endif
    }
}

extension Net {
    /// Asks one DNS server for `name`'s address over UDP and says whether it answered with an address. Layer 4 asks
    /// only DNS servers on the local network (usually the router), never internet servers. The query is a plain DNS
    /// packet; nothing else is sent.
    public static func dnsQuery(server: String, name: String = "www.apple.com", timeout: TimeInterval = 2) async -> Bool {
        await withCheckedContinuation { c in
            DispatchQueue.global(qos: .userInitiated).async { c.resume(returning: dnsQuerySync(server: server, name: name, timeout: timeout)) }
        }
    }

    /// The DNS query packet: header (id, recursion desired, one question), then the name, type A, class IN.
    public static func dnsPacket(name: String, id: UInt16) -> [UInt8] {
        var p: [UInt8] = [UInt8(id >> 8), UInt8(id & 0xff), 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0]
        for label in name.split(separator: ".") {
            let bytes = Array(label.utf8.prefix(63))
            p.append(UInt8(bytes.count))
            p += bytes
        }
        p += [0, 0, 1, 0, 1]
        return p
    }

    /// True when `reply` answers query `id` without an error and with at least one answer record.
    public static func dnsReplyHasAnswer(_ reply: [UInt8], id: UInt16) -> Bool {
        guard reply.count >= 12, reply[0] == UInt8(id >> 8), reply[1] == UInt8(id & 0xff), reply[2] & 0x80 != 0 else { return false }
        let rcode = reply[3] & 0x0f
        let answers = Int(reply[6]) << 8 | Int(reply[7])
        return rcode == 0 && answers > 0
    }

    static func dnsQuerySync(server: String, name: String, timeout: TimeInterval) -> Bool {
        #if os(Windows)
        return WinSock.dnsQuery(server: server, packet: { dnsPacket(name: name, id: $0) }, check: dnsReplyHasAnswer, timeout: timeout)
        #else
        #if canImport(Darwin)
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        #else
        let fd = socket(AF_INET, Int32(SOCK_DGRAM.rawValue), 0)
        #endif
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(53).bigEndian
        guard inet_pton(AF_INET, server, &addr.sin_addr) == 1 else { return false }
        let id = UInt16.random(in: 1...UInt16.max)
        let packet = dnsPacket(name: name, id: id)
        let sent = packet.withUnsafeBytes { buf in
            withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, buf.baseAddress, buf.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard sent == packet.count else { return false }
        let deadline = Date().addingTimeInterval(timeout)
        var buffer = [UInt8](repeating: 0, count: 1500)
        while Date() < deadline {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, Int32(max(1, deadline.timeIntervalSinceNow * 1000))) > 0 else { return false }
            let n = recv(fd, &buffer, buffer.count, 0)
            if n > 0, dnsReplyHasAnswer(Array(buffer.prefix(n)), id: id) { return true }
            if n > 0, buffer[0] == UInt8(id >> 8), buffer[1] == UInt8(id & 0xff) { return false }
        }
        return false
        #endif
    }
}

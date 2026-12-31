#if os(Windows)
import Foundation
import WinSDK

/// Windows sockets (Winsock) for `Net`: the same TCP handshake, name lookups and DNS query as the POSIX code in
/// `Net.swift`. Look-only like everything else: a TCP connect never sends data, the DNS query is one plain packet.
/// Winsock's macros don't come through to Swift, so their values are written out here.
enum WinSock {
    static let FIONBIO = Int32(bitPattern: 0x8004_667E)
    static let SOL_SOCKET: Int32 = 0xFFFF
    static let SO_ERROR: Int32 = 0x1007
    static let SO_RCVTIMEO: Int32 = 0x1006
    static let NI_NAMEREQD: Int32 = 0x04
    static let WSAEWOULDBLOCK: Int32 = 10035
    static let WSAECONNREFUSED: Int32 = 10061
    static let WSAETIMEDOUT: Int32 = 10060
    static let WSAENETUNREACH: Int32 = 10051
    static let WSAEHOSTUNREACH: Int32 = 10065
    static let invalid = ~SOCKET(0)

    /// Winsock must be started once per process (Foundation may already have done it; a second start is harmless).
    static let started: Bool = {
        var data = WSADATA()
        return WSAStartup(0x0202, &data) == 0
    }()

    static func address(_ ip: String, port: UInt16) -> sockaddr_in? {
        var addr = sockaddr_in()
        addr.sin_family = ADDRESS_FAMILY(AF_INET)
        addr.sin_port = port.bigEndian
        let ok = ip.withCString { inet_pton(AF_INET, $0, &addr.sin_addr) }
        return ok == 1 ? addr : nil
    }

    static func tcpConnect(_ ip: String, port: UInt16, timeout: TimeInterval) -> Net.TCPResult {
        guard started else { return .error("Winsock didn't start") }
        guard var addr = address(ip, port: port) else { return .error("not an IPv4 address") }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd != invalid else { return .error("socket failed") }
        defer { closesocket(fd) }
        var nonBlocking: u_long = 1
        _ = ioctlsocket(fd, FIONBIO, &nonBlocking)

        let start = Date()
        func ms() -> Double { Date().timeIntervalSince(start) * 1000 }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, Int32(MemoryLayout<sockaddr_in>.size)) }
        }
        if rc == 0 { return .open(ms: ms()) }
        let first = WSAGetLastError()
        if first == WSAECONNREFUSED { return .refused(ms: ms()) }
        guard first == WSAEWOULDBLOCK else { return .error("connect failed (\(first))") }

        // Connected → writable; failed (refused, unreachable) → in the "except" set.
        var writable = fd_set()
        writable.fd_count = 1
        writable.fd_array.0 = fd
        var failed = fd_set()
        failed.fd_count = 1
        failed.fd_array.0 = fd
        var wait = timeval(tv_sec: Int32(timeout), tv_usec: Int32((timeout - Double(Int(timeout))) * 1_000_000))
        let ready = select(0, nil, &writable, &failed, &wait)
        guard ready > 0 else { return .timeout }
        if writable.fd_count > 0 { return .open(ms: ms()) }
        var err: Int32 = 0
        var len = Int32(MemoryLayout<Int32>.size)
        _ = withUnsafeMutableBytes(of: &err) { getsockopt(fd, SOL_SOCKET, SO_ERROR, $0.baseAddress?.assumingMemoryBound(to: CChar.self), &len) }
        switch err {
        case WSAECONNREFUSED: return .refused(ms: ms())
        case WSAETIMEDOUT, WSAEHOSTUNREACH, WSAENETUNREACH, 0: return .timeout
        default: return .error("connect failed (\(err))")
        }
    }

    static func resolve(_ host: String) -> [String] {
        guard started else { return [] }
        var hints = ADDRINFOA()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<ADDRINFOA>?
        guard getaddrinfo(host, nil, &hints, &result) == 0 else { return [] }
        defer { freeaddrinfo(result) }
        var out: [String] = []
        var p = result
        while let info = p {
            if let sa = info.pointee.ai_addr, info.pointee.ai_family == AF_INET {
                let text = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin -> String in
                    var a = sin.pointee.sin_addr
                    var buf = [CChar](repeating: 0, count: 22)
                    _ = inet_ntop(AF_INET, &a, &buf, buf.count)
                    return String(cString: buf)
                }
                if !out.contains(text) { out.append(text) }
            }
            p = info.pointee.ai_next
        }
        return out
    }

    static func reverseName(_ ip: String) -> String? {
        guard started, var addr = address(ip, port: 0) else { return nil }
        var host = [CChar](repeating: 0, count: 1025)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getnameinfo($0, Int32(MemoryLayout<sockaddr_in>.size), &host, DWORD(host.count), nil, 0, NI_NAMEREQD)
            }
        }
        let name = rc == 0 ? String(cString: host) : nil
        return name == ip ? nil : name
    }

    /// One UDP DNS query; true when `check` accepts a reply.
    static func dnsQuery(server: String, packet: (UInt16) -> [UInt8], check: ([UInt8], UInt16) -> Bool, timeout: TimeInterval) -> Bool {
        guard started, var addr = address(server, port: 53) else { return false }
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd != invalid else { return false }
        defer { closesocket(fd) }
        var waitMs = DWORD(max(1, timeout * 1000))
        _ = withUnsafeBytes(of: &waitMs) {
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, $0.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(MemoryLayout<DWORD>.size))
        }
        let id = UInt16.random(in: 1...UInt16.max)
        let bytes = packet(id)
        let sent = bytes.withUnsafeBytes { buf in
            withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, buf.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(buf.count), 0, $0, Int32(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard sent == Int32(bytes.count) else { return false }
        let deadline = Date().addingTimeInterval(timeout)
        var buffer = [CChar](repeating: 0, count: 1500)
        while Date() < deadline {
            let n = recv(fd, &buffer, Int32(buffer.count), 0)
            guard n > 0 else { return false }   // timed out or failed
            let reply = buffer.prefix(Int(n)).map { UInt8(bitPattern: $0) }
            if check(reply, id) { return true }
            if reply.count >= 2, reply[0] == UInt8(id >> 8), reply[1] == UInt8(id & 0xff) { return false }
        }
        return false
    }
}
#endif

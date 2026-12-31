import Foundation
import Network

/// Resolves a continuation exactly once, even when callbacks race with a timeout.
private final class Once<T>: @unchecked Sendable {   // guarded by `lock`
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?

    init(_ continuation: CheckedContinuation<T, Never>) { self.continuation = continuation }

    func resume(_ value: T) {
        lock.lock()
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume(returning: value)
    }
}

enum TCPProbe {
    enum Outcome: Equatable {
        case open(ms: Double)
        case refused
        case timedOut
        case failed(String)

        /// Open or refused both prove the remote TCP stack answered.
        var answered: Bool {
            switch self {
            case .open, .refused: true
            default: false
            }
        }

        var description: String {
            switch self {
            case .open(let ms): String(format: "open (%.0f ms)", ms)
            case .refused: "refused"
            case .timedOut: "no answer"
            case .failed(let reason): reason
            }
        }
    }

    static func probe(host: String, port: UInt16, timeout: TimeInterval = 3) async -> Outcome {
        await withCheckedContinuation { continuation in
            let once = Once(continuation)
            let queue = DispatchQueue(label: "netfix.tcp-probe")
            let connection = NWConnection(host: NWEndpoint.Host(host),
                                          port: NWEndpoint.Port(rawValue: port)!,
                                          using: .tcp)
            let start = Date()

            @Sendable func finish(_ outcome: Outcome) {
                connection.cancel()
                once.resume(outcome)
            }

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(.open(ms: Date().timeIntervalSince(start) * 1000))
                case .waiting(let error), .failed(let error):
                    if case .posix(.ECONNREFUSED) = error { finish(.refused) }
                    else { finish(.failed(error.localizedDescription)) }
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { finish(.timedOut) }
        }
    }
}

enum LoopbackProbe {
    /// Opens a TCP listener on 127.0.0.1 and connects to it, proving this Mac's own
    /// TCP/IP stack works. (Pinging 127.0.0.1 is unreliable: firewall stealth mode drops it.)
    static func tcpSelfTest(timeout: TimeInterval = 3) async -> TCPProbe.Outcome {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        guard let listener = try? NWListener(using: parameters) else { return .failed("Could not open a listener") }
        defer { listener.cancel() }
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) { connection.cancel() }
        }

        let port: UInt16? = await withCheckedContinuation { continuation in
            let once = Once<UInt16?>(continuation)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: once.resume(listener.port?.rawValue)
                case .failed, .cancelled: once.resume(nil)
                default: break
                }
            }
            listener.start(queue: DispatchQueue(label: "netfix.loopback"))
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { once.resume(nil) }
        }
        guard let port else { return .failed("Listener didn't start") }
        return await TCPProbe.probe(host: "127.0.0.1", port: port, timeout: timeout)
    }
}

/// Asks a DNS server a question over UDP and reports whether it answered at all.
/// Only ever pointed at servers on the local network (Layer 4); Netfix never contacts internet servers.
enum DNSServerProbe {
    enum Outcome: Equatable {
        case answered(ms: Double)
        case noAnswer
        case failed(String)
    }

    /// The question asked: the reverse (PTR) name of the server's own address. Resolvers answer
    /// private reverse names themselves, so this works without the internet.
    static func queryName(for server: String) -> String {
        if let v4 = NetworkInfo.ipv4Value(server) {
            return (0..<4).map { String((v4 >> (8 * UInt32($0))) & 0xFF) }.joined(separator: ".") + ".in-addr.arpa"
        }
        return "localhost"
    }

    /// Builds a standard DNS query packet (RFC 1035) for one question.
    static func buildQuery(id: UInt16, name: String, type: UInt16) -> Data {
        var packet = Data([UInt8(id >> 8), UInt8(id & 0xFF),
                           0x01, 0x00,            // flags: recursion desired
                           0x00, 0x01,            // 1 question
                           0, 0, 0, 0, 0, 0])     // no answer/authority/additional records
        for label in name.split(separator: ".") {
            let bytes = Array(label.utf8.prefix(63))
            packet.append(UInt8(bytes.count))
            packet.append(contentsOf: bytes)
        }
        packet.append(0)
        packet.append(contentsOf: [UInt8(type >> 8), UInt8(type & 0xFF), 0x00, 0x01])   // class IN
        return packet
    }

    /// True when `data` is a DNS response to the query with this ID (any result code counts).
    static func isResponse(_ data: Data, to id: UInt16) -> Bool {
        let bytes = [UInt8](data.prefix(3))
        guard bytes.count == 3 else { return false }
        return UInt16(bytes[0]) << 8 | UInt16(bytes[1]) == id && bytes[2] & 0x80 != 0
    }

    static func query(server: String, port: UInt16 = 53, timeout: TimeInterval = 3) async -> Outcome {
        let host = server.components(separatedBy: "%")[0]
        let id = UInt16.random(in: 1...UInt16.max)
        let packet = buildQuery(id: id, name: queryName(for: host), type: 12)   // 12 = PTR

        return await withCheckedContinuation { continuation in
            let once = Once(continuation)
            let queue = DispatchQueue(label: "netfix.dns-probe")
            let connection = NWConnection(host: NWEndpoint.Host(server), port: NWEndpoint.Port(rawValue: port)!, using: .udp)
            let start = Date()

            @Sendable func finish(_ outcome: Outcome) {
                connection.cancel()
                once.resume(outcome)
            }

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    connection.send(content: packet, completion: .contentProcessed { error in
                        if let error { finish(.failed(error.localizedDescription)) }
                    })
                    connection.receiveMessage { data, _, _, error in
                        if let data, isResponse(data, to: id) {
                            finish(.answered(ms: Date().timeIntervalSince(start) * 1000))
                        } else if let error {
                            finish(.failed(error.localizedDescription))
                        }
                    }
                case .failed(let error):
                    finish(.failed(error.localizedDescription))
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { finish(.noAnswer) }
        }
    }
}

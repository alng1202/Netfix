import Foundation
import Network

/// Whether macOS lets Netfix talk to devices on the local network (Privacy & Security → Local Network, macOS 15
/// and later). macOS asks once; if the user says no, connections to the router and printers quietly fail, which
/// would look like "Your Mac can't reach your router". So the checkup asks first and skips those checks instead.
enum LocalNetworkAccess {
    /// A quick UDP "connection" to the router (nothing is sent). Refused with `localNetworkDenied` → true.
    /// Waits up to `timeout` while macOS's own prompt may be showing; a yes in that time counts.
    static func denied(gateway: String, timeout: TimeInterval = 5) async -> Bool {
        let connection = NWConnection(host: NWEndpoint.Host(gateway), port: 53, using: .udp)
        let result = Result()
        return await withCheckedContinuation { done in
            func finish(_ denied: Bool) {
                guard result.finish() else { return }
                connection.cancel()
                done.resume(returning: denied)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(false)
                case .failed: finish(connection.currentPath?.unsatisfiedReason == .localNetworkDenied)
                default: break   // .waiting: maybe macOS's prompt is up; keep waiting until the timeout
                }
            }
            connection.start(queue: .global(qos: .userInitiated))
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                finish(connection.currentPath?.unsatisfiedReason == .localNetworkDenied)
            }
        }
    }

    /// Lets `finish` run once, from whichever callback gets there first.
    private final class Result: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        /// True the first time only.
        func finish() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
    }

    /// Why the router and printer checks were skipped, shown in place of their result.
    static let skippedReason = "Skipped: Netfix isn't allowed on your local network (Privacy & Security → Local Network)"
}

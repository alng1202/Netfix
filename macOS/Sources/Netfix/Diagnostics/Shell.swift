import Foundation

/// Runs macOS command-line networking tools (ifconfig, route, arp, ping, …).
enum Shell {
    struct Output {
        let status: Int32
        let text: String
        var succeeded: Bool { status == 0 }
    }

    static func run(_ path: String, _ arguments: [String], timeout: TimeInterval = 10) async -> Output {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: path)
                process.arguments = arguments
                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = pipe

                do {
                    try process.run()
                } catch {
                    continuation.resume(returning: Output(status: -1, text: error.localizedDescription))
                    return
                }

                let killer = DispatchWorkItem { if process.isRunning { process.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)

                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                killer.cancel()
                continuation.resume(returning: Output(status: process.terminationStatus,
                                                      text: String(decoding: data, as: UTF8.self)))
            }
        }
    }
}

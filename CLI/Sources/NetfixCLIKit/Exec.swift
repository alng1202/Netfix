import Foundation

/// Runs a command-line tool and returns its output (stdout and stderr together). Works on macOS, Linux and Windows.
/// A missing tool returns status -1, never throws.
public enum Exec {
    public struct Output {
        public let status: Int32
        public let text: String
        public var succeeded: Bool { status == 0 }
    }

    public static func run(_ path: String, _ arguments: [String], timeout: TimeInterval = 10,
                           environment: [String: String] = [:]) async -> Output {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: runSync(path, arguments, timeout: timeout, environment: environment))
            }
        }
    }

    /// `environment`: extra variables on top of this process's.
    public static func runSync(_ path: String, _ arguments: [String], timeout: TimeInterval = 10,
                               environment: [String: String] = [:]) -> Output {
        guard let executable = resolve(path) else { return Output(status: -1, text: "\(path): not found") }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        var env = ProcessInfo.processInfo.environment
        env["LC_ALL"] = "C"   // English, dot decimals: what the parsers expect
        env["LANG"] = "C"
        env.merge(environment) { _, new in new }
        process.environment = env
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return Output(status: -1, text: error.localizedDescription) }
        let killer = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        killer.cancel()
        return Output(status: process.terminationStatus, text: String(decoding: data, as: UTF8.self))
    }

    /// A full path stays as it is; a bare name ("ip") is looked up in the usual system folders, since SSH sessions
    /// have a short PATH. On Windows the PATH is split on ";" and ".exe" is added when missing.
    public static func resolve(_ name: String) -> String? {
        let fm = FileManager.default
        let env = ProcessInfo.processInfo.environment
        #if os(Windows)
        let names = name.lowercased().hasSuffix(".exe") ? [name] : [name + ".exe", name]
        if name.contains("\\") || name.contains("/") || name.contains(":") { return names.first { fm.fileExists(atPath: $0) } }
        let root = env["SystemRoot"] ?? env["SYSTEMROOT"] ?? "C:\\Windows"
        let path = (env["Path"] ?? env["PATH"] ?? "").split(separator: ";").map(String.init)
        for dir in path + [root + "\\System32", root + "\\System32\\WindowsPowerShell\\v1.0", root] {
            for n in names {
                let candidate = dir.hasSuffix("\\") ? dir + n : dir + "\\" + n
                if fm.fileExists(atPath: candidate) { return candidate }
            }
        }
        return nil
        #else
        if name.contains("/") { return fm.isExecutableFile(atPath: name) ? name : nil }
        let path = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        for dir in path + ["/usr/sbin", "/usr/bin", "/sbin", "/bin", "/usr/local/sbin", "/usr/local/bin"] {
            let candidate = dir + "/" + name
            if fm.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
        #endif
    }

    /// Reads a small text file (`/proc`, `/sys`), trimmed; nil when missing or unreadable.
    public static func read(_ path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}

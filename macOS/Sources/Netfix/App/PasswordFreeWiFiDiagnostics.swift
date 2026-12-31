import Foundation

/// macOS's Wi‑Fi diagnostics (`wdutil diagnose`) without a password. The installer (or `macOS/scripts/install-cli.sh`)
/// puts a root-owned script at `helper` and a sudoers rule, `/etc/sudoers.d/netfix`, that lets `sudo -n` run only
/// that script, with no arguments (full diagnostics, printed as a tar holding wdutil's .tar.gz), `info` (quick summary)
/// or `uninstall`. Without them, the diagnostic
/// report falls back to asking for the password. Use `canRunWithoutPassword` for wording only: `sudo -l` can't tell.
enum PasswordFreeWiFiDiagnostics {
    static let helper = "/Library/Application Support/Netfix/wifi-diagnostics"
    static let sudoersFile = "/etc/sudoers.d/netfix"

    /// True when the helper is installed. (The sudoers file itself isn't readable without root.)
    static var canRunWithoutPassword: Bool { isInstalled }
    static var isInstalled: Bool { FileManager.default.isExecutableFile(atPath: helper) }

    enum Outcome: Equatable {
        /// Not installed, or sudo wants a password (no rule): ask for the password instead.
        case unavailable
        case done
        /// The helper ran and failed: don't run the diagnostics a second time with a password.
        case failed
    }

    /// `wdutil diagnose` runs a full sysdiagnose: 5–10 minutes, sometimes more.
    static let timeout: TimeInterval = 20 * 60

    /// Runs the helper with `sudo -n` and unpacks its diagnostics into `folder`.
    static func collect(into folder: URL) async -> Outcome {
        guard isInstalled else { return .unavailable }
        let archive = folder.appendingPathComponent("wifi-diagnostics.tar")
        guard FileManager.default.createFile(atPath: archive.path, contents: nil),
              let out = try? FileHandle(forWritingTo: archive) else { return .failed }
        defer { try? FileManager.default.removeItem(at: archive) }
        let started = Date()
        let result = await run("/usr/bin/sudo", ["-n", helper], stdout: out, timeout: timeout)
        try? out.close()
        let size = (try? FileManager.default.attributesOfItem(atPath: archive.path)[.size] as? Int) ?? 0
        guard result.status == 0, size > 0 else {
            // No rule: sudo stops at once ("a password is required") without running anything.
            let noRule = result.errors.contains("password is required") || Date().timeIntervalSince(started) < 3
            return noRule ? .unavailable : .failed
        }
        guard await run("/usr/bin/tar", ["-xf", archive.path, "-C", folder.path], stdout: nil, timeout: 300).status == 0
        else { return .failed }
        // An empty result (an older helper, or wdutil giving up while another sysdiagnose ran) isn't a success.
        let unpacked = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return unpacked.contains { $0 != archive.lastPathComponent && !$0.hasPrefix(".") } ? .done : .failed
    }

    /// The quick Wi‑Fi summary, `wdutil info` (a few seconds): network, signal, channel, and Wi‑Fi faults and
    /// recoveries in the last hour. Nil when the helper isn't installed or sudo wants a password; never prompts.
    static func info() async -> String? {
        guard isInstalled else { return nil }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("netfix-wifi-info-\(UUID().uuidString).txt")
        guard FileManager.default.createFile(atPath: file.path, contents: nil),
              let out = try? FileHandle(forWritingTo: file) else { return nil }
        defer { try? FileManager.default.removeItem(at: file) }
        let status = await run("/usr/bin/sudo", ["-n", helper, "info"], stdout: out, timeout: 60).status
        try? out.close()
        guard status == 0, let text = try? String(contentsOf: file, encoding: .utf8),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    /// Removes the helper and its sudoers rule (the rule allows `uninstall` without a password). Used by Uninstall.
    static func uninstall() {
        guard isInstalled else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        process.arguments = ["-n", helper, "uninstall"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
    }

    /// Runs a command, writing stdout to `stdout` (or discarding it); returns its exit status and error output.
    /// Killed after `timeout`.
    private static func run(_ path: String, _ arguments: [String], stdout: FileHandle?,
                            timeout: TimeInterval) async -> (status: Int32, errors: String) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: path)
                process.arguments = arguments
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = stdout ?? FileHandle.nullDevice
                let errors = Pipe()
                process.standardError = errors
                do { try process.run() } catch { continuation.resume(returning: (-1, "")); return }
                let killer = DispatchWorkItem { if process.isRunning { process.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
                let text = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                process.waitUntilExit()
                killer.cancel()
                continuation.resume(returning: (process.terminationStatus, text))
            }
        }
    }
}

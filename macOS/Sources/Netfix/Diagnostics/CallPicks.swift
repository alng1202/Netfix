import CoreAudio
import Foundation

/// The speaker and the microphone the user chose for calls. They can be different devices, like
/// wired earbuds for sound and a desk microphone for their voice. Kept by macOS's lasting device ID
/// (`uid`), so they're found again after being unplugged. Saved in UserDefaults.
struct CallPicks: Equatable {
    struct Pick: Equatable {
        var uid: String
        var name: String
    }

    var speaker: Pick?
    var microphone: Pick?

    var isEmpty: Bool { speaker == nil && microphone == nil }

    private enum Key {
        static let speakerUID = "callSpeakerUID", speakerName = "callSpeakerName"
        static let microphoneUID = "callMicrophoneUID", microphoneName = "callMicrophoneName"
        static let keep = "keepCallPicks"
    }

    /// The saved picks (empty if none).
    static func load(_ defaults: UserDefaults = .standard) -> CallPicks {
        func pick(_ uid: String, _ name: String) -> Pick? {
            defaults.string(forKey: uid).map { Pick(uid: $0, name: defaults.string(forKey: name) ?? $0) }
        }
        return CallPicks(speaker: pick(Key.speakerUID, Key.speakerName), microphone: pick(Key.microphoneUID, Key.microphoneName))
    }

    /// Saves the picks; a nil pick is removed.
    func save(_ defaults: UserDefaults = .standard) {
        func store(_ pick: Pick?, _ uid: String, _ name: String) {
            defaults.set(pick?.uid, forKey: uid)
            defaults.set(pick?.name, forKey: name)
        }
        store(speaker, Key.speakerUID, Key.speakerName)
        store(microphone, Key.microphoneUID, Key.microphoneName)
    }

    /// "Switch back to my picks when something else connects" (on unless the user turns it off).
    static var keep: Bool {
        get { UserDefaults.standard.object(forKey: Key.keep) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: Key.keep) }
    }

    /// Each pick that's plugged in but isn't the one the Mac uses: what to switch to. Pure, unit-tested.
    func switches(outputs: [Calls.AudioDevice], inputs: [Calls.AudioDevice],
                  defaultOutput: String?, defaultInput: String?) -> (output: Calls.AudioDevice?, input: Calls.AudioDevice?) {
        func needed(_ pick: Pick?, _ devices: [Calls.AudioDevice], _ current: String?) -> Calls.AudioDevice? {
            guard let pick, pick.uid != current else { return nil }
            return devices.first { $0.uid == pick.uid }
        }
        return (needed(speaker, outputs, defaultOutput), needed(microphone, inputs, defaultInput))
    }

    /// Switches the Mac to every pick that's plugged in. Returns the devices it switched to.
    @discardableResult
    func apply() -> [Calls.AudioDevice] {
        let todo = switches(outputs: Calls.devices(input: false), inputs: Calls.devices(input: true),
                            defaultOutput: Calls.defaultDevice(input: false)?.uid, defaultInput: Calls.defaultDevice(input: true)?.uid)
        var switched: [Calls.AudioDevice] = []
        if let output = todo.output, Calls.makeDefaultOutput(output) { switched.append(output) }
        if let input = todo.input, Calls.makeDefaultInput(input) { switched.append(input) }
        return switched
    }
}

/// Keeps the Mac on the user's call picks. When a device connects (a monitor, AirPods, a dock), macOS
/// often moves sound or the microphone to it; this moves them back. It only acts when the list of
/// devices changes, so a choice the user makes in Control Center or Sound settings is left alone.
/// Event-driven (a CoreAudio listener), so it costs nothing while idle.
@MainActor
final class CallDeviceKeeper {
    /// Runs after the device list changes (and after any switch), so open lists can refresh.
    var onChange: () -> Void = {}
    private var pending: Task<Void, Never>?

    /// macOS picks its new default a moment after the device appears; wait for that, then switch back.
    static let settleDelay = Duration.milliseconds(1500)

    /// Starts listening for speakers and microphones connecting or disconnecting.
    func start() {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.devicesChanged() }
        }
    }

    /// Waits for macOS to settle, switches back to the picks if the user wants that, then refreshes.
    private func devicesChanged() {
        pending?.cancel()
        pending = Task {
            try? await Task.sleep(for: Self.settleDelay)
            guard !Task.isCancelled else { return }
            if CallPicks.keep { CallPicks.load().apply() }
            onChange()
        }
    }
}

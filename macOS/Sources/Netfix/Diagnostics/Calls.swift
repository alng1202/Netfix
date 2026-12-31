import AVFoundation
import AppKit
import AudioToolbox
import CoreAudio
import Foundation

/// The parts of this Mac that calls in Teams, Zoom and other apps depend on: speakers, microphone,
/// camera, the sound system, and whether macOS blocked a call app from the camera, microphone or
/// screen. Everything here is local, needs no password to check, and works offline.
enum Calls {
    /// What macOS calls the three permissions, and how to say them.
    enum Permission: String, CaseIterable {
        case camera = "kTCCServiceCamera", microphone = "kTCCServiceMicrophone", screen = "kTCCServiceScreenCapture"

        /// The name `tccutil reset` takes.
        var tccName: String {
            switch self {
            case .camera: "Camera"
            case .microphone: "Microphone"
            case .screen: "ScreenCapture"
            }
        }

        var thing: String {
            switch self {
            case .camera: "camera"
            case .microphone: "microphone"
            case .screen: "screen"
            }
        }

        var topic: Topic {
            switch self {
            case .camera: .camera
            case .microphone: .microphone
            case .screen: .screenSharing
            }
        }

        var settings: Fix.Destination {
            switch self {
            case .camera: .cameraPrivacy
            case .microphone: .microphonePrivacy
            case .screen: .screenRecordingPrivacy
            }
        }
    }

    /// Apps people make calls with (browsers for Google Meet and web calls), by bundle ID prefix.
    /// Helpers count as their app (e.g. `us.zoom.CptHost` is Zoom).
    static let callApps: [(prefix: String, name: String)] = [
        ("us.zoom.", "Zoom"), ("com.microsoft.teams2", "Microsoft Teams"), ("com.microsoft.teams", "Microsoft Teams"), ("com.tinyspeck.slackmacgap", "Slack"),
        ("Cisco-Systems.Spark", "Webex"), ("com.cisco.webexmeetings", "Webex"), ("com.webex.", "Webex"),
        ("com.google.Chrome", "Google Chrome"), ("com.microsoft.edgemac", "Microsoft Edge"), ("com.apple.Safari", "Safari"),
        ("org.mozilla.firefox", "Firefox"), ("com.apple.FaceTime", "FaceTime"), ("com.hnc.Discord", "Discord"),
        ("com.ringcentral.", "RingCentral"), ("com.logmein.goto", "GoTo"),
    ]

    /// The call app a bundle ID belongs to, if any.
    static func callApp(_ bundleID: String) -> String? {
        callApps.first { bundleID == $0.prefix || bundleID.hasPrefix($0.prefix.hasSuffix(".") ? $0.prefix : $0.prefix + ".") }?.name
    }

    /// A call app macOS refused the camera, microphone or screen.
    struct Denial: Equatable, Hashable {
        var permission: Permission
        var bundleID: String
        var app: String
    }

    /// How far back to look for blocked apps: people check right after a call goes wrong.
    static let lookBack = "1h"

    /// Call apps blocked from the camera, microphone or screen in the last hour, from macOS's
    /// privacy log (readable without a password; the permission list itself isn't).
    static func recentDenials() async -> [Denial] {
        let predicate = #"subsystem == "com.apple.TCC" AND category == "access" AND (eventMessage BEGINSWITH "AUTHREQ_CTX" OR eventMessage BEGINSWITH "AUTHREQ_ATTRIBUTION" OR eventMessage BEGINSWITH "AUTHREQ_RESULT")"#
        let text = await Shell.run("/usr/bin/log", ["show", "--last", lookBack, "--style", "compact", "--predicate", predicate], timeout: 40).text
        return parseDenials(text, resets: resets())
    }

    /// When Let <app> ask again last cleared each permission (key `resetKey`), so the privacy log's older
    /// "denied" lines, which stay there for the hour, don't bring the card back.
    private static let resetsDefaultsKey = "permissionResets"

    /// The key a reset is saved under: the permission's privacy-database name and the app's bundle ID.
    static func resetKey(_ permission: Permission, _ bundleID: String) -> String { permission.tccName + "|" + bundleID }

    /// The saved reset times, by `resetKey`.
    static func resets() -> [String: Date] {
        (UserDefaults.standard.dictionary(forKey: resetsDefaultsKey) as? [String: Date]) ?? [:]
    }

    /// Remembers that `service` (a `tccName`) was just reset for `bundleID`. Entries older than a day are dropped.
    static func noteReset(service: String, bundleID: String, at date: Date = Date()) {
        var all = resets().filter { date.timeIntervalSince($0.value) < 86_400 }
        all[service + "|" + bundleID] = date
        UserDefaults.standard.set(all, forKey: resetsDefaultsKey)
    }

    // MARK: - Sound (CoreAudio)

    /// A speaker or microphone, as macOS's sound settings see it.
    struct AudioDevice: Equatable {
        var id: AudioDeviceID
        var name: String
        /// nil when the device has no mute switch or volume control.
        var muted: Bool?
        var volume: Float?
        var transport: UInt32
        /// macOS's lasting ID for the device (`kAudioDevicePropertyDeviceUID`), used to play to or record from it.
        var uid: String = ""

        var isDisplay: Bool { [kAudioDeviceTransportTypeDisplayPort, kAudioDeviceTransportTypeHDMI].contains(transport) }
        var isAirPlay: Bool { transport == kAudioDeviceTransportTypeAirPlay }
        var isBuiltIn: Bool { transport == kAudioDeviceTransportTypeBuiltIn }
        /// A real device a person would pick, not a virtual one an app made for itself.
        var isPickable: Bool { ![kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate].contains(transport) }
        /// How it's connected, in everyday words.
        var connection: String {
            switch transport {
            case kAudioDeviceTransportTypeBuiltIn: "Built in"
            case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: "Bluetooth"
            case kAudioDeviceTransportTypeUSB: "USB"
            case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: "Monitor"
            case kAudioDeviceTransportTypeAirPlay: "AirPlay"
            case kAudioDeviceTransportTypeThunderbolt: "Thunderbolt"
            case kAudioDeviceTransportTypeContinuityCaptureWired, kAudioDeviceTransportTypeContinuityCaptureWireless: "iPhone"
            default: ""
            }
        }
    }

    /// The speakers or microphone macOS currently uses, or nil when there are none.
    static func defaultDevice(input: Bool) -> AudioDevice? {
        var address = AudioObjectPropertyAddress(
            mSelector: input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr,
              id != kAudioObjectUnknown else { return nil }
        return device(id, input: input)
    }

    /// Every real speaker (`input: false`) or microphone (`input: true`) the user can pick, in macOS's
    /// order. Virtual devices (Zoom's and Teams' own, screen recorders) and hidden ones are left out.
    static func devices(input: Bool) -> [AudioDevice] {
        allDevices().filter { hasStreams($0, input: input) }.compactMap { device($0, input: input) }.filter(\.isPickable)
    }

    /// Makes `device` the microphone macOS uses.
    static func makeDefaultInput(_ device: AudioDevice) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var id = device.id
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
                                          UInt32(MemoryLayout<AudioDeviceID>.size), &id) == noErr
    }

    /// The Mac's own speakers, if it has them.
    static func builtInSpeakers() -> AudioDevice? {
        allDevices().lazy.filter { hasStreams($0, input: false) }.compactMap { device($0, input: false) }.first(where: \.isBuiltIn)
    }

    /// Unmutes the device and raises its volume to at least `volume`. False if macOS won't let it.
    static func turnUp(_ device: AudioDevice, input: Bool, volume: Float) -> Bool {
        let scope = input ? kAudioDevicePropertyScopeInput : kAudioDevicePropertyScopeOutput
        var ok = false
        if device.muted != nil { ok = set(device.id, kAudioDevicePropertyMute, scope, UInt32(0)) || ok }
        if device.volume.map({ $0 < volume }) ?? false {
            let selector = input ? kAudioDevicePropertyVolumeScalar : kAudioHardwareServiceDeviceProperty_VirtualMainVolume
            ok = set(device.id, selector, scope, Float32(volume)) || ok
        }
        return ok
    }

    /// Makes `device` the speakers macOS uses.
    static func makeDefaultOutput(_ device: AudioDevice) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var id = device.id
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
                                          UInt32(MemoryLayout<AudioDeviceID>.size), &id) == noErr
    }

    /// One device's name, mute switch, volume and connection type, for output or input.
    private static func device(_ id: AudioDeviceID, input: Bool) -> AudioDevice? {
        let scope = input ? kAudioDevicePropertyScopeInput : kAudioDevicePropertyScopeOutput
        var nameAddress = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &nameAddress, 0, nil, &size, &name) == noErr, let name else { return nil }
        let volumeSelector = input ? kAudioDevicePropertyVolumeScalar : kAudioHardwareServiceDeviceProperty_VirtualMainVolume
        guard (get(id, kAudioDevicePropertyIsHidden, kAudioObjectPropertyScopeGlobal) as UInt32?) != 1 else { return nil }
        return AudioDevice(id: id, name: name.takeRetainedValue() as String,
                           muted: (get(id, kAudioDevicePropertyMute, scope) as UInt32?).map { $0 != 0 },
                           volume: get(id, volumeSelector, scope) as Float32?,
                           transport: get(id, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal) ?? 0,
                           uid: string(id, kAudioDevicePropertyDeviceUID) ?? "")
    }

    /// Every sound device macOS knows about.
    private static func allDevices() -> [AudioDeviceID] {
        objectList(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal)
    }

    /// A list of audio objects (devices, or the apps using sound).
    private static func objectList(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    /// A text property, such as a device's name or an app's bundle ID.
    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    /// Whether a device can play (output) or record (input) sound.
    private static func hasStreams(_ id: AudioDeviceID, input: Bool) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                                 mScope: input ? kAudioDevicePropertyScopeInput : kAudioDevicePropertyScopeOutput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr && size > 0
    }

    /// Reads a property from the whole device, or else from its first channel.
    private static func get<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> T? {
        for element in [kAudioObjectPropertyElementMain, 1] {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
            guard AudioObjectHasProperty(id, &address) else { continue }
            var size = UInt32(MemoryLayout<T>.size)
            let value = UnsafeMutablePointer<T>.allocate(capacity: 1)
            defer { value.deallocate() }
            if AudioObjectGetPropertyData(id, &address, 0, nil, &size, value) == noErr { return value.pointee }
        }
        return nil
    }

    /// Sets a property on the whole device and on its first two channels, wherever it's settable.
    private static func set<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope, _ value: T) -> Bool {
        var ok = false
        for element in [kAudioObjectPropertyElementMain, 1, 2] {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
            var settable: DarwinBoolean = false
            guard AudioObjectHasProperty(id, &address), AudioObjectIsPropertySettable(id, &address, &settable) == noErr,
                  settable.boolValue else { continue }
            var copy = value
            if AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<T>.size), &copy) == noErr { ok = true }
        }
        return ok
    }

    // MARK: - Which speaker and microphone call apps really use

    /// The speakers and microphones a call app is playing to and recording from right now.
    struct AppAudio: Equatable {
        var app: String
        var playing: Bool
        var recording: Bool
        var outputs: [(id: AudioDeviceID, name: String)]
        var inputs: [(id: AudioDeviceID, name: String)]

        static func == (a: AppAudio, b: AppAudio) -> Bool {
            a.app == b.app && a.playing == b.playing && a.recording == b.recording
                && a.outputs.map(\.id) == b.outputs.map(\.id) && a.inputs.map(\.id) == b.inputs.map(\.id)
        }
    }

    /// Call apps using sound right now, with the devices they actually use (macOS 14.2+, no
    /// permission needed). Zoom and Teams keep their own speaker and microphone choice, which can
    /// differ from the Mac's; this is the only way to see it. Helpers count as their app.
    static func callAppAudio() -> [AppAudio] {
        guard #available(macOS 14.2, *) else { return [] }
        var byApp: [String: AppAudio] = [:]
        var order: [String] = []
        for process in objectList(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList, kAudioObjectPropertyScopeGlobal) {
            guard let bundleID = string(process, kAudioProcessPropertyBundleID), let app = callApp(bundleID) else { continue }
            let playing = (get(process, kAudioProcessPropertyIsRunningOutput, kAudioObjectPropertyScopeGlobal) as UInt32?) == 1
            let recording = (get(process, kAudioProcessPropertyIsRunningInput, kAudioObjectPropertyScopeGlobal) as UInt32?) == 1
            guard playing || recording else { continue }
            func devices(_ scope: AudioObjectPropertyScope) -> [(id: AudioDeviceID, name: String)] {
                objectList(process, kAudioProcessPropertyDevices, scope).map { ($0, string($0, kAudioObjectPropertyName) ?? "Unknown") }
            }
            var entry = byApp[app] ?? AppAudio(app: app, playing: false, recording: false, outputs: [], inputs: [])
            if byApp[app] == nil { order.append(app) }
            entry.playing = entry.playing || playing
            entry.recording = entry.recording || recording
            if playing { entry.outputs += devices(kAudioObjectPropertyScopeOutput).filter { d in !entry.outputs.contains { $0.id == d.id } } }
            if recording { entry.inputs += devices(kAudioObjectPropertyScopeInput).filter { d in !entry.inputs.contains { $0.id == d.id } } }
            byApp[app] = entry
        }
        return order.compactMap { byApp[$0] }
    }

    /// Where each call app keeps its speaker and microphone choice, as short steps, naming the
    /// devices to pick when they're known.
    static func deviceSteps(for app: String, speaker: String? = nil, microphone: String? = nil) -> [String] {
        let pick: String
        switch (speaker, microphone) {
        case let (s?, m?) where s == m: pick = "Pick “\(s)” for both the speaker and the microphone."
        case let (s?, m?): pick = "Pick “\(s)” as the speaker and “\(m)” as the microphone."
        case let (s?, nil): pick = "Pick “\(s)” as the speaker."
        case let (nil, m?): pick = "Pick “\(m)” as the microphone."
        case (nil, nil): pick = "Pick the speaker and microphone you're using."
        }
        switch app {
        case "Zoom":
            return ["In Zoom, click the small arrow next to Mute.",
                    "Under Select a Speaker, click “Same as System”.",
                    "Under Select a Microphone, click “Same as System”."]
        case "Microsoft Teams":
            return ["In the Teams meeting, click More, then Settings, then Device settings.", pick]
        case "Slack":
            return ["In Slack, click your profile picture, then Preferences, then Audio & video.", pick]
        case "Webex":
            return ["In Webex, click the small arrow next to Mute.", pick]
        case "FaceTime":
            return ["In FaceTime, click Video in the menu bar at the top of your screen.", pick]
        case "Google Chrome", "Microsoft Edge", "Safari", "Firefox":
            return ["In the call's page (like Google Meet), click More options (three dots), then Settings, then Audio.", pick]
        default:
            return ["In \(app), open its audio settings.", pick]
        }
    }

    // MARK: - Camera and sound system

    /// Names of the cameras macOS can see (listing them needs no permission).
    static func cameras() -> [String] {
        var types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .external]
        if #available(macOS 14.0, *) { types.append(.continuityCamera) }
        return AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified)
            .devices.map(\.localizedName)
    }

    /// Whether macOS's sound system (`coreaudiod`) is running.
    static func soundSystemRunning() async -> Bool {
        await Shell.run("/usr/bin/pgrep", ["-x", "coreaudiod"], timeout: 5).status == 0
    }

    // MARK: - The check

    /// Everything a call needs, as plain-language results.
    static func check() async -> (issues: [Issue], healthy: [HealthItem]) {
        async let denials = recentDenials()
        async let soundRunning = soundSystemRunning()
        return evaluate(speakers: defaultDevice(input: false), microphone: defaultDevice(input: true),
                        builtInSpeakers: builtInSpeakers(), cameras: cameras(),
                        soundRunning: await soundRunning, denials: await denials, callAudio: callAppAudio(),
                        picks: CallPicks.load(), outputs: devices(input: false), inputs: devices(input: true))
    }

    /// Turns what was found into issues and healthy items. Pure, unit-tested.
    static func evaluate(speakers: AudioDevice?, microphone: AudioDevice?, builtInSpeakers: AudioDevice?,
                         cameras: [String], soundRunning: Bool, denials: [Denial],
                         callAudio: [AppAudio] = [], picks: CallPicks = CallPicks(),
                         outputs: [AudioDevice] = [], inputs: [AudioDevice] = []) -> (issues: [Issue], healthy: [HealthItem]) {
        var issues: [Issue] = []
        var healthy: [HealthItem] = []
        func issue(_ id: String, _ severity: Issue.Severity, _ topic: Topic, _ title: String, _ explanation: String,
                   fixes: [Fix] = [], steps: [String], technical: String? = nil) -> Issue {
            Issue(id: id, severity: severity, topic: topic, title: title, explanation: explanation,
                  fixes: fixes, steps: steps, technical: technical)
        }
        let soundSteps = ["Click Restart sound above, and type your password if asked.",
                          "Using a headset? Unplug it and plug it back in, or turn Bluetooth headphones off and on.",
                          "Still nothing? Restart your Mac.",
                          Support.stillNotWorking]

        // The speaker and microphone the user picked for calls, when plugged in, and whether the Mac uses them.
        let pickedSpeaker = picks.speaker.flatMap { pick in outputs.first { $0.uid == pick.uid } }
        let pickedMicrophone = picks.microphone.flatMap { pick in inputs.first { $0.uid == pick.uid } }
        let wrongSpeaker = pickedSpeaker.flatMap { $0.uid == speakers?.uid ? nil : $0 }
        let wrongMicrophone = pickedMicrophone.flatMap { $0.uid == microphone?.uid ? nil : $0 }

        if !soundRunning {
            issues.append(issue("soundSystem", .problem, .sound, "Your Mac's sound isn't working",
                                "The part of macOS that plays and records sound has stopped, so calls have no sound and no microphone.",
                                fixes: [.restartSound], steps: soundSteps, technical: "coreaudiod is not running"))
        }

        // Speakers
        if let speakers {
            let percent = speakers.volume.map { Int(($0 * 100).rounded()) }
            if speakers.muted == true || (speakers.volume ?? 1) < 0.05 {
                issues.append(issue("speakersOff", .problem, .sound, "Your sound is turned off",
                                    "Your Mac's sound is muted or all the way down, so you can't hear anyone.",
                                    fixes: [.unmuteSpeakers],
                                    steps: ["Click Turn sound on above.", "Still quiet? Check the volume in the call app too."],
                                    technical: "\(speakers.name): muted=\(speakers.muted.map(String.init) ?? "n/a"), volume=\(percent.map { "\($0)%" } ?? "n/a")"))
            } else if (speakers.isDisplay || speakers.isAirPlay) && pickedSpeaker == nil {
                let place = speakers.isAirPlay ? "an AirPlay speaker or TV" : "your monitor"
                issues.append(issue("speakersElsewhere", .warning, .sound, "Your sound is going to \(place)",
                                    "Sound plays through “\(speakers.name)”. If you can't hear it, it may have no speakers or be turned down.",
                                    fixes: (builtInSpeakers.map { _ in [Fix.useMacSpeakers] } ?? []) + [.open(.soundSettings)],
                                    steps: ["Click Use Mac speakers above.",
                                            "Or click Open Sound settings, then pick your speakers or headset under Output."],
                                    technical: "Default output: \(speakers.name)"))
            } else {
                healthy.append(HealthItem(topic: .sound, detail: "\(speakers.name)" + (percent.map { ", volume \($0)%" } ?? "")))
            }
        } else if soundRunning {
            issues.append(issue("noSpeakers", .problem, .sound, "Your Mac can't find any speakers",
                                "There's nothing to play sound through, so you can't hear anyone.",
                                fixes: [.restartSound, .open(.soundSettings)], steps: soundSteps))
        }

        // Microphone
        if let microphone {
            if microphone.muted == true || (microphone.volume ?? 1) < 0.1 {
                issues.append(issue("microphoneOff", .problem, .microphone, "Your microphone is turned down",
                                    "Your microphone is muted or all the way down, so people in your calls can't hear you.",
                                    fixes: [.turnUpMicrophone],
                                    steps: ["Click Turn microphone up above.", "Check you aren't muted in the call app too."],
                                    technical: "\(microphone.name): muted=\(microphone.muted.map(String.init) ?? "n/a"), volume=\(microphone.volume.map { "\(Int($0 * 100))%" } ?? "n/a")"))
            } else {
                healthy.append(HealthItem(topic: .microphone, detail: microphone.name))
            }
        } else if soundRunning {
            issues.append(issue("noMicrophone", .problem, .microphone, "Your Mac can't find a microphone",
                                "There's no microphone to use, so people in your calls can't hear you.",
                                fixes: [.restartSound, .open(.soundSettings)],
                                steps: ["Using a MacBook with the lid closed? Open the lid, or plug in a headset.",
                                        "Using a headset? Unplug it and plug it back in."] + soundSteps.dropFirst(2)))
        }

        // Picks plugged in but not used: calls follow the Mac, so switch it back.
        if soundRunning, wrongSpeaker != nil || wrongMicrophone != nil {
            let title = switch (wrongSpeaker, wrongMicrophone) {
            case let (s?, m?) where s.name == m.name: "Your Mac isn't using “\(s.name)”"
            case (_?, _?): "Your Mac isn't using the speaker and microphone you picked"
            case let (s?, nil): "Your sound isn't going to “\(s.name)”"
            case let (nil, m?): "Your Mac isn't listening to “\(m.name)”"
            case (nil, nil): ""
            }
            let explanation = [wrongSpeaker.map { "You picked “\($0.name)” for sound, but your Mac plays through “\(speakers?.name ?? "nothing")”." },
                               wrongMicrophone.map { "You picked “\($0.name)” as your microphone, but your Mac listens to “\(microphone?.name ?? "nothing")”." }]
                .compactMap { $0 }.joined(separator: " ") + " Call apps follow your Mac, so you may not hear people, or they may not hear you."
            let fix = Fix.useCallPicks(speaker: wrongSpeaker?.name, microphone: wrongMicrophone?.name)
            issues.append(issue("callPicks", .problem, .callAudio, title, explanation, fixes: [fix],
                                steps: ["Click \(fix.label) above.",
                                        "In the call app, choose “Same as System” for the speaker and microphone, if it has it."],
                                technical: "Picked output \(picks.speaker?.name ?? "none"), default \(speakers?.name ?? "none"); picked input \(picks.microphone?.name ?? "none"), default \(microphone?.name ?? "none")"))
        }

        // Call apps in a call: are they using the Mac's speaker and microphone? Zoom and Teams keep
        // their own choice, which can point at a monitor, an old headset or an unplugged device.
        // With picks, the app should use them; an app that follows the Mac to the wrong device is
        // covered by the "callPicks" issue above, whose fix moves it too.
        var inCall: [String] = []
        let targetSpeaker = pickedSpeaker ?? speakers, targetMicrophone = pickedMicrophone ?? microphone
        for app in callAudio {
            var mismatched = false
            let steps = deviceSteps(for: app.app, speaker: targetSpeaker?.name, microphone: targetMicrophone?.name)
                + ["Still wrong? Click Check again during the call."]
            func uses(_ devices: [(id: AudioDeviceID, name: String)], _ device: AudioDevice?) -> Bool {
                device.map { d in devices.contains { $0.id == d.id } } ?? false
            }
            if app.playing, let target = targetSpeaker, let used = app.outputs.first, !uses(app.outputs, target),
               !(wrongSpeaker != nil && uses(app.outputs, speakers)) {
                mismatched = true
                issues.append(issue("appSpeaker-\(app.app)", .warning, .callAudio, "\(app.app) is using a different speaker",
                                    "\(app.app) plays sound through “\(used.name)”, but \(pickedSpeaker != nil ? "you picked" : "your Mac uses") “\(target.name)”. That's why you may not hear people.",
                                    steps: steps,
                                    technical: "\(app.app) output: \(app.outputs.map(\.name).joined(separator: ", ")); Mac default: \(speakers?.name ?? "none"); picked: \(pickedSpeaker?.name ?? "none")"))
            }
            if app.recording, let target = targetMicrophone, let used = app.inputs.first, !uses(app.inputs, target),
               !(wrongMicrophone != nil && uses(app.inputs, microphone)) {
                mismatched = true
                issues.append(issue("appMicrophone-\(app.app)", .warning, .callAudio, "\(app.app) is using a different microphone",
                                    "\(app.app) listens through “\(used.name)”, but \(pickedMicrophone != nil ? "you picked" : "your Mac uses") “\(target.name)”. That's why people may not hear you.",
                                    steps: steps,
                                    technical: "\(app.app) input: \(app.inputs.map(\.name).joined(separator: ", ")); Mac default: \(microphone?.name ?? "none"); picked: \(pickedMicrophone?.name ?? "none")"))
            }
            if !mismatched {
                let parts = (app.playing ? app.outputs.first.map { ["sound through \($0.name)"] } ?? [] : [])
                    + (app.recording ? app.inputs.first.map { ["microphone \($0.name)"] } ?? [] : [])
                if !parts.isEmpty { inCall.append("\(app.app): " + parts.joined(separator: ", ")) }
            }
        }
        if !inCall.isEmpty { healthy.append(HealthItem(topic: .callAudio, detail: inCall.joined(separator: " · "))) }

        // Camera
        if let camera = cameras.first {
            healthy.append(HealthItem(topic: .camera, detail: camera + (cameras.count > 1 ? " and \(cameras.count - 1) more" : "")))
        } else {
            issues.append(issue("noCamera", .problem, .camera, "Your Mac can't find a camera",
                                "There's no camera to use, so people in your calls can't see you.",
                                steps: ["Using a MacBook with the lid closed? Open the lid.",
                                        "Using a USB camera? Unplug it and plug it back in.",
                                        "Still missing? Restart your Mac.",
                                        Support.stillNotWorking]))
        }

        // Permissions: one issue per app and permission.
        for denial in Set(denials).sorted(by: { ($0.app, $0.permission.rawValue) < ($1.app, $1.permission.rawValue) }) {
            let who = denial.permission == .microphone ? "people in your calls can't hear you"
                : denial.permission == .camera ? "people in your calls can't see you" : "you can't share your screen"
            issues.append(issue("blocked-\(denial.permission.tccName)-\(denial.bundleID)", .problem, denial.permission.topic,
                                "\(denial.app) isn't allowed to use your \(denial.permission.thing)",
                                "Your Mac blocked \(denial.app) from your \(denial.permission.thing), so \(who).",
                                fixes: [.resetPermission(service: denial.permission.tccName, bundleID: denial.bundleID, app: denial.app),
                                        .open(denial.permission.settings)],
                                steps: ["Click Let \(denial.app) ask again above. \(denial.app) quits.",
                                        "Open \(denial.app) again. When it asks, click Allow.",
                                        "Or click Open Privacy settings and turn on \(denial.app).",
                                        "Switch greyed out? \(Support.contactStep)"],
                                technical: "\(denial.permission.rawValue) denied for \(denial.bundleID) in the last hour (privacy log)"))
        }
        if denials.isEmpty {
            healthy.append(HealthItem(topic: .screenSharing, detail: "No call app was blocked from your camera, microphone or screen in the last hour"))
        }
        return (issues, healthy)
    }

    // MARK: - Parsers (pure, unit-tested)

    /// Joins macOS's privacy log lines by request: `AUTHREQ_CTX` says what was asked for,
    /// `AUTHREQ_ATTRIBUTION` which app, `AUTHREQ_RESULT` the answer (`authValue=0` is denied).
    /// Lines from the two privacy daemons are kept apart by the daemon's process ID.
    /// Only each app's latest answer counts (allowed after a denial means it's fixed), and answers from
    /// before the permission was reset (`resets`, keyed by `resetKey`) are ignored.
    static func parseDenials(_ text: String, resets: [String: Date] = [:]) -> [Denial] {
        var service: [String: Permission] = [:], app: [String: String] = [:]
        var results: [(key: String, denied: Bool, date: Date?)] = []
        for raw in text.split(separator: "\n") {
            let line = String(raw)
            guard let daemon = capture(line, after: "tccd[", until: ":"), let msg = capture(line, after: "msgID=", until: ",") else { continue }
            let key = daemon + "/" + msg
            if line.contains("AUTHREQ_CTX:") {
                if let name = capture(line, after: "service=", until: ","), let permission = Permission(rawValue: name) { service[key] = permission }
            } else if line.contains("AUTHREQ_ATTRIBUTION:") {
                let accessing = line.range(of: "accessing=").map { String(line[$0.upperBound...]) } ?? line
                if let id = capture(accessing, after: "identifier=", until: ",") { app[key] = id }
            } else if line.contains("AUTHREQ_RESULT:"), let value = capture(line, after: "authValue=", until: ",") {
                results.append((key, value == "0", logDate.date(from: String(line.prefix(23)))))
            }
        }
        // The latest answer for each app and permission, in log order.
        var latest: [Denial: Bool] = [:], order: [Denial] = []
        for result in results {
            guard let permission = service[result.key], let id = app[result.key], let name = callApp(id) else { continue }
            if let reset = resets[resetKey(permission, id)], let date = result.date, date < reset { continue }
            let denial = Denial(permission: permission, bundleID: id, app: name)
            if latest[denial] == nil { order.append(denial) }
            latest[denial] = result.denied
        }
        return order.filter { latest[$0] == true }
    }

    /// The timestamp at the start of a `log show --style compact` line, in local time.
    private static let logDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    /// The text after `start`, up to `end`, a space or `}`.
    private static func capture(_ text: String, after start: String, until end: Character) -> String? {
        guard let range = text.range(of: start) else { return nil }
        let rest = text[range.upperBound...]
        let value = rest.prefix { $0 != end && $0 != " " && $0 != "}" }
        return value.isEmpty ? nil : String(value)
    }
}

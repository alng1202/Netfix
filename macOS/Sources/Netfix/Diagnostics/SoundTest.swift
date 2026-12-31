import AppKit
import AVFoundation
import CoreAudio

/// Lists every speaker and microphone, plays a test sound through one speaker, or listens to one
/// microphone for a few seconds, so the user can find a device that works and switch to it. Nothing
/// runs in the background: each test stops by itself.
@MainActor
final class SoundTester: NSObject, ObservableObject {
    @Published private(set) var outputs: [Calls.AudioDevice] = []
    @Published private(set) var inputs: [Calls.AudioDevice] = []
    @Published private(set) var defaultOutput: AudioDeviceID?
    @Published private(set) var defaultInput: AudioDeviceID?
    /// The speaker and microphone macOS uses now, even a virtual one the lists leave out.
    @Published private(set) var currentOutput: Calls.AudioDevice?
    @Published private(set) var currentInput: Calls.AudioDevice?
    /// The speaker and microphone the user picked for calls (see `CallPicks`).
    @Published private(set) var picks = CallPicks.load()
    /// Switch back to the picks when something else connects (`CallDeviceKeeper`).
    @Published var keepPicks = CallPicks.keep {
        didSet {
            CallPicks.keep = keepPicks
            if keepPicks { picks.apply(); refresh() }
        }
    }
    /// The speaker playing the test sound right now.
    @Published private(set) var playing: AudioDeviceID?
    /// The microphone being listened to right now, and how loud it is (0–1).
    @Published private(set) var listening: AudioDeviceID?
    @Published private(set) var level: Float = 0
    /// After a mic test: whether it heard anything, by device.
    @Published private(set) var heard: [AudioDeviceID: Bool] = [:]
    /// A one-line result to show under the list ("Netfix isn't allowed to use the microphone…").
    @Published private(set) var message: String?
    /// macOS said no to Netfix using the microphone; the list offers Open Privacy settings.
    @Published private(set) var micDenied = false

    /// "Test mic" with playback: recording the user, then playing it back so they hear how they sound.
    enum PlaybackTest: Equatable { case idle, recording, playingBack, live }
    @Published private(set) var playbackTest: PlaybackTest = .idle

    /// The sound playing now (the chime, or the playback), so Cancel can stop it.
    private var nowPlaying: NSSound?
    /// The user clicked Cancel during a test.
    private var cancelled = false

    /// How long "Listen live" runs before stopping by itself.
    static let liveSeconds = 15.0
    private var engine: AVAudioEngine?
    private var liveStop: Task<Void, Never>?

    /// Whether listening live would squeal: the speaker plays into the room (the Mac's speakers, a monitor, an
    /// AirPlay speaker) and the microphone hears the room (the Mac's own, or a webcam's or monitor's). Headphones, or
    /// a headset's microphone close to the mouth, are fine.
    nonisolated static func liveWouldSqueal(input: Calls.AudioDevice?, output: Calls.AudioDevice?) -> Bool {
        guard let input, let output else { return true }
        func named(_ d: Calls.AudioDevice, _ words: [String]) -> Bool { words.contains { d.name.lowercased().contains($0) } }
        let headphones = named(output, ["headphone", "headset", "airpods", "earbuds", "buds"])
            || output.transport == kAudioDeviceTransportTypeBluetooth || output.transport == kAudioDeviceTransportTypeBluetoothLE
        let openSpeaker = !headphones && (output.isBuiltIn || output.isDisplay || output.isAirPlay)
        let headsetMic = named(input, ["headset", "airpods", "headphone", "earbuds", "buds"])
            || input.transport == kAudioDeviceTransportTypeBluetooth || input.transport == kAudioDeviceTransportTypeBluetoothLE
        let roomMic = !headsetMic && (input.isBuiltIn || input.isDisplay || named(input, ["webcam", "camera", "display"]))
        return openSpeaker && roomMic
    }

    /// How long a mic test listens.
    static let listenSeconds = 5.0
    /// Louder than this (in decibels) counts as hearing the user, not just room noise.
    static let heardLevel: Float = -42

    private var session: AVCaptureSession?
    private let sampleQueue = DispatchQueue(label: "netfix.mictest")

    /// Reads the devices again (after plugging in a headset, or switching).
    func refresh() {
        outputs = Calls.devices(input: false)
        inputs = Calls.devices(input: true)
        currentOutput = Calls.defaultDevice(input: false)
        currentInput = Calls.defaultDevice(input: true)
        defaultOutput = currentOutput?.id
        defaultInput = currentInput?.id
        picks = CallPicks.load()
    }

    /// Refreshes when the user switches speaker or microphone elsewhere (Control Center, Sound
    /// settings, a call app). Event-driven (a CoreAudio listener), so it costs nothing while idle.
    func watchDefaults() {
        for selector in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultInputDevice] {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main) { [weak self] _, _ in
                MainActor.assumeIsolated {
                    self?.refresh()
                    self?.onDefaultsChange()
                }
            }
        }
    }

    /// Runs after the speaker or microphone in use changes (`watchDefaults`), so results on screen can update.
    var onDefaultsChange: () -> Void = {}

    /// Plays a short chime through one speaker only, whatever the Mac is set to.
    func play(_ device: Calls.AudioDevice) {
        guard playing == nil, let sound = NSSound(contentsOfFile: "/System/Library/Sounds/Glass.aiff", byReference: true) else { return }
        message = nil
        sound.playbackDeviceIdentifier = device.uid
        sound.volume = 1
        playing = device.id
        nowPlaying = sound
        sound.play()
        Task {
            try? await Task.sleep(for: .seconds(max(sound.duration, 1) + 0.3))
            if nowPlaying === sound { nowPlaying = nil }
            playing = nil
        }
    }

    /// Picks the device for calls (the speaker and microphone are picked separately) and makes it
    /// the one macOS, and call apps set to "Same as System", use.
    /// `quietly` skips the one-line result (the Custom Scans pickers show the new choice themselves).
    func use(_ device: Calls.AudioDevice, input: Bool, quietly: Bool = false) {
        var picks = CallPicks.load()
        let pick = CallPicks.Pick(uid: device.uid, name: device.name)
        if input { picks.microphone = pick } else { picks.speaker = pick }
        picks.save()
        let ok = input ? Calls.makeDefaultInput(device) : Calls.makeDefaultOutput(device)
        message = ok ? "Calls now use \(device.name)\(input ? " as the microphone" : " for sound"). In the call app, choose “Same as System” if it has it."
                     : "Couldn't switch to \(device.name). Open Sound settings and pick it there."
        if quietly && ok { message = nil }
        refresh()
    }

    /// Forgets the call picks; the Mac keeps whatever it uses now.
    func forgetPicks() {
        CallPicks().save()
        message = nil
        refresh()
    }

    /// Listens to one microphone for a few seconds and shows how loud it is. macOS asks the user
    /// the first time, because Netfix needs permission to hear the microphone.
    func testMicrophone(_ device: Calls.AudioDevice) async {
        guard listening == nil else { return }
        message = nil
        // A bare debug binary has no Info.plist to explain why it wants the microphone; macOS would quit it.
        guard Bundle.main.bundleIdentifier != nil else {
            message = "Testing a microphone only works in the Netfix app (build/Netfix.app)."
            return
        }
        micDenied = false
        guard await Permissions.microphone() else {
            micDenied = true
            message = "Netfix isn't allowed to use the microphone, so the test was skipped. Click it again to be asked again."
            return
        }
        guard let mic = AVCaptureDevice(uniqueID: device.uid), let input = try? AVCaptureDeviceInput(device: mic) else {
            message = "Couldn't open \(device.name). Unplug it and plug it back in, then try again."
            return
        }
        let session = AVCaptureSession()
        let output = AVCaptureAudioDataOutput()
        output.setSampleBufferDelegate(self, queue: sampleQueue)
        guard session.canAddInput(input), session.canAddOutput(output) else { return }
        session.addInput(input)
        session.addOutput(output)
        self.session = session
        listening = device.id
        level = 0
        sampleQueue.async { session.startRunning() }

        var loudest: Float = -160
        let start = Date()
        while Date().timeIntervalSince(start) < Self.listenSeconds {
            try? await Task.sleep(for: .milliseconds(100))
            let power = output.connections.first?.audioChannels.map(\.averagePowerLevel).max() ?? -160
            loudest = max(loudest, power)
            level = Self.meter(power)
        }
        sampleQueue.async { session.stopRunning() }
        self.session = nil
        listening = nil
        level = 0
        heard[device.id] = loudest > Self.heardLevel
    }

    /// Records a few seconds from `mic`, then plays it back through `speaker`, so the user hears how they sound
    /// (like the mic test in Zoom or Teams). Recording first, then playing, avoids the squeal live monitoring makes
    /// on the Mac's own speakers. The recording is a temporary file, deleted right after it plays.
    func testWithPlayback(mic device: Calls.AudioDevice, speaker: Calls.AudioDevice?) async {
        guard playbackTest == .idle, listening == nil else { return }
        message = nil
        guard Bundle.main.bundleIdentifier != nil else {
            message = "Testing a microphone only works in the Netfix app (build/Netfix.app)."
            return
        }
        micDenied = false
        guard await Permissions.microphone() else {
            micDenied = true
            message = "Netfix isn't allowed to use the microphone, so the test was skipped. Click it again to be asked again."
            return
        }
        guard let mic = AVCaptureDevice(uniqueID: device.uid), let input = try? AVCaptureDeviceInput(device: mic) else {
            message = "Couldn't open \(device.name). Unplug it and plug it back in, then try again."
            return
        }
        let session = AVCaptureSession()
        let output = AVCaptureAudioFileOutput()
        guard session.canAddInput(input), session.canAddOutput(output) else { return }
        session.addInput(input)
        session.addOutput(output)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("netfix-mic-test-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: file) }

        playbackTest = .recording
        listening = device.id
        level = 0
        cancelled = false
        await withCheckedContinuation { done in sampleQueue.async { session.startRunning(); done.resume() } }
        output.startRecording(to: file, outputFileType: .m4a, recordingDelegate: self)
        var loudest: Float = -160
        let start = Date()
        while Date().timeIntervalSince(start) < Self.listenSeconds, !cancelled {
            try? await Task.sleep(for: .milliseconds(100))
            let power = output.connections.first?.audioChannels.map(\.averagePowerLevel).max() ?? -160
            loudest = max(loudest, power)
            level = Self.meter(power)
        }
        output.stopRecording()
        // The file is finished a moment after stopping.
        for _ in 0..<20 where output.isRecording { try? await Task.sleep(for: .milliseconds(100)) }
        try? await Task.sleep(for: .milliseconds(300))
        sampleQueue.async { session.stopRunning() }
        listening = nil
        level = 0
        if cancelled {
            playbackTest = .idle
            message = "Cancelled."
            return
        }
        let heardYou = loudest > Self.heardLevel
        heard[device.id] = heardYou

        guard heardYou else {
            playbackTest = .idle
            message = "Netfix didn't hear anything from \(device.name). Check it isn't muted, or pick another microphone."
            return
        }
        guard let sound = NSSound(contentsOf: file, byReference: false) else {
            playbackTest = .idle
            message = "\(device.name) works, but the recording couldn't be played back."
            return
        }
        playbackTest = .playingBack
        if let speaker { sound.playbackDeviceIdentifier = speaker.uid }
        sound.volume = 1
        nowPlaying = sound
        sound.play()
        let playStart = Date()
        while Date().timeIntervalSince(playStart) < max(sound.duration, 1) + 0.3, !cancelled {
            try? await Task.sleep(for: .milliseconds(100))
        }
        nowPlaying = nil
        playbackTest = .idle
        if cancelled { message = "Cancelled."; return }
        message = "That's how you sound in calls on \(device.name)\(speaker.map { ", played through \($0.name)" } ?? ""). Nothing was saved."
    }

    /// Plays the microphone in use straight into the speaker in use, so the user hears themselves live. Only for
    /// pairs that won't squeal (`liveWouldSqueal`): headphones, or a headset's microphone. Stops after 15 seconds or on Stop.
    func listenLive() async {
        guard playbackTest == .idle, listening == nil else { return }
        message = nil
        guard Bundle.main.bundleIdentifier != nil else {
            message = "Testing a microphone only works in the Netfix app (build/Netfix.app)."
            return
        }
        guard !Self.liveWouldSqueal(input: currentInput, output: currentOutput) else {
            message = "Listening live with \(currentOutput?.name ?? "these speakers") and \(currentInput?.name ?? "this microphone") would squeal. Pick headphones or a headset, or use Test mic."
            return
        }
        micDenied = false
        guard await Permissions.microphone() else {
            micDenied = true
            message = "Netfix isn't allowed to use the microphone, so the test was skipped. Click it again to be asked again."
            return
        }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.inputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            message = "Couldn't open \(currentInput?.name ?? "the microphone"). Unplug it and plug it back in, then try again."
            return
        }
        engine.connect(input, to: engine.mainMixerNode, format: format)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            let power = Self.power(buffer)
            Task { @MainActor in self?.level = Self.meter(power) }
        }
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            message = "Couldn't listen live. Try Test mic instead."
            return
        }
        self.engine = engine
        playbackTest = .live
        listening = currentInput?.id
        liveStop = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.liveSeconds))
            guard !Task.isCancelled else { return }
            self?.stopLive()
        }
    }

    /// Cancels whatever sound test is running: the chime, the mic recording, its playback, or Listen live.
    func cancelTest() {
        cancelled = true
        nowPlaying?.stop()
        nowPlaying = nil
        playing = nil
        if playbackTest == .live { stopLive() }
    }

    /// Stops "Listen live".
    func stopLive() {
        liveStop?.cancel()
        liveStop = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        if playbackTest == .live {
            playbackTest = .idle
            listening = nil
            level = 0
            message = "If you heard yourself clearly, \(currentInput?.name ?? "your microphone") works."
        }
    }

    /// The loudest sample in a buffer, in decibels.
    nonisolated static func power(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let data = buffer.floatChannelData, buffer.frameLength > 0 else { return -160 }
        var peak: Float = 0
        for channel in 0..<Int(buffer.format.channelCount) {
            for i in 0..<Int(buffer.frameLength) { peak = max(peak, abs(data[channel][i])) }
        }
        return peak > 0 ? 20 * log10(peak) : -160
    }

    /// Decibels (−160…0) to a 0–1 meter, where −60 dB and quieter shows empty.
    nonisolated static func meter(_ decibels: Float) -> Float {
        min(1, max(0, (decibels + 60) / 60))
    }
}

extension SoundTester: AVCaptureFileOutputRecordingDelegate {
    /// The mic test's recording is finished; `testWithPlayback` waits for it and plays it.
    nonisolated func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL,
                                from connections: [AVCaptureConnection], error: Error?) {}
}

extension SoundTester: AVCaptureAudioDataOutputSampleBufferDelegate {
    /// Samples aren't kept; the session only runs so macOS measures the level.
    nonisolated func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {}
}

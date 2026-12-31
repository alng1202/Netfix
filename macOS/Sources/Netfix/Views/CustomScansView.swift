import CoreAudio
import SwiftUI

/// "Custom Scans": quicker checks of just one thing, for when the user knows what's wrong and
/// doesn't want to wait for the full checkup. Performance, network and hardware scans show their results on
/// Check My Device; Sound, camera & Bluetooth opens its box right here. The one-minute connection test isn't
/// listed: the network scan's results offer it ("Still cutting out?"). "Still need help?"
/// (the diagnostic report) is at the bottom.
struct CustomScansView: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Check just one thing").font(.system(size: 30, weight: .bold, design: .rounded))
                    Text("These are quicker than Check my device, because each one only looks at one part.")
                        .font(.title3).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.bottom, 8)
                .appearAnimation()

                ForEach(Array(scans.enumerated()), id: \.element.title) { index, scan in
                    Group {
                        if scan.kind == .calls, !state.callCheck.isIdle {
                            CallCheckBox()
                        } else {
                            ScanRow(scan: scan, disabled: scan.kind == .checkup && state.isCheckingUp).hoverLift()
                        }
                    }
                    .appearAnimation(delay: 0.05 + Double(index) * 0.05)
                }

                DiagnosticReportBox()
                    .padding(.top, 8)
                    .appearAnimation(delay: 0.05 + Double(scans.count) * 0.05)
            }
            .padding(32)
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
        }
        .background(GlowBackdrop())
        .navigationTitle(Screen.customScans.rawValue)
    }

    private var scans: [Scan] {
        [Scan(title: "Performance", symbol: "gauge.with.dots.needle.67percent", color: .purple,
              detail: "Is something slowing your Mac down? Finds apps using too much power, memory or internet.",
              time: "About 3 seconds", button: "Check performance") { state.runCheckup(.performance) },
         Scan(title: "Network", symbol: "wifi", color: .blue,
              detail: "Can't get online, or websites won't load? Checks your Wi‑Fi, router and internet.",
              time: "About 10 seconds", button: "Check network", info: .network) { state.runCheckup(.network) },
         Scan(title: "Hardware", symbol: "laptopcomputer", color: .orange,
              detail: "A monitor won't turn on, drops out or flickers? Checks your monitors, your dock and what's plugged into it, your Mac's storage, whether it's too hot, and when it last restarted.",
              time: "About 1 second", button: "Check hardware", info: .hardware) { state.runCheckup(.hardware) },
         Scan(title: "Sound, camera & Bluetooth", symbol: "headphones", color: .green,
              detail: "No sound, the microphone doesn't pick you up, the camera doesn't work, or Bluetooth headphones act up? Also checks that Teams, Zoom and other call apps are allowed to use them.",
              time: "A few seconds", button: "Check sound & camera", kind: .calls, info: .sound) { state.runCallCheck() }]
    }
}

/// One custom scan: what it checks, how long it takes, and its button.
private struct Scan {
    let title: String
    let symbol: String
    let color: Color
    let detail: String
    let time: String
    let button: String
    /// `.checkup` scans show their results on Check My Device; the others open in place.
    var kind: CheckupResult.Kind = .checkup
    /// What its "Additional information" lists, if anything.
    var info: InfoList?
    enum InfoList { case hardware, network, sound }
    let run: () -> Void
}

private struct ScanRow: View {
    @EnvironmentObject private var state: AppState
    let scan: Scan
    let disabled: Bool

    var body: some View {
        // The icon and the button line up with the title and description, so opening "Additional information"
        // only adds space below instead of sliding them down.
        HStack(alignment: .scanHeader, spacing: 14) {
            IconBadge(symbol: scan.symbol, color: scan.color, size: 34)
                .alignmentGuide(.scanHeader) { $0[VerticalAlignment.center] }
            VStack(alignment: .leading, spacing: 3) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(scan.title).font(.headline)
                    Text(scan.detail).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .alignmentGuide(.scanHeader) { $0[VerticalAlignment.center] }
                switch scan.info {
                case .hardware?:
                    AdditionalInfoSection(key: "Hardware list", help: "Monitors, your dock and USB devices, and printers") {
                        InventoryList { await Inventory.hardware() }
                    }
                case .network?:
                    AdditionalInfoSection(key: "Network list", help: "Wi‑Fi, network cables and VPNs") {
                        InventoryList { await Inventory.network() }
                    }
                case .sound?:
                    AdditionalInfoSection(key: "Sound devices", help: "Pick and test your speaker and microphone, and see your Bluetooth devices") {
                        VStack(alignment: .leading, spacing: 10) {
                            SoundDevicePickers(sound: state.sound)
                            InventoryList { await Inventory.bluetooth() }
                        }
                    }
                case nil:
                    EmptyView()
                }
                Label(scan.time, systemImage: "clock").font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            Button(scan.button) {
                // Results show on Check My Device, like the full checkup's.
                if scan.kind == .checkup { state.screen = .checkup }
                scan.run()
            }
            .controlSize(.large)
            .disabled(disabled)
            .alignmentGuide(.scanHeader) { $0[VerticalAlignment.center] }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
    }
}

/// "Additional information" under the Sound scan: the speaker and microphone pickers with their tests, closed by
/// default so the row reads like the others. Stays open once opened (kept in `AppState.openHealthGroups`).
/// "Additional information" under a scan: closed by default so the rows read alike, and stays open once opened
/// (kept in `AppState.openHealthGroups`). The content loads only when it's opened.
private struct AdditionalInfoSection<Content: View>: View {
    @EnvironmentObject private var state: AppState
    let key: String
    let help: String
    @ViewBuilder let content: () -> Content
    private var isOpen: Bool { state.openHealthGroups.contains(key) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                let change = { if isOpen { state.openHealthGroups.remove(key) } else { state.openHealthGroups.insert(key) } }
                if Motion.off { change() } else { withAnimation(.easeInOut(duration: 0.2)) { change() } }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                    Text("Additional information").font(.callout)
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(help)

            if isOpen { content().padding(.leading, 18) }
        }
        .padding(.vertical, 4)
    }
}

/// Loads one inventory list (what's connected) when it appears, and again on Refresh.
@MainActor
private final class InventoryLoader: ObservableObject {
    @Published private(set) var items: [InventoryItem] = []
    @Published private(set) var loading = false
    private let load: () async -> [InventoryItem]

    init(_ load: @escaping () async -> [InventoryItem]) { self.load = load }

    func refresh() {
        guard !loading else { return }
        loading = true
        Task {
            items = await load()
            loading = false
        }
    }
}

/// A grouped list of what's connected ("Monitors", "Printers"…), each with a dot: green working, orange needs a look,
/// grey just information.
private struct InventoryList: View {
    @StateObject private var loader: InventoryLoader

    init(load: @escaping () async -> [InventoryItem]) {
        _loader = StateObject(wrappedValue: InventoryLoader(load))
    }

    private var groups: [String] {
        loader.items.reduce(into: [String]()) { if !$0.contains($1.group) { $0.append($1.group) } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if loader.items.isEmpty && loader.loading {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Checking…").font(.callout).foregroundStyle(.secondary) }
            }
            ForEach(groups, id: \.self) { group in
                VStack(alignment: .leading, spacing: 4) {
                    Text(group).font(.callout.weight(.semibold))
                    ForEach(loader.items.filter { $0.group == group }) { item in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Circle().fill(item.ok == true ? Color.green : item.ok == false ? Color.orange : Color.secondary)
                                .frame(width: 8, height: 8)
                            Text(item.name).font(.callout).lineLimit(1).layoutPriority(1)
                            Text(item.detail).font(.callout).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            if !loader.items.isEmpty {
                Button(loader.loading ? "Checking…" : "Refresh") { loader.refresh() }
                    .disabled(loader.loading)
            }
        }
        .onAppear { loader.refresh() }
    }
}


/// The speaker and microphone the Mac uses now; each opens a list of every choice, and picking one
/// switches to it (and keeps it as the call pick, like Use this in the sound list).
private struct SoundDevicePickers: View {
    @ObservedObject var sound: SoundTester

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            row("Speaker", symbol: "speaker.wave.2", input: false)
            row("Microphone", symbol: "mic", input: true)
            switch sound.playbackTest {
            case .recording:
                // The bar is how loud the microphone hears you, as in Listen live.
                status("Recording… say something", bar: Double(sound.level), note: "Mic level",
                       button: "Cancel") { sound.cancelTest() }
            case .playingBack:
                status("Playing it back…", button: "Cancel") { sound.cancelTest() }
            case .live:
                // The bar is how loud the microphone hears you.
                status("Listening live… you should hear yourself", bar: Double(sound.level), note: "Mic level",
                       button: "Stop") { sound.stopLive() }
            case .idle:
                if sound.playing != nil {
                    status("Playing a test sound…", button: "Cancel") { sound.cancelTest() }
                } else if let message = sound.message {
                    Text(message).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .onAppear { sound.refresh() }
    }

    /// What a running test is doing, with its bar and a Cancel/Stop button; on two lines when the window is narrow.
    private func status(_ text: String, bar: Double? = nil, note: String? = nil, button: String,
                        action: @escaping () -> Void) -> some View {
        @ViewBuilder var controls: some View {
            if let bar { ProgressView(value: bar).frame(width: 120) }
            if let note { Text(note).font(.callout).foregroundStyle(.secondary).monospacedDigit() }
            Button(button, action: action)
        }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { Text(text).font(.callout); controls }
            VStack(alignment: .leading, spacing: 4) { Text(text).font(.callout); HStack(spacing: 8) { controls } }
        }
    }

    /// A test is running (a chime or the mic recording/playback): the Test buttons wait.
    private var busy: Bool { sound.playing != nil || sound.playbackTest != .idle || sound.listening != nil }

    /// One line: what it is, then a menu of every device with the one in use selected, then its test buttons.
    /// In a narrow window the buttons move under the menu instead of pushing the page wider than the window.
    private func row(_ title: String, symbol: String, input: Bool) -> some View {
        let current = input ? sound.currentInput : sound.currentOutput
        var choices = input ? sound.inputs : sound.outputs
        if let current, !choices.contains(where: { $0.id == current.id }) { choices.insert(current, at: 0) }
        let selection = Binding<AudioDeviceID?>(
            get: { current?.id },
            set: { id in
                if let device = choices.first(where: { $0.id == id }), device.id != current?.id {
                    sound.use(device, input: input, quietly: true)
                }
            })
        let label = Label(title, systemImage: symbol).font(.callout).foregroundStyle(.secondary)
            .lineLimit(1).frame(width: 112, alignment: .leading)
        @ViewBuilder var menu: some View {
            if choices.isEmpty {
                Text(input ? "No microphone found" : "No speaker found").font(.callout)
            } else {
                Picker(title, selection: selection) {
                    ForEach(choices, id: \.id) { device in
                        Text(device.connection.isEmpty ? device.name : "\(device.name) (\(device.connection))")
                            .tag(AudioDeviceID?.some(device.id))
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                // Long device names shorten ("MacBook Pro Spea…") rather than widen the page.
                .frame(minWidth: 150, maxWidth: 320, alignment: .leading)
                .help("Pick what the Mac uses \(input ? "to hear you" : "to play sound")")
            }
        }
        @ViewBuilder var buttons: some View {
            if let current, !choices.isEmpty {
                HStack(spacing: 8) {
                    Button(input ? "Test mic" : "Test speaker") {
                        if input {
                            Task { await sound.testWithPlayback(mic: current, speaker: sound.currentOutput) }
                        } else {
                            sound.play(current)
                        }
                    }
                    .fixedSize()
                    .disabled(busy)
                    .help(input ? "Records 5 seconds, then plays it back so you hear yourself" : "Plays a short sound through this speaker")
                    // Hearing yourself live squeals when the speaker plays into the room the microphone hears.
                    if input {
                        let squeal = SoundTester.liveWouldSqueal(input: sound.currentInput, output: sound.currentOutput)
                        Button("Listen live") { Task { await sound.listenLive() } }
                            .fixedSize()
                            .disabled(busy || squeal)
                            .help(squeal ? "These speakers and this microphone would squeal. Pick headphones or a headset to listen live."
                                         : "Plays your microphone into your speaker for 15 seconds, so you hear yourself live")
                    }
                }
            }
        }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { label; menu; buttons }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) { label; menu }
                buttons.padding(.leading, 120)
            }
        }
    }
}

private extension VerticalAlignment {
    /// The middle of a scan row's title and description.
    enum ScanHeader: AlignmentID {
        static func defaultValue(in d: ViewDimensions) -> CGFloat { d[VerticalAlignment.center] }
    }
    static let scanHeader = VerticalAlignment(ScanHeader.self)
}

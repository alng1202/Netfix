import SwiftUI

// Shared animations and decoration. Everything here respects System Settings → Accessibility →
// Display → Reduce motion: with it on, things appear in place without moving.
/// `NETFIX_NO_MOTION=1` turns animations off (for profiling and screenshots).
enum Motion {
    static let off = ProcessInfo.processInfo.environment["NETFIX_NO_MOTION"] == "1"
}

// No SwiftUI `@State` (it doesn't compile with the Command Line Tools SDK): small `@StateObject` flags instead.

/// Soft color glow behind a screen, tinted with the user's accent color. Drawn once, so it costs nothing while idle.
struct GlowBackdrop: View {
    @EnvironmentObject private var prefs: Preferences

    var body: some View {
        GeometryReader { geo in
            let side = max(geo.size.width, geo.size.height) * 1.3
            ZStack {
                Circle().fill(prefs.accent.color).frame(width: side * 0.4).offset(x: -side * 0.18, y: -side * 0.15)
                Circle().fill(Color.purple).frame(width: side * 0.32).offset(x: side * 0.2, y: -side * 0.08)
                Circle().fill(Color.teal).frame(width: side * 0.36).offset(x: side * 0.05, y: side * 0.2)
            }
            // Size the layer first so the blur fades out inside it instead of being cut off at the edges.
            .frame(width: side, height: side)
            .blur(radius: 70)
            .drawingGroup()
            .position(x: geo.size.width / 2, y: geo.size.height / 2)
        }
        .opacity(0.22)
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

/// Counts "play it again" moments (appearing, hovering) so finite animations can replay.
private final class Replay: ObservableObject {
    @Published var count = 0
}

/// The big round action button. Rings ripple out of it when it appears and when the pointer moves
/// over it, then it rests, so an idle window uses no CPU.
struct HeroButton: View {
    @EnvironmentObject private var prefs: Preferences
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    private var reduceMotion: Bool { systemReduceMotion || Motion.off }
    @StateObject private var replay = Replay()
    let title: String
    let symbol: String
    let action: () -> Void

    var body: some View {
        ZStack {
            if !reduceMotion {
                ForEach(0..<3) { i in
                    Circle()
                        .stroke(prefs.accent.color.opacity(0.5), lineWidth: 2)
                        .frame(width: 200, height: 200)
                        .phaseAnimator([0, 1, 2], trigger: replay.count) { ring, phase in
                            ring.scaleEffect(phase == 2 ? 1.45 : 1).opacity(phase == 1 ? 1 : 0)
                        } animation: { phase in
                            phase == 2 ? .easeOut(duration: 1.6).delay(Double(i) * 0.35) : .linear(duration: 0.01)
                        }
                }
            }
            Button(action: action) {
                VStack(spacing: 8) {
                    Image(systemName: symbol).font(.system(size: 44, weight: .semibold))
                        .symbolEffect(.bounce, value: replay.count)
                    Text(title).font(.title2.bold())
                }
                .foregroundStyle(.white)
                .frame(width: 200, height: 200)
                .background(
                    Circle().fill(LinearGradient(colors: [prefs.accent.color.opacity(0.8), prefs.accent.color, prefs.accent.color.opacity(0.7)],
                                                 startPoint: .topLeading, endPoint: .bottomTrailing))
                )
                .overlay(Circle().strokeBorder(.white.opacity(0.25), lineWidth: 1))
                .shadow(color: prefs.accent.color.opacity(0.45), radius: 22, y: 8)
            }
            .buttonStyle(PressableStyle())
            .keyboardShortcut(.defaultAction)
            .onHover { if $0 && !reduceMotion { replay.count += 1 } }
        }
        .frame(width: 300, height: 300)
        .onAppear {
            guard !reduceMotion else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { replay.count += 1 }
        }
    }
}

/// Buttons that dip slightly when pressed.
struct PressableStyle: ButtonStyle {
/// Shrinks the button a little while it is held down.
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.6), value: configuration.isPressed)
    }
}

/// What's shown while checks run: a radar sweep for "Check My Device", a live heartbeat (not used on screen at the moment).
struct ScanningIndicator: View {
    enum Style { case radar, heartbeat }

    @EnvironmentObject private var prefs: Preferences
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    private var reduceMotion: Bool { systemReduceMotion || Motion.off }
    let style: Style

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            switch style {
            case .radar: radar(t)
            case .heartbeat: heartbeat(t)
            }
        }
    }

/// A sweeping radar beam over rings, with a gently pulsing stethoscope.
    private func radar(_ t: TimeInterval) -> some View {
        ZStack {
            ForEach(1..<4) { i in
                Circle().stroke(prefs.accent.color.opacity(0.18), lineWidth: 1)
                    .frame(width: CGFloat(i) * 60, height: CGFloat(i) * 60)
            }
            Circle()
                .fill(AngularGradient(colors: [prefs.accent.color.opacity(0.55), .clear, .clear],
                                      center: .center, angle: .degrees(t * 120)))
                .frame(width: 180, height: 180)
            Image(systemName: "stethoscope")
                .font(.system(size: 34, weight: .semibold))
                .foregroundStyle(prefs.accent.color)
                .scaleEffect(1 + 0.06 * sin(t * 4))
        }
        .frame(width: 200, height: 200)
    }

/// A scrolling heartbeat line, like a monitor.
    private func heartbeat(_ t: TimeInterval) -> some View {
        Canvas { context, size in
            var path = Path()
            let mid = size.height / 2
            for x in stride(from: 0, through: size.width, by: 2) {
                let u = (Double(x) / Double(size.width) * 3 - t * 0.8).truncatingRemainder(dividingBy: 1)
                let phase = u < 0 ? u + 1 : u
                // A heartbeat-like spike once per cycle, flat otherwise.
                let y: Double
                switch phase {
                case 0.40..<0.45: y = -18 * (phase - 0.40) / 0.05
                case 0.45..<0.50: y = -18 + 60 * (phase - 0.45) / 0.05
                case 0.50..<0.55: y = 42 - 52 * (phase - 0.50) / 0.05
                case 0.55..<0.60: y = -10 + 10 * (phase - 0.55) / 0.05
                default: y = 0
                }
                let point = CGPoint(x: x, y: mid - y)
                x == 0 ? path.move(to: point) : path.addLine(to: point)
            }
            context.stroke(path, with: .linearGradient(Gradient(colors: [prefs.accent.color.opacity(0.1), prefs.accent.color]),
                                                       startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0)),
                           style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
        }
        .frame(width: 360, height: 120)
    }
}

/// Slides and fades a view in when it appears, optionally after a delay (for staggered lists).
private final class AppearFlag: ObservableObject {
    @Published var shown = false
}

private struct AppearModifier: ViewModifier {
    @StateObject private var flag = AppearFlag()
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    private var reduceMotion: Bool { systemReduceMotion || Motion.off }
    let delay: Double

/// Starts slightly lower and transparent, then springs into place.
    func body(content: Content) -> some View {
        content
            .opacity(flag.shown || reduceMotion ? 1 : 0)
            .offset(y: flag.shown || reduceMotion ? 0 : 16)
            .scaleEffect(flag.shown || reduceMotion ? 1 : 0.98)
            .onAppear {
                withAnimation(.spring(response: 0.5, dampingFraction: 0.8).delay(delay)) { flag.shown = true }
            }
    }
}

/// Lifts a card slightly with a stronger shadow while the pointer is over it.
private final class HoverFlag: ObservableObject {
    @Published var hovering = false
}

private struct HoverLiftModifier: ViewModifier {
    @StateObject private var flag = HoverFlag()
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    private var reduceMotion: Bool { systemReduceMotion || Motion.off }

/// Grows slightly and deepens the shadow on hover.
    func body(content: Content) -> some View {
        content
            .scaleEffect(flag.hovering && !reduceMotion ? 1.012 : 1)
            .shadow(color: .black.opacity(flag.hovering ? 0.18 : 0.06), radius: flag.hovering ? 14 : 6, y: flag.hovering ? 6 : 2)
            .animation(.spring(response: 0.3, dampingFraction: 0.75), value: flag.hovering)
            .onHover { flag.hovering = $0 }
    }
}

extension View {
    /// Slides and fades in on appear; `delay` staggers items in a list.
    func appearAnimation(delay: Double = 0) -> some View { modifier(AppearModifier(delay: delay)) }

    /// Lifts slightly on hover.
    func hoverLift() -> some View { modifier(HoverLiftModifier()) }
}

/// A white symbol on a colored rounded square, like the icons in System Settings.
struct IconBadge: View {
    let symbol: String
    let color: Color
    var size: CGFloat = 22

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.55, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(LinearGradient(colors: [color.opacity(0.85), color], startPoint: .top, endPoint: .bottom),
                        in: RoundedRectangle(cornerRadius: size * 0.26))
    }
}

/// A status dot that sends out a soft pulse when it appears and whenever the status changes.
struct PulsingDot: View {
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    private var reduceMotion: Bool { systemReduceMotion || Motion.off }
    let color: Color
    let pulsing: Bool

    var body: some View {
        ZStack {
            if !reduceMotion {
                Circle().fill(color.opacity(0.5))
                    .frame(width: 8, height: 8)
                    .phaseAnimator([0, 1, 2], trigger: pulsing) { dot, phase in
                        dot.scaleEffect(phase == 2 ? 2.6 : 1).opacity(phase == 1 ? 0.9 : 0)
                    } animation: { phase in phase == 2 ? .easeOut(duration: 1.4) : .linear(duration: 0.01) }
            }
            Circle().fill(color).frame(width: 8, height: 8)
        }
        .frame(width: 12, height: 12)
    }
}

/// A disclosure whose whole title row opens and closes it, not just the small arrow.
struct WideDisclosureStyle: DisclosureGroupStyle {
    /// Draws the disclosure with its whole title row clickable.
    func makeBody(configuration: Configuration) -> some View {
        WideDisclosure(configuration: configuration)
    }
}

private struct WideDisclosure: View {
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    private var reduceMotion: Bool { systemReduceMotion || Motion.off }
    let configuration: DisclosureGroupStyleConfiguration

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) {
                    configuration.isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(configuration.isExpanded ? 90 : 0))
                    configuration.label
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if configuration.isExpanded { configuration.content }
        }
    }
}

import SwiftUI

extension TimerPhase {
    var dialSymbol: String { isBreak ? "moon.fill" : "sun.max.fill" }

    // Progress moves the sun or moon, but only a phase change can switch day and night.
    var dialSkyColors: [Color] {
        let night = Color(red: 0.05, green: 0.10, blue: 0.23)
        switch self {
        case .focus:
            return [Color(red: 0.24, green: 0.69, blue: 1), Color(red: 0.64, green: 0.89, blue: 1),
                    Color(red: 1, green: 0.96, blue: 0.80)]
        case .shortBreak:
            return [night, Color(red: 0.05, green: 0.20, blue: 0.29), Color(red: 0.06, green: 0.31, blue: 0.36)]
        case .longBreak:
            return [night, Color(red: 0.15, green: 0.13, blue: 0.33), Color(red: 0.31, green: 0.23, blue: 0.52)]
        }
    }

    var dialSky: LinearGradient {
        LinearGradient(colors: dialSkyColors, startPoint: .top, endPoint: .bottom)
    }
}

/// Separate weights keep the departing break's tint when the new phase is focus.
struct DialSkyFrame: Equatable {
    let night: Double
    let breakPhase: TimerPhase
    let longBreakShare: Double
    private let destination: TimerPhase
    private let sunset: Bool

    init(phase: TimerPhase) {
        self.init(weights: Self.weights(for: phase), destination: phase)
    }

    init(weights: AnimatablePair<Double, Double>, destination: TimerPhase, sunset: Bool? = nil) {
        self.destination = destination
        self.sunset = sunset ?? destination.isBreak
        night = min(1, max(0, weights.first + weights.second))
        longBreakShare = night > 0 ? min(1, max(0, weights.second / night)) : 0
        breakPhase = longBreakShare > 0.5 ? .longBreak : .shortBreak
    }

    static func weights(for phase: TimerPhase) -> AnimatablePair<Double, Double> {
        AnimatablePair(phase == .shortBreak ? 1 : 0, phase == .longBreak ? 1 : 0)
    }

    // Switch ink once at twilight. Interpolating ink through grey loses contrast.
    var dark: Bool { night >= 0.5 }
    var sun: DialSkyOrbit { DialSkyOrbit(distance: sunset ? night : -night, departing: destination.isBreak) }
    var moon: DialSkyOrbit { DialSkyOrbit(distance: sunset ? night - 1 : 1 - night, departing: !destination.isBreak) }
    var twilight: Double { 4 * night * (1 - night) }

    // User shadow preset: day alpha 0, night alpha 0, twilight #3a5a73 @ 0.59, power 4.5.
    var shadowOpacity: Double {
        guard night > 0, night < 1 else { return 0 }
        return 0.59 * pow(sin(night * .pi), 4.5)
    }

    var arrival: Double {
        switch destination {
        case .focus: 1 - night
        case .shortBreak: night * (1 - longBreakShare)
        case .longBreak: night * longBreakShare
        }
    }

    // A deep blue crossing keeps the sky chromatic through the change of ink.
    var twilightBlue: Color {
        let depth = min(1, max(0, (night - 0.54) / 0.28))
        return Color(red: 0.20, green: 0.48, blue: 0.69)
            .mix(with: Color(red: 0.05, green: 0.14, blue: 0.27), by: depth)
    }

    func tint(day: Color, shortBreak: Color, longBreak: Color, via dusk: Color) -> Color {
        let moonlight = shortBreak.mix(with: longBreak, by: longBreakShare)
        return day.mix(with: moonlight, by: night).mix(with: dusk, by: twilight)
    }

    func ink(day: Color, night moonlight: Color) -> Color {
        let contrast = twilight * twilight
        return dark ? moonlight.mix(with: .white, by: contrast) : day.mix(with: .black, by: contrast)
    }

    var background: some View {
        ZStack {
            TimerPhase.shortBreak.dialSky
            TimerPhase.longBreak.dialSky.opacity(longBreakShare)
            TimerPhase.focus.dialSky.opacity(1 - night)
            twilightBlue.opacity(twilight * twilight)
            LinearGradient(colors: [.clear, .orange.opacity(0.36)], startPoint: UnitPoint(x: 0.5, y: 0.72), endPoint: .bottom)
                .opacity(twilight)
        }
        .accessibilityHidden(true)
    }
}

/// Signed travel moves each light clockwise, from the left rim to rest or from rest to the right rim.
struct DialSkyOrbit: Sendable {
    private let departing: Bool
    private let travel: Double
    private static let rim = 70.0 * Double.pi / 180

    init(distance: Double, departing: Bool) {
        self.departing = departing
        travel = min(1, max(-1, distance / 0.62))
    }

    var visibility: Double {
        let fade = max(0, 2 * abs(travel) - 1)
        return 1 - fade * fade * (3 - 2 * fade)
    }

    // Keep the exact resting position on the existing 100-unit dial, including early finishes.
    func point(progress: Double, departingProgress: Double) -> CGPoint {
        let position = 2 * (departing ? departingProgress : progress) - 1
        let x = 16 * position
        let up = 34 - 3 * position * position
        let radius = hypot(x, up)
        let angle = (1 - abs(travel)) * atan2(x, up) + travel * Self.rim
        return CGPoint(x: 50 + radius * sin(angle), y: 50 - radius * cos(angle))
    }

    func symbolOffset(in size: CGSize) -> CGSize {
        let angle = travel * Self.rim
        let radius = min(size.width, size.height)
        return CGSize(width: radius * sin(angle), height: radius * (1 - cos(angle)))
    }
}

extension EnvironmentValues {
    @Entry var dialSkyFrame: DialSkyFrame?
}

/// Hold the transition outside the active/idle branch so finishing a timer
/// can replace the readout without replacing the animation.
struct DialSkyTransition<Content: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let phase: TimerPhase
    var isDimmed = false
    @ViewBuilder let content: (DialSkyFrame) -> Content

    var body: some View {
        InterpolatedSky(animatableData: DialSkyFrame.weights(for: phase), destination: phase, content: content)
            .animation(reduceMotion || isDimmed ? nil : .easeInOut(duration: 1.2), value: phase)
    }
}

private struct InterpolatedSky<Content: View>: View, Animatable {
    @State private var sunset: Bool?
    var animatableData: AnimatablePair<Double, Double>
    let destination: TimerPhase
    let content: (DialSkyFrame) -> Content

    var body: some View {
        let frame = DialSkyFrame(weights: animatableData, destination: destination, sunset: sunset)
        content(frame)
            // An interrupted transition retraces the same arc until it reaches a resting sky.
            .onChange(of: frame.night > 0 && frame.night < 1) { _, moving in
                sunset = moving ? destination.isBreak : nil
            }
            .transaction { $0.animation = nil }
    }
}

struct DialSkySymbol: View {
    let frame: DialSkyFrame

    var body: some View {
        ZStack {
            light(.focus, orbit: frame.sun)
            light(frame.breakPhase, orbit: frame.moon)
        }
        .clipped()
        .accessibilityHidden(true)
    }

    private func light(_ phase: TimerPhase, orbit: DialSkyOrbit) -> some View {
        Image(systemName: phase.dialSymbol)
            .visualEffect { image, proxy in
                let offset = orbit.symbolOffset(in: proxy.size)
                return image.offset(x: offset.width, y: offset.height)
            }
            .opacity(orbit.visibility)
    }
}

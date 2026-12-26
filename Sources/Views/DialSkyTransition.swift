import SwiftUI

extension TimerPhase {
    var dialSymbol: String { isBreak ? "moon.fill" : "sun.max.fill" }

    /// The dial spec theme this phase draws with.
    var dialTheme: DialTheme {
        switch self {
        case .focus: DialSpec.focus
        case .shortBreak: DialSpec.shortBreak
        case .longBreak: DialSpec.longBreak
        }
    }

    // Progress moves the sun or moon, but only a phase change can switch day and night.
    var dialSkyColors: [Color] { dialTheme.sky.map(\.color.color) }

    var dialSky: LinearGradient { LinearGradient.dialSky(dialTheme.sky) }
}

extension LinearGradient {
    /// A top-to-bottom sky from dial spec stops.
    static func dialSky(_ stops: [DialStop]) -> LinearGradient {
        LinearGradient(
            stops: stops.map { Gradient.Stop(color: $0.color.color, location: $0.offset) },
            startPoint: .top, endPoint: .bottom
        )
    }
}

extension Animation {
    /// The dial spec's day and night change.
    static var dialSky: Animation {
        let curve = DialSpec.transitionEasing
        return .timingCurve(curve[0], curve[1], curve[2], curve[3], duration: DialSpec.transitionSeconds)
    }
}

/// Separate weights keep the departing break's tint when the new phase is focus.
struct DialSkyFrame: Equatable {
    let night: Double
    let breakPhase: TimerPhase
    let longBreakShare: Double
    let isDusk: Bool
    private let destination: TimerPhase
    private let sunset: Bool

    static let dusk = Self(dusk: true)

    private init(dusk: Bool) {
        self.night = 0
        self.breakPhase = .shortBreak
        self.longBreakShare = 0
        self.isDusk = dusk
        self.destination = .focus
        self.sunset = false
    }

    init(phase: TimerPhase) {
        self.init(weights: Self.weights(for: phase), destination: phase)
    }

    init(weights: AnimatablePair<Double, Double>, destination: TimerPhase, sunset: Bool? = nil) {
        self.destination = destination
        self.sunset = sunset ?? destination.isBreak
        self.isDusk = false
        night = min(1, max(0, weights.first + weights.second))
        longBreakShare = night > 0 ? min(1, max(0, weights.second / night)) : 0
        breakPhase = longBreakShare > 0.5 ? .longBreak : .shortBreak
    }

    static func weights(for phase: TimerPhase) -> AnimatablePair<Double, Double> {
        AnimatablePair(phase == .shortBreak ? 1 : 0, phase == .longBreak ? 1 : 0)
    }

    // Switch ink once at twilight. Interpolating ink through grey loses contrast.
    var dark: Bool { night >= DialSpec.transitionInkSwitch }
    var sun: DialSkyOrbit { DialSkyOrbit(distance: sunset ? night : -night, departing: destination.isBreak) }
    var moon: DialSkyOrbit { DialSkyOrbit(distance: sunset ? night - 1 : 1 - night, departing: !destination.isBreak) }
    var twilight: Double { 4 * night * (1 - night) }

    // Label shadow: none by day or night, strongest at twilight.
    var shadowOpacity: Double {
        guard night > 0, night < 1 else { return 0 }
        return DialSpec.transitionShadowOpacity * pow(sin(night * .pi), DialSpec.transitionShadowPower)
    }

    var arrival: Double {
        switch destination {
        case .focus: 1 - night
        case .shortBreak: night * (1 - longBreakShare)
        case .longBreak: night * longBreakShare
        }
    }

    /// A theme colour of this frame: dusk during flow overtime, otherwise day
    /// blends into the break's night and the two breaks blend by their share.
    func color(_ key: KeyPath<DialTheme, DialColor>) -> Color {
        if isDusk { return DialSpec.dusk[keyPath: key].color }
        return Self.mix(DialSpec.focus[keyPath: key], nightColor(key), by: night)
    }

    /// A theme colour of the break night alone, for the moon and night land.
    func nightColor(_ key: KeyPath<DialTheme, DialColor>) -> Color {
        Self.mix(DialSpec.shortBreak[keyPath: key], DialSpec.longBreak[keyPath: key], by: longBreakShare)
    }

    func nightValue(_ key: KeyPath<DialTheme, Double>) -> Double {
        let short = DialSpec.shortBreak[keyPath: key]
        return short + (DialSpec.longBreak[keyPath: key] - short) * longBreakShare
    }

    /// Text ink switches once at twilight and gains contrast while the sky changes.
    func ink(_ key: KeyPath<DialTheme, DialColor>, night nightKey: KeyPath<DialTheme, DialColor>? = nil) -> Color {
        if isDusk { return DialSpec.dusk[keyPath: key].color }
        let contrast = twilight * twilight
        let day = DialSpec.focus[keyPath: key].color
        return dark
            ? nightColor(nightKey ?? key).mix(with: .white, by: contrast)
            : day.mix(with: .black, by: contrast)
    }

    private static func mix(_ from: DialColor, _ to: Color, by amount: Double) -> Color {
        from.color.mix(with: to, by: amount)
    }

    private static func mix(_ from: DialColor, _ to: DialColor, by amount: Double) -> Color {
        from.color.mix(with: to.color, by: amount)
    }

    var background: some View {
        ZStack {
            if isDusk {
                LinearGradient.dialSky(DialSpec.dusk.sky)
            } else {
                TimerPhase.shortBreak.dialSky
                TimerPhase.longBreak.dialSky.opacity(longBreakShare)
                TimerPhase.focus.dialSky.opacity(1 - night)
                LinearGradient.dialSky(DialSpec.transitionTwilightSky).opacity(twilight * twilight)
            }
        }
        .accessibilityHidden(true)
    }
}

/// Signed travel moves each light clockwise, from the left rim to rest or from rest to the right rim.
struct DialSkyOrbit: Sendable {
    private let departing: Bool
    private let travel: Double
    private static let rim = DialSpec.orbitSetDegrees * Double.pi / 180

    init(distance: Double, departing: Bool) {
        self.departing = departing
        travel = min(1, max(-1, distance / DialSpec.orbitSetShare))
    }

    var visibility: Double {
        let fade = max(0, 2 * abs(travel) - 1)
        return 1 - fade * fade * (3 - 2 * fade)
    }

    // Keep the exact resting position on the existing 100-unit dial, including early finishes.
    func point(progress: Double, departingProgress: Double) -> CGPoint {
        let position = 2 * (departing ? departingProgress : progress) - 1
        let x = DialSpec.orbitReachX * position
        let up = DialSpec.orbitTopRise - DialSpec.orbitSideDrop * position * position
        let radius = hypot(x, up)
        let angle = (1 - abs(travel)) * atan2(x, up) + travel * Self.rim
        return CGPoint(x: DialSpec.orbitCenterX + radius * sin(angle), y: DialSpec.orbitCenterY - radius * cos(angle))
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
            .animation(reduceMotion || isDimmed ? nil : .dialSky, value: phase)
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

import SwiftUI

/// Separate weights keep the departing break's tint when the new phase is focus.
struct DialSkyFrame: Equatable {
    let night: Double
    let breakPhase: TimerPhase

    init(phase: TimerPhase) {
        self.init(weights: Self.weights(for: phase))
    }

    init(weights: AnimatablePair<Double, Double>) {
        night = min(1, max(0, weights.first + weights.second))
        breakPhase = weights.second > weights.first ? .longBreak : .shortBreak
    }

    static func weights(for phase: TimerPhase) -> AnimatablePair<Double, Double> {
        AnimatablePair(phase == .shortBreak ? 1 : 0, phase == .longBreak ? 1 : 0)
    }

    // Switch ink once at twilight. Interpolating ink through grey loses contrast.
    var dark: Bool { night >= 0.55 }
    var sun: Double { max(0, 1 - night * 2) }
    var moon: Double { max(0, night * 2 - 1) }
    var twilight: Double { 4 * night * (1 - night) }

    func background(_ theme: DialTheme) -> some View {
        ZStack {
            theme.sky(for: breakPhase)
            theme.sky(for: .focus).opacity(1 - night)
            LinearGradient(colors: [.clear, .orange.opacity(0.56)], startPoint: .center, endPoint: .bottom)
                .opacity(twilight)
        }
        .accessibilityHidden(true)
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
        InterpolatedSky(animatableData: DialSkyFrame.weights(for: phase), content: content)
            .animation(reduceMotion || isDimmed ? nil : .easeInOut(duration: 1.2), value: phase.isBreak)
    }
}

private struct InterpolatedSky<Content: View>: View, Animatable {
    var animatableData: AnimatablePair<Double, Double>
    let content: (DialSkyFrame) -> Content

    var body: some View {
        content(DialSkyFrame(weights: animatableData))
            .transaction { $0.animation = nil }
    }
}

struct DialSkySymbol: View {
    let frame: DialSkyFrame

    var body: some View {
        ZStack {
            light(.focus, visibility: frame.sun)
            light(frame.breakPhase, visibility: frame.moon)
        }
        .accessibilityHidden(true)
    }

    private func light(_ phase: TimerPhase, visibility: Double) -> some View {
        Image(systemName: phase.dialSymbol)
            .visualEffect { image, proxy in
                image.offset(y: proxy.size.height * (1 - visibility) * 0.6)
            }
            .opacity(visibility)
    }
}

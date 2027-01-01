import SwiftUI

struct TimerBackdrop: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.breakNight) private var breakNight
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var sky = DialSkyFrame(phase: .focus)

    /// Glow diameter follows the smaller container dimension so the wash
    /// covers phones and wide windows alike instead of banding past a
    /// fixed 280pt circle.
    static func glowDiameter(for size: CGSize) -> CGFloat {
        max(0, min(size.width, size.height) * 0.7)
    }

    /// Glow center stays at the same relative corner at any size,
    /// matching the shipped -150/-220 on a 390x844 canvas.
    static func glowOffset(for size: CGSize) -> CGSize {
        CGSize(width: -size.width * 0.38, height: -size.height * 0.26)
    }

    /// Signal band spans nearly the full width with a height floor, so
    /// wide windows get a repeating wash instead of a fixed 360x150 bar.
    static func bandSize(for size: CGSize) -> CGSize {
        CGSize(width: max(0, size.width * 0.92), height: max(120, size.height * 0.18))
    }

    /// Band center stays at the same relative corner at any size,
    /// matching the shipped 170/260 on a 390x844 canvas.
    static func bandOffset(for size: CGSize) -> CGSize {
        CGSize(width: size.width * 0.44, height: size.height * 0.31)
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                LinearGradient(
                    colors: backdropColors,
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                if let breakNight {
                    LinearGradient(
                        colors: Self.nightColors(breakNight),
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    .transition(.opacity)
                }
                glow(in: proxy.size)
                band(in: proxy.size)
            }
            .animation(BreakNight.animation(reduceMotion: reduceMotion), value: breakNight != nil)
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }

    private func glow(in size: CGSize) -> some View {
        Circle()
            .fill(sky.color(\.light)
                .opacity(colorScheme == .dark ? 0.06 : 0.14))
            .frame(width: Self.glowDiameter(for: size), height: Self.glowDiameter(for: size))
            .blur(radius: 18)
            .offset(Self.glowOffset(for: size))
    }

    private func band(in size: CGSize) -> some View {
        RoundedRectangle(cornerRadius: 80)
            .fill(sky.ringAccent.opacity(colorScheme == .dark ? 0.06 : 0.08))
            .frame(width: Self.bandSize(for: size).width, height: Self.bandSize(for: size).height)
            .rotationEffect(.degrees(-14))
            .blur(radius: 20)
            .offset(Self.bandOffset(for: size))
    }

    /// Opaque bottom-edge backdrop color shared with docked controls above the
    /// tab bar so their full-bleed backing blends seamlessly in both schemes.
    static func bottomEdgeColor(for colorScheme: ColorScheme, night: DialTheme? = nil) -> Color {
        if let night { return night.page.color }
        return colorScheme == .dark ? PomodoroughTheme.nightSurface : PomodoroughTheme.sky
    }

    /// The break sky of the dial spec: page at the edges, surface between.
    static func nightColors(_ night: DialTheme) -> [Color] {
        [night.page.color, night.surface.color, night.page.color]
    }

    private var backdropColors: [Color] {
        let bottom = Self.bottomEdgeColor(for: colorScheme)
        if colorScheme == .dark {
            return [PomodoroughTheme.night, PomodoroughTheme.platformDeep, bottom]
        }
        return [PomodoroughTheme.sky, PomodoroughTheme.porcelain, bottom]
    }
}

#if DEBUG
#Preview {
    TimerBackdrop()
}
#endif

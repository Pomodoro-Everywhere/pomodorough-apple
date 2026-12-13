import SwiftUI

private struct DialLabelBounds: PreferenceKey {
    static var defaultValue: [Anchor<CGRect>] { [] }

    static func reduce(value: inout [Anchor<CGRect>], nextValue: () -> [Anchor<CGRect>]) {
        value.append(contentsOf: nextValue())
    }
}

struct PortraitDialFace: View {
    @ScaledMetric(relativeTo: .caption) private var captionSize: CGFloat = 12
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let progress: Double
    let phase: TimerPhase
    let status: String
    let timeText: String
    /// Minutes of the displayed timer; drives the tick count.
    var minutes: Int = 60
    var completedFocusCount = 0
    var isIdle = false

    @Environment(\.portraitTimerFocus) private var immersive
    private var focus: Bool { phase == .focus }
    private var labelInk: Color { focus ? PomodoroughTheme.platformDeep : PomodoroughTheme.porcelain }
    private var halo: Color { focus ? .white : PomodoroughTheme.platformDeep }
    private var digitInk: Color { focus ? PomodoroughTheme.platformDeep : PomodoroughTheme.ticket }

    var body: some View {
        GeometryReader { geometry in
            face(diameter: geometry.size.width)
        }
        .aspectRatio(1, contentMode: .fit)
    }

    private func face(diameter: CGFloat) -> some View {
        let labelSize = max(captionSize, diameter * 0.035)
        let labelFont = Font.system(size: labelSize, weight: .bold, design: .rounded)
        return ZStack {
            AlpineSky(phase: phase, progress: isIdle ? nil : progress, showsSymbol: labelSize <= diameter * 0.05)
            let ring = StrokeStyle(lineWidth: diameter * 0.023, lineCap: .round)
            Circle().strokeBorder(PomodoroughTheme.sky.opacity(0.24), style: ring)
            Circle()
                .trim(from: 0, to: min(1, max(0, progress)))
                .stroke(PomodoroughTheme.accent(for: phase), style: ring)
                .rotationEffect(.degrees(-90))
                .padding(ring.lineWidth / 2)
            TickMarks(count: minutes)
                .stroke(labelInk.opacity(0.72), style: StrokeStyle(lineWidth: diameter * 0.004, lineCap: .round))
                .padding(diameter * 0.024)
            let gap = labelSize * 0.5
            VStack(spacing: gap) {
                readout(diameter: diameter, labelFont: labelFont, spacing: gap)
                LongBreakProgressIndicator(completedToday: completedFocusCount, color: digitInk, font: labelFont)
                    .anchorPreference(key: DialLabelBounds.self, value: .bounds) { [$0] }
            }
            .compositingGroup()
            .shadow(color: halo.opacity(0.5), radius: diameter * 0.035)
            .backgroundPreferenceValue(DialLabelBounds.self) { anchors in
                labelHalos(anchors, diameter: diameter)
            }
            .frame(width: diameter * (immersive.wrappedValue ? 0.84 : 0.76))
        }
        .aspectRatio(1, contentMode: .fit)
    }

    // Draw all halos behind the entire stack. A blur on each label can wash out
    // the text next to it, particularly at large accessibility sizes.
    private func labelHalos(_ anchors: [Anchor<CGRect>], diameter: CGFloat) -> some View {
        let blur = diameter * 0.035
        return GeometryReader { geometry in
            let top = (diameter - geometry.size.height) / 2
            Path { path in
                for anchor in anchors {
                    let bounds = geometry[anchor]
                    let bottom = (top + bounds.maxY) / diameter
                    let safeWidth: CGFloat = bottom <= 0.54 ? 0.76 : (bottom <= 0.60 ? 0.62 : 0.22)
                    if top + bounds.minY < diameter * 0.26 || bottom > 0.75 || bounds.width > diameter * safeWidth {
                        path.addRoundedRect(in: bounds.insetBy(dx: -blur, dy: -blur),
                                            cornerSize: CGSize(width: blur, height: blur))
                    }
                }
            }
            .fill(halo.opacity(0.72))
            .blur(radius: blur)
        }
        .allowsHitTesting(false)
    }

    private func readout(diameter: CGFloat, labelFont: Font, spacing: CGFloat) -> some View {
        VStack(spacing: spacing) {
            Text(phase.title)
                .font(labelFont)
                .foregroundStyle(labelInk)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .anchorPreference(key: DialLabelBounds.self, value: .bounds) { [$0] }
            Text(timeText)
                .contentTransition(reduceMotion ? .identity : .numericText(countsDown: true))
                .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: timeText)
                .font(.system(size: diameter * (immersive.wrappedValue ? 0.31 : 0.28), weight: .bold, design: .rounded))
                .monospacedDigit()
                .minimumScaleFactor(0.48)
                .lineLimit(1)
                .foregroundStyle(digitInk)
                .anchorPreference(key: DialLabelBounds.self, value: .bounds) { [$0] }
                .accessibilityIdentifier("AP08-countdown-digits")
            if !isIdle {
                Text(status)
                    .font(labelFont)
                    .foregroundStyle(labelInk)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .anchorPreference(key: DialLabelBounds.self, value: .bounds) { [$0] }
            }
        }
        .timerAccessibilityElement(phase: phase, status: status, timeText: timeText)
    }
}

/// The drawing uses a 100-unit square, scaled to the dial in a single transform.
private struct AlpineSky: View {
    let phase: TimerPhase
    let progress: Double?
    let showsSymbol: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var journey: Double {
        reduceMotion ? 0.5 : min(1, max(0, progress ?? 0.5))
    }

    private var horizon: Color {
        switch phase {
        case .focus: Color(red: 1, green: 0.89, blue: 0.68)
        case .shortBreak: Color(red: 0.10, green: 0.42 + 0.24 * journey, blue: 0.58)
        case .longBreak: Color(red: 0.30 + 0.22 * journey, green: 0.30, blue: 0.65)
        }
    }

    private var light: Color {
        switch phase {
        case .focus: Color(red: 1, green: 0.96, blue: 0.69)
        case .shortBreak: Color(red: 0.66, green: 0.91, blue: 0.84)
        case .longBreak: PomodoroughTheme.ticket
        }
    }

    var body: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 100, y: size.height / 100)
            drawSky(in: context)
            drawMountains(in: &context)
        }
        .background(LinearGradient(
            colors: [PomodoroughTheme.platformDeep, Color(red: 0.08, green: 0.17, blue: 0.36),
                     horizon],
            startPoint: .top, endPoint: .bottom
        ))
        .clipShape(Circle())
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    private func drawSky(in context: GraphicsContext) {
        let position = journey * 2 - 1
        let x = 50 + 16 * position
        let y = 16 + 4 * position * position
        let daylight = phase == .focus ? min(1, max(0, (0.88 - journey) / 0.16)) : 0
        let night = phase == .focus ? max(0, (journey - 0.88) / 0.12) : 0.55 + 0.45 * (1 - position * position)
        var sky = context
        if phase == .focus { drawDay(in: context, daylight: daylight) }
        let stars = [(26.0, 20.0, 0.43), (34, 15, 0.32), (38, 18, 0.5), (47, 12, 0.27),
                     (59, 16, 0.26), (67, 21, 0.5), (74, 18, 0.35), (55, 22, 0.25)]
        for (sx, sy, radius) in stars where night > 0 {
            let distance = phase == .focus ? 1 : min(1, max(0, (hypot(x - sx, y - sy) - 7) / 6))
            let star = CGRect(x: sx - radius, y: sy - radius, width: radius * 2, height: radius * 2)
            sky.fill(Path(ellipseIn: star), with: .color(.white.opacity(distance * pow(night, 0.5 / radius) * 0.9)))
        }
        sky.translateBy(x: x, y: y)
        let visibility = phase == .focus ? daylight : 1
        let glow = phase == .focus ? 0.28 + 0.32 * journey : 0.22 + 0.14 * night
        sky.fill(Path(ellipseIn: CGRect(x: -30, y: -30, width: 60, height: 60)), with: .radialGradient(
            Gradient(colors: [light.opacity(glow * visibility), light.opacity(0)]),
            center: .zero, startRadius: 0, endRadius: 30
        ))
        sky.opacity = visibility
        if showsSymbol { drawPhase(in: &sky) }
    }

    private func drawDay(in context: GraphicsContext, daylight: Double) {
        var sky = context
        let frame = Path(CGRect(x: 0, y: 0, width: 100, height: 100))
        let bottom = CGPoint(x: 0, y: 100)
        // Keep the dark part of sunset above the text throughout the crossfade.
        sky.fill(frame, with: .linearGradient(Gradient(stops: [
            .init(color: Color(red: 0.09, green: 0.15, blue: 0.33), location: 0),
            .init(color: Color(red: 0.33, green: 0.33, blue: 0.55), location: 0.16),
            .init(color: Color(red: 1, green: 0.68, blue: 0.64), location: 0.28),
            .init(color: horizon, location: 0.67)
        ]), startPoint: .zero, endPoint: bottom))
        sky.opacity = daylight
        sky.fill(frame, with: .linearGradient(Gradient(stops: [
            .init(color: Color(red: 0.21, green: 0.62, blue: 0.94), location: 0),
            .init(color: Color(red: 0.64, green: 0.89, blue: 1), location: 0.42),
            .init(color: Color(red: 1, green: 0.96, blue: 0.80), location: 0.77)
        ]), startPoint: .zero, endPoint: bottom))
        var west = Path()
        west.move(to: .init(x: 7, y: 29))
        west.addQuadCurve(to: .init(x: 13, y: 26), control: .init(x: 8, y: 26))
        west.addCurve(to: .init(x: 23, y: 26), control1: .init(x: 14, y: 20), control2: .init(x: 22, y: 20))
        west.addQuadCurve(to: .init(x: 30, y: 29), control: .init(x: 28, y: 25))
        sky.fill(west, with: .color(.white.opacity(0.85)))
        var east = Path()
        east.move(to: .init(x: 72, y: 33))
        east.addQuadCurve(to: .init(x: 78, y: 30), control: .init(x: 74, y: 29))
        east.addCurve(to: .init(x: 90, y: 30), control1: .init(x: 80, y: 22), control2: .init(x: 89, y: 24))
        east.addQuadCurve(to: .init(x: 97, y: 33), control: .init(x: 95, y: 29))
        sky.fill(east, with: .color(.white.opacity(0.70)))
    }

    private func drawPhase(in sky: inout GraphicsContext) {
        func disk(_ radius: CGFloat) -> Path {
            Path(ellipseIn: CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2))
        }
        sky.fill(disk(13), with: .radialGradient(
            Gradient(colors: [light.opacity(0.38), light.opacity(0)]), center: .zero, startRadius: 0, endRadius: 13
        ))
        switch phase {
        case .focus:
            sky.fill(disk(4.6), with: .linearGradient(
                Gradient(colors: [Color(red: 1, green: 0.98, blue: 0.82), Color(red: 1, green: 0.69, blue: 0.13)]),
                startPoint: CGPoint(x: 0, y: -4), endPoint: CGPoint(x: 0, y: 4)
            ))
        case .shortBreak:
            sky.fill(disk(3.2), with: .color(light))
            sky.rotate(by: .degrees(-20))
            let ring = Path(ellipseIn: CGRect(x: -6, y: -1.3, width: 12, height: 2.6))
            sky.stroke(ring, with: .color(light), lineWidth: 0.5)
        case .longBreak:
            var moon = Path()
            moon.move(to: .init(x: 1, y: -4))
            moon.addCurve(to: .init(x: 1, y: 4), control1: .init(x: -6, y: -5), control2: .init(x: -6, y: 5))
            moon.addQuadCurve(to: .init(x: 4, y: 1), control: .init(x: 4, y: 3))
            moon.addCurve(to: .init(x: 1, y: -4), control1: .init(x: 1, y: 3), control2: .init(x: -2, y: -1))
            sky.fill(moon, with: .color(light))
        }
    }

    private func drawMountains(in context: inout GraphicsContext) {
        let focus = phase == .focus
        let snow = focus ? Color.white.opacity(0.94) : light.opacity(0.65)
        let distant = focus ? Color(red: 0.40, green: 0.60, blue: 0.72) : Color(red: 0.19, green: 0.29, blue: 0.42)
        let valley = focus ? Color(red: 0.19, green: 0.47, blue: 0.53) : Color(red: 0.12, green: 0.21, blue: 0.34)
        func ridge(_ points: [(CGFloat, CGFloat)]) -> Path {
            var path = Path()
            path.addLines(points.map { CGPoint(x: $0.0, y: $0.1) })
            path.closeSubpath()
            return path
        }
        context.fill(ridge([
            (0, 67), (10, 55), (18, 64), (24, 61), (37, 78), (41, 77), (50, 80), (61, 76),
            (66, 77), (76, 60), (80, 62), (89, 53), (100, 68), (100, 100), (0, 100)
        ]), with: .color(distant))
        context.fill(ridge([
            (10, 55), (18, 64), (12, 60), (12, 62), (9, 58), (6, 60)
        ]), with: .color(snow))
        context.fill(ridge([
            (89, 53), (94, 60), (89, 56), (87, 61), (86, 59), (80, 62)
        ]), with: .color(snow))
        context.fill(ridge([
            (0, 75), (17, 62), (21, 67), (25, 66), (40, 78), (54, 80), (69, 73), (80, 65),
            (84, 67), (93, 60), (100, 64), (100, 100), (0, 100)
        ]), with: .color(valley))
        context.fill(ridge([
            (0, 71), (9, 66), (21, 73), (25, 72), (37, 80), (49, 83), (63, 79), (68, 80),
            (84, 70), (89, 71), (100, 64), (100, 100), (0, 100)
        ]), with: .color(focus ? Color(red: 0.09, green: 0.27, blue: 0.38) : PomodoroughTheme.platformDeep))
    }
}

#if DEBUG
#Preview {
    PortraitDialFace(progress: 0.42, phase: .focus, status: "Running", timeText: "17:00")
        .padding()
        .background(PomodoroughTheme.platform)
}
#endif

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

    @Environment(\.dialSkyFrame) private var skyFrame
    private var sky: DialSkyFrame { skyFrame ?? DialSkyFrame(phase: phase) }
    @Environment(\.isPortraitTimerFocused) private var immersive
    @Environment(\.departingDial) private var departure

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
            AlpineSky(phase: phase, progress: isIdle ? nil : progress)
            rim(diameter: diameter)
            let gap = labelSize * 0.5
            VStack(spacing: gap) {
                readout(diameter: diameter, labelFont: labelFont, spacing: gap)
                    .zIndex(1)
                LongBreakProgressIndicator(completedToday: completedFocusCount, color: sky.digitInk, font: labelFont)
                    .anchorPreference(key: DialLabelBounds.self, value: .bounds) { [$0] }
            }
            .backgroundPreferenceValue(DialLabelBounds.self) { anchors in
                labelHalos(anchors, diameter: diameter)
            }
            .frame(width: diameter * 0.80)
            .scaleEffect(immersive ? 1.08 : 1)
            .animation(reduceMotion ? nil : .spring(duration: 0.40, bounce: 0.0), value: immersive)
        }
        .aspectRatio(1, contentMode: .fit)
    }

    private func rim(diameter: CGFloat) -> some View {
        let ring = StrokeStyle(lineWidth: diameter * 0.023, lineCap: .round)
        let ticks = StrokeStyle(lineWidth: diameter * 0.004, lineCap: .round)
        let priorCount = departure?.minutes ?? minutes
        let replacing = priorCount != minutes && sky.arrival < 1
        return ZStack {
            Circle().strokeBorder(sky.track.opacity(0.24), style: ring)
            if let prior = departure?.progress, sky.arrival < 1 {
                arc(prior, style: ring).opacity(1 - sky.arrival)
            }
            arc(progress, style: ring)
            ZStack {
                if replacing {
                    TickMarks(count: priorCount).stroke(style: ticks).opacity(1 - sky.arrival)
                }
                TickMarks(count: minutes).stroke(style: ticks).opacity(replacing ? sky.arrival : 1)
            }
            .foregroundStyle(PomodoroughTheme.platformDeep.mix(with: PomodoroughTheme.porcelain, by: 1 - pow(1 - sky.night, 3)))
            .opacity(0.72)
            .shadow(color: PomodoroughTheme.night.opacity(sky.twilight), radius: ticks.lineWidth)
            .padding(diameter * 0.024)
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    private func arc(_ value: Double, style: StrokeStyle) -> some View {
        Circle()
            .trim(from: 0, to: min(1, max(0, value)))
            .stroke(sky.ringAccent, style: style)
            .rotationEffect(.degrees(-90))
            .padding(style.lineWidth / 2)
    }

    // Draw per-element blurred cushions behind the stack during twilight only
    // (user preset: day 0, night 0, blur 5.5%, spread 1.03 x 1.09, dy 0).
    private func labelHalos(_ anchors: [Anchor<CGRect>], diameter: CGFloat) -> some View {
        let opacity = sky.shadowOpacity
        let blur = diameter * 0.055
        return GeometryReader { geometry in
            if opacity > 0.001 {
                Path { path in
                    for anchor in anchors {
                        let bounds = geometry[anchor]
                        let width = bounds.width * 1.03
                        let height = bounds.height * 1.09
                        let ellipse = CGRect(
                            x: bounds.midX - width / 2,
                            y: bounds.midY - height / 2,
                            width: width,
                            height: height
                        )
                        path.addEllipse(in: ellipse)
                    }
                }
                .fill(sky.halo.opacity(opacity))
                .blur(radius: blur)
            }
        }
        .allowsHitTesting(false)
    }

    private func readout(diameter: CGFloat, labelFont: Font, spacing: CGFloat) -> some View {
        VStack(spacing: spacing) {
            Text(phase.title)
                .font(labelFont)
                .foregroundStyle(sky.labelInk)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .anchorPreference(key: DialLabelBounds.self, value: .bounds) { [$0] }
            Text(timeText)
                .contentTransition(reduceMotion ? .identity : .numericText(countsDown: !isIdle))
                .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: timeText)
                .font(.system(size: diameter * 0.28, weight: .bold, design: .rounded))
                .monospacedDigit()
                .minimumScaleFactor(0.48)
                .lineLimit(1)
                .foregroundStyle(sky.digitInk)
                .anchorPreference(key: DialLabelBounds.self, value: .bounds) { [$0] }
                .accessibilityIdentifier("AP08-countdown-digits")
            if !isIdle {
                Text(status)
                    .font(labelFont)
                    .foregroundStyle(sky.labelInk)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .contentTransition(.identity)
                    .transaction { $0.animation = nil }
                    .transition(.opacity.animation(reduceMotion ? nil : .easeOut(duration: 0.10)))
                    .anchorPreference(key: DialLabelBounds.self, value: .bounds) { [$0] }
            }
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: isIdle)
        .timerAccessibilityElement(phase: phase, status: status, timeText: timeText)
    }
}

/// The drawing uses a 100-unit square, scaled to the dial in a single transform.
struct AlpineSky: View {
    let phase: TimerPhase
    let progress: Double?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.departingDial) private var departure
    @Environment(\.dialSkyFrame) private var skyFrame
    @State private var lastProgress = 0.5

    private var frame: DialSkyFrame { skyFrame ?? DialSkyFrame(phase: phase) }
    private var isActive: Bool { progress != nil }
    private var activeProgress: Double { Self.clamped(progress ?? lastProgress) }

    /// Blends the celestial body between idle noon (0.5) and active timer progress.
    /// Keeping only the blend factor animatable prevents 0.25s timer ticks from
    /// cancelling an in-flight start glide or driving continuous frame redraws.
    static func journey(activeBlend: Double, progress: Double) -> Double {
        let blend = clamped(activeBlend)
        return clamped(0.5 + blend * (clamped(progress) - 0.5))
    }

    private static func clamped(_ value: Double) -> Double {
        min(1, max(0, value))
    }

    var body: some View {
        AlpineSkyCanvas(
            animatableData: (!reduceMotion && isActive) ? 1 : 0,
            activeProgress: activeProgress,
            frame: frame,
            departureProgress: departure?.progress ?? 0.5
        )
        .animation(reduceMotion ? nil : .smooth(duration: 0.45), value: isActive)
        // Reset blend instantaneously across phase changes so the arriving light
        // enters at the new phase's position without inheriting parent animations.
        .id(phase)
        .transaction { $0.animation = nil }
        .background { frame.background }
        .clipShape(Circle())
        .accessibilityHidden(true)
        .allowsHitTesting(false)
        .onChange(of: progress, initial: true) { _, newProgress in
            if let newProgress { lastProgress = Self.clamped(newProgress) }
        }
        .onChange(of: phase) {
            lastProgress = progress.map(Self.clamped) ?? 0.5
        }
    }
}

private struct AlpineSkyCanvas: View, Animatable {
    var animatableData: Double
    let activeProgress: Double
    let frame: DialSkyFrame
    let departureProgress: Double

    private var journey: Double {
        AlpineSky.journey(activeBlend: animatableData, progress: activeProgress)
    }

    private var moonlight: Color { PomodoroughTheme.mint.mix(with: PomodoroughTheme.ticket, by: frame.longBreakShare) }

    var body: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 100, y: size.height / 100)
            drawSky(in: context)
            if frame.night < 1 { drawMountains(in: &context, focus: true) }
            if frame.night > 0 {
                context.opacity = frame.night
                context.drawLayer { layer in drawMountains(in: &layer, focus: false) }
            }
        }
    }

    private func drawSky(in context: GraphicsContext) {
        if frame.night < 1 {
            var clouds = context
            clouds.opacity = 1 - frame.night
            drawClouds(in: clouds)
        }
        let moon = frame.moon.point(progress: journey, departingProgress: departureProgress)
        if frame.night > 0 { drawStars(in: context, x: moon.x, y: moon.y) }
        let sun = frame.sun.point(progress: journey, departingProgress: departureProgress)
        drawLight(in: context, at: sun, phase: .focus, visibility: frame.sun.visibility)
        drawLight(in: context, at: moon, phase: frame.breakPhase, visibility: frame.moon.visibility)
    }

    private func drawLight(in context: GraphicsContext, at point: CGPoint, phase: TimerPhase, visibility: Double) {
        guard visibility > 0 else { return }
        var sky = context
        sky.translateBy(x: point.x, y: point.y)
        sky.opacity = visibility
        let light = phase.isBreak ? moonlight : Color(red: 1, green: 0.96, blue: 0.69)
        let glow = phase.isBreak ? 0.16 : 0.32
        sky.fill(Path(ellipseIn: CGRect(x: -30, y: -30, width: 60, height: 60)), with: .radialGradient(
            Gradient(colors: [light.opacity(glow), light.opacity(0)]),
            center: .zero, startRadius: 0, endRadius: 30
        ))
        drawPhase(in: &sky, phase: phase, light: light)
    }

    private func drawStars(in sky: GraphicsContext, x: Double, y: Double) {
        let night = frame.night * (0.65 + 0.35 * frame.longBreakShare)
        let stars = [(26.0, 20.0, 0.43), (34, 15, 0.32), (38, 18, 0.5), (47, 12, 0.27),
                     (59, 16, 0.26), (67, 21, 0.5), (74, 18, 0.35), (55, 22, 0.25)]
        for (sx, sy, radius) in stars {
            let distance = min(1, max(0, (hypot(x - sx, y - sy) - 7) / 6))
            let star = CGRect(x: sx - radius, y: sy - radius, width: radius * 2, height: radius * 2)
            sky.fill(Path(ellipseIn: star), with: .color(.white.opacity(distance * pow(night, 0.5 / radius) * 0.9)))
        }
    }

    private func drawClouds(in sky: GraphicsContext) {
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

    private func drawPhase(in sky: inout GraphicsContext, phase: TimerPhase, light: Color) {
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
            var ray = Path()
            ray.move(to: .init(x: 0, y: -5.8))
            ray.addLine(to: .init(x: 0, y: -7.4))
            for _ in 0..<8 {
                sky.stroke(ray, with: .color(light), style: StrokeStyle(lineWidth: 0.7, lineCap: .round))
                sky.rotate(by: .degrees(45))
            }
        case .shortBreak, .longBreak:
            var moon = Path()
            moon.move(to: .init(x: 1, y: -4))
            moon.addCurve(to: .init(x: 1, y: 4), control1: .init(x: -6, y: -5), control2: .init(x: -6, y: 5))
            moon.addQuadCurve(to: .init(x: 4, y: 1), control: .init(x: 4, y: 3))
            moon.addCurve(to: .init(x: 1, y: -4), control1: .init(x: 1, y: 3), control2: .init(x: -2, y: -1))
            sky.fill(moon, with: .color(light))
        }
    }

    private func drawMountains(in context: inout GraphicsContext, focus: Bool) {
        let snow = focus ? Color.white.opacity(0.94) : moonlight.opacity(0.65)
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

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
    let status: CanonicalTimerStatus?
    let timeText: String
    /// Minutes of the displayed timer; drives the tick count.
    var minutes: Int = 60
    var completedFocusCount = 0
    var isIdle = false
    var isFlowOvertime = false
    var taskTitle: String? = nil

    static func displayTaskTitle(_ title: String?) -> String? {
        guard let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    static func taskFontSize(for diameter: CGFloat, captionSize: CGFloat) -> CGFloat {
        max(captionSize * 0.9, diameter * 0.042)
    }

    static func taskMaxWidth(for diameter: CGFloat) -> CGFloat {
        diameter * 0.52
    }

    @Environment(\.dialSkyFrame) private var skyFrame
    private var sky: DialSkyFrame {
        if isFlowOvertime { return .dusk }
        return skyFrame ?? DialSkyFrame(phase: phase)
    }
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
            AlpineSky(phase: phase, progress: isIdle ? nil : progress, isDusk: isFlowOvertime)
                // The web dial's glow; its blur is not in the dial spec.
                .shadow(color: sky.halo.opacity(DialSpec.lightHaloOpacity), radius: diameter * 0.04)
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
            if let task = Self.displayTaskTitle(taskTitle) {
                taskBandLabel(task, diameter: diameter)
            }
        }
        .aspectRatio(1, contentMode: .fit)
    }

    private func taskBandLabel(_ title: String, diameter: CGFloat) -> some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            Text(verbatim: title)
                .font(.system(
                    size: Self.taskFontSize(for: diameter, captionSize: captionSize),
                    weight: .semibold,
                    design: .rounded
                ))
                .foregroundStyle(DialSpec.brandPorcelain.color)
                .shadow(color: .black.opacity(0.35), radius: diameter * 0.01)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: Self.taskMaxWidth(for: diameter))
                .padding(.bottom, diameter * 0.105)
                .accessibilityIdentifier("dial.task-title")
        }
        .frame(width: diameter, height: diameter)
    }

    private func rim(diameter: CGFloat) -> some View {
        let unit = diameter / 100
        let ring = StrokeStyle(lineWidth: unit * DialSpec.ringWidth, lineCap: .round)
        return ZStack {
            Circle().strokeBorder(sky.rim, lineWidth: unit * DialSpec.ringRimWidth)
            ticks(unit: unit)
            ZStack {
                Circle().stroke(sky.track, lineWidth: ring.lineWidth)
                if let prior = departure?.progress, sky.arrival < 1 {
                    arc(prior, style: ring).opacity(1 - sky.arrival)
                }
                arc(progress, style: ring)
                tip(unit: unit)
            }
            .padding(unit * (50 - DialSpec.ringRadius))
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    /// Ticks over the sky and over the land take their own colours; a new
    /// tick count fades in over the departing one.
    private func ticks(unit: CGFloat) -> some View {
        let style = StrokeStyle(lineWidth: unit * DialSpec.ticksWidth, lineCap: .round)
        let priorCount = departure?.minutes ?? minutes
        let replacing = priorCount != minutes && sky.arrival < 1
        func layer(_ count: Int) -> some View {
            ZStack {
                TickMarks(count: count, overLand: false).stroke(sky.color(\.tick), style: style)
                TickMarks(count: count, overLand: true).stroke(sky.color(\.tickOnLand), style: style)
            }
        }
        return ZStack {
            if replacing { layer(priorCount).opacity(1 - sky.arrival) }
            layer(minutes).opacity(replacing ? sky.arrival : 1)
        }
        .opacity(DialSpec.ticksOpacity)
    }

    private func arc(_ value: Double, style: StrokeStyle) -> some View {
        Circle()
            .trim(from: 0, to: min(1, max(0, value)))
            .stroke(sky.ringAccent, style: style)
            .rotationEffect(.degrees(-90))
    }

    /// The fixed tip at twelve o'clock: the ring colour while running, ticket otherwise.
    private func tip(unit: CGFloat) -> some View {
        let radius = unit * DialSpec.ringTipRadius
        return Circle()
            .fill(status == .running ? sky.ringAccent : DialSpec.brandTicket.color)
            .frame(width: radius * 2, height: radius * 2)
            .offset(y: -radius)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // Per-element blurred cushions behind the labels, during twilight only.
    private func labelHalos(_ anchors: [Anchor<CGRect>], diameter: CGFloat) -> some View {
        let opacity = sky.shadowOpacity
        let blur = diameter * DialSpec.transitionShadowBlur / 100
        return GeometryReader { geometry in
            if opacity > 0.001 {
                Path { path in
                    for anchor in anchors {
                        let bounds = geometry[anchor]
                        let width = bounds.width * DialSpec.transitionShadowSpreadX
                        let height = bounds.height * DialSpec.transitionShadowSpreadY
                        let ellipse = CGRect(
                            x: bounds.midX - width / 2,
                            y: bounds.midY - height / 2,
                            width: width,
                            height: height
                        )
                        path.addEllipse(in: ellipse)
                    }
                }
                .fill(sky.labelShadow.opacity(opacity))
                .blur(radius: blur)
            }
        }
        .allowsHitTesting(false)
    }

    private func readout(diameter: CGFloat, labelFont: Font, spacing: CGFloat) -> some View {
        VStack(spacing: spacing) {
            Text(status.dialTitle(phase, isFlowOvertime: isFlowOvertime))
                .font(labelFont)
                .foregroundStyle(sky.labelInk)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .anchorPreference(key: DialLabelBounds.self, value: .bounds) { [$0] }
            Text(timeText)
                .font(.system(size: diameter * 0.28, weight: .bold, design: .rounded))
                .monospacedDigit()
                .minimumScaleFactor(0.48)
                .lineLimit(1)
                .foregroundStyle(sky.digitInk)
                .anchorPreference(key: DialLabelBounds.self, value: .bounds) { [$0] }
                .accessibilityIdentifier("AP08-countdown-digits")
            if !isIdle && !status.showsSymbol {
                Text(status.dialText)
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
        .timerAccessibilityElement(phase: phase, status: status.spokenText, timeText: timeText)
    }
}

/// The drawing uses a 100-unit square, scaled to the dial in a single transform.
struct AlpineSky: View {
    let phase: TimerPhase
    let progress: Double?
    var isDusk = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.departingDial) private var departure
    @Environment(\.dialSkyFrame) private var skyFrame
    @State private var lastProgress = 0.5

    private var frame: DialSkyFrame { isDusk ? .dusk : (skyFrame ?? DialSkyFrame(phase: phase)) }
    private var isActive: Bool { progress != nil }
    private var activeProgress: Double { Self.clamped(progress ?? lastProgress) }

    /// Blends the celestial body between idle noon (0.5) and active timer progress.
    /// Keeping only the blend factor animatable prevents 0.25s timer ticks from
    /// cancelling an in-flight start glide or driving continuous frame redraws.
    static func journey(activeBlend: Double, progress: Double) -> Double {
        let blend = clamped(activeBlend)
        return clamped(0.5 + blend * (clamped(progress) - 0.5))
    }

    /// The radiance brightens as focus runs; a break sky is darkest mid-arc.
    static func radianceOpacity(focus: Bool, progress: Double) -> Double {
        if focus { return DialSpec.lightFocusGlowStart + DialSpec.lightFocusGlowGain * progress }
        let position = 2 * progress - 1
        let night = 1 - DialSpec.lightNightFade * position * position
        return DialSpec.lightBreakGlowStart + DialSpec.lightBreakGlowGain * night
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

    var body: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 100, y: size.height / 100)
            if frame.isDusk {
                drawLand(in: context, theme: DialLand(theme: DialSpec.dusk))
                return
            }
            drawSky(in: context)
            if frame.night < 1 { drawLand(in: context, theme: DialLand(theme: DialSpec.focus)) }
            if frame.night > 0 {
                var night = context
                night.opacity = frame.night
                night.drawLayer { layer in drawLand(in: layer, theme: DialLand(frame: frame)) }
            }
        }
    }

    private func drawSky(in context: GraphicsContext) {
        if frame.night < 1 {
            var clouds = context
            clouds.opacity = 1 - frame.night
            clouds.fill(DialShapes.cloudsWest, with: .color(.white.opacity(DialSpec.cloudsWestOpacity)))
            clouds.fill(DialShapes.cloudsEast, with: .color(.white.opacity(DialSpec.cloudsEastOpacity)))
        }
        let moon = frame.moon.point(progress: journey, departingProgress: departureProgress)
        if frame.night > 0 { drawStars(in: context, moon: moon) }
        let sun = frame.sun.point(progress: journey, departingProgress: departureProgress)
        drawLight(in: context, at: sun, focus: true, visibility: frame.sun.visibility)
        drawLight(in: context, at: moon, focus: false, visibility: frame.moon.visibility)
    }

    private func drawLight(in context: GraphicsContext, at point: CGPoint, focus: Bool, visibility: Double) {
        guard visibility > 0 else { return }
        var sky = context
        sky.translateBy(x: point.x, y: point.y)
        sky.opacity = visibility
        let light = focus ? DialSpec.focus.light.color : frame.nightColor(\.light)
        let glow = AlpineSky.radianceOpacity(focus: focus, progress: journey)
        sky.fill(DialShapes.disk(radius: DialSpec.lightRadianceRadius), with: .radialGradient(
            Gradient(colors: [light.opacity(glow), light.opacity(0)]),
            center: .zero, startRadius: 0, endRadius: DialSpec.lightRadianceRadius
        ))
        sky.fill(DialShapes.disk(radius: DialSpec.lightHaloRadius), with: .radialGradient(
            Gradient(colors: [light.opacity(DialSpec.lightHaloOpacity), light.opacity(0)]),
            center: .zero, startRadius: 0, endRadius: DialSpec.lightHaloRadius
        ))
        if focus {
            let radius = DialSpec.lightSunRadius
            sky.fill(DialShapes.disk(radius: radius), with: .linearGradient(
                Gradient(colors: [DialSpec.lightSunTop.color, DialSpec.lightSunBottom.color]),
                startPoint: CGPoint(x: 0, y: -radius), endPoint: CGPoint(x: 0, y: radius)
            ))
        } else {
            sky.fill(DialShapes.moon, with: .color(light))
        }
    }

    /// A star fades out inside the moon's halo, so the moon never sits on one.
    private func drawStars(in sky: GraphicsContext, moon: CGPoint) {
        let halo = DialSpec.lightHaloRadius / 2
        let ink = DialSpec.brandPorcelain.color
        for star in DialSpec.stars {
            let (x, y, radius) = (star[0], star[1], star[2])
            let distance = min(1, max(0, (hypot(moon.x - x, moon.y - y) - halo) / halo))
            let dot = CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2)
            sky.fill(Path(ellipseIn: dot), with: .color(ink.opacity(distance * frame.night)))
        }
    }

    private func drawLand(in context: GraphicsContext, theme land: DialLand) {
        context.fill(DialShapes.peaks, with: .color(land.peaks))
        context.fill(DialShapes.iceField, with: .color(land.snow))
        context.fill(DialShapes.summit, with: .color(land.snow))
        context.fill(DialShapes.valley, with: .color(land.valley))
        context.fill(DialShapes.foothills, with: .color(land.foothills))
    }
}

/// Land colours of one sky: the focus day, or the break night of a frame.
private struct DialLand {
    let peaks: Color
    let snow: Color
    let valley: Color
    let foothills: Color

    init(theme: DialTheme) {
        peaks = theme.peaks.color
        snow = theme.snow.color.opacity(theme.snowOpacity)
        valley = theme.valley.color
        foothills = theme.foothills.color
    }

    init(frame: DialSkyFrame) {
        peaks = frame.nightColor(\.peaks)
        snow = frame.nightColor(\.snow).opacity(frame.nightValue(\.snowOpacity))
        valley = frame.nightColor(\.valley)
        foothills = frame.nightColor(\.foothills)
    }
}

#if DEBUG
#Preview {
    PortraitDialFace(progress: 0.42, phase: .focus, status: .running, timeText: "17:00")
        .padding()
        .background(PomodoroughTheme.platform)
}
#endif

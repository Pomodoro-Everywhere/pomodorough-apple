import SwiftUI
import WidgetKit
import OSLog

struct TimerWidgetEntry: TimelineEntry {
    let date: Date
    let snapshot: TimerWidgetSnapshot
}

struct TimerWidgetProvider: TimelineProvider {
    func placeholder(in context: Context) -> TimerWidgetEntry {
        TimerWidgetEntry(date: .now, snapshot: TimerWidgetSnapshot(timer: nil))
    }

    func getSnapshot(in context: Context, completion: @escaping (TimerWidgetEntry) -> Void) {
        completion(entry())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<TimerWidgetEntry>) -> Void) {
        let now = Date()
        let current = entry()
        var entries = [TimerWidgetEntry(date: now, snapshot: current.snapshot)]
        // Precompute one entry per minute so the dial ring stays fresh without
        // burning timeline-reload budget; digits tick live via Text(timerInterval:).
        if let timer = current.snapshot.timer, !timer.isPaused {
            let isOpenEnded = timer.openEnded == true && timer.phase == "focus"
            let finalEnd = isOpenEnded ? timer.startedAt.addingTimeInterval(14_400) : timer.endsAt
            if finalEnd > now {
                var tick = now.addingTimeInterval(60)
                while tick < finalEnd, entries.count < 88 {
                    entries.append(TimerWidgetEntry(date: tick, snapshot: current.snapshot))
                    tick = tick.addingTimeInterval(60)
                }
                if isOpenEnded, timer.endsAt > now, timer.endsAt < finalEnd {
                    entries.append(TimerWidgetEntry(date: timer.endsAt, snapshot: current.snapshot))
                }
                entries.append(TimerWidgetEntry(date: finalEnd, snapshot: current.snapshot))
                entries.sort { $0.date < $1.date }
            }
        }
        completion(Timeline(entries: entries, policy: .atEnd))
    }

    private func entry() -> TimerWidgetEntry {
        var snapshot = TimerWidgetSnapshot(timer: nil)
        if let data = UserDefaults(suiteName: TimerWidgetSnapshot.appGroup)?.data(forKey: TimerWidgetSnapshot.storageKey) {
            do {
                snapshot = try JSONDecoder().decode(TimerWidgetSnapshot.self, from: data)
            } catch {
                Logger(subsystem: "me.egigoka.pomodorough", category: "Widget").error("Invalid timer snapshot")
                // AP122: the extension cannot reach Sentry — count only, no payload.
                if let defaults = UserDefaults(suiteName: TimerWidgetSnapshot.appGroup) {
                    TimerWidgetSnapshot.recordDecodeFailure(in: defaults)
                }
            }
        }
        return TimerWidgetEntry(date: .now, snapshot: snapshot)
    }
}

private enum WidgetURLs {
    static let open = URL(string: "pomodorough://timer")!
}

private struct WidgetTimerDisplay {
    let phase: String?
    let taskTitle: String?
    /// Live countdown range while running; nil when paused/complete/idle.
    let countdownInterval: ClosedRange<Date>?
    let overtimeInterval: ClosedRange<Date>?
    /// Seconds left in the phase. The dial fills with elapsed time,
    /// starting empty, while the digits count down to zero.
    let remaining: TimeInterval
    let overtime: TimeInterval
    let duration: TimeInterval
    /// Elapsed fraction (0 = just started, 1 = done).
    let progress: Double
    let paused: Bool
    let complete: Bool
    let hasTimer: Bool
    let isFlowOvertime: Bool

    init(timer: TimerActivityAttributes.ContentState?, at date: Date) {
        hasTimer = timer != nil
        phase = timer?.phase
        taskTitle = timer?.taskTitle
        paused = timer?.isPaused ?? false
        let isOpenEnded = timer?.openEnded == true && timer?.phase == "focus"
        complete = timer.map { item in
            guard !item.isPaused else { return false }
            return isOpenEnded ? item.startedAt.addingTimeInterval(14_400) <= date : item.endsAt <= date
        } ?? false
        guard let timer else {
            duration = 0
            remaining = 0
            overtime = 0
            progress = 0
            isFlowOvertime = false
            countdownInterval = nil
            overtimeInterval = nil
            return
        }
        duration = max(0, timer.endsAt.timeIntervalSince(timer.startedAt))
        let metrics = Self.timingMetrics(
            for: timer,
            at: date,
            duration: duration,
            isOpenEnded: isOpenEnded,
            complete: complete
        )
        remaining = metrics.remaining
        overtime = metrics.overtime
        progress = metrics.progress
        isFlowOvertime = metrics.isFlowOvertime
        countdownInterval = metrics.countdownInterval
        overtimeInterval = metrics.overtimeInterval
    }

    private struct TimingMetrics {
        let remaining: TimeInterval
        let overtime: TimeInterval
        let progress: Double
        let isFlowOvertime: Bool
        let countdownInterval: ClosedRange<Date>?
        let overtimeInterval: ClosedRange<Date>?
    }

    private static func timingMetrics(
        for timer: TimerActivityAttributes.ContentState,
        at date: Date,
        duration: TimeInterval,
        isOpenEnded: Bool,
        complete: Bool
    ) -> TimingMetrics {
        let inOvertime = isOpenEnded && !complete && (timer.isPaused ? timer.isPausedInFlowOvertime : date >= timer.endsAt)
        if inOvertime {
            let flowLimit = timer.flowLimit
            let elapsed = timer.isPaused
                ? (timer.pausedElapsed ?? duration)
                : min(TimerActivityAttributes.ContentState.maxOpenEndedDuration, max(duration, date.timeIntervalSince(timer.startedAt)))
            let extra = max(0, elapsed - duration)
            let lap = duration > 0 ? (extra / duration).truncatingRemainder(dividingBy: 1) : 0
            return TimingMetrics(
                remaining: 0,
                overtime: extra,
                progress: extra > 0 && lap == 0 ? 1 : lap,
                isFlowOvertime: true,
                countdownInterval: nil,
                overtimeInterval: timer.isPaused ? nil : timer.endsAt...flowLimit
            )
        }
        let remaining: TimeInterval = if timer.isPaused {
            max(0, min(duration, timer.remaining))
        } else if timer.endsAt <= date {
            0
        } else {
            max(0, min(duration, timer.endsAt.timeIntervalSince(date)))
        }
        return TimingMetrics(
            remaining: remaining,
            overtime: 0,
            progress: duration > 0 ? 1 - remaining / duration : 0,
            isFlowOvertime: false,
            countdownInterval: TimerWidgetAccessibility.countdownInterval(
                startedAt: timer.startedAt,
                endsAt: timer.endsAt,
                isPaused: timer.isPaused,
                isComplete: complete
            ),
            overtimeInterval: nil
        )
    }

    var title: LocalizedStringKey {
        if isFlowOvertime { return "Flow" }
        return switch phase {
        case "short_break": "Short break"
        case "long_break": "Long break"
        case "focus": "Focus"
        case nil: "Pomodorough"
        default: "Focus"
        }
    }

    var theme: DialTheme { isFlowOvertime ? DialSpec.dusk : DialTheme.widget(phase: phase) }
    var tint: Color { theme.ring.color }

    var buttonTitle: LocalizedStringKey {
        if !hasTimer || complete { "Start" }
        else if paused { "Resume" } else { "Pause" }
    }

    var buttonSymbol: String {
        paused || !hasTimer || complete ? "play.fill" : "pause.fill"
    }

    var statusLine: LocalizedStringKey? {
        guard hasTimer else { return nil }
        if complete { return "Complete" }
        if paused { return "Paused" }
        return nil
    }

    var accessibilityStatus: TimerWidgetAccessibility.Status {
        if !hasTimer { return .idle }
        if complete { return .completed }
        if paused { return .paused }
        return .running
    }

    var accessibility: TimerWidgetAccessibility {
        TimerWidgetAccessibility(
            phase: phase,
            taskTitle: taskTitle,
            remaining: remaining,
            status: accessibilityStatus
        )
    }
}

struct TimerStandByWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: TimerWidgetSnapshot.kind, provider: TimerWidgetProvider()) { entry in
            TimerWidgetView(entry: entry)
                .fontDesign(.rounded)
                .containerBackground(for: .widget) { DialSpec.brandTrack.color }
                .widgetURL(WidgetURLs.open)
        }
        .configurationDisplayName("Pomodorough Timer")
        .description("Your current focus or break timer, on your Home Screen or in StandBy.")
        .supportedFamilies(TimerStandByWidget.families)
    }

    /// `.systemExtraLargePortrait` is unavailable in iOS in the current
    /// SDK, so only the four classic families ship. `portraitLayout`
    /// below is kept for a future SDK that vends the tall portrait family.
    static var families: [WidgetFamily] {
        [.systemSmall, .systemMedium, .systemLarge, .systemExtraLarge]
    }
}

private struct TimerWidgetView: View {
    let entry: TimerWidgetEntry
    @Environment(\.widgetFamily) private var family

    private var display: WidgetTimerDisplay {
        WidgetTimerDisplay(timer: entry.snapshot.timer, at: entry.date)
    }

    var body: some View {
        Group {
            switch family {
            case .systemMedium:
                mediumLayout
            case .systemLarge:
                // Same full-tile circular dial as the 2x2 small widget.
                smallLayout
            case .systemExtraLarge:
                extraLargeLayout
            default:
                smallLayout
            }
        }
    }

    // A snapshot saved by an older build may lack the active timer ID.
    // Reject its commands instead of targeting whichever session is live now.
    private var commandTimerID: String? {
        entry.snapshot.timerID ?? (display.hasTimer ? "unidentified-snapshot" : nil)
    }

    private var primary: TimerWidgetIntent {
        let action: TimerWidgetAction = !display.hasTimer || display.complete ? .start : (display.paused ? .resume : .pause)
        return TimerWidgetIntent(action, timerID: commandTimerID)
    }

    private var smallLayout: some View {
        GeometryReader { geometry in
            // The dial takes the full widget height; the toggle is a
            // small circular icon button overlapping the bottom corner.
            let diameter = min(geometry.size.width, geometry.size.height)
            ZStack(alignment: .bottomTrailing) {
                TimerDialView(display: display)
                    .frame(width: diameter, height: diameter)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Button(intent: primary) {
                    Image(systemName: display.buttonSymbol)
                        .font(.system(size: diameter * 0.11, weight: .bold))
                        .foregroundStyle(PrimaryActionStyle.label)
                        .frame(width: diameter * 0.26, height: diameter * 0.26)
                        .background(PrimaryActionStyle.fill, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(display.accessibility.actionLabel)
                .accessibilityHint(display.accessibility.actionHint)
                .padding(max(2, diameter * 0.02))
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var mediumLayout: some View {
        GeometryReader { geometry in
            // Compact dial: big digits with the progress stroke running
            // around a rounded-rectangle perimeter; toggle is a small
            // circular icon button in the corner, like the small widget.
            let height = geometry.size.height
            ZStack(alignment: .bottomTrailing) {
                WidgetCompactDial(display: display)
                Button(intent: primary) {
                    Image(systemName: display.buttonSymbol)
                        .font(.system(size: height * 0.13, weight: .bold))
                        .foregroundStyle(PrimaryActionStyle.label)
                        .frame(width: height * 0.3, height: height * 0.3)
                        .background(PrimaryActionStyle.fill, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(display.accessibility.actionLabel)
                .accessibilityHint(display.accessibility.actionHint)
                .padding(max(2, height * 0.06))
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var extraLargeLayout: some View {
        VStack {
            TimerDialView(display: display)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            WidgetStatusLines(display: display, centered: true)
                .accessibilityHidden(true)
            WidgetToggleButton(display: display, primary: primary)
            if display.hasTimer, !display.complete, let id = entry.snapshot.timerID {
                HStack {
                    WidgetSecondaryButton(title: "Finish", symbol: "checkmark", intent: TimerWidgetIntent(.finish, timerID: id))
                    WidgetSecondaryButton(title: "Cancel", symbol: "xmark", intent: TimerWidgetIntent(.cancel, timerID: id))
                }
            } else if !display.hasTimer || display.complete {
                WidgetSecondaryButton(
                    title: "Skip", symbol: "forward.fill", intent: TimerWidgetIntent(.skip, timerID: commandTimerID)
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
    }

    /// Tall 4x6 portrait tile: full circular dial up top taking
    /// all leftover height, status lines plus full-width toggle below.
    /// Unused until an iOS SDK vends the tall portrait family.
    private var portraitLayout: some View {
        VStack {
            TimerDialView(display: display)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            WidgetStatusLines(display: display, centered: true)
                .accessibilityHidden(true)
            WidgetToggleButton(display: display, primary: primary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
    }
}

/// Collapses decorative dial rings and visual labels into one VoiceOver
/// element while preserving live countdown speech for running timers.
private struct WidgetDialAccessibility: ViewModifier {
    let display: WidgetTimerDisplay

    func body(content: Content) -> some View {
        let description = display.accessibility
        if let interval = display.countdownInterval {
            content
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(description.dialLabel)
                .accessibilityValue(
                    Text("\(Text(timerInterval: interval)) remaining, \(description.statusText)")
                )
        } else {
            content
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(description.dialLabel)
                .accessibilityValue(description.dialValue)
        }
    }
}

private extension View {
    func widgetDialAccessibility(_ display: WidgetTimerDisplay) -> some View {
        modifier(WidgetDialAccessibility(display: display))
    }
}

private struct TimerDialView: View {
    let display: WidgetTimerDisplay

    var body: some View {
        GeometryReader { geometry in
            let diameter = min(geometry.size.width, geometry.size.height)
            ZStack {
                Circle()
                    .stroke(display.theme.ringTrack.color, lineWidth: max(4, diameter * 0.07))
                // The widget has no sky, so every tick sits on dark ground.
                TickMarks(count: max(1, Int((display.duration / 60).rounded())))
                    .stroke(display.theme.tickOnLand.color, lineWidth: max(1, diameter * DialSpec.ticksWidth / 100))
                    .opacity(DialSpec.ticksOpacity)
                Circle()
                    .trim(from: 0, to: display.progress)
                    .stroke(display.tint, style: StrokeStyle(lineWidth: max(4, diameter * 0.07), lineCap: .round))
                    .rotationEffect(.degrees(-90))
                VStack(spacing: max(1, diameter * 0.02)) {
                    WidgetCountdown(display: display)
                        .font(.system(size: diameter * 0.24, weight: .bold))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                        .foregroundStyle(DialSpec.brandTicket.color)
                    Text(display.title)
                        .font(.system(size: max(8, diameter * 0.085), weight: .semibold))
                        .foregroundStyle(display.tint)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                    if let task = display.taskTitle, !task.isEmpty {
                        Text(verbatim: task)
                            .font(.system(size: max(7, diameter * 0.07), weight: .medium))
                            .foregroundStyle(.white.opacity(0.8))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .padding(max(4, diameter * 0.14))
            }
            .frame(width: diameter, height: diameter)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .widgetDialAccessibility(display)
    }
}

/// Walks a rounded-rectangle perimeter clockwise starting at top-center.
/// Returns the point and inward normal at fraction `t` in 0..<1.
private func roundedRectPoint(at t: CGFloat, width w: CGFloat, height h: CGFloat, radius r: CGFloat) -> (point: CGPoint, normal: CGVector) {
    let a = max(0, w / 2 - r)
    let c = max(0, h - 2 * r)
    let d = max(0, w - 2 * r)
    let b = CGFloat.pi * r / 2
    let total = max(1, 2 * a + 2 * c + d + 4 * b)
    var dist = (t.truncatingRemainder(dividingBy: 1) + 1).truncatingRemainder(dividingBy: 1) * total
    if dist < a { return (CGPoint(x: w / 2 + dist, y: 0), CGVector(dx: 0, dy: 1)) }
    dist -= a
    if dist < b { return cornerPoint(centerX: w - r, centerY: r, startAngle: -.pi / 2, dist: dist, radius: r) }
    dist -= b
    if dist < c { return (CGPoint(x: w, y: r + dist), CGVector(dx: -1, dy: 0)) }
    dist -= c
    if dist < b { return cornerPoint(centerX: w - r, centerY: h - r, startAngle: 0, dist: dist, radius: r) }
    dist -= b
    if dist < d { return (CGPoint(x: w - r - dist, y: h), CGVector(dx: 0, dy: -1)) }
    dist -= d
    if dist < b { return cornerPoint(centerX: r, centerY: h - r, startAngle: .pi / 2, dist: dist, radius: r) }
    dist -= b
    if dist < c { return (CGPoint(x: 0, y: h - r - dist), CGVector(dx: 1, dy: 0)) }
    dist -= c
    if dist < b { return cornerPoint(centerX: r, centerY: r, startAngle: .pi, dist: dist, radius: r) }
    dist -= b
    return (CGPoint(x: r + min(dist, a), y: 0), CGVector(dx: 0, dy: 1))
}

private func cornerPoint(
    centerX: CGFloat, centerY: CGFloat, startAngle: CGFloat, dist: CGFloat, radius r: CGFloat
) -> (point: CGPoint, normal: CGVector) {
    let ang = startAngle + dist / max(1, r)
    let cosAng = cos(ang)
    let sinAng = sin(ang)
    return (CGPoint(x: centerX + cosAng * r, y: centerY + sinAng * r), CGVector(dx: -cosAng, dy: -sinAng))
}

/// Progress stroke around a rounded rectangle starting at top-center and
/// running clockwise. All sizes derive from the rect.
private struct WidgetTopStartProgress: Shape {
    var cornerRadius: CGFloat
    var fraction: Double

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let p = max(0, min(1, fraction))
        guard p > 0 else { return path }
        let r = min(cornerRadius, rect.width / 2, rect.height / 2)
        let steps = max(8, Int(p * 120))
        let start = roundedRectPoint(at: 0, width: rect.width, height: rect.height, radius: r)
        path.move(to: start.point)
        for i in 1...steps {
            path.addLine(to: roundedRectPoint(at: p * CGFloat(i) / CGFloat(steps), width: rect.width, height: rect.height, radius: r).point)
        }
        return path
    }
}

/// Minute notches around a rounded-rectangle perimeter, mirroring the
/// circular TickMarks. Every fifth notch runs longer.
private struct WidgetRoundedRectTicks: Shape {
    var cornerRadius: CGFloat
    var count: Int

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let r = min(cornerRadius, rect.width / 2, rect.height / 2)
        let total = max(1, count)
        let len = min(rect.width, rect.height)
        for index in 0..<total {
            let (point, normal) = roundedRectPoint(at: CGFloat(index) / CGFloat(total), width: rect.width, height: rect.height, radius: r)
            let inner = index.isMultiple(of: 5) ? len * 0.07 : len * 0.035
            path.move(to: point)
            path.addLine(to: CGPoint(x: point.x + normal.dx * inner, y: point.y + normal.dy * inner))
        }
        return path
    }
}

/// Compact dial for the medium widget: big countdown digits with the
/// elapsed progress stroke running around a rounded-rectangle perimeter.
/// All sizes derive from the rect.
private struct WidgetCompactDial: View {
    let display: WidgetTimerDisplay

    var body: some View {
        GeometryReader { geometry in
            let height = geometry.size.height
            let line = max(4, min(geometry.size.width, height) * 0.09)
            let radius = min(height * 0.3, geometry.size.width / 2, height / 2)
            ZStack {
                RoundedRectangle(cornerRadius: radius)
                    .stroke(display.theme.ringTrack.color, lineWidth: line)
                WidgetRoundedRectTicks(
                    cornerRadius: radius,
                    count: max(1, Int((display.duration / 60).rounded()))
                )
                .stroke(display.theme.tickOnLand.color, lineWidth: max(1, line * 0.18))
                .opacity(DialSpec.ticksOpacity)
                WidgetTopStartProgress(cornerRadius: radius, fraction: display.progress)
                    .stroke(display.tint, style: StrokeStyle(lineWidth: line, lineCap: .round))
                VStack(spacing: max(1, height * 0.03)) {
                    WidgetCountdown(display: display)
                        .font(.system(size: height * 0.38, weight: .bold))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                        .foregroundStyle(DialSpec.brandTicket.color)
                    Text(display.title)
                        .font(.system(size: max(8, height * 0.13), weight: .semibold))
                        .foregroundStyle(display.tint)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                    if let task = display.taskTitle, !task.isEmpty {
                        Text(verbatim: task)
                            .font(.system(size: max(7, height * 0.1), weight: .medium))
                            .foregroundStyle(.white.opacity(0.8))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .padding(height * 0.16)
            }
            .padding(line / 2)
        }
        .widgetDialAccessibility(display)
    }
}

private struct WidgetCountdown: View {
    let display: WidgetTimerDisplay

    var body: some View {
        Group {
            if let overtimeInterval = display.overtimeInterval {
                HStack(spacing: 0) {
                    Text(verbatim: "+")
                    Text(timerInterval: overtimeInterval, countsDown: false)
                }
            } else if display.isFlowOvertime {
                let seconds = max(0, Int(floor(display.overtime)))
                let formatted = "+" + Duration.seconds(seconds).formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond))
                Text(verbatim: formatted)
            } else if let interval = display.countdownInterval {
                Text(timerInterval: interval)
            } else if !display.hasTimer {
                Text("Ready")
            } else {
                Text(Duration.seconds(max(0, Int(display.remaining.rounded(.up)))).formatted(.time(pattern: display.remaining >= 3600 ? .hourMinuteSecond : .minuteSecond)))
            }
        }
    }
}

private struct WidgetStatusLines: View {
    let display: WidgetTimerDisplay
    var centered = false

    var body: some View {
        VStack(alignment: centered ? .center : .leading, spacing: 2) {
            if let status = display.statusLine {
                Text(status)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            if let task = display.taskTitle, !task.isEmpty {
                Text(verbatim: task)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.8))
                    .lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: centered ? .center : .leading)
    }
}

private struct WidgetToggleButton: View {
    let display: WidgetTimerDisplay
    let primary: TimerWidgetIntent

    var body: some View {
        Button(intent: primary) {
            Label(display.buttonTitle, systemImage: display.buttonSymbol)
                .font(.headline)
                .foregroundStyle(PrimaryActionStyle.label)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(PrimaryActionStyle.fill, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(display.accessibility.actionLabel)
        .accessibilityHint(display.accessibility.actionHint)
    }
}

private struct WidgetSecondaryButton: View {
    let title: LocalizedStringKey
    let symbol: String
    let intent: TimerWidgetIntent

    var body: some View {
        Button(intent: intent) {
            Label(title, systemImage: symbol)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(.white.opacity(0.15), in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

private func widgetPreviewEntry(
    phase: String = "focus",
    task: String? = "Write the next chapter",
    elapsed: TimeInterval = 300,
    duration: TimeInterval = 1500,
    paused: Bool = false
) -> TimerWidgetEntry {
    let now = Date()
    let remaining = duration - elapsed
    return TimerWidgetEntry(
        date: now,
        snapshot: TimerWidgetSnapshot(timer: TimerActivityAttributes.ContentState(
            phase: phase,
            taskTitle: task,
            startedAt: now.addingTimeInterval(-elapsed),
            endsAt: now.addingTimeInterval(remaining),
            remaining: remaining,
            isPaused: paused
        ))
    )
}

#Preview(as: .systemSmall) {
    TimerStandByWidget()
} timeline: {
    widgetPreviewEntry()
}

#Preview(as: .systemMedium) {
    TimerStandByWidget()
} timeline: {
    widgetPreviewEntry()
    widgetPreviewEntry(phase: "short_break", task: nil, elapsed: 120, duration: 300, paused: true)
}

#Preview(as: .systemLarge) {
    TimerStandByWidget()
} timeline: {
    widgetPreviewEntry()
}

#Preview(as: .systemExtraLarge) {
    TimerStandByWidget()
} timeline: {
    widgetPreviewEntry()
}

extension DialTheme {
    /// The dial theme of a widget or Live Activity phase name.
    static func widget(phase: String?) -> DialTheme {
        switch phase {
        case "short_break": DialSpec.shortBreak
        case "long_break": DialSpec.longBreak
        default: DialSpec.focus
        }
    }
}

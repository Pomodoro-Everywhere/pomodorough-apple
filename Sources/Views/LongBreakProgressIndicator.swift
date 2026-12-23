import SwiftUI

struct LongBreakProgressIndicator: View {
    @Environment(\.focusFireworkStart) private var startedAt
    let progress: Int
    let completedToday: Int
    var color: Color = PomodoroughTheme.ticket
    var font: Font = .caption.monospacedDigit().bold()

    init(progress: Int, completedToday: Int, color: Color = PomodoroughTheme.ticket) {
        self.progress = progress
        self.completedToday = completedToday
        self.color = color
    }

    init(completedToday: Int, color: Color = PomodoroughTheme.ticket, font: Font = .caption.monospacedDigit().bold()) {
        self.init(progress: completedToday == 0 ? 0 : ((completedToday - 1) % 4) + 1, completedToday: completedToday, color: color)
        self.font = font
    }

    var body: some View {
        VStack(spacing: 0) {
            Text(verbatim: progressDots)
                .font(font)
                .hidden()
                .overlay {
                    if let startedAt {
                        TimelineView(.animation) { tick in
                            FocusDotRow(progress: progress, color: color, elapsed: tick.date.timeIntervalSince(startedAt))
                        }
                    } else {
                        FocusDotRow(progress: progress, color: color, elapsed: FocusFirework.duration)
                    }
                }
        }
        .accessibilityElement(children: .ignore)
        // R55-AU13: the indicator is read-only. Without a trait the
        // element reads as a possible control, and the hit-region audit
        // took it for a too-small touch target. Keep the wrapping element:
        // without it the audit judges the Text itself as clipped text.
        .accessibilityAddTraits(.isStaticText)
        .accessibilityLabel(String(localized: "Pomodoro progress"))
        .accessibilityValue(spokenValue)
    }

    var progressDots: String {
        String(repeating: "●", count: progress) + String(repeating: "○", count: 4 - progress)
    }

    private var countdown: String {
        switch progress {
        case 4: String(localized: "Long break due")
        case 3: String(localized: "One session until a long break")
        default: String(localized: "\(4 - progress) sessions until a long break")
        }
    }

    var spokenValue: String {
        String(localized: "\(countdown), \(completedToday) completed today")
    }
}

/// Follow the completed focus that just left the dial. An alert alone can
/// belong to a break, and auto-starting a break can consume the alert.
struct FocusDotProgress {
    private(set) var completedToday: Int?
    private var lastTimerID: String?
    var startedAt: Date?

    mutating func update(completedToday count: Int, departing timer: CanonicalTimer?,
                         history: [HistoryItem], reduceMotion: Bool) {
        defer { completedToday = count }
        startedAt = nil
        guard let completedToday, count == completedToday + 1,
              let timer, timer.phase == .focus, timer.id != lastTimerID,
              history.contains(where: {
                  $0.timerId == timer.id && $0.phase == .focus && $0.status == CanonicalTimer.Status.completed.rawValue
              }) else { return }
        lastTimerID = timer.id
        if !reduceMotion { startedAt = .now }
    }
}

extension EnvironmentValues {
    @Entry var focusFireworkStart: Date?
}

struct FocusFirework {
    static let duration = 2.2
    let progress: Int
    let elapsed: TimeInterval

    struct Burst {
        let rays: Int
        let spread: Double
        let delay: Double
    }

    var bursts: [Burst] {
        if progress == 4 {
            return [Burst(rays: 30, spread: 1.85, delay: 0), Burst(rays: 18, spread: 1.25, delay: 0.4)]
        }
        return [Burst(rays: 18, spread: 1, delay: 0)]
    }

    private var charge: Double {
        let t = min(1, max(0, elapsed / 0.53))
        return t * t * (3 - 2 * t)
    }

    var pulse: Double {
        let t = min(1, max(0, (elapsed - 0.25) / 0.56))
        return pow(sin(.pi * t), 2)
    }

    func fill(slot: Int) -> Double {
        guard slot == progress else { return slot < progress ? 1 : 0 }
        return 0.18 + 0.82 * charge
    }

    // The canvas extends beyond the text bounds, with one unit per dot slot.
    func draw(in context: GraphicsContext, at origin: CGPoint) {
        guard elapsed > 0, elapsed < Self.duration else { return }
        var sky = context
        sky.translateBy(x: origin.x, y: origin.y)
        let radius = 0.5 + 0.75 * pulse
        let glow = Path(ellipseIn: CGRect(x: -radius, y: -radius, width: 2 * radius, height: 2 * radius))
        sky.fill(glow, with: .radialGradient(
            Gradient(colors: [PomodoroughTheme.porcelain.opacity(pulse), PomodoroughTheme.ticket.opacity(0)]),
            center: .zero, startRadius: 0, endRadius: radius
        ))
        guard elapsed > 0.5 else { return }
        for burst in bursts {
            for ray in 0..<burst.rays {
                drawSpark(ray, burst: burst, in: sky)
            }
        }
    }

    private func drawSpark(_ ray: Int, burst: Burst, in sky: GraphicsContext) {
        let delay = Double(ray % 3) * 0.045
        let age = (elapsed - 0.5 - burst.delay - delay) / (1.3 - delay)
        guard age > 0, age < 1 else { return }
        let angle = (Double(ray) + 0.5) * 2 * .pi / Double(burst.rays)
        let reach = burst.spread * (1.85 + 0.33 * Double(ray * 3 % 7))
        let tint = ray.isMultiple(of: 3) || burst.delay > 0 ? PomodoroughTheme.mint : PomodoroughTheme.ticket
        let fade = min(1, age * 12) * (1 - age * age)
        func point(_ t: Double) -> CGPoint {
            let distance = 0.35 + reach * (1 - pow(1 - t, 3))
            let curl = angle + (ray.isMultiple(of: 2) ? 0.18 : -0.18) * t
            // Let the wider fourth bloom open sideways below the countdown.
            let height = (sin(curl) < 0 ? 0.58 : 0.80) * distance
            return CGPoint(x: cos(curl) * distance, y: sin(curl) * height + 0.95 * t * t)
        }
        let tail = max(0, age - 0.27 * (1 - age))
        let start = point(tail)
        let end = point(age)
        var trail = Path()
        trail.move(to: start)
        trail.addQuadCurve(to: end, control: point((tail + age) / 2))
        sky.stroke(trail, with: .linearGradient(
            Gradient(colors: [tint.opacity(0), tint.opacity(fade)]), startPoint: start, endPoint: end
        ), style: StrokeStyle(lineWidth: 0.12, lineCap: .round))
        let radius = (ray.isMultiple(of: 2) ? 0.14 : 0.10) * fade
        let head = CGRect(x: end.x - radius, y: end.y - radius, width: radius * 2, height: radius * 2)
        sky.fill(Path(ellipseIn: head), with: .color(tint.mix(with: PomodoroughTheme.porcelain, by: 0.48).opacity(fade)))
    }
}

private struct FocusDotRow: View {
    let progress: Int
    let color: Color
    let elapsed: TimeInterval

    var body: some View {
        GeometryReader { proxy in
            let slot = proxy.size.width / 4
            let frame = FocusFirework(progress: progress, elapsed: elapsed)
            let span = elapsed >= FocusFirework.duration ? 4.0 : (progress == 4 ? 20.0 : 13.0)
            Canvas { context, size in
                context.translateBy(x: size.width / 2, y: size.height / 2)
                context.scaleBy(x: slot, y: slot)
                if progress > 0 {
                    frame.draw(in: context, at: CGPoint(x: Double(progress) - 2.5, y: 0))
                }
                for position in 1...4 {
                    let scale = position == progress ? 1 + 0.34 * frame.pulse : 1
                    let radius = 0.32 * scale
                    let circle = Path(ellipseIn: CGRect(
                        x: Double(position) - 2.5 - radius, y: -radius, width: radius * 2, height: radius * 2
                    ))
                    let fill = frame.fill(slot: position)
                    context.fill(circle, with: .color(color.opacity(fill)))
                    context.stroke(circle, with: .color(color), lineWidth: 0.1)
                }
            }
            .frame(width: slot * span, height: slot * span)
            .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

#if DEBUG
#Preview {
    LongBreakProgressIndicator(progress: 3, completedToday: 7)
        .padding()
        .background(PomodoroughTheme.platform)
}
#endif

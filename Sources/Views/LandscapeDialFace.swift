import SwiftUI

struct LandscapeDialFace: View {
    @Environment(\.dialSkyFrame) private var skyFrame
    @Environment(\.departingDial) private var departure
    private var sky: DialSkyFrame {
        if isFlowOvertime { return .dusk }
        return skyFrame ?? DialSkyFrame(phase: phase)
    }

    @ScaledMetric(relativeTo: .caption) private var captionSize: CGFloat = 12
    let progress: Double
    let phase: TimerPhase
    let status: CanonicalTimerStatus?
    let timeText: String
    var completedFocusCount = 0
    var isIdle = false
    var isFlowOvertime = false
    var taskTitle: String? = nil

    var body: some View {
        GeometryReader { geometry in
            readout(size: geometry.size)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { sky.background.clipShape(.rect(cornerRadius: 24)) }
        .overlay {
            RoundedRectangle(cornerRadius: 24)
                .stroke(sky.rim, lineWidth: 1.5)
            GeometryReader { geometry in
                let inset = min(geometry.size.width, geometry.size.height) * 0.04
                track(inset: inset)
                if let prior = departure?.progress, sky.arrival < 1 {
                    rim(prior, inset: inset).opacity(1 - sky.arrival)
                }
                rim(progress, inset: inset)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private func track(inset: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: max(0, 24 - inset))
            .stroke(sky.track, lineWidth: inset * 0.68)
            .padding(inset)
    }

    private func rim(_ value: Double, inset: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: max(0, 24 - inset))
            .trim(from: 0, to: max(0, min(1, value)))
            .stroke(sky.ringAccent, style: StrokeStyle(lineWidth: inset * 0.68, lineCap: .round))
            .padding(inset)
    }

    private func readout(size: CGSize) -> some View {
        let labelSize = max(captionSize, Self.digitSize(for: size) * 0.075)
        let labelFont = Font.system(size: labelSize, weight: .bold, design: .rounded)
        return VStack(spacing: labelSize * 0.35) {
            Spacer(minLength: 0)
            countdown(size: size, labelFont: labelFont, spacing: labelSize * 0.35)
                .zIndex(1)
            HStack(spacing: labelSize * 0.75) {
                // Read as part of the timer element's value.
                if !isIdle && !status.showsSymbol {
                    Text(status.dialText)
                        .zIndex(1)
                        .font(labelFont)
                        .foregroundStyle(sky.labelInk)
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                        .accessibilityHidden(true)
                }
                LongBreakProgressIndicator(completedToday: completedFocusCount, color: sky.digitInk, font: labelFont)
            }
            if let task = PortraitDialFace.displayTaskTitle(taskTitle) {
                Text(verbatim: task)
                    .font(labelFont)
                    .foregroundStyle(sky.labelInk)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: size.width * 0.78)
                    .accessibilityIdentifier("dial.task-title")
            }

            Spacer(minLength: 0)
        }
        .padding(min(size.width, size.height) * 0.08)
        .frame(width: size.width, height: size.height)
    }

    private func countdown(size: CGSize, labelFont: Font, spacing: CGFloat) -> some View {
        VStack(spacing: spacing) {
            Label { Text(status.dialTitle(phase, isFlowOvertime: isFlowOvertime)) } icon: { DialSkySymbol(frame: sky) }
                .labelStyle(.titleAndIcon)
                .font(labelFont)
                .foregroundStyle(sky.titleInk)
                .lineLimit(1)
                .minimumScaleFactor(0.5)

            Text(timeText)
                .font(
                    .system(
                        size: Self.digitSize(for: size),
                        weight: .bold,
                        design: .rounded
                    )
                )
                .monospacedDigit()
                .minimumScaleFactor(0.45)
                .lineLimit(1)
                .foregroundStyle(sky.digitInk)
                .accessibilityIdentifier("AP08-countdown-digits")
        }
        .timerAccessibilityElement(phase: phase, status: status.spokenText, timeText: timeText)
    }

    /// Digits fill the face from either dimension: tall faces are capped
    /// by width (five glyphs at ~0.65em advance), wide faces by height.
    static func digitSize(for size: CGSize) -> CGFloat {
        min(size.height * 0.5, size.width / 3.3)
    }
}

#if DEBUG
#Preview {
    LandscapeDialFace(progress: 0.42, phase: .focus, status: .running, timeText: "17:00")
        .frame(width: 700, height: 300)
        .padding()
        .background(PomodoroughTheme.platform)
}
#endif

import SwiftUI

struct AccessibleDialFace: View {
    static let progressIdentifier = "timer-dial-progress"

    let progress: Double
    let phase: TimerPhase
    let status: CanonicalTimerStatus?
    let timeText: String
    var completedFocusCount = 0
    var isFlowOvertime = false
    var taskTitle: String? = nil

    @Environment(\.dialSkyFrame) private var skyFrame
    private var sky: DialSkyFrame {
        if isFlowOvertime { return .dusk }
        return skyFrame ?? DialSkyFrame(phase: phase)
    }

    @ScaledMetric(relativeTo: .largeTitle) private var countdownSize: CGFloat = 56

    var body: some View {
        dialContent
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(sky.labelInk)
            .background { sky.background.clipShape(.rect(cornerRadius: 18)) }
            .overlay {
                RoundedRectangle(cornerRadius: 18)
                    .stroke(sky.rim, lineWidth: 2)
            }
    }

    private var dialContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            readout.zIndex(1)
            LongBreakProgressIndicator(completedToday: completedFocusCount, color: sky.digitInk)
            if let task = PortraitDialFace.displayTaskTitle(taskTitle) {
                Text(verbatim: task)
                    .font(.headline)
                    .foregroundStyle(sky.titleInk)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .accessibilityIdentifier("dial.task-title")
            }
            // The timer element already reads the remaining time, so the
            // bar stays out of VoiceOver except for the UITest probe.
            ProgressView(value: max(0, min(1, progress)))
                .tint(sky.ringAccent)
                .accessibilityIdentifier(Self.progressIdentifier)
                .accessibilityHidden(!TimerAccessibilityElement.showsDigitProbe)
        }
    }

    private var readout: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label { Text(status.dialTitle(phase, isFlowOvertime: isFlowOvertime)) } icon: { DialSkySymbol(frame: sky) }
                .labelStyle(.titleAndIcon)
                .font(.title2.bold())
                .foregroundStyle(sky.titleInk)
            Text(timeText)
                .font(.system(size: countdownSize, weight: .black, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .foregroundStyle(sky.digitInk)
                .accessibilityIdentifier("AP08-countdown-digits")
            if !status.showsSymbol {
                Text(status.dialText)
                    .font(.headline)
            }
        }
        .timerAccessibilityElement(phase: phase, status: status.spokenText, timeText: timeText)
    }
}

#if DEBUG
#Preview {
    AccessibleDialFace(progress: 0.42, phase: .focus, status: .running, timeText: "17:00")
        .padding()
        .background(PomodoroughTheme.platform)
        .environment(\.dynamicTypeSize, .accessibility1)
}
#endif

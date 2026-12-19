import SwiftUI

struct AccessibleDialFace: View {
    static let progressIdentifier = "timer-dial-progress"

    let progress: Double
    let phase: TimerPhase
    let status: String
    let timeText: String
    var completedFocusCount = 0

    @Environment(\.dialSkyFrame) private var skyFrame
    private var sky: DialSkyFrame { skyFrame ?? DialSkyFrame(phase: phase) }
    @AppStorage(DialTheme.storageKey, store: DefaultStorageLocation.defaults) private var theme = DialTheme.alpine

    @ScaledMetric(relativeTo: .largeTitle) private var countdownSize: CGFloat = 56

    var body: some View {
        dialContent
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(sky.labelInk)
            .background { sky.background(theme).clipShape(.rect(cornerRadius: 18)) }
            .overlay {
                RoundedRectangle(cornerRadius: 18)
                    .stroke(sky.track.opacity(0.8), lineWidth: 2)
            }
    }

    private var dialContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            readout.zIndex(1)
            LongBreakProgressIndicator(completedToday: completedFocusCount, color: sky.digitInk)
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
            Label { Text(phase.title) } icon: { DialSkySymbol(frame: sky) }
                .labelStyle(.titleAndIcon)
                .font(.title2.bold())
                .foregroundStyle(sky.ink(day: PomodoroughTheme.platformDeep, night: sky.ringAccent))
            Text(timeText)
                .font(.system(size: countdownSize, weight: .black, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .foregroundStyle(sky.digitInk)
                .accessibilityIdentifier("AP08-countdown-digits")
            Text(status)
                .font(.headline)
        }
        .timerAccessibilityElement(phase: phase, status: status, timeText: timeText)
    }
}

#if DEBUG
#Preview {
    AccessibleDialFace(progress: 0.42, phase: .focus, status: "Running", timeText: "17:00")
        .padding()
        .background(PomodoroughTheme.platform)
        .environment(\.dynamicTypeSize, .accessibility1)
}
#endif

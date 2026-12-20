import SwiftUI

struct ServicePatternCard: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SectionHeading(
                kicker: "ACCOUNT SYNC", title: "Timer settings",
                subtitle: "Durations and auto-start sync when you sign in."
            )
            if model.isTimerActive {
                // R50-U01: fill-derived foreground on the system-background
                // card. Vivid signal is 2.98:1 on white; signalText keeps
                // darkened signal in light and vivid signal in dark.
                Label("Duration changes apply to next timer", systemImage: "forward.end.fill")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(PomodoroughTheme.signalText)
                    .accessibilityHint("Duration changes do not alter the running or paused timer. Auto-start controls the break after the current focus.")
            }
            ForEach(TimerPhase.allCases) { phase in
                DurationRow(
                    phase: phase,
                    minutes: model.durationMinutes(for: phase),
                    selected: model.selectedPhase == phase,
                    disabled: false,
                    select: { model.selectPhase(phase, from: .patternScreen) },
                    changeMinutes: { model.setDurationMinutes($0, for: phase) }
                )
            }
            Divider().overlay(PomodoroughTheme.steel)
            Toggle("Auto-start breaks", isOn: $model.autoStartBreaks)
                .font(.headline)
                .accessibilityHint(model.isTimerActive
                    ? String(localized: "Controls the break after the current focus. Take a long break every 4 focus sessions. Other breaks are short.")
                    : String(localized: "Take a long break every 4 focus sessions. Other breaks are short."))
            Text(model.isTimerActive
                ? String(localized: "Starts the break after the current focus automatically. Take a long break every 4 focus sessions. Other breaks are short.")
                : String(localized: "Take a long break every 4 focus sessions. Other breaks are short."))
                .font(.caption)
                .foregroundStyle(PomodoroughTheme.secondaryText)
                .accessibilityHidden(true)
        }
        .padding(18)
        .animateChange(of: model.isTimerActive)
        .animateChange(of: model.autoStartBreaks)
        .background(.background, in: .rect(cornerRadius: 22))
        .overlay {
            RoundedRectangle(cornerRadius: 22).stroke(PomodoroughTheme.steel, lineWidth: 2)
        }
    }
}

#if DEBUG
#Preview {
    ServicePatternCard(model: AppModel.preview())
        .padding()
}
#endif

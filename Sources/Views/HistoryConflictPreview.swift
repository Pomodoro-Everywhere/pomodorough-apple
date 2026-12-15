import SwiftUI

struct HistoryConflictPreview: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading) {
            summary("This device", tasks: model.tasks, history: model.history,
                    minutes: TimerPhase.allCases.map { model.durationMinutes(for: $0) },
                    autoStart: model.autoStartBreaks)
            if let snapshot = model.accountPreview {
                let settings = snapshot.durationsMs
                summary("Account", tasks: snapshot.tasks, history: snapshot.history,
                        minutes: [settings.focus, settings.shortBreak, settings.longBreak].map { Int($0 / 60_000) },
                        autoStart: snapshot.autoStartBreaks)
            }
        }
        .foregroundStyle(PomodoroughTheme.porcelain)
    }

    private func summary(
        _ label: LocalizedStringKey, tasks: [FocusTask], history: [HistoryItem], minutes: [Int], autoStart: Bool
    ) -> some View {
        VStack(alignment: .leading) {
            Text(label).font(.headline)
            Text("Tasks: \(tasks.count) · Sessions: \(history.count)")
            if !tasks.isEmpty {
                Text(tasks.prefix(3).map(\.title).formatted(.list(type: .and)))
                    .lineLimit(3)
            }
            Text("Focus \(minutes[0]) min · Short break \(minutes[1]) min · Long break \(minutes[2]) min")
            Text(autoStart ? String(localized: "Breaks start automatically") : String(localized: "Breaks start manually"))
        }
        .font(.subheadline)
        .accessibilityElement(children: .combine)
    }
}

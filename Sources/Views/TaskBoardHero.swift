import SwiftUI

struct TaskBoardHero: View {
    let finishedPomodoros: Int
    let timeSpentMs: Int64
    let date: Date

    init(finishedPomodoros: Int, timeSpentMs: Int64, date: Date = .now) {
        self.finishedPomodoros = finishedPomodoros
        self.timeSpentMs = timeSpentMs
        self.date = date
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                day
                Spacer()
                totals
            }
            VStack(alignment: .leading) {
                day
                totals
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .foregroundStyle(PomodoroughTheme.panelInk)
        .background {
            RoundedRectangle(cornerRadius: 22)
                .fill(PomodoroughTheme.panel)
                .shadow(color: PomodoroughTheme.signal.opacity(0.9), radius: 0, x: 6, y: 6)
        }
        .accessibilityRepresentation {
            Text("Task board")
                .accessibilityValue(Self.accessibilityValue(
                    finishedPomodoros: finishedPomodoros, timeSpentMs: timeSpentMs, date: date
                ))
        }
    }

    private var day: some View {
        Text(date, format: .dateTime.weekday(.wide).month(.abbreviated).day())
            .font(.headline)
    }

    private var totals: some View {
        Text("\(finishedPomodoros) sessions · \(TaskTimeText.compact(timeSpentMs))")
            .font(.subheadline.monospacedDigit().bold())
            .foregroundStyle(PomodoroughTheme.panelAccent)
    }

    /// Composed from single-count strings so the pomodoro count pluralizes
    /// ("1 finished pomodoro", "3 finished pomodoros").
    static func accessibilityValue(finishedPomodoros: Int, timeSpentMs: Int64, date: Date) -> String {
        let day = date.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())
        let finished = String(localized: "\(finishedPomodoros) finished pomodoros")
        let spoken = TaskTimeText.spoken(timeSpentMs)
        return String(localized: "\(day), \(finished), \(spoken) focus time")
    }
}

#if DEBUG
#Preview {
    TaskBoardHero(finishedPomodoros: 3, timeSpentMs: 75 * 60_000)
        .padding()
}
#endif

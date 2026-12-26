import SwiftUI

enum TodayFinishedSessions {
    /// Returns today's finished sessions ordered oldest first.
    static func items(
        from history: [HistoryItem],
        on date: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> [HistoryItem] {
        let dayStart = calendar.startOfDay(for: date)
        let dayEnd = calendar.dateInterval(of: .day, for: dayStart)?.end
            ?? calendar.date(byAdding: .day, value: 1, to: dayStart)
            ?? dayStart.addingTimeInterval(24 * 60 * 60)
        return history
            .filter { item in
                guard item.status == CanonicalTimer.Status.completed.rawValue,
                      let ended = item.date else { return false }
                return ended >= dayStart && ended < dayEnd
            }
            .sorted { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }
    }

    /// Formats the session time: start time when known, otherwise end time only.
    static func timeLabel(for item: HistoryItem) -> String {
        if let start = item.knownStartedAt {
            return start.formatted(date: .omitted, time: .shortened)
        }
        if let end = item.date {
            return end.formatted(date: .omitted, time: .shortened)
        }
        return ""
    }

    static func durationLabel(for item: HistoryItem) -> String {
        let minutes = max(1, Int((item.recordedElapsedMs + 30_000) / 60_000))
        return String(localized: "\(minutes)m")
    }
}

struct TodayFinishedSection: View {
    let model: AppModel
    let today: Date
    @State private var showsEarlier = false

    private var allItems: [HistoryItem] {
        TodayFinishedSessions.items(from: model.history, on: today)
    }

    private var hiddenCount: Int {
        max(0, allItems.count - 2)
    }

    private var visibleItems: [HistoryItem] {
        showsEarlier ? allItems : Array(allItems.suffix(2))
    }

    var body: some View {
        if !allItems.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                if hiddenCount > 0 {
                    earlierButton
                }
                ForEach(visibleItems) { item in
                    finishedRow(item)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("today.finished-section")
        }
    }

    private var earlierButton: some View {
        Button {
            showsEarlier.toggle()
        } label: {
            Text(showsEarlier
                ? String(localized: "Show fewer")
                : String(localized: "Show earlier (\(hiddenCount))"))
                .font(.caption.weight(.medium))
                .foregroundStyle(PomodoroughTheme.secondaryText)
                .frame(minHeight: 44, alignment: .leading)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("today.show-earlier")
    }

    private func finishedRow(_ item: HistoryItem) -> some View {
        let title = item.phase == .focus ? model.taskContext(for: item) : item.phase.title
        let time = TodayFinishedSessions.timeLabel(for: item)
        let duration = TodayFinishedSessions.durationLabel(for: item)
        return HStack(spacing: 10) {
            Text(time)
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(PomodoroughTheme.secondaryText)
            Text(title)
                .font(.subheadline)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(duration)
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(PomodoroughTheme.secondaryText)
        }
        .accessibilityElement(children: .combine)
    }
}

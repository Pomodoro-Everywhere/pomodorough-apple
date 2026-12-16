import Foundation

struct HistoryBlock: Identifiable {
    let item: HistoryItem
    let start: Date?
    let end: Date
    let visibleStart: Date
    let visibleEnd: Date
    var id: String { item.id }
    var interrupted: Bool { item.status != CanonicalTimer.Status.completed.rawValue || item.isFinishedEarly }

    static func activeInterval(for blocks: [Self], day: DateInterval) -> DateInterval {
        guard let first = blocks.map(\.visibleStart).min(),
              let last = blocks.map(\.visibleEnd).max() else { return day }
        // Leave context on either side, even for a single zero-length session.
        let margin = max(last.timeIntervalSince(first) / 10, 60)
        return DateInterval(start: max(day.start, first.addingTimeInterval(-margin)),
                            end: min(day.end, last.addingTimeInterval(margin)))
    }

    func distance(to instant: Date) -> TimeInterval {
        max(0, visibleStart.timeIntervalSince(instant), instant.timeIntervalSince(visibleEnd))
    }

    init?(item: HistoryItem, day: DateInterval, observedStart: Date?) {
        guard let end = item.date else { return nil }
        let start = observedStart.flatMap { $0 <= end ? $0 : nil }
        // Older and remote rows may carry only counted time. Draw that
        // duration up to the recorded end without claiming a wall-clock start.
        let left = start ?? end.addingTimeInterval(-Double(item.recordedElapsedMs) / 1000)
        guard left < day.end, end > day.start || (end == day.start && left == end) else { return nil }
        self.item = item
        self.start = start
        self.end = end
        visibleStart = max(left, day.start)
        visibleEnd = min(end, day.end)
    }
}

struct FocusWeek {
    let tasks: [CompletedFocusSummary]
    let dailyTimeMs: [Date: Int64]

    var sessions: Int { tasks.reduce(0) { $0 + $1.completedPomodoros } }
    var milliseconds: Int64 { tasks.reduce(0) { $0 + $1.timeSpentMs } }
    var mostWorked: [CompletedFocusSummary] {
        Array(tasks.filter { UUID(uuidString: $0.id) != nil }.sorted { lhs, rhs in
            lhs.timeSpentMs == rhs.timeSpentMs ? lhs.id < rhs.id : lhs.timeSpentMs > rhs.timeSpentMs
        }.prefix(3))
    }

    init(
        history: [HistoryItem], interval: DateInterval, calendar: Calendar = .current,
        lookup: (HistoryItem) -> FocusTask?
    ) {
        let entries = history.filter { item in
            guard let date = item.date else { return false }
            return date >= interval.start && date < interval.end
        }
        tasks = HistoryAnalytics.completedFocusSummaries(from: entries, taskForItem: lookup)
        // Limit the chart to this week's entries, preserving the selected day's cache.
        dailyTimeMs = entries.reduce(into: [:]) { totals, item in
            guard item.phase == .focus, item.status == CanonicalTimer.Status.completed.rawValue,
                  let completion = item.completedAt else { return }
            totals[calendar.startOfDay(for: completion), default: 0] += item.recordedElapsedMs
        }
    }
}

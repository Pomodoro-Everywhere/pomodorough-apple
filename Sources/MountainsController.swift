import Foundation
import OSLog

enum MountainsRange: String, CaseIterable, Identifiable, Sendable {
    case day
    case week
    case month
    case quarter
    case year

    var id: String { rawValue }

    var title: String {
        switch self {
        case .day: String(localized: "Day")
        case .week: String(localized: "Week")
        case .month: String(localized: "Month")
        case .quarter: String(localized: "Quarter")
        case .year: String(localized: "Year")
        }
    }
}

struct LocalLandscapeSpan: Equatable, Identifiable, Sendable {
    let start: Date
    let end: Date
    let label: String
    let drillDownRange: MountainsRange?
    let drillDownAnchor: Date

    var id: TimeInterval { start.timeIntervalSince1970 }

    var coreSpan: CoreLandscapeSpan {
        CoreLandscapeSpan(start: start, end: end)
    }
}

enum MountainsSpans {
    static func build(
        range: MountainsRange,
        anchor: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> [LocalLandscapeSpan] {
        switch range {
        case .day: daySpans(anchor: anchor, calendar: calendar)
        case .week: weekSpans(anchor: anchor, calendar: calendar)
        case .month: monthSpans(anchor: anchor, calendar: calendar)
        case .quarter: quarterSpans(anchor: anchor, calendar: calendar)
        case .year: yearSpans(anchor: anchor, calendar: calendar)
        }
    }

    static func shift(
        anchor: Date,
        range: MountainsRange,
        step: Int,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Date {
        let component: Calendar.Component
        let value: Int
        switch range {
        case .day: (component, value) = (.day, step)
        case .week: (component, value) = (.day, step * 7)
        case .month: (component, value) = (.month, step)
        case .quarter: (component, value) = (.day, step * 7 * 13)
        case .year: (component, value) = (.year, step)
        }
        return calendar.date(byAdding: component, value: value, to: anchor) ?? anchor
    }

    static func title(
        for range: MountainsRange,
        anchor: Date,
        spans: [LocalLandscapeSpan],
        calendar: Calendar = .autoupdatingCurrent
    ) -> String {
        switch range {
        case .day:
            return anchor.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().year())
        case .week, .quarter:
            guard let first = spans.first?.start, let last = spans.last?.drillDownAnchor else {
                return anchor.formatted(date: .abbreviated, time: .omitted)
            }
            let startText = first.formatted(.dateTime.month(.abbreviated).day())
            let endText = last.formatted(.dateTime.month(.abbreviated).day())
            return String(localized: "\(startText) – \(endText)")
        case .month:
            return anchor.formatted(.dateTime.month(.wide).year())
        case .year:
            return String(calendar.component(.year, from: anchor))
        }
    }

    static func nowFraction(in window: CoreLandscapeWindow, now: Date) -> Double? {
        let total = window.end.timeIntervalSince(window.start)
        guard total > 0 else { return nil }
        let elapsed = now.timeIntervalSince(window.start)
        guard elapsed >= 0, elapsed <= total else { return nil }
        return elapsed / total
    }

    static func nearestPeakIndex(atXFraction fraction: Double, in peaks: [CoreLandscapePeak]) -> Int? {
        guard !peaks.isEmpty else { return nil }
        let targetX = fraction * 10_000
        return peaks.enumerated().min {
            abs(Double($0.element.x) - targetX) < abs(Double($1.element.x) - targetX)
        }?.offset
    }

    private static func daySpans(anchor: Date, calendar: Calendar) -> [LocalLandscapeSpan] {
        let start = calendar.startOfDay(for: anchor)
        let end = nextDay(after: start, calendar: calendar)
        let label = start.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
        return [LocalLandscapeSpan(start: start, end: end, label: label, drillDownRange: nil, drillDownAnchor: start)]
    }

    private static func weekSpans(anchor: Date, calendar: Calendar) -> [LocalLandscapeSpan] {
        let endDay = calendar.startOfDay(for: anchor)
        let shifted = calendar.date(byAdding: .day, value: -6, to: endDay) ?? endDay
        let startDay = calendar.startOfDay(for: shifted)
        return consecutiveDaySpans(startingAt: startDay, count: 7, calendar: calendar)
    }

    private static func monthSpans(anchor: Date, calendar: Calendar) -> [LocalLandscapeSpan] {
        let comps = calendar.dateComponents([.year, .month], from: anchor)
        guard let monthStart = calendar.date(from: comps),
              let dayRange = calendar.range(of: .day, in: .month, for: monthStart) else {
            return daySpans(anchor: anchor, calendar: calendar)
        }
        return consecutiveDaySpans(startingAt: monthStart, count: dayRange.count, calendar: calendar)
    }

    private static func quarterSpans(anchor: Date, calendar: Calendar) -> [LocalLandscapeSpan] {
        let weekInterval = calendar.dateInterval(of: .weekOfYear, for: anchor)
        let currentWeekStart = calendar.startOfDay(for: weekInterval?.start ?? anchor)
        let shiftedFirst = calendar.date(byAdding: .day, value: -7 * 12, to: currentWeekStart) ?? currentWeekStart
        var result: [LocalLandscapeSpan] = []
        var cursor = calendar.startOfDay(for: shiftedFirst)
        for _ in 0..<13 {
            let rawNext = calendar.date(byAdding: .day, value: 7, to: cursor)
                ?? cursor.addingTimeInterval(7 * 24 * 60 * 60)
            let next = calendar.startOfDay(for: rawNext)
            let label = cursor.formatted(.dateTime.month(.abbreviated).day())
            let rawAnchorEnd = calendar.date(byAdding: .day, value: 6, to: cursor) ?? cursor
            let anchorEnd = calendar.startOfDay(for: rawAnchorEnd)
            result.append(LocalLandscapeSpan(
                start: cursor, end: next, label: label, drillDownRange: .week, drillDownAnchor: anchorEnd
            ))
            cursor = next
        }
        return result
    }

    private static func yearSpans(anchor: Date, calendar: Calendar) -> [LocalLandscapeSpan] {
        let year = calendar.component(.year, from: anchor)
        var result: [LocalLandscapeSpan] = []
        for month in 1...12 {
            guard let rawStart = calendar.date(from: DateComponents(year: year, month: month, day: 1)),
                  let interval = calendar.dateInterval(of: .month, for: rawStart) else { continue }
            let start = interval.start
            let end = interval.end
            let label = start.formatted(.dateTime.month(.abbreviated).year())
            result.append(LocalLandscapeSpan(
                start: start, end: end, label: label, drillDownRange: .month, drillDownAnchor: start
            ))
        }
        return result
    }

    private static func consecutiveDaySpans(
        startingAt firstDay: Date,
        count: Int,
        calendar: Calendar
    ) -> [LocalLandscapeSpan] {
        var result: [LocalLandscapeSpan] = []
        var cursor = calendar.startOfDay(for: firstDay)
        for _ in 0..<count {
            let end = nextDay(after: cursor, calendar: calendar)
            let label = cursor.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
            result.append(LocalLandscapeSpan(
                start: cursor, end: end, label: label, drillDownRange: .day, drillDownAnchor: cursor
            ))
            cursor = end
        }
        return result
    }

    private static func nextDay(after dayStart: Date, calendar: Calendar) -> Date {
        calendar.dateInterval(of: .day, for: dayStart)?.end
            ?? calendar.date(byAdding: .day, value: 1, to: dayStart)
            ?? dayStart.addingTimeInterval(24 * 60 * 60)
    }

    static func sanitizeHistoryForLandscape(_ history: [HistoryItem]) -> [HistoryItem] {
        history.map { item in
            var copy = item
            copy.startedAt = item.knownStartedAt
            copy.startEstimated = nil
            return copy
        }
    }
}

extension AppModel {
    private static let mountainsLogger = Logger(
        subsystem: "me.egigoka.pomodorough",
        category: "Mountains"
    )

    func landscape(for spans: [LocalLandscapeSpan]) -> CoreLandscapeOutput? {
        guard !spans.isEmpty else { return nil }
        let input = CoreLandscapeInput(
            spans: spans.map(\.coreSpan),
            history: MountainsSpans.sanitizeHistoryForLandscape(history)
        )
        do {
            return try SharedCore.bundled().historyLandscape(input)
        } catch {
            Self.mountainsLogger.error("historyLandscape failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            return nil
        }
    }
}

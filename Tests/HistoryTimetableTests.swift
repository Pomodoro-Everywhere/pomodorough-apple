import Foundation
import Testing
@testable import Pomodorough

struct HistoryTimetableTests {
    @Test func blockIncludesOnlyCompletedFocusAndClipsToDay() throws {
        let day = DateInterval(start: TestFixtures.anchor, duration: 86_400)
        let focus = TestFixtures.history(id: "focus", status: "completed", durationMs: 120_000,
                                         elapsedMs: 60_000, date: day.start.addingTimeInterval(30))
        let fallback = try #require(HistoryBlock(item: focus, day: day, observedStart: nil))
        #expect(fallback.visibleStart == day.start)
        #expect(fallback.visibleEnd == focus.date)
        let observed = day.start.addingTimeInterval(-120)
        let recorded = try #require(HistoryBlock(item: focus, day: day, observedStart: observed))
        #expect(recorded.visibleStart == day.start)
        #expect(recorded.visibleEnd == focus.date)

        let cancelled = TestFixtures.history(id: "cancelled", status: "cancelled", durationMs: 120_000,
                                             elapsedMs: 60_000, date: day.start.addingTimeInterval(600))
        #expect(HistoryBlock(item: cancelled, day: day, observedStart: nil) == nil)

        let shortBreak = TestFixtures.history(id: "break", phase: .shortBreak, status: "completed",
                                              durationMs: 300_000, elapsedMs: 300_000,
                                              date: day.start.addingTimeInterval(900))
        #expect(HistoryBlock(item: shortBreak, day: day, observedStart: nil) == nil)
    }

    @Test func blockHandlesZeroLengthMidnightSessionOnShortDay() throws {
        let day = DateInterval(start: TestFixtures.anchor, duration: 23 * 3_600)
        let row = TestFixtures.history(id: "now", durationMs: 60_000, elapsedMs: 0, date: day.start)
        let block = try #require(HistoryBlock(item: row, day: day, observedStart: nil))
        #expect(block.visibleStart == day.start)
        #expect(block.visibleEnd == day.start)
    }

    @Test @MainActor func summariesRequireTheJustCompletedTimerAndUseCreditedTime() {
        let early = TestFixtures.history(id: "early", durationMs: 60_000, elapsedMs: 7_000, date: TestFixtures.anchor)
        let cancel = TestFixtures.history(id: "stop", status: "cancelled", durationMs: 60_000,
                                          elapsedMs: 4_000, date: TestFixtures.anchor)
        let history = [cancel, early]
        #expect(SessionFeedback.completion(for: "early", in: history, on: .tasks)?.recordedElapsedMs == 7_000)
        #expect(SessionFeedback.completion(for: "early", in: history, on: .pattern)?.id == early.id)
        #expect(SessionFeedback.completion(for: "early", in: history, on: .history)?.id == early.id)
        #expect(SessionFeedback.completion(for: "early", in: history, on: .timer) == nil)
        #expect(SessionFeedback.completion(for: "stop", in: history, on: .tasks) == nil)
        #expect(SessionFeedback.completion(for: nil, in: history, on: .tasks) == nil)
        #expect(SessionFeedback.completion(for: "other", in: history, on: .tasks) == nil)
        #expect(SessionFeedback.visibleSummary(for: early.id, in: history, on: .tasks)?.id == early.id)
        #expect(SessionFeedback.visibleSummary(for: early.id, in: history, on: .timer) == nil)
        #expect(SessionFeedback.visibleSummary(for: nil, in: history, on: .tasks) == nil)
    }

    @Test func weekCountsOnlyCompletedFocusInsideHalfOpenInterval() throws {
        let week = DateInterval(start: TestFixtures.anchor, duration: 7 * 86_400)
        let task = try #require(FocusTask(title: "Report"))
        let rows = [
            TestFixtures.history(id: "early", durationMs: 120_000, elapsedMs: 30_000, date: week.start,
                                 taskID: task.id.uuidString.lowercased()),
            TestFixtures.history(id: "break", phase: .shortBreak, durationMs: 60_000, elapsedMs: 60_000, date: week.start),
            TestFixtures.history(id: "cancelled", status: "cancelled", durationMs: 60_000,
                                 elapsedMs: 55_000, date: week.start),
            TestFixtures.history(id: "future", durationMs: 60_000, elapsedMs: 60_000, date: week.end)
        ]
        let focus = FocusWeek(history: rows, interval: week) { _ in task }
        #expect(focus.sessions == 1)
        #expect(focus.milliseconds == 30_000)
        #expect(focus.dailyTimeMs == [Calendar.current.startOfDay(for: week.start): 30_000])
        #expect(focus.mostWorked.first?.taskTitle == task.title)
    }

    @Test func refreshedDateAdvancesTodayAcrossMidnightAndPreservesPastSelection() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let yesterday = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 23, hour: 15)))
        let previousToday = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 23, minute: 58)))
        let newToday = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 0, minute: 1)))

        let advanced = HistoryTimetableView.refreshedDate(
            selected: previousToday,
            previousToday: previousToday,
            newToday: newToday,
            calendar: calendar
        )
        #expect(calendar.isDate(advanced, inSameDayAs: newToday))

        let preserved = HistoryTimetableView.refreshedDate(
            selected: yesterday,
            previousToday: previousToday,
            newToday: newToday,
            calendar: calendar
        )
        #expect(calendar.isDate(preserved, inSameDayAs: yesterday))
    }
}

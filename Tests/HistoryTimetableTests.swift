import Foundation
import Testing
@testable import Pomodorough

struct HistoryTimetableTests {
    @Test func blockClipsToDayWithoutReportingAnInventedStart() throws {
        let day = DateInterval(start: TestFixtures.anchor, duration: 86_400)
        let item = TestFixtures.history(id: "interrupted", status: "cancelled", durationMs: 120_000,
                                        elapsedMs: 60_000, date: day.start.addingTimeInterval(30))
        let fallback = try #require(HistoryBlock(item: item, day: day, observedStart: nil))
        #expect(fallback.visibleStart == day.start)
        #expect(fallback.visibleEnd == item.date)
        #expect(fallback.start == nil)
        #expect(fallback.interrupted)
        let observed = day.start.addingTimeInterval(-120)
        let recorded = try #require(HistoryBlock(item: item, day: day, observedStart: observed))
        #expect(recorded.start == observed)
        #expect(recorded.visibleStart == day.start)
    }

    @Test func activeHoursKeepZeroLengthAndMidnightRowsInsideShortDay() throws {
        let day = DateInterval(start: TestFixtures.anchor, duration: 23 * 3_600)
        let row = TestFixtures.history(id: "now", durationMs: 60_000, elapsedMs: 0, date: day.start)
        let first = try #require(HistoryBlock(item: row, day: day, observedStart: nil))
        let zoom = HistoryBlock.activeInterval(for: [first], day: day)
        #expect(zoom.start == day.start)
        #expect(zoom.duration > 0 && zoom.duration < day.duration)
        let late = TestFixtures.history(id: "late", durationMs: 60_000, elapsedMs: 60_000, date: day.end)
        let final = try #require(HistoryBlock(item: late, day: day, observedStart: nil))
        #expect(HistoryBlock.activeInterval(for: [first, final], day: day) == day)
        #expect(HistoryBlock.activeInterval(for: [], day: day) == day)
    }

    @Test @MainActor func summariesRequireTheJustCompletedTimerAndUseCreditedTime() {
        let early = TestFixtures.history(id: "early", durationMs: 60_000, elapsedMs: 7_000, date: TestFixtures.anchor)
        let cancel = TestFixtures.history(id: "stop", status: "cancelled", durationMs: 60_000,
                                          elapsedMs: 4_000, date: TestFixtures.anchor)
        let history = [cancel, early]
        #expect(SessionFeedback.completion(for: "early", in: history)?.recordedElapsedMs == 7_000)
        #expect(SessionFeedback.completion(for: "stop", in: history) == nil)
        #expect(SessionFeedback.completion(for: nil, in: history) == nil)
        #expect(SessionFeedback.completion(for: "other", in: history) == nil)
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
}

import Foundation
import SwiftUI
import Testing
@testable import Pomodorough

@Suite("Mountains landscape", .sentryCaptureScope)
@MainActor
struct MountainsTests {
    @Test(arguments: [(3, 8, 23), (11, 1, 25), (9, 5, 24)])
    func daySpanHandlesDSTTwentyThreeAndTwentyFiveHourDays(
        month: Int, day: Int, expectedHours: Int
    ) throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
        let anchor = try #require(calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: 12)))
        let spans = MountainsSpans.build(range: .day, anchor: anchor, calendar: calendar)
        #expect(spans.count == 1)
        let span = try #require(spans.first)
        #expect(span.end.timeIntervalSince(span.start) == TimeInterval(expectedHours * 3_600))
    }

    @Test func midnightDSTInAmericaHavanaNeverDriftsSubsequentDaysOrWeeks() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Havana"))
        let dstDay = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 12)))
        let afterDST = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 12, hour: 12)))

        let daySpan = try #require(MountainsSpans.build(range: .day, anchor: dstDay, calendar: calendar).first)
        #expect(daySpan.end.timeIntervalSince(daySpan.start) == 23 * 3_600)
        #expect(calendar.component(.hour, from: daySpan.end) == 0)

        let week = MountainsSpans.build(range: .week, anchor: afterDST, calendar: calendar)
        #expect(week.count == 7)
        for span in week.dropFirst(3) {
            #expect(calendar.component(.hour, from: span.start) == 0)
            #expect(calendar.component(.hour, from: span.end) == 0)
            #expect(span.end.timeIntervalSince(span.start) == 24 * 3_600)
        }

        let quarter = MountainsSpans.build(range: .quarter, anchor: afterDST, calendar: calendar)
        #expect(quarter.count == 13)
        let lastWeek = try #require(quarter.last)
        #expect(calendar.component(.hour, from: lastWeek.end) == 0)
    }

    @Test func estimatedStartIsSanitizedForCoreAndHiddenInPeakDetail() throws {
        let end = Date(timeIntervalSince1970: 1_798_030_000)
        let start = end.addingTimeInterval(-1_500)
        let estimated = HistoryItem(
            id: "est-1", timerId: "t1", commandId: nil, taskId: nil, phase: .focus,
            status: "completed", plannedDurationMs: 1_500_000,
            completedAt: end, endedAt: end, elapsedMs: 1_500_000,
            startedAt: start, startEstimated: true
        )
        let exact = HistoryItem(
            id: "real-1", timerId: "t2", commandId: nil, taskId: nil, phase: .focus,
            status: "completed", plannedDurationMs: 1_500_000,
            completedAt: end, endedAt: end, elapsedMs: 1_500_000,
            startedAt: start, startEstimated: false
        )
        let sanitized = MountainsSpans.sanitizeHistoryForLandscape([estimated, exact])
        #expect(sanitized[0].startedAt == nil)
        #expect(sanitized[0].startEstimated == nil)
        #expect(sanitized[1].startedAt == start)
        #expect(sanitized[1].startEstimated == nil)

        let estPeak = CoreLandscapePeak(x: 5_000, y: 5_000, elapsedMs: 1_500_000, historyId: "est-1", startedAt: start, endedAt: end, span: nil, sessions: nil, longestHistoryId: nil)
        let realPeak = CoreLandscapePeak(x: 5_000, y: 5_000, elapsedMs: 1_500_000, historyId: "real-1", startedAt: start, endedAt: end, span: nil, sessions: nil, longestHistoryId: nil)
        #expect(MountainsScreen.peakDetail(estPeak, history: [estimated, exact]) == end.formatted(date: .omitted, time: .shortened))
        #expect(MountainsScreen.peakDetail(realPeak, history: [estimated, exact]).contains("–"))
    }

    @Test func allFiveRangesStayWithinCoreSpanBoundsAndAreNonOverlapping() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let anchor = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 23, hour: 12)))

        let expectedCounts: [(MountainsRange, Int)] = [
            (.day, 1), (.week, 7), (.month, 31), (.quarter, 13), (.year, 12),
        ]
        for (range, expected) in expectedCounts {
            let spans = MountainsSpans.build(range: range, anchor: anchor, calendar: calendar)
            #expect(spans.count == expected, "\(range)")
            #expect((1...62).contains(spans.count))
            for index in 1..<spans.count {
                #expect(spans[index - 1].end <= spans[index].start, "\(range) overlap at \(index)")
            }
            for span in spans {
                let seconds = span.end.timeIntervalSince(span.start)
                #expect(seconds >= 22 * 3_600, "\(range) too short")
                #expect(seconds <= 31 * 86_400 + 2 * 3_600, "\(range) too long")
            }
        }
    }

    @Test func coreLandscapeBuildsPeaksForDayWeekAndYearAndFlatLandWhenEmpty() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let anchor = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 23, hour: 12)))
        let emptyModel = AppModel.preview(.local)
        let emptyDay = try #require(emptyModel.landscape(for: MountainsSpans.build(range: .day, anchor: anchor, calendar: calendar)))
        #expect(emptyDay.peaks.isEmpty)
        #expect(!emptyDay.near.isEmpty && !emptyDay.far.isEmpty)

        let suite = "mountains-core-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var state = PersistedTimerState.fresh()
        let focusStart = anchor.addingTimeInterval(-3 * 3_600)
        let focusEnd = focusStart.addingTimeInterval(2_400)
        state.history = [
            HistoryItem(
                id: "m1", timerId: "t1", commandId: nil, taskId: nil, phase: .focus,
                status: "completed", plannedDurationMs: 2_400_000,
                completedAt: focusEnd, endedAt: focusEnd, elapsedMs: 2_400_000,
                startedAt: focusStart, startEstimated: false
            ),
        ]
        defaults.set(try JSONEncoder.api.encode(state), forKey: PersistedStateLoader.storageKey)
        let model = AppModel(defaults: defaults, now: { anchor }, uptime: { 100 })

        for range in [MountainsRange.day, .week, .year] {
            let spans = MountainsSpans.build(range: range, anchor: anchor, calendar: calendar)
            let output = try #require(model.landscape(for: spans), "\(range)")
            #expect(output.peaks.count == 1, "\(range)")
            let path = MountainsRidgeView.ridgePath(points: output.near, in: CGSize(width: 300, height: 150))
            #expect(!path.isEmpty)
        }
    }

    @Test func nearestPeakSelectionAndDrillDownRangesWork() throws {
        let peaks = [
            CoreLandscapePeak(x: 2_000, y: 4_000, elapsedMs: 1_500_000, historyId: "a", startedAt: nil, endedAt: nil, span: nil, sessions: nil, longestHistoryId: nil),
            CoreLandscapePeak(x: 7_500, y: 6_000, elapsedMs: 2_400_000, historyId: "b", startedAt: nil, endedAt: nil, span: nil, sessions: nil, longestHistoryId: nil),
        ]
        #expect(MountainsSpans.nearestPeakIndex(atXFraction: 0.15, in: peaks) == 0)
        #expect(MountainsSpans.nearestPeakIndex(atXFraction: 0.80, in: peaks) == 1)
        #expect(MountainsSpans.nearestPeakIndex(atXFraction: 0.50, in: []) == nil)

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let anchor = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 23, hour: 12)))
        #expect(MountainsSpans.build(range: .year, anchor: anchor, calendar: calendar).first?.drillDownRange == .month)
        #expect(MountainsSpans.build(range: .quarter, anchor: anchor, calendar: calendar).first?.drillDownRange == .week)
        #expect(MountainsSpans.build(range: .month, anchor: anchor, calendar: calendar).first?.drillDownRange == .day)
        #expect(MountainsSpans.build(range: .week, anchor: anchor, calendar: calendar).first?.drillDownRange == .day)
        #expect(MountainsSpans.build(range: .day, anchor: anchor, calendar: calendar).first?.drillDownRange == nil)
    }

#if os(iOS)
    @Test(arguments: [MountainsRange.day, .week, .year])
    func mountainsScreenRendersCleanly(range: MountainsRange) throws {
        let view = MountainsScreen(model: AppModel.preview(.populated), openToday: {}, initialRange: range)
        let snapshot = try InProcessUIHost.render(view, size: CGSize(width: 390, height: 844))
        #expect(!snapshot.drawnTexts.isEmpty)
    }
#endif
}

import Foundation
import SwiftUI
import Testing
@testable import Pomodorough

@Suite("Today screen and navigation", .sentryCaptureScope)
@MainActor
struct TodayScreenTests {
    @Test func legacyAndNewDeepLinksMapToTodayMountainsAndSettings() throws {
        let model = AppModel.preview(.populated)
        let cases: [(String, MainTab)] = [
            ("pomodorough://today", .today),
            ("pomodorough://timer", .today),
            ("pomodorough://tasks", .today),
            ("pomodorough://history", .mountains),
            ("pomodorough://mountains", .mountains),
            ("pomodorough://settings", .settings),
            ("pomodorough://pattern", .settings),
            ("pomodorough://sync", .settings),
            ("pomodorough://network", .settings),
            ("pomodorough://account", .settings),
        ]
        for (raw, expected) in cases {
            let url = try #require(URL(string: raw))
            #expect(MainContainer.route(for: url, model: model) == expected, "\(raw)")
        }
        #expect(MainContainer.route(for: try #require(URL(string: "pomodorough://unknown")), model: model) == nil)
    }

    @Test func finishedSessionsSortOldestFirstAndRespectStartEstimated() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let day = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 23, hour: 12)))
        let earlyEnd = day.addingTimeInterval(-3 * 3_600)
        let lateEnd = day.addingTimeInterval(-1 * 3_600)
        let earlierStart = earlyEnd.addingTimeInterval(-1_500)

        let early = HistoryItem(
            id: "early", timerId: "t1", commandId: nil, taskId: nil, phase: .focus,
            status: "completed", plannedDurationMs: 1_500_000,
            completedAt: earlyEnd, endedAt: earlyEnd, elapsedMs: 1_500_000,
            startedAt: earlierStart, startEstimated: false
        )
        let lateEstimated = HistoryItem(
            id: "late", timerId: "t2", commandId: nil, taskId: nil, phase: .focus,
            status: "completed", plannedDurationMs: 1_500_000,
            completedAt: lateEnd, endedAt: lateEnd, elapsedMs: 1_500_000,
            startedAt: lateEnd.addingTimeInterval(-1_500), startEstimated: true
        )

        let sorted = TodayFinishedSessions.items(from: [lateEstimated, early], on: day, calendar: calendar)
        #expect(sorted.map(\.id) == ["early", "late"])
        #expect(early.knownStartedAt == earlierStart)
        #expect(lateEstimated.knownStartedAt == nil)
        #expect(TodayFinishedSessions.timeLabel(for: lateEstimated) == lateEnd.formatted(date: .omitted, time: .shortened))
    }

    @Test func finishedSessionsExcludeCancelledAndSupersededMatchingMountains() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let day = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 12)))
        let completed = HistoryItem(
            id: "done-1", timerId: "t1", commandId: nil, taskId: nil, phase: .focus,
            status: "completed", plannedDurationMs: 1_500_000,
            completedAt: day, endedAt: day, elapsedMs: 1_500_000
        )
        let cancelled = HistoryItem(
            id: "cancel-1", timerId: "t2", commandId: nil, taskId: nil, phase: .focus,
            status: "cancelled", plannedDurationMs: 1_500_000,
            completedAt: nil, endedAt: day, elapsedMs: 60_000
        )
        let superseded = HistoryItem(
            id: "sup-1", timerId: "t3", commandId: nil, taskId: nil, phase: .focus,
            status: "superseded", plannedDurationMs: 1_500_000,
            completedAt: nil, endedAt: day, elapsedMs: 60_000
        )
        let visible = TodayFinishedSessions.items(from: [completed, cancelled, superseded], on: day, calendar: calendar)
        #expect(visible.map(\.id) == ["done-1"])
    }

    @Test func wideLayoutCopyInlineHeaderNowLineAndExitDeviceRoleRules() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let staleNow = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 10, minute: 5)))
        let finishedAt = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 10, minute: 6)))
        let finished = HistoryItem(
            id: "f1", timerId: "t1", commandId: nil, taskId: nil, phase: .focus,
            status: "completed", plannedDurationMs: 1_500_000,
            completedAt: finishedAt, endedAt: finishedAt, elapsedMs: 1_500_000
        )
        #expect(TodayScreen.nowLineDate(now: staleNow, history: [finished], calendar: calendar) == finishedAt)

        #expect(TodayTaskListSection.emptyPlanPrompt(wide: true) == "Type to start or drag a task here to plan your day.")
        #expect(TodayTaskListSection.emptyPlanPrompt(wide: false) == "Type above or drag a task here to plan today.")
#if os(macOS)
        #expect(TodayScreen.showsInlineHeader == false)
#else
        #expect(TodayScreen.showsInlineHeader == true)
#endif
        #expect(MainContainer.tabAfterExitingDeviceRole(currentTab: .settings) == .today)
        #expect(MainContainer.tabAfterExitingDeviceRole(currentTab: .today) == .today)
        #expect(MainContainer.tabAfterExitingDeviceRole(currentTab: .mountains) == .mountains)
    }

    @Test func layoutHelpersScaleProportionallyWithoutFixedSizes() {
        let phone = CGSize(width: 390, height: 844)
        let wide = CGSize(width: 1180, height: 820)
        #expect(!TodayScreen.isWideLayout(for: phone.width))
        #expect(TodayScreen.isWideLayout(for: wide.width))
        #expect(TodayScreen.stripHeight(for: phone, wide: false) >= 44)
        #expect(TodayScreen.stripHeight(for: wide, wide: true) > TodayScreen.stripHeight(for: phone, wide: false))
    }

    @Test func startOrQueueDoesNotRetargetActiveFocusTimer() async throws {
        let anchor = Date(timeIntervalSince1970: 1_798_030_000)
        let suite = "today-start-or-queue-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(defaults: defaults, now: { anchor }, uptime: { 100 })
        #expect(await model.addTask("Current task", selectForTimer: true))
        #expect(await model.addTask("Queued task", selectForTimer: false))
        let currentID = try #require(model.tasks.first { $0.title == "Current task" }?.id)
        let queuedID = try #require(model.tasks.first { $0.title == "Queued task" }?.id)

        #expect(model.start())
        #expect(model.activeTimer?.taskId?.lowercased() == currentID.uuidString.lowercased())

        TodayTaskListSection.startOrQueue(queuedID, model: model, today: anchor)
        #expect(model.activeTimer?.taskId?.lowercased() == currentID.uuidString.lowercased())
        #expect(model.dayPlanLists(for: anchor).today.first?.taskId == queuedID.uuidString.lowercased())
        #expect(model.selectedTaskID == queuedID)
    }

    @Test func sessionFeedbackReadsEstimateFromDayPlanStateOnly() async throws {
        let suite = "session-feedback-estimate-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(defaults: defaults, now: { Date(timeIntervalSince1970: 1_798_030_000) }, uptime: { 100 })
        #expect(await model.addTask("Taxes", selectForTimer: false))
        let taskID = try #require(model.tasks.first?.id)

        model.setEstimate(9, for: taskID)
        #expect(SessionFeedback.taskEstimate(for: taskID, in: model) == nil)
        #expect(model.setPlanEstimate(3, for: taskID))
        #expect(SessionFeedback.taskEstimate(for: taskID, in: model) == 3)
        #expect(model.setPlanEstimate(nil, for: taskID))
        #expect(SessionFeedback.taskEstimate(for: taskID, in: model) == nil)
    }

#if os(iOS)
    @Test func firstPlannedTaskAndDialFitAboveTheFoldAt390x844() async throws {
        let suite = "today-above-fold-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(defaults: defaults, now: { Date(timeIntervalSince1970: 1_798_030_000) }, uptime: { 100 })
        let uniqueTitle = "Prepare quarterly tax packet"
        #expect(await model.addTask(uniqueTitle, selectForTimer: false))
        let taskID = try #require(model.tasks.first?.id)
        #expect(model.planTask(taskID, position: .first))

        let view = TodayScreen(model: model, openMountains: {}, openSettings: {})
            .environment(PendingTaskDeletion())
        let snapshot = try InProcessUIHost.render(
            view,
            size: CGSize(width: 390, height: 844),
            dynamicType: .large
        )
        let expectedToken = "len:\(uniqueTitle.count)"
        #expect(
            snapshot.drawnTexts.contains(expectedToken),
            "First planned task (\(uniqueTitle)) must be drawn above the fold at 390x844; got \(snapshot.drawnTexts)"
        )
        let startControl = try #require(RenderedImagePixels.bounds(in: snapshot.bounds, of: snapshot) { r, g, b in
            abs(r - 245) <= 20 && abs(g - 208) <= 20 && abs(b - 91) <= 24
        }, "Dial primary control must be visible above the fold at 390x844")
        #expect(snapshot.bounds.contains(startControl.insetBy(dx: 1, dy: 1)))
        let width = snapshot.bounds.width
        // The sun inside the dial also matches the button color. Anchor at the button's bottom.
        let middle = CGRect(x: 0, y: startControl.maxY - width * 0.75, width: width, height: width * 0.3)
        let dial = try #require(RenderedImagePixels.bounds(in: middle, of: snapshot) { r, g, b in
            r < 90 && g < 130 && b > r + 30
        })
        #expect(dial.width > width * 0.85)
    }
#endif
}

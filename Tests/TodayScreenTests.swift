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

#if os(macOS)
    @Test func macDialKeepsLabelsLegibleWhenBannersReduceHeight() {
        for height: CGFloat in [120, 208, NSFont.systemFontSize * 20, 340] {
            let size = CGSize(width: 516, height: height)
            #expect(MacTodayLayout(size: size, taskCount: 4).dialWidth >= NSFont.systemFontSize * 10)
            #expect(MacTodayLayout(size: size, taskCount: 4, hasTask: true).dialWidth >= NSFont.systemFontSize * 16)
        }
    }

    @Test(arguments: [0, 4, 40])
    func macDialFillsWindowsAndLeavesRoomForThePlan(taskCount: Int) {
        for size in [CGSize(width: 1512, height: 920), CGSize(width: 756, height: 900),
                     CGSize(width: 756, height: 390), CGSize(width: 640, height: 340),
                     CGSize(width: 640, height: 360), CGSize(width: 756, height: 420),
                     CGSize(width: 516, height: 340)] {
            let layout = MacTodayLayout(size: size, taskCount: taskCount)
            #expect(layout.isStacked == (size.height > size.width))
            #expect(layout.dialWidth >= min(size.width, size.height) * 0.44)
            // Narrow windows stack the timer buttons in two rows below the dial.
            let controlsHeight = NSFont.systemFontSize * (size.width < 700 ? 11.5 : 7)
            #expect(size.height - layout.dialWidth >= controlsHeight)
            #expect(layout.isStacked || size.width - layout.timerColumnWidth >= size.width * 0.4)
            #expect(layout.rowHeight >= MacTodayLayout.minimumRowHeight)
            #expect(layout.rowHeight <= max(MacTodayLayout.minimumRowHeight, size.height * 0.13))
        }
    }

    @Test func macPlanKeepsEarlierSessionsExpandedAcrossOrientations() async throws {
        let model = try macModelWithFourFinishedSessions()
        let host = NSHostingView(rootView: TodayScreen(model: model, openSettings: {})
            .environment(PendingTaskDeletion()))
        let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host

        window.setContentSize(CGSize(width: 900, height: 700))
        // SwiftUI builds accessibility nodes only for an assistive client and a window on screen.
        let assistiveClient = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        NSApp.accessibilitySetValue(true, forAttribute: assistiveClient)
        defer { NSApp.accessibilitySetValue(false, forAttribute: assistiveClient) }
        window.orderFrontRegardless()
        let showEarlier = try #require(await node(labelled: "Show earlier (2)", in: host))
        #expect(showEarlier.value(forKey: "accessibilityPerformPress") as? Bool == true)
        #expect(await node(labelled: "Show fewer", in: host) != nil)

        window.setContentSize(CGSize(width: 600, height: 900))
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        #expect(accessibilityNode(labelled: "Show fewer", under: host) != nil)
        #expect(accessibilityNode(labelled: "Show earlier (2)", under: host) == nil)
    }

    private func macModelWithFourFinishedSessions() throws -> AppModel {
        let suite = "today-mac-resize-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let noon = try #require(Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date()))
        var state = PersistedTimerState.fresh()
        state.history = (1...4).map { index in
            let end = noon.addingTimeInterval(-Double(index) * 1_800)
            return HistoryItem(
                id: "resize-\(index)", timerId: "resize-timer-\(index)", commandId: nil, taskId: nil,
                phase: .focus, status: "completed", plannedDurationMs: 1_500_000,
                completedAt: end, endedAt: end, elapsedMs: 1_500_000
            )
        }
        defaults.set(try JSONEncoder.api.encode(state), forKey: "timer-state-v2")
        return AppModel(defaults: defaults, now: { noon }, uptime: { 100 })
    }

    private func node(labelled label: String, in host: NSView) async -> NSObject? {
        for _ in 0..<40 {
            host.layoutSubtreeIfNeeded()
            if let found = accessibilityNode(labelled: label, under: host) { return found }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return nil
    }

    /// SwiftUI's nodes answer these selectors but do not conform to `NSAccessibilityProtocol`.
    private func accessibilityNode(labelled label: String, under node: NSObject) -> NSObject? {
        if node.responds(to: #selector(NSAccessibilityProtocol.accessibilityLabel)),
           node.value(forKey: "accessibilityLabel") as? String == label { return node }
        guard node.responds(to: #selector(NSAccessibilityProtocol.accessibilityChildren)) else { return nil }
        let children = node.value(forKey: "accessibilityChildren") as? [NSObject] ?? []
        return children.lazy.compactMap { accessibilityNode(labelled: label, under: $0) }.first
    }

    @Test func macInlineRowActionsNeedAWidePlan() {
        let fullScreen = MacTodayLayout(size: CGSize(width: 1512, height: 920), taskCount: 4)
        let defaultWindow = MacTodayLayout(size: CGSize(width: 920, height: 760), taskCount: 4)
        let quarter = MacTodayLayout(size: CGSize(width: 756, height: 390), taskCount: 4)
        #expect(fullScreen.showsInlineActions)
        #expect(!defaultWindow.showsInlineActions)
        #expect(!quarter.showsInlineActions)
    }

    @Test func macRowsShrinkAsThePlanGrows() {
        let size = CGSize(width: 1512, height: 920)
        let few = MacTodayLayout(size: size, taskCount: 4)
        let many = MacTodayLayout(size: size, taskCount: 40)
        #expect(few.rowHeight > many.rowHeight)
        #expect(few.titleSize > many.titleSize)
        #expect(many.rowHeight == MacTodayLayout.minimumRowHeight)
    }
#endif

    @Test func layoutHelpersScaleProportionallyWithoutFixedSizes() {
        let phone = CGSize(width: 390, height: 844)
        let portraitHalfScreen = CGSize(width: 640, height: 760)
        let landscapePhone = CGSize(width: 667, height: 375)
        let wide = CGSize(width: 1180, height: 820)
        #expect(!TodayScreen.isWideLayout(for: phone.width))
        #expect(TodayScreen.isWideLayout(for: wide.width))
        #expect(!TodayScreen.usesSideControls(for: phone))
        #expect(!TodayScreen.usesSideControls(for: portraitHalfScreen))
        #expect(TodayScreen.usesSideControls(for: landscapePhone))
        #expect(TodayScreen.usesSideControls(for: wide))
        #expect(!TodayScreen.usesSideControls(for: wide, isAccessibilitySize: true))
        let landscapeDial = TodayScreen.sideDialMaxWidth(for: landscapePhone, wide: false)
        let wideDial = TodayScreen.sideDialMaxWidth(for: wide, wide: true)
        #expect(landscapeDial > 0 && landscapeDial <= landscapePhone.height * 0.62)
        #expect(wideDial > landscapeDial)
        #expect(TodayScreen.sideDialMaxWidth(for: .zero, wide: false) == 0)
    }

    @Test func iOSNavigationStateKeepsTwoTabsAndRoutesSettingsSheet() {
        var nav = IOSNavigationState()
        #expect(nav.selectedTab == .today)
        #expect(!nav.showingSettings)
        #expect(nav.activeTab == .today)

        nav.open(.mountains)
        #expect(nav.selectedTab == .mountains)
        #expect(!nav.showingSettings)
        #expect(nav.activeTab == .mountains)

        nav.open(.settings)
        #expect(nav.selectedTab == .mountains)
        #expect(nav.showingSettings)
        #expect(nav.activeTab == .settings)

        nav.dismissSettings()
        #expect(nav.selectedTab == .mountains)
        #expect(!nav.showingSettings)
        #expect(nav.activeTab == .mountains)

        nav.open(.settings)
        nav.open(.today)
        #expect(nav.selectedTab == .today)
        #expect(!nav.showingSettings)
        #expect(nav.activeTab == .today)
    }

    @Test func typedStartDisclosureStartsCollapsedAndCollapsesOnCancelOrExecution() throws {
        var state = TypedStartDisclosure()
        #expect(!state.isExpanded)
        #expect(state.text.isEmpty)

        state.expand()
        state.text = "50 taxes"
        #expect(state.isExpanded)

        state.handleExecuted(nil)
        #expect(state.isExpanded)
        #expect(state.text == "50 taxes")

        let model = AppModel.preview(.populated)
        let parsed = try #require(model.parseTypedStart("25 focus"))
        state.handleExecuted(parsed)
        #expect(!state.isExpanded)
        #expect(state.text.isEmpty)

        state.expand()
        state.text = "draft"
        state.collapse()
        #expect(!state.isExpanded)
        #expect(state.text.isEmpty)
    }

    @Test func todayScreenSourceOmitsMountainsStripAndActiveCaptionRow() throws {
        let views = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "Sources/Views")
        let todaySource = try String(contentsOf: views.appending(path: "TodayScreen.swift"), encoding: .utf8)
        let mainSource = try String(contentsOf: views.appending(path: "MainContainer.swift"), encoding: .utf8)
        #expect(!todaySource.contains("TodayMountainsStrip"))
        #expect(!todaySource.contains("today.mountains-strip"))
        #expect(!todaySource.contains("today.active-task"))
        #expect(todaySource.contains("taskTitle: model.roleTaskTitle"))
        #expect(mainSource.contains("TabView(selection:"))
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

        let view = TodayScreen(model: model, openSettings: {})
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

    @Test func portraitDialRendersActiveTaskInsideDialAndOmitsWhenNil() throws {
        let taskTitle = "Quarterly tax filing"
        let withTask = try InProcessUIHost.render(
            PortraitDialFace(progress: 0.4, phase: .focus, status: .running, timeText: "15:00", taskTitle: taskTitle),
            size: CGSize(width: 300, height: 300)
        )
        let withoutTask = try InProcessUIHost.render(
            PortraitDialFace(progress: 0.4, phase: .focus, status: .running, timeText: "15:00", taskTitle: nil),
            size: CGSize(width: 300, height: 300)
        )
        let token = "len:\(taskTitle.count)"
        #expect(withTask.drawnTexts.contains(token), "Expected task title inside dial; got \(withTask.drawnTexts)")
        #expect(!withoutTask.drawnTexts.contains(token), "Expected nil task title omitted; got \(withoutTask.drawnTexts)")
    }

    @Test func todayScreenCollapsesTypedStartAndPlacesControlsBesideDialAtWideWidths() throws {
        let model = try InProcessUIHost.makeModel(tasks: ["Quarterly tax filing"], selectedTaskIndex: 0)
        let view = TodayScreen(model: model, openSettings: {})
            .environment(PendingTaskDeletion())
        let snapshot = try InProcessUIHost.render(
            view,
            size: CGSize(width: 600, height: 600),
            dynamicType: .large
        )
        let buttonToken = "len:\("Type to start".count)"
        let promptToken = "len:\("Type to start, for example 50 taxes".count)"
        #expect(snapshot.drawnTexts.contains(buttonToken), "Expected collapsed Type to start button; got \(snapshot.drawnTexts)")
        #expect(!snapshot.drawnTexts.contains(promptToken), "TypedStartField prompt must stay hidden while collapsed")
        // Controls sit to the right half of the 600pt container beside the dial.
        let rightHalf = CGRect(x: snapshot.bounds.midX, y: 0, width: snapshot.bounds.width / 2, height: snapshot.bounds.height)
        let sideStart = try #require(RenderedImagePixels.bounds(in: rightHalf, of: snapshot) { r, g, b in
            abs(r - 245) <= 20 && abs(g - 208) <= 20 && abs(b - 91) <= 24
        }, "Start control should sit beside the dial in the right half at 600pt width")
        #expect(sideStart.minX >= snapshot.bounds.midX)
    }

    @Test(arguments: [
        CGSize(width: 1024, height: 768), CGSize(width: 1133, height: 744), CGSize(width: 1194, height: 834),
        CGSize(width: 768, height: 1024), CGSize(width: 667, height: 375),
        CGSize(width: 840, height: 700), CGSize(width: 860, height: 640), CGSize(width: 900, height: 700),
        CGSize(width: 960, height: 720), CGSize(width: 430, height: 420),
    ])
    func runningTimerButtonsKeepAllTheirWords(size: CGSize) throws {
        let model = try InProcessUIHost.makeModel(tasks: ["Quarterly tax filing"], runningFocus: true)
        let view = TodayScreen(model: model, openSettings: {})
            .environment(PendingTaskDeletion())
        let snapshot = try InProcessUIHost.render(view, size: size)
        let label = "len:\("Type to start".count)"
        #expect(snapshot.drawnTexts.contains(label), "Button text is cut at \(size); got \(snapshot.drawnTexts)")
        #expect(snapshot.drawnTexts.contains("len:\("Pause".count)"), "Pause is cut at \(size); got \(snapshot.drawnTexts)")
        // Finish and Cancel have the same length.
        let sixLetterTitles = snapshot.drawnTexts.filter { $0 == "len:\("Finish".count)" }
        #expect(sixLetterTitles.count >= 2, "Finish or Cancel is cut at \(size); got \(snapshot.drawnTexts)")
    }

    @Test(arguments: [
        CGSize(width: 840, height: 700), CGSize(width: 900, height: 700),
        CGSize(width: 1024, height: 768), CGSize(width: 1194, height: 834),
    ])
    func dialKeepsItsSizeWhenTheTimerStarts(size: CGSize) throws {
        func dialWidth(running: Bool) throws -> CGFloat {
            let model = try InProcessUIHost.makeModel(tasks: ["Quarterly tax filing"], runningFocus: running)
            let view = TodayScreen(model: model, openSettings: {}).environment(PendingTaskDeletion())
            let snapshot = try InProcessUIHost.render(view, size: size)
            let column = CGRect(x: 0, y: 0, width: size.width / 2, height: size.height)
            // Only the sky of the dial has these colors.
            return try #require(RenderedImagePixels.bounds(in: column, of: snapshot) { r, g, b in
                g > 170 && b > 220 && b - r > 70
            }).width
        }
        #expect(abs(try dialWidth(running: true) - dialWidth(running: false)) <= 1)
    }

    @Test(arguments: [
        CGSize(width: 840, height: 700), CGSize(width: 900, height: 700), CGSize(width: 1024, height: 768),
        CGSize(width: 1194, height: 834), CGSize(width: 667, height: 375),
    ])
    func idleTimerButtonsKeepAllTheirWords(size: CGSize) throws {
        let model = try InProcessUIHost.makeModel(tasks: ["Quarterly tax filing"])
        let view = TodayScreen(model: model, openSettings: {}).environment(PendingTaskDeletion())
        let snapshot = try InProcessUIHost.render(view, size: size)
        for title in ["Start focus", "Skip to Short break", "Type to start"] {
            #expect(
                snapshot.drawnTexts.contains("len:\(title.count)"),
                "\(title) is cut at \(size); got \(snapshot.drawnTexts)"
            )
        }
    }
#endif
}

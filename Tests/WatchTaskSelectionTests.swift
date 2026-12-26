import Foundation
import Testing
@testable import Pomodorough

@Suite("Watch task switching")
struct WatchTaskSelectionTests {
    @Test func legacySnapshotAndCommandDecodeWithoutTaskFields() throws {
        let now = TestFixtures.anchor.timeIntervalSinceReferenceDate
        let legacySnapshotJSON = """
        {"phase":"focus","status":"running","plannedDurationMs":1500000,"elapsedAtAnchorMs":0,"anchorAt":\(now),"selectedPhase":"focus","focusDurationMs":1500000,"shortBreakDurationMs":300000,"longBreakDurationMs":900000,"updatedAt":\(now)}
        """
        let snapshot = try JSONDecoder().decode(WatchTimerSnapshot.self, from: Data(legacySnapshotJSON.utf8))
        #expect(snapshot.selectedTaskId == nil)
        #expect(snapshot.tasks.isEmpty)

        let legacyCommandJSON = """
        {"name":"pause","sentAt":\(now)}
        """
        let command = try JSONDecoder().decode(WatchTimerCommand.self, from: Data(legacyCommandJSON.utf8))
        #expect(command.taskId == nil)
    }

    @Test func cacheStripsTaskListAndSelectedTaskForPrivacy() {
        let task = WatchTaskSummary(id: UUID().uuidString.lowercased(), title: "Private work")
        var snapshot = sampleSnapshot(tasks: [task], selectedTaskId: task.id)
        snapshot.activeTaskTitle = task.title
        let cached = snapshot.forCache
        #expect(cached.activeTaskTitle == nil)
        #expect(cached.selectedTaskId == nil)
        #expect(cached.tasks.isEmpty)
    }

    @Test func crownAndListOptionsStepThroughNoTaskAndTasks() {
        let tasks = [
            WatchTaskSummary(id: "aaa", title: "Write"),
            WatchTaskSummary(id: "bbb", title: "Review"),
        ]
        #expect(WatchTaskSelection.options(from: tasks).map(\.taskId) == [nil, "aaa", "bbb"])
        #expect(WatchTaskSelection.index(for: nil, in: tasks) == 0)
        #expect(WatchTaskSelection.index(for: "AAA", in: tasks) == 1)
        #expect(WatchTaskSelection.index(for: "bbb", in: tasks) == 2)
        #expect(WatchTaskSelection.index(for: "missing", in: tasks) == 0)
        #expect(WatchTaskSelection.taskId(atCrownValue: -2, in: tasks) == nil)
        #expect(WatchTaskSelection.taskId(atCrownValue: 0.4, in: tasks) == nil)
        #expect(WatchTaskSelection.taskId(atCrownValue: 1.0, in: tasks) == "aaa")
        #expect(WatchTaskSelection.taskId(atCrownValue: 9.0, in: tasks) == "bbb")
        #expect(WatchTaskSelection.taskId(atCrownValue: .nan, in: tasks) == nil)
    }

    @Test func headerShowsTaskFirstDuringFocusOnlyWhenVisible() {
        let task = WatchTaskSummary(id: "aaa", title: "Write draft")
        let focus = sampleSnapshot(tasks: [task], selectedTaskId: task.id)
        #expect(WatchTaskSelection.headerTitle(for: focus, phase: .focus, isLuminanceReduced: false) == ("Write draft", true))
        #expect(WatchTaskSelection.headerTitle(for: focus, phase: .focus, isLuminanceReduced: true) == ("Focus", false))
        #expect(WatchTaskSelection.headerTitle(for: focus, phase: .shortBreak, isLuminanceReduced: false) == ("Short break", false))
        #expect(WatchTaskSelection.commandForSelection(targetTaskId: "AAA", currentTaskId: "aaa") == nil)
        #expect(WatchTaskSelection.commandForSelection(targetTaskId: "bbb", currentTaskId: "aaa")?.taskId == "bbb")
    }

    @Test func selectTaskCommandStampsWorkspaceGenerationAndAllowsQueueing() {
        let generation = UUID()
        var snapshot = sampleSnapshot(tasks: [], selectedTaskId: nil)
        snapshot.workspaceGeneration = generation
        let command = WatchTimerCommand.selectTask("aaa")
        let plan = planWatchCommandSend(command, snapshot: snapshot, isActivated: true, isReachable: false)
        guard case .queued(let stamped) = plan else {
            Issue.record("expected queued plan")
            return
        }
        #expect(stamped.workspaceGeneration == generation)
        #expect(stamped.taskId == "aaa")
    }

    @Test @MainActor func snapshotCarriesOpenTasksAndSelectTaskUpdatesPhone() throws {
        var state = TimerControlFixture.state(seededTimerStatus: nil)
        let first = try #require(FocusTask(title: "Write chapter draft"))
        let second = try #require(FocusTask(title: "Review pull requests"))
        state.tasks = [first, second]
        state.knownTasks = [first, second]
        let fixture = try TimerControlFixture(state: state, now: TimerControlFixture.launchDate)
        defer { fixture.cleanUp() }
        let model = fixture.model

        let initial = model.makeWatchSnapshot()
        #expect(initial.tasks.map(\.title) == ["Review pull requests", "Write chapter draft"])
        #expect(initial.selectedTaskId == nil)

        var selectFirst = WatchTimerCommand.selectTask(first.id.uuidString.lowercased())
        selectFirst.workspaceGeneration = initial.workspaceGeneration
        #expect(model.applyWatchCommand(selectFirst, isDeferred: true))
        #expect(model.selectedTaskID == first.id)
        #expect(model.makeWatchSnapshot().selectedTaskId == first.id.uuidString.lowercased())

        #expect(model.start())
        var switchToSecond = WatchTimerCommand.selectTask(second.id.uuidString.lowercased())
        switchToSecond.workspaceGeneration = initial.workspaceGeneration
        #expect(model.applyWatchCommand(switchToSecond))
        #expect(model.activeTimer?.taskId == second.id.uuidString.lowercased())
        #expect(model.makeWatchSnapshot().activeTaskTitle == "Review pull requests")

        var clearTask = WatchTimerCommand.selectTask(nil)
        clearTask.workspaceGeneration = initial.workspaceGeneration
        #expect(model.applyWatchCommand(clearTask))
        #expect(model.selectedTaskID == nil)

        #expect(!model.applyWatchCommand(.selectTask("not-a-uuid")))
        #expect(!model.applyWatchCommand(.selectTask(UUID().uuidString.lowercased())))
        var stale = WatchTimerCommand.selectTask(first.id.uuidString.lowercased())
        stale.workspaceGeneration = UUID()
        #expect(!model.applyWatchCommand(stale, isDeferred: true))
    }

    private func sampleSnapshot(
        tasks: [WatchTaskSummary],
        selectedTaskId: String?
    ) -> WatchTimerSnapshot {
        WatchTimerSnapshot(
            phase: "focus",
            status: "idle",
            plannedDurationMs: 1_500_000,
            elapsedAtAnchorMs: 0,
            anchorAt: TestFixtures.anchor,
            selectedPhase: "focus",
            focusDurationMs: 1_500_000,
            shortBreakDurationMs: 300_000,
            longBreakDurationMs: 900_000,
            updatedAt: TestFixtures.anchor,
            selectedTaskId: selectedTaskId,
            tasks: tasks
        )
    }
}

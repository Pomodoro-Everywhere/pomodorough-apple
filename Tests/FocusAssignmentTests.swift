import Foundation
import Testing
@testable import Pomodorough

@MainActor
struct FocusAssignmentTests {
    @Test func switchingAfterQueueingRetargetsEvenWhenSelectionIsUnchanged() throws {
        let fixture = try TimerControlFixture.pausedOnFirstOfTwoTasks()
        defer { fixture.cleanUp() }
        let model = fixture.model
        let timer = try #require(model.activeTimer)
        let target = try #require(model.tasks.first { $0.id != model.selectedTaskID })
        let assignment = FocusAssignment(id: target.id, timerID: timer.id, surface: .timerControls)
        #expect(model.assignFocus(assignment, scope: .next))
        #expect(model.selectedTaskID == target.id)
        #expect(model.activeTimer?.taskId == timer.taskId)
        #expect(model.assignFocus(assignment, scope: .current))
        #expect(model.activeTimer?.taskId == target.id.uuidString.lowercased())
        #expect(model.activeTimer?.id == timer.id)
        #expect(model.activeTimer?.elapsedAtAnchorMs == timer.elapsedAtAnchorMs)
    }

    @Test(arguments: [FocusSessionScope.current, .next])
    func creatingTaskAndAssigningItKeepsTheSameSession(scope: FocusSessionScope) throws {
        let fixture = try TimerControlFixture.pausedOnFirstOfTwoTasks()
        defer { fixture.cleanUp() }
        let model = fixture.model
        let timer = try #require(model.activeTimer)
        let task = try #require(model.prepareTask("Prepare next report"))
        let assignment = FocusAssignment(id: task.id, timerID: timer.id, surface: .timerControls, newTask: task)
        #expect(model.assignFocus(assignment, scope: scope))
        #expect(model.tasks.contains(task))
        #expect(model.selectedTaskID == task.id)
        #expect(model.activeTimer?.id == timer.id)
        let expected = scope == .next ? timer.taskId : task.id.uuidString.lowercased()
        #expect(model.activeTimer?.taskId == expected)
    }

    @Test func staleChoiceCannotCreateOrRetarget() throws {
        let fixture = try TimerControlFixture.pausedOnFirstOfTwoTasks()
        defer { fixture.cleanUp() }
        let model = fixture.model
        let before = model.activeTimer
        let task = try #require(model.prepareTask("Stale draft"))
        let stale = FocusAssignment(id: task.id, timerID: "old-session", surface: .timerControls, newTask: task)
        #expect(!model.assignFocus(stale, scope: .current))
        #expect(!model.tasks.contains(task))
        #expect(model.activeTimer == before)
    }

    @Test func continueAndRepeatSkipFinishedTasksAndPreserveHistory() throws {
        var state = TimerControlFixture.state(seededTimerStatus: nil)
        let task = try #require(FocusTask(title: "Example"))
        state.tasks = [task]
        state.knownTasks = [task]
        state.history = [TestFixtures.history(
            id: "recorded", durationMs: 60_000, elapsedMs: 60_000,
            date: TestFixtures.anchor, taskID: task.id.uuidString.lowercased()
        )]
        let fixture = try TimerControlFixture(state: state, now: TimerControlFixture.launchDate)
        defer { fixture.cleanUp() }
        let model = fixture.model
        let row = try #require(model.history.first)
        #expect(model.continueTask == task)
        model.toggleTaskBoardDone(task.id)
        #expect(model.continueTask == nil)
        #expect(!model.repeatFocus(row))
        model.toggleTaskBoardDone(task.id)
        #expect(model.repeatFocus(row))
        #expect(model.activeTimer?.taskId == row.taskId)
        #expect(model.history.contains(row))
    }

    @Test func watchShowsProjectedBreakOnlyDuringFocus() throws {
        let fixture = try TimerControlFixture(seededTimerStatus: .running)
        defer { fixture.cleanUp() }
        #expect(fixture.model.makeWatchSnapshot().upcomingBreak == TimerPhase.shortBreak.rawValue)
        fixture.model.cancel()
        #expect(fixture.model.makeWatchSnapshot().upcomingBreak == nil)
    }

    #if os(iOS)
    @Test func widgetRejectsStaleAndRepeatedActions() throws {
        let fixture = try TimerControlFixture(seededTimerStatus: .running)
        defer { fixture.cleanUp() }
        let model = fixture.model
        let timer = try #require(model.activeTimer)
        #expect(!model.performWidgetAction(.pause, timerID: "previous"))
        #expect(model.activeTimer?.status == .running)
        #expect(model.performWidgetAction(.pause, timerID: timer.id))
        #expect(!model.performWidgetAction(.pause, timerID: timer.id))
        #expect(model.performWidgetAction(.resume, timerID: timer.id))
    }
    #endif
}

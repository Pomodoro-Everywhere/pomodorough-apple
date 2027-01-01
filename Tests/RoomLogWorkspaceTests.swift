import Foundation
import Testing
@testable import Pomodorough

/// How a room of an older version moves to the event log, and how the edits
/// of this device get into that log.
struct RoomLogWorkspaceTests {
    private static let device = "device-room-a001"
    private static let start = Date(timeIntervalSince1970: 1_780_000_000)
    private static let startMs: Int64 = 1_780_000_000_000
    private static let timerID = "11111111-2222-4333-8444-555555555555"

    // MARK: - Fixtures

    private static func upsert(_ title: String, sequence: Int64 = 1) throws -> TaskOperation {
        let task = try #require(FocusTask(title: title))
        return TaskOperation(
            id: UUID().uuidString.lowercased(), taskId: task.id.uuidString.lowercased(), type: .upsert,
            title: title, occurredAt: start, hlcWallMs: startMs, hlcCounter: sequence
        )
    }

    private static func startCommand() -> TimerCommand {
        TimerCommand(
            id: UUID().uuidString.lowercased(), deviceSequence: 1, timerId: timerID, taskId: nil, type: .start,
            phase: .focus, plannedDurationMs: 60_000, occurredAt: start, hlcWallMs: startMs, hlcCounter: 0,
            observedElapsedMs: 0
        )
    }

    private static func plan(_ taskID: String, estimate: Int, editID: String, atMs: Int64) -> TaskPlan {
        TaskPlan(
            taskId: taskID, day: "2026-05-28", rank: 0, estimate: estimate, editId: editID, updatedAtMs: atMs
        )
    }

    /// An open room as an older version saved it, with `edit` made in it.
    private func olderRoom(_ edit: (inout PersistedTimerState) throws -> Void) throws -> LogRoom {
        let room = try LogRoom(Self.device, hasLog: false)
        try room.store.changeOpenRoom(room.roomID) { try edit(&$0.roomState); return .durable }
        return room
    }

    private static func runningTimer(startedBy deviceID: String) -> CanonicalTimer {
        CanonicalTimer(
            id: timerID, taskId: nil, phase: .focus, status: .running, plannedDurationMs: 60_000,
            elapsedAtAnchorMs: 0, anchorAt: start, startedByDeviceId: deviceID,
            lastIntent: TimerIntent(
                type: .start, commandId: "command-older001", occurredAt: start, deviceId: deviceID
            ),
            startedAt: start
        )
    }

    private func startLog(in room: LogRoom, at date: Date) throws -> IrohRoomWorkspace {
        try room.store.changeOpenRoom(room.roomID) { workspace in
            try workspace.startLog(core: room.core, now: date)
            return .durable
        }
        return try room.store.openRoom(room.roomID)
    }

    // MARK: - From the saved state of an older version to the log

    @Test func logShowsWhatTheRoomShowedLast() throws {
        let room = try olderRoom {
            $0.tasks = [try #require(FocusTask(title: "Write")), try #require(FocusTask(title: "Read"))]
            $0.canonicalTimer = Self.runningTimer(startedBy: Self.device)
            $0.localTimerOwners[Self.timerID] = Self.device
        }
        defer { room.remove() }
        let before = try room.state

        let workspace = try startLog(in: room, at: Self.start.addingTimeInterval(10))

        #expect(!workspace.startsFromSavedState)
        #expect(workspace.roomLog?.deviceID == Self.device)
        #expect(Set(workspace.roomState.tasks) == Set(before.tasks))
        #expect(workspace.roomState.canonicalTimer?.id == Self.timerID)
        #expect(workspace.roomState.canonicalTimer?.status == .running)
        let peer = try LogRoom("device-room-b001")
        defer { peer.remove() }
        #expect(try peer.pull(from: room, at: Self.start.addingTimeInterval(20))?.tasks.count == 2)
    }

    @Test func ownSessionThatRanOutWhileTheAppWasClosedStaysOpen() throws {
        let room = try olderRoom {
            $0.canonicalTimer = Self.runningTimer(startedBy: Self.device)
            $0.localTimerOwners[Self.timerID] = Self.device
        }
        defer { room.remove() }

        let shown = try startLog(in: room, at: Self.start.addingTimeInterval(300)).roomState

        #expect(shown.canonicalTimer?.id == Self.timerID)
        #expect(shown.canonicalTimer?.status == .running)
        #expect(shown.history.isEmpty)
    }

    @Test func sessionOfAnotherDeviceThatRanOutIsFinished() throws {
        let room = try olderRoom { $0.canonicalTimer = Self.runningTimer(startedBy: "device-room-b001") }
        defer { room.remove() }

        let shown = try startLog(in: room, at: Self.start.addingTimeInterval(300)).roomState

        #expect(shown.canonicalTimer?.status != .running)
        #expect(shown.history.map(\.timerId) == [Self.timerID])
    }

    /// The state of a room whose join never finished is still a copy of the
    /// workspace of this device. Peers must never get it.
    @Test func unfinishedJoinStartsEmpty() throws {
        let room = try olderRoom { $0.tasks = [try #require(FocusTask(title: "Private"))] }
        defer { room.remove() }
        var workspace = try room.store.openRoom(room.roomID)
        workspace.startsFromSavedState = false
        #expect(!workspace.hasSharedState)

        try workspace.startLog(core: room.core, now: Self.start.addingTimeInterval(10))

        #expect(workspace.hasSharedState)
        #expect(workspace.roomLog?.snapshotJSON == nil)
        #expect(workspace.roomState.tasks.isEmpty)
    }

    @Test func logStartsWithTheMarksAndPlansOfItsTasks() throws {
        let task = try #require(FocusTask(title: "Planned"))
        let taskID = task.id.uuidString.lowercased(), other = UUID().uuidString.lowercased()
        let room = try olderRoom { $0.tasks = [task] }
        defer { room.remove() }
        let editID = "10000000-0000-4000-8000-000000000001"
        var workspace = try room.store.openRoom(room.roomID)

        try workspace.startLog(
            completions: [
                TaskCompletionEdit(taskId: task.id, done: true, editId: UUID(), updatedAtMs: Self.startMs),
                TaskCompletionEdit(taskId: UUID(), done: true, editId: UUID(), updatedAtMs: Self.startMs)
            ],
            plans: [
                Self.plan(taskID, estimate: 5, editID: editID, atMs: Self.startMs),
                Self.plan(other, estimate: 2, editID: editID, atMs: Self.startMs)
            ],
            core: room.core, now: Self.start.addingTimeInterval(10)
        )

        let board = try self.board(in: workspace.roomState, room: room)
        #expect(board.taskPlans?.map(\.estimate) == [5])
        #expect(board.taskCompletions?.map(\.taskId) == [task.id])
    }

    // MARK: - Edits of this device

    @Test func editIsRecordedOnceInTheStoredLogEvenFromAnOldState() throws {
        let room = try LogRoom(Self.device), peer = try LogRoom("device-room-b001")
        defer { room.remove(); peer.remove() }
        var old = try room.state
        try peer.record(upsertTask("From B"), at: Self.start)
        try room.pull(from: peer, at: Self.start)
        old.pendingTaskOperations = [try Self.upsert("From A")]

        let shown = try room.store.captureLocalOperations(from: old)
        let again = try room.store.captureLocalOperations(from: old)

        #expect(Set(shown.tasks.map(\.title)) == ["From A", "From B"])
        #expect(shown.pendingTaskOperations.isEmpty)
        #expect(try again.eventLogState?.eventIDs() == shown.eventLogState?.eventIDs())
        #expect(again.eventLogState?.nextOriginSeq == shown.eventLogState?.nextOriginSeq)
        #expect(try peer.pull(from: room, at: Self.start)?.tasks.count == 2)
    }

    @Test func refusedEditStoresNothing() throws {
        let room = try LogRoom(Self.device)
        defer { room.remove() }
        let before = try room.state
        #expect(throws: (any Error).self) {
            try room.store.recordInOpenRoom([
                (nil, upsertTask("Lost")),
                (nil, ["type": "timer.pause", "timerId": Self.timerID, "observedElapsedMs": 0])
            ])
        }
        #expect(try room.state == before)
    }

    @Test func planEditBecomesAnEvent() throws {
        let room = try LogRoom(Self.device)
        defer { room.remove() }
        let operation = try Self.upsert("Planned")
        _ = try room.store.recordInOpenRoom([(operation.id, upsertTask("Planned"))])
        let editID = "10000000-0000-4000-8000-000000000001"

        try room.store.captureTaskPlanEdits(
            [Self.plan(operation.taskId, estimate: 4, editID: editID, atMs: Self.startMs)]
        )

        let state = try room.state
        #expect(try board(in: state, room: room).taskPlans?.map(\.estimate) == [4])
        #expect(try state.eventLogState?.eventIDs() == [operation.id, editID])
    }

    @Test func legacyTasksAreRecordedBeforeTheirReceiptCounts() throws {
        let room = try LogRoom(Self.device)
        defer { room.remove() }
        let operation = try Self.upsert("Old task")
        let task = try #require(FocusTask(title: "Old task"))
        let source = try JSONEncoder.api.encode(LocalTaskState(tasks: [task], selectedTaskID: nil, assignments: [:]))
        var state = try room.state
        state.pendingTaskOperations = [operation]
        state.irohLegacyTaskMigration = IrohLegacyTaskMigration(roomID: room.roomID, source: source, state: state)
        var unrecorded = state
        unrecorded.pendingTaskOperations = []
        #expect(throws: IrohProtocolError.self) { try room.store.captureLocalOperations(from: unrecorded) }

        let shown = try room.store.captureLocalOperations(from: state)

        #expect(shown.tasks.map(\.title) == ["Old task"])
        #expect(try room.store.committedLegacyTaskMigration(source: source) == state.irohLegacyTaskMigration)
    }

    @Test func editAfterANewInstallIdentityIsWrittenUnderIt() throws {
        let room = try LogRoom(Self.device)
        defer { room.remove() }
        var state = try room.state
        state.pendingTaskOperations = [try Self.upsert("Before")]
        state = try room.store.captureLocalOperations(from: state)
        #expect(try DeviceInstallIdentity.reconcileBackupRestore(
            state: &state, coreCall: EventLogRuntime.makeCoreCall(room.core), installDeviceID: "device-room-new1"
        ))
        state.pendingTaskOperations = [try Self.upsert("After", sequence: 2)]

        let shown = try room.store.captureLocalOperations(from: state)

        #expect(shown.deviceId == "device-room-new1")
        #expect(shown.eventLogState?.deviceID == "device-room-new1")
        #expect(Set(shown.tasks.map(\.title)) == ["Before", "After"])
        #expect(shown.eventLogState?.pendingEventsJSON.contains("device-room-new1") == true)
    }

    @Test func historyKeepsTheNameOfADeletedTask() throws {
        let room = try LogRoom(Self.device)
        defer { room.remove() }
        let task = try #require(FocusTask(title: "Gone"))
        var state = try room.state
        state.pendingTaskOperations = [try Self.upsert("Gone")]
        state = try room.store.captureLocalOperations(from: state)
        state.pendingTaskOperations = [TaskOperation(
            id: UUID().uuidString.lowercased(), taskId: task.id.uuidString.lowercased(), type: .delete,
            title: nil, occurredAt: Self.start, hlcWallMs: Self.startMs, hlcCounter: 2
        )]

        let shown = try room.store.captureLocalOperations(from: state)

        #expect(shown.tasks.isEmpty)
        #expect(shown.knownTasks.map(\.title) == ["Gone"])
    }

    @Test @MainActor
    func signingOutKeepsTheLogOfTheOpenRoom() throws {
        let room = try LogRoom(Self.device)
        defer { room.remove() }
        let lifecycle = AccountLifecycleController(
            api: APIClient(), googleIdentityProvider: RecordingGoogleIdentityProvider()
        )
        let state = try room.state

        let signedOut = lifecycle.signedOutStorageTransition(
            state: state, replicationMode: .iroh, preservesBootstrapResolution: false, activeReturnState: .fresh()
        ).state

        #expect(signedOut.eventLogState == state.eventLogState)
        var account = state
        account.eventLogState?.ownerID = "user-1"
        #expect(lifecycle.signedOutStorageTransition(
            state: account, replicationMode: .iroh, preservesBootstrapResolution: false, activeReturnState: .fresh()
        ).state.eventLogState == nil)
    }

    // MARK: - Opening a room that has a log

    @Test func roomWithALogCanBeLeftAndOpenedAgain() throws {
        let room = try LogRoom(Self.device)
        defer { room.remove() }
        _ = try room.store.recordInOpenRoom([(nil, upsertTask("Kept"))])
        var account = PersistedTimerState.fresh()
        account.deviceId = "device-account-1"
        _ = try room.store.captureAndSuspendActiveRoom(from: room.state)

        let opened = try room.store.activateExistingRoom(roomID: room.roomID, returnState: account)

        #expect(opened.tasks.map(\.title) == ["Kept"])
        #expect(opened.deviceId == Self.device)
        _ = try room.store.captureAndSuspendActiveRoom(from: opened)
        #expect(try room.store.activateJoinedRoom(roomID: room.roomID, returnState: account).tasks == opened.tasks)
    }

    private func board(in state: PersistedTimerState, room: LogRoom) throws -> EventLogReduceProjection {
        try #require(try EventLogRuntime.reduceBoardProjection(
            state: state, coreCall: EventLogRuntime.makeCoreCall(room.core), nowMs: Self.startMs
        ))
    }
}

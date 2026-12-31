import Foundation
import Testing
@testable import Pomodorough

/// How a room moves from its old records to the event log, and how the edits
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

    /// An open room that still has the old records, with `edit` published in it.
    private func recordRoom(_ edit: (inout PersistedTimerState) throws -> Void) throws -> LogRoom {
        let room = try LogRoom(Self.device, hasLog: false)
        var state = try room.state
        try edit(&state)
        _ = try room.store.captureLocalOperations(from: state)
        return room
    }

    private func startLog(in room: LogRoom, at date: Date) throws -> IrohRoomWorkspace {
        try room.store.changeOpenRoom(room.roomID) { workspace in
            try workspace.startLog(core: room.core, now: date)
            return .durable
        }
        return try room.store.openRoom(room.roomID)
    }

    // MARK: - From records to the log

    @Test func logShowsWhatTheRecordsShowedAndReplacesThem() throws {
        let room = try recordRoom {
            $0.pendingTaskOperations = [try Self.upsert("Write"), try Self.upsert("Read", sequence: 2)]
            $0.pendingCommands = [Self.startCommand()]
            $0.localTimerOwners[Self.timerID] = Self.device
        }
        defer { room.remove() }
        let before = try room.state

        let workspace = try startLog(in: room, at: Self.start.addingTimeInterval(10))

        #expect(workspace.records.isEmpty)
        #expect(workspace.roomLog?.deviceID == Self.device)
        #expect(Set(workspace.roomState.tasks.map(\.title)) == ["Write", "Read"])
        #expect(workspace.roomState.tasks.map(\.id) == before.tasks.map(\.id))
        #expect(workspace.roomState.canonicalTimer?.id == Self.timerID)
        #expect(workspace.roomState.canonicalTimer?.status == .running)
        let peer = try LogRoom("device-room-b001")
        defer { peer.remove() }
        #expect(try peer.pull(from: room, at: Self.start.addingTimeInterval(20))?.tasks.count == 2)
    }

    @Test func ownSessionThatRanOutWhileTheAppWasClosedStaysOpen() throws {
        let room = try recordRoom {
            $0.pendingCommands = [Self.startCommand()]
            $0.localTimerOwners[Self.timerID] = Self.device
        }
        defer { room.remove() }

        let shown = try startLog(in: room, at: Self.start.addingTimeInterval(300)).roomState

        #expect(shown.canonicalTimer?.id == Self.timerID)
        #expect(shown.canonicalTimer?.status == .running)
        #expect(shown.history.isEmpty)
    }

    @Test func sessionOfAnotherDeviceThatRanOutIsFinished() throws {
        let room = try recordRoom { _ in }
        defer { room.remove() }
        _ = try room.store.insertRemoteRecords([
            IrohOperationRecord(domain: .timer, deviceId: "device-room-b001", payload: .timer(Self.startCommand()))
        ], roomID: room.roomID, now: Self.start)

        let shown = try startLog(in: room, at: Self.start.addingTimeInterval(300)).roomState

        #expect(shown.canonicalTimer?.status != .running)
        #expect(shown.history.map(\.timerId) == [Self.timerID])
    }

    @Test func conflictedRoomKeepsWhatItShowedLast() throws {
        let room = try recordRoom { $0.pendingTaskOperations = [try Self.upsert("Kept")] }
        defer { room.remove() }
        var workspace = try room.store.openRoom(room.roomID)
        workspace.conflict = IrohConflictEvidence(
            domain: .task, id: "operation", localDigest: "a", receivedDigest: "b", detectedAt: Self.start
        )

        try workspace.startLog(core: room.core, now: Self.start.addingTimeInterval(10))

        #expect(workspace.conflict == nil)
        #expect(workspace.roomLog != nil)
        #expect(workspace.roomState.tasks.map(\.title) == ["Kept"])
    }

    /// The state of a room whose join never finished is still a copy of the
    /// workspace of this device. Peers must never get it.
    @Test func conflictedJoinWithoutGenesisStartsEmpty() throws {
        let room = try recordRoom { $0.pendingTaskOperations = [try Self.upsert("Private")] }
        defer { room.remove() }
        var workspace = try room.store.openRoom(room.roomID)
        workspace.records = []
        workspace.conflict = IrohConflictEvidence(
            domain: .task, id: "operation", localDigest: "a", receivedDigest: "b", detectedAt: Self.start
        )
        #expect(workspace.roomState.tasks.map(\.title) == ["Private"])

        try workspace.startLog(core: room.core, now: Self.start.addingTimeInterval(10))

        #expect(workspace.conflict == nil)
        #expect(workspace.roomLog?.snapshotJSON == nil)
        #expect(workspace.roomState.tasks.isEmpty)
    }

    @Test func roomWithoutRecordsStartsEmpty() throws {
        let room = try recordRoom { _ in }
        defer { room.remove() }
        var workspace = try room.store.openRoom(room.roomID)
        workspace.records = []
        #expect(!workspace.hasSharedState)

        try workspace.startLog(core: room.core, now: Self.start)

        #expect(workspace.hasSharedState)
        #expect(workspace.roomLog?.snapshotJSON == nil)
        #expect(workspace.roomState.tasks.isEmpty)
    }

    @Test func logKeepsTheLatestPlanOfEachTask() throws {
        let operation = try Self.upsert("Planned")
        let room = try recordRoom { $0.pendingTaskOperations = [operation] }
        defer { room.remove() }
        let first = "10000000-0000-4000-8000-000000000001", second = "20000000-0000-4000-8000-000000000002"
        try room.store.captureTaskPlanEdits([
            Self.plan(operation.taskId, estimate: 5, editID: second, atMs: Self.startMs),
            Self.plan(operation.taskId, estimate: 2, editID: first, atMs: Self.startMs),
            Self.plan(operation.taskId, estimate: 3, editID: first.replacingOccurrences(of: "1", with: "9"),
                      atMs: Self.startMs - 1)
        ], deviceID: Self.device)

        let state = try startLog(in: room, at: Self.start.addingTimeInterval(10)).roomState

        #expect(try plans(in: state, room: room).map(\.estimate) == [5])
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
        #expect(try room.store.openRoom(room.roomID).records.count == 1)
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
            [Self.plan(operation.taskId, estimate: 4, editID: editID, atMs: Self.startMs)], deviceID: Self.device
        )

        let state = try room.state
        #expect(try plans(in: state, room: room).map(\.estimate) == [4])
        #expect(try state.eventLogState?.eventIDs() == [operation.id, editID])
        #expect(room.store.taskPlanOperations(roomID: room.roomID).isEmpty)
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
        try room.store.changeOpenRoom(room.roomID) { $0.records = []; return .durable }
        var account = PersistedTimerState.fresh()
        account.deviceId = "device-account-1"
        _ = try room.store.captureAndSuspendActiveRoom(from: room.state)
        try room.store.discardUnconflictedInactiveRoom(roomID: room.roomID)

        let opened = try room.store.activateExistingRoom(roomID: room.roomID, returnState: account)

        #expect(opened.tasks.map(\.title) == ["Kept"])
        #expect(opened.deviceId == Self.device)
        _ = try room.store.captureAndSuspendActiveRoom(from: opened)
        #expect(try room.store.activateJoinedRoom(roomID: room.roomID, returnState: account).tasks == opened.tasks)
    }

    private func plans(in state: PersistedTimerState, room: LogRoom) throws -> [TaskPlan] {
        try EventLogRuntime.reduceBoardProjection(
            state: state, coreCall: EventLogRuntime.makeCoreCall(room.core), nowMs: Self.startMs
        )?.taskPlans ?? []
    }
}

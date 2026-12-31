import Foundation
import Testing
@testable import Pomodorough

private actor BoardRoomService: RoomReplicationServing {
    let handlers: RoomReplicationController.ServiceHandlers

    init(_ handlers: RoomReplicationController.ServiceHandlers) { self.handlers = handlers }

    func start(_ context: IrohServiceContext) async throws -> String { "endpoint-ticket" }
    func stop() async {}
    func currentEndpointTicket() async throws -> String { "endpoint-ticket" }
    func syncNow() async {}
    func foregroundSync() async -> RoomSyncOutcome { .synchronizedWithPeer }
    func markConflict(roomID: String?) async {}
    func join(invite: IrohRoomInvite) async throws {}
}

private final class BoardClock: @unchecked Sendable {
    private let lock = NSLock()
    private var seconds: TimeInterval = 5

    var elapsed: TimeInterval { lock.withLock { seconds } }
    var now: Date { Date(timeIntervalSince1970: 1_780_000_000 + elapsed) }
    func advance(_ interval: TimeInterval) { lock.withLock { seconds += interval } }
}

/// The app with an open room on the event log, and a peer in the same room.
@MainActor
private final class BoardApp {
    let suite = "PomodoroughTests.RoomLogBoard.\(UUID().uuidString)"
    let defaults: UserDefaults
    let clock = BoardClock()
    let room: LogRoom
    let peer: LogRoom
    private(set) var service: BoardRoomService?

    init() throws {
        let clock = clock
        defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set(ReplicationMode.iroh.rawValue, forKey: "replication-mode-v1")
        room = try LogRoom("device-room-a001", now: { clock.now })
        peer = try LogRoom("device-room-b001", now: { clock.now })
    }

    func launch() -> AppModel {
        let clock = clock
        return AppModel(
            api: APIClient(session: TestFixtures.session(for: suite), keychain: StaticTokenStore()),
            defaults: defaults,
            roomStore: room.store,
            roomServiceFactory: { [unowned self] handlers in
                let service = BoardRoomService(handlers)
                self.service = service
                return service
            },
            alarmScheduler: RecordingAlarmScheduler(),
            completionScheduler: TimerCompletionScheduler(sleep: { _ in try await Task.sleep(for: .seconds(3_600)) }),
            googleIdentityProvider: RecordingGoogleIdentityProvider(),
            now: { clock.now },
            uptime: { clock.elapsed }
        )
    }

    /// What the replication service does after an exchange with the peer.
    func receive() async throws {
        clock.advance(1)
        let shown = try #require(try room.pull(from: peer, at: clock.now))
        try #require(service).handlers.projection(room.roomID, shown)
    }

    /// What the board of the peer shows after it took over the log of the app.
    func boardOfPeer() throws -> EventLogReduceProjection {
        let received = try #require(try peer.pull(from: room, at: clock.now))
        return try #require(try EventLogRuntime.reduceBoardProjection(
            state: received, coreCall: EventLogRuntime.makeCoreCall(peer.core), nowMs: 1_780_000_100_000
        ))
    }

    func cleanUp() {
        defaults.removePersistentDomain(forName: suite)
        room.remove()
        peer.remove()
    }
}

/// The task board, the day plan and the timer of an open room on the event log.
struct RoomLogBoardTests {
    @Test @MainActor
    func boardEditsReachThePeerAndSurviveARestart() async throws {
        let app = try BoardApp()
        defer { app.cleanUp() }
        let model = app.launch()
        #expect(await model.addTask("Write"))
        let task = try #require(model.tasks.first)
        app.clock.advance(1)
        model.setTaskBoardDone(true, id: task.id)
        app.clock.advance(1)
        #expect(model.setPlanEstimate(3, for: task.id))

        #expect(model.taskBoardDone == [task.id])
        #expect(model.dayPlanState.plans.map(\.estimate) == [3])
        #expect(!model.hasPendingDayPlanEdits)
        let board = try app.boardOfPeer()
        #expect(board.taskCompletions?.map(\.done) == [true])
        #expect(board.taskPlans?.map(\.estimate) == [3])
        app.defaults.removeObject(forKey: TaskBoardPlan.storageKey)
        app.defaults.removeObject(forKey: "taskBoardDone")

        let restarted = app.launch()

        #expect(restarted.taskBoardDone == [task.id])
        #expect(restarted.dayPlanState.plans.map(\.estimate) == [3])
    }

    @Test @MainActor
    func changesOfAPeerShowOnTheBoard() async throws {
        let app = try BoardApp()
        defer { app.cleanUp() }
        let model = app.launch()
        await model.syncIrohNow()
        let task = try #require(FocusTask(title: "Read"))
        let taskID = task.id.uuidString.lowercased()
        try app.peer.record(["type": "task.upsert", "taskId": taskID, "title": "Read"], at: app.clock.now)
        try app.peer.record(["type": "task.complete", "taskId": taskID, "done": true], at: app.clock.now)
        try app.peer.record(
            ["type": "task.plan", "taskId": taskID, "day": NSNull(), "rank": 0, "estimate": 2], at: app.clock.now
        )

        try await app.receive()

        #expect(model.tasks.map(\.title) == ["Read"])
        #expect(model.taskBoardDone == [task.id])
        #expect(model.dayPlanState.plans.map(\.estimate) == [2])
        app.clock.advance(1)
        model.setTaskBoardDone(false, id: task.id)
        #expect(model.taskBoardDone.isEmpty)
        #expect(try app.boardOfPeer().taskCompletions?.contains(where: \.done) != true)
    }

    @Test @MainActor
    func ownFocusThatRunsOutIsCompletedAndStartsItsBreak() async throws {
        let app = try BoardApp()
        defer { app.cleanUp() }
        try app.room.record(["type": "pref.autoStart", "enabled": true], at: app.clock.now)
        let model = app.launch()
        app.clock.advance(1)
        #expect(model.start(plannedDurationMs: 60_000))
        let focus = try #require(model.canonicalTimer)
        app.clock.advance(61)

        model.completeIrohTimerIfNeeded(focus, at: app.clock.now)

        #expect(model.history.map(\.timerId) == [focus.id])
        #expect(model.canonicalTimer?.phase == .shortBreak)
        #expect(model.canonicalTimer?.status == .running)
        let received = try #require(try app.peer.pull(from: app.room, at: app.clock.now))
        #expect(received.history.map(\.status) == ["completed"])
        #expect(received.canonicalTimer?.id == model.canonicalTimer?.id)
        #expect(received.canonicalTimer?.status == .running)
    }

    @Test @MainActor
    func planEditThatWasNotStoredIsRecordedAtLaunch() async throws {
        let app = try BoardApp()
        defer { app.cleanUp() }
        let model = app.launch()
        #expect(await model.addTask("Write"))
        let task = try #require(model.tasks.first)
        let edit = TaskPlan(
            taskId: task.id.uuidString.lowercased(), day: nil, rank: 0, estimate: 4,
            editId: UUID().uuidString.lowercased(), updatedAtMs: 1_780_000_006_000
        )
        model.dayPlanState.pendingEdits[edit.taskId] = edit
        model.saveDayPlanState()

        let restarted = app.launch()

        #expect(restarted.dayPlanState.plans.map(\.estimate) == [4])
        #expect(!restarted.hasPendingDayPlanEdits)
        #expect(try app.boardOfPeer().taskPlans?.map(\.estimate) == [4])
    }
}

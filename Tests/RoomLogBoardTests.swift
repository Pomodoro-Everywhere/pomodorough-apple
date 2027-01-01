import Foundation
import IrohLib
import Testing
#if os(iOS)
import WatchConnectivity
#endif
@testable import Pomodorough

private actor BoardRoomService: RoomReplicationServing {
    let handlers: RoomReplicationController.ServiceHandlers

    init(_ handlers: RoomReplicationController.ServiceHandlers) { self.handlers = handlers }

    func start(_ context: IrohServiceContext) async throws -> String { try Self.ticket() }
    func stop() async {}
    func currentEndpointTicket() async throws -> String { try Self.ticket() }
    func syncNow() async {}
    func foregroundSync() async -> RoomSyncOutcome { .synchronizedWithPeer }
    func join(invite: IrohRoomInvite) async throws {}

    private static func ticket() throws -> String {
        let id = try SecretKey.fromBytes(bytes: Data(repeating: 41, count: 32)).public()
        return try EndpointTicket.fromAddr(addr: EndpointAddr(id: id, relayUrl: nil, addresses: [])).description
    }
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
    let alarms = RecordingAlarmScheduler()
    let room: LogRoom
    let peer: LogRoom
    private(set) var service: BoardRoomService?

    /// `hasLog` false leaves the room the way an older version of the app stored it.
    init(hasLog: Bool = true) throws {
        let clock = clock
        defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set(ReplicationMode.iroh.rawValue, forKey: "replication-mode-v1")
        room = try LogRoom("device-room-a001", hasLog: hasLog, now: { clock.now })
        peer = try LogRoom("device-room-b001", now: { clock.now })
    }

    func launch(store: IrohRoomStore? = nil) -> AppModel {
        let clock = clock
        return AppModel(
            api: APIClient(session: TestFixtures.session(for: suite), keychain: StaticTokenStore()),
            defaults: defaults,
            roomStore: store ?? room.store,
            roomServiceFactory: { [weak self] handlers in
                let service = BoardRoomService(handlers)
                self?.service = service
                return service
            },
            alarmScheduler: alarms,
            completionScheduler: TimerCompletionScheduler(sleep: { _ in try await Task.sleep(for: .seconds(3_600)) }),
            googleIdentityProvider: RecordingGoogleIdentityProvider(),
            now: { clock.now },
            uptime: { clock.elapsed }
        )
    }

    /// The app with a focus of one minute, and automatic breaks on.
    func launchWithRunningFocus() throws -> (model: AppModel, focus: CanonicalTimer) {
        try room.record(["type": "pref.autoStart", "enabled": true], at: clock.now)
        let model = launch()
        clock.advance(1)
        #expect(model.start(plannedDurationMs: 60_000))
        return (model, try #require(model.canonicalTimer))
    }

    /// What this device recorded about sessions, oldest first.
    func timerActions() throws -> [[String: Any]] {
        try room.store.logActions(roomID: room.roomID).filter { ($0["type"] as? String)?.hasPrefix("timer.") == true }
    }

    /// Tasks and a running focus of this device, recorded by an older version.
    func captureOldRecords(task: FocusTask, others: [FocusTask] = [], focusMs: Int64) throws {
        let nowMs = Int64(clock.now.timeIntervalSince1970 * 1_000)
        let timerID = UUID().uuidString.lowercased()
        var state = try room.state
        state.pendingTaskOperations = ([task] + others).map { task in
            TaskOperation(
                id: UUID().uuidString.lowercased(), taskId: task.id.uuidString.lowercased(), type: .upsert,
                title: task.title, occurredAt: clock.now, hlcWallMs: nowMs, hlcCounter: 1
            )
        }
        state.pendingCommands = [TimerCommand(
            id: UUID().uuidString.lowercased(), deviceSequence: 1, timerId: timerID, taskId: nil, type: .start,
            phase: .focus, plannedDurationMs: focusMs, occurredAt: clock.now, hlcWallMs: nowMs, hlcCounter: 2,
            observedElapsedMs: 0
        )]
        state.pendingAutoStartOperations = [AutoStartOperation(
            id: UUID(), deviceId: state.deviceId, enabled: true, occurredAt: clock.now,
            hlcWallMs: nowMs, hlcCounter: 3
        )]
        state.localTimerOwners[timerID] = state.deviceId
        _ = try room.store.captureLocalOperations(from: state)
        try room.store.dropRoomLog(room.roomID)
    }

    /// A Done mark that an older version kept on this device only.
    func saveDoneMark(of task: FocusTask) throws {
        var plan = TaskBoardPlan()
        plan.setDone(true, id: task.id, at: Int64(clock.now.timeIntervalSince1970 * 1_000))
        defaults.set(try JSONEncoder().encode(plan), forKey: TaskBoardPlan.storageKey)
        clock.advance(1)
    }

    /// The older version kept an edit that a newer plan of the task had replaced.
    func saveReplacedPlanEdit(of task: FocusTask, editEstimate: Int, planEstimate: Int) throws {
        let nowMs = Int64(clock.now.timeIntervalSince1970 * 1_000)
        func plan(_ estimate: Int, at milliseconds: Int64) -> TaskPlan {
            TaskPlan(
                taskId: task.id.uuidString.lowercased(), day: nil, rank: 0, estimate: estimate,
                editId: UUID().uuidString.lowercased(), updatedAtMs: milliseconds
            )
        }
        var saved = DayPlanState()
        saved.adoptedLegacyBoard = true
        saved.plans = [plan(planEstimate, at: nowMs)]
        saved.pendingEdits[task.id.uuidString.lowercased()] = plan(editEstimate, at: nowMs - 10_000)
        defaults.set(try JSONEncoder().encode(saved), forKey: DayPlanState.storageKey)
        clock.advance(1)
    }

    /// The older version closed before it moved on from a break that ended.
    func finishBreakInOldRoom() throws {
        let end = clock.now
        try room.store.changeRoom(room.roomID) { room in
            room.roomState.canonicalTimer = CanonicalTimer(
                id: UUID().uuidString.lowercased(), taskId: nil, phase: .shortBreak, status: .completed,
                plannedDurationMs: 60_000, elapsedAtAnchorMs: 60_000, anchorAt: end, lastIntent: nil
            )
            room.roomState.settings.selectedPhase = .shortBreak
            room.roomState.hasExplicitPhaseSelection = false
            return .durable
        }
    }

    /// What the replication service does after an exchange with the peer.
    func receive() async throws {
        clock.advance(1)
        let shown = try #require(try room.pull(from: peer, at: clock.now))
        try #require(service).handlers.projection(room.roomID, shown)
    }

    /// Runs `action` while the file of the rooms cannot be written.
    func withBlockedRoomFile<Result>(_ action: () throws -> Result) throws -> Result {
        let original = try Data(contentsOf: room.fileURL)
        try FileManager.default.removeItem(at: room.fileURL)
        try FileManager.default.createDirectory(at: room.fileURL, withIntermediateDirectories: false)
        defer {
            try? FileManager.default.removeItem(at: room.fileURL)
            try? original.write(to: room.fileURL)
        }
        return try action()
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
    func ownFocusFinishedLateStartsItsBreakWhenItEnded() async throws {
        let app = try BoardApp()
        defer { app.cleanUp() }
        let (model, focus) = try app.launchWithRunningFocus()
        let focusEnd = focus.anchorAt.addingTimeInterval(60)
        app.clock.advance(60 + 120)

        model.completeIfNeeded(timerID: focus.id, at: app.clock.now)
        await model.waitForAlarmOperations()

        let automaticBreak = try #require(model.canonicalTimer)
        #expect(automaticBreak.phase == .shortBreak)
        #expect(automaticBreak.status == .running)
        #expect(abs(automaticBreak.anchorAt.timeIntervalSince(focusEnd) - 0.001) < 0.000_5)
        #expect(model.history.map(\.date) == [focusEnd])
        // The app removes the alarm of the focus too.
        let breakAlarms = app.alarms.operations.filter { $0 != .cancel(timerID: focus.id) }
        guard breakAlarms.count == 1,
              case .schedule(automaticBreak.id, .shortBreak, let duration) = breakAlarms.first else {
            Issue.record("the alarm operations are \(app.alarms.operations)")
            return
        }
        #expect(abs(duration - (300 - 120)) < 1)
        let actions = try app.timerActions()
        #expect(actions.map { $0["type"] as? String } == ["timer.start", "timer.finish", "timer.start"])
        #expect(actions.last?["afterTimerId"] as? String == focus.id)
    }

    @Test @MainActor
    func breakThatRanOutBeforeTheRoomWasReopenedIsOnlyRecorded() async throws {
        let app = try BoardApp()
        defer { app.cleanUp() }
        let (_, focus) = try app.launchWithRunningFocus()
        app.clock.advance(30 * 60)
        let reopened = app.launch()

        reopened.completeIfNeeded(timerID: focus.id, at: app.clock.now)
        await reopened.waitForAlarmOperations()

        #expect(!app.alarms.operations.contains { if case .schedule = $0 { true } else { false } })
        for model in [reopened, app.launch()] {
            #expect(model.canonicalTimer?.status != .running)
            #expect(model.selectedPhase == .focus)
            #expect(model.history.map(\.phase) == [.shortBreak, .focus])
            #expect(model.history.last?.date == focus.anchorAt.addingTimeInterval(60))
        }
        #expect(try app.timerActions().count == 3)
    }

    @Test @MainActor
    func oneBreakSurvivesWhenTwoDevicesEndTheSameFocus() async throws {
        let app = try BoardApp()
        defer { app.cleanUp() }
        let (model, focus) = try app.launchWithRunningFocus()
        await model.syncIrohNow()
        _ = try app.peer.pull(from: app.room, at: app.clock.now)
        app.clock.advance(60 + 30)
        try app.peer.record(["type": "timer.finish", "timerId": focus.id], at: app.clock.now)
        try app.peer.record([
            "type": "timer.start", "timerId": "timer-peer-break", "phase": "short_break",
            "plannedDurationMs": 300_000, "afterTimerId": focus.id
        ], at: app.clock.now)
        app.clock.advance(30)
        model.completeIfNeeded(timerID: focus.id, at: app.clock.now)

        try await app.receive()

        let shownByPeer = try #require(try app.peer.pull(from: app.room, at: app.clock.now))
        #expect(model.canonicalTimer?.status == .running)
        #expect(model.canonicalTimer?.phase == .shortBreak)
        #expect(shownByPeer.canonicalTimer?.id == model.canonicalTimer?.id)
        #expect(shownByPeer.canonicalTimer?.status == .running)
        #expect(model.history.filter { $0.status == "completed" }.map(\.timerId) == [focus.id])
        #expect(shownByPeer.history.filter { $0.status == "completed" }.map(\.timerId) == [focus.id])
    }

    @Test @MainActor
    func focusFinishedByHandIsLinkedToItsBreak() async throws {
        let app = try BoardApp()
        defer { app.cleanUp() }
        let (model, focus) = try app.launchWithRunningFocus()
        app.clock.advance(20)

        #expect(model.finish())

        let automaticBreak = try #require(model.canonicalTimer)
        #expect(automaticBreak.phase == .shortBreak)
        #expect(abs(automaticBreak.anchorAt.timeIntervalSince(app.clock.now)) < 1)
        #expect(try app.timerActions().last?["afterTimerId"] as? String == focus.id)
    }

    @Test @MainActor
    func marksOfATaskThatComesBackAreShownAgain() async throws {
        let app = try BoardApp()
        defer { app.cleanUp() }
        let model = app.launch()
        #expect(await model.addTask("Write"))
        let task = try #require(model.tasks.first)
        app.clock.advance(1)
        model.setTaskBoardDone(true, id: task.id)
        app.clock.advance(1)
        #expect(model.setPlanEstimate(3, for: task.id))
        app.clock.advance(1)
        #expect(model.deleteTask(id: task.id))
        #expect(model.taskBoardDone.isEmpty)
        app.clock.advance(1)

        #expect(await model.addTask("Write"))

        let board = try app.boardOfPeer()
        #expect(model.taskBoardDone.contains(task.id) == (board.taskCompletions?.contains(where: \.done) == true))
        #expect(model.dayPlanState.plans.compactMap(\.estimate) == (board.taskPlans ?? []).compactMap(\.estimate))
        #expect(model.taskBoardDone == [task.id])
    }

    @Test @MainActor
    func renamedTaskKeepsItsMarkAndPlan() async throws {
        let app = try BoardApp()
        defer { app.cleanUp() }
        let model = app.launch()
        #expect(await model.addTask("Write"))
        let task = try #require(model.tasks.first)
        app.clock.advance(1)
        model.setTaskBoardDone(true, id: task.id)
        app.clock.advance(1)
        #expect(model.setPlanEstimate(3, for: task.id))
        app.clock.advance(1)

        #expect(await model.renameTask(id: task.id, title: "Edit"))

        let renamed = try #require(FocusTask(title: "Edit"))
        #expect(model.tasks.map(\.title) == ["Edit"])
        #expect(model.taskBoardDone == [renamed.id])
        #expect(model.dayPlanState.plans.map(\.taskId) == [renamed.id.uuidString.lowercased()])
        #expect(try app.boardOfPeer().taskPlans?.map(\.estimate) == [3])
    }

    @Test @MainActor
    func pauseOfAPeerThatComesWithABoardEditStopsTheAlarm() async throws {
        let app = try BoardApp()
        defer { app.cleanUp() }
        let model = app.launch()
        #expect(await model.addTask("Write"))
        let task = try #require(model.tasks.first)
        app.clock.advance(1)
        #expect(model.start(plannedDurationMs: 60_000))
        let focus = try #require(model.canonicalTimer)
        _ = try app.peer.pull(from: app.room, at: app.clock.now)
        app.clock.advance(1)
        try app.peer.record(
            ["type": "timer.pause", "timerId": focus.id, "observedElapsedMs": 1_000], at: app.clock.now
        )
        // Stored, but not shown yet.
        _ = try app.room.pull(from: app.peer, at: app.clock.now)
        #expect(model.canonicalTimer?.status == .running)
        app.clock.advance(1)

        model.setTaskBoardDone(true, id: task.id)

        #expect(model.canonicalTimer?.status == .paused)
        await waitUntil { app.alarms.operations.last == .cancel(timerID: focus.id) }
    }

    @Test @MainActor
    func planEditThatCannotBeStoredYetStaysOnTheBoard() async throws {
        let app = try BoardApp()
        defer { app.cleanUp() }
        let first = app.launch()
        #expect(await first.addTask("Write"))
        let task = try #require(first.tasks.first)
        let edit = TaskPlan(
            taskId: task.id.uuidString.lowercased(), day: nil, rank: 0, estimate: 4,
            editId: UUID().uuidString.lowercased(), updatedAtMs: 1_780_000_006_000
        )
        first.dayPlanState.pendingEdits[edit.taskId] = edit
        first.saveDayPlanState()

        let model = try app.withBlockedRoomFile { app.launch() }

        #expect(model.dayPlanState.plans.map(\.estimate) == [4])
        #expect(model.hasPendingDayPlanEdits)
        app.clock.advance(5)
        model.setTaskBoardDone(true, id: task.id)
        #expect(model.taskBoardDone == [task.id])
        #expect(model.hasPendingDayPlanEdits)

        let restarted = app.launch()

        #expect(restarted.dayPlanState.plans.map(\.estimate) == [4])
        #expect(!restarted.hasPendingDayPlanEdits)
        #expect(try app.boardOfPeer().taskPlans?.map(\.estimate) == [4])
    }

    @Test @MainActor
    func planEditThatWasNotStoredFollowsARename() async throws {
        let app = try BoardApp()
        defer { app.cleanUp() }
        let first = app.launch()
        #expect(await first.addTask("Write"))
        let task = try #require(first.tasks.first)
        let edit = TaskPlan(
            taskId: task.id.uuidString.lowercased(), day: nil, rank: 0, estimate: 4,
            editId: UUID().uuidString.lowercased(), updatedAtMs: 1_780_000_006_000
        )
        first.dayPlanState.pendingEdits[edit.taskId] = edit
        first.saveDayPlanState()
        let model = try app.withBlockedRoomFile { app.launch() }
        #expect(model.hasPendingDayPlanEdits)
        app.clock.advance(20)

        #expect(await model.renameTask(id: task.id, title: "Edit"))

        #expect(model.tasks.map(\.title) == ["Edit"])
        #expect(model.dayPlanState.plans.map(\.estimate) == [4])
        #expect(!model.hasPendingDayPlanEdits)
        #expect(try app.boardOfPeer().taskPlans?.map(\.estimate) == [4])
    }

    @Test(arguments: [true, false]) @MainActor
    func renameWaitsOnlyForThePlanOfItsOwnTask(ownPlanIsPending: Bool) async throws {
        let app = try BoardApp()
        defer { app.cleanUp() }
        let model = app.launch()
        #expect(await model.addTask("Write"))
        let task = try #require(model.tasks.first)
        // Core refuses this estimate, so no pending edit can be stored.
        let refused = TaskPlan(
            taskId: UUID().uuidString.lowercased(), day: nil, rank: 0, estimate: 99,
            editId: UUID().uuidString.lowercased(), updatedAtMs: 1_780_000_006_000
        )
        model.dayPlanState.pendingEdits[refused.taskId] = refused
        if ownPlanIsPending {
            let edit = TaskPlan(
                taskId: task.id.uuidString.lowercased(), day: nil, rank: 0, estimate: 4,
                editId: UUID().uuidString.lowercased(), updatedAtMs: 1_780_000_006_000
            )
            model.dayPlanState.pendingEdits[edit.taskId] = edit
        }
        app.clock.advance(20)

        #expect(await model.renameTask(id: task.id, title: "Edit") != ownPlanIsPending)

        #expect(model.tasks.map(\.title) == [ownPlanIsPending ? "Write" : "Edit"])
        #expect((model.errorMessage != nil) == ownPlanIsPending)
        #expect((model.dayPlanState.pendingEdits[task.id.uuidString.lowercased()] != nil) == ownPlanIsPending)
    }

    @Test @MainActor
    func newerPlanInTheLogReplacesAnEditThatWasNotStored() async throws {
        let app = try BoardApp()
        defer { app.cleanUp() }
        let model = app.launch()
        #expect(await model.addTask("Write"))
        let task = try #require(model.tasks.first)
        app.clock.advance(10)
        #expect(model.setPlanEstimate(2, for: task.id))
        let edit = TaskPlan(
            taskId: task.id.uuidString.lowercased(), day: nil, rank: 0, estimate: 4,
            editId: UUID().uuidString.lowercased(), updatedAtMs: 1_780_000_006_000
        )
        model.dayPlanState.pendingEdits[edit.taskId] = edit
        model.saveDayPlanState()

        let restarted = app.launch()

        #expect(restarted.dayPlanState.plans.map(\.estimate) == [2])
        #expect(!restarted.hasPendingDayPlanEdits)
        #expect(try app.boardOfPeer().taskPlans?.map(\.estimate) == [2])
    }

    #if os(iOS)
    @Test @MainActor
    func watchLeavesOutATaskThatAPeerMarkedDone() async throws {
        let app = try BoardApp()
        defer { app.cleanUp() }
        let model = app.launch()
        await model.syncIrohNow()
        for title in ["Read", "Write"] {
            let id = try #require(FocusTask(title: title)).id.uuidString.lowercased()
            try app.peer.record(["type": "task.upsert", "taskId": id, "title": title], at: app.clock.now)
        }
        let done = try #require(FocusTask(title: "Read")).id.uuidString.lowercased()
        try app.peer.record(["type": "task.complete", "taskId": done, "done": true], at: app.clock.now)

        try await app.receive()

        var reply: [String: Any] = [:]
        model.watchSync.session(WCSession.default, didReceiveMessage: [WatchSyncKeys.requestSync: true]) { reply = $0 }
        let snapshot = try JSONDecoder().decode(
            WatchTimerSnapshot.self, from: try #require(reply[WatchSyncKeys.snapshot] as? Data)
        )
        #expect(snapshot.tasks.map(\.title) == ["Write"])
    }
    #endif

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

    // MARK: - A new room

    @Test @MainActor
    func newRoomKeepsTheMarksAndPlansOfTheWorkspace() async throws {
        let app = try BoardApp()
        defer { app.cleanUp() }
        _ = try app.room.store.captureAndSuspendActiveRoom(from: app.room.state)
        app.defaults.set(ReplicationMode.offline.rawValue, forKey: "replication-mode-v1")
        let model = app.launch()
        #expect(await model.addTask("Write"))
        let task = try #require(model.tasks.first)
        app.clock.advance(1)
        model.setTaskBoardDone(true, id: task.id)
        #expect(model.setPlanEstimate(3, for: task.id))
        app.clock.advance(1)

        #expect(await model.createIrohRoom(name: "Desk"))

        #expect(model.taskBoardDone == [task.id])
        #expect(model.dayPlanState.plans.map(\.estimate) == [3])
        let state = try #require(app.room.store.activeRoomState)
        let shared = try #require(try EventLogRuntime.reduceBoardProjection(
            state: state,
            coreCall: EventLogRuntime.makeCoreCall(app.room.core), nowMs: 1_780_000_100_000
        ))
        #expect(shared.taskCompletions?.map(\.taskId) == [task.id])
        #expect(shared.taskCompletions?.map(\.done) == [true])
        #expect(app.launch().taskBoardDone == [task.id])
    }

    /// A room created while another one is open is not a way back into that other room.
    @Test @MainActor
    func leavingARoomCreatedInsideAnotherOneShowsTheWorkspaceOfThisDevice() async throws {
        let app = try BoardApp()
        defer { app.cleanUp() }
        _ = try app.room.store.captureAndSuspendActiveRoom(from: app.room.state)
        app.defaults.set(ReplicationMode.offline.rawValue, forKey: "replication-mode-v1")
        let model = app.launch()
        #expect(await model.addTask("Mine"))
        #expect(await model.createIrohRoom(name: "First"))
        let own = try #require(app.room.store.activeReturnState)
        #expect(own.pendingTaskOperations.count == 1)
        app.clock.advance(1)
        #expect(await model.addTask("Shared"))
        #expect(model.selectPhase(.shortBreak, from: .timerControls))

        #expect(await model.createIrohRoom(name: "Second"))

        #expect(model.selectedPhase == .shortBreak)
        #expect(Set(model.tasks.map(\.title)) == ["Mine", "Shared"])
        #expect(app.room.store.activeReturnState == own)
        model.requestIrohRoomLeave()
        await model.confirmIrohRoomLeave()?.value
        #expect(model.replicationMode == .offline)
        #expect(model.tasks.map(\.title) == ["Mine"])
        #expect(model.selectedPhase == .focus)
    }

    /// A launch that cannot read the room shows the workspace of this device and leaves the room open in the store.
    @Test @MainActor
    func aRoomCreatedAfterAnUnreadableOneReturnsToTheLatestWorkspaceOfThisDevice() async throws {
        let app = try BoardApp()
        defer { app.cleanUp() }
        let unreadable = IrohRoomStore(fileURL: app.room.fileURL, secretStore: MemoryIrohRoomSecretStore())
        #expect(app.launch(store: unreadable).replicationMode == .offline)
        let model = app.launch()
        #expect(model.replicationMode == .offline)
        #expect(app.room.store.activeRoomID == app.room.roomID)
        #expect(await model.addTask("Mine"))

        #expect(await model.createIrohRoom(name: "Second"))

        model.requestIrohRoomLeave()
        await model.confirmIrohRoomLeave()?.value
        #expect(model.replicationMode == .offline)
        #expect(model.tasks.map(\.title) == ["Mine"])
    }

    @Test @MainActor
    func openingTheRoomThatCouldNotBeReadReturnsToTheLatestWorkspaceOfThisDevice() async throws {
        let app = try BoardApp()
        defer { app.cleanUp() }
        let unreadable = IrohRoomStore(fileURL: app.room.fileURL, secretStore: MemoryIrohRoomSecretStore())
        #expect(app.launch(store: unreadable).replicationMode == .offline)
        let model = app.launch()
        #expect(await model.addTask("Mine"))

        await model.setReplicationMode(.iroh)

        #expect(model.replicationMode == .iroh)
        #expect(!model.tasks.map(\.title).contains("Mine"))
        model.requestIrohRoomLeave()
        await model.confirmIrohRoomLeave()?.value
        #expect(model.replicationMode == .offline)
        #expect(model.tasks.map(\.title) == ["Mine"])
    }

    @Test
    func markOfAMigratedTaskIsRecordedOnceWhenTheRoomCloses() throws {
        let room = try LogRoom("device-room-a001")
        defer { room.remove() }
        try room.record(upsertTask("Write"), at: Date(timeIntervalSince1970: 1_780_000_000))
        let state = try room.state
        let task = try #require(state.tasks.first), elsewhere = UUID()
        room.store.legacyDoneTasks = [task.id, elsewhere]

        _ = try room.store.captureAndSuspendActiveRoom(from: state)

        #expect(room.store.legacyDoneTasks == [elsewhere])
        _ = try room.store.activateExistingRoom(roomID: room.roomID, returnState: state)
        #expect(try room.store.logActions(roomID: room.roomID).filter {
            $0["type"] as? String == "task.complete"
        }.count == 1)
    }

    // MARK: - A room from an older version of the app

    @Test @MainActor
    func marksWaitForTheLogOfAnOlderRoomThatCouldNotStart() async throws {
        let app = try BoardApp(hasLog: false)
        defer { app.cleanUp() }
        let task = try #require(FocusTask(title: "Write"))
        try app.captureOldRecords(task: task, focusMs: 60_000)
        app.clock.advance(100)
        try app.saveDoneMark(of: task)
        let model = try app.withBlockedRoomFile { app.launch() }
        #expect(!app.room.store.hasOpenRoomLog(app.room.roomID))

        #expect(await model.addTask("Read"))

        #expect(app.room.store.hasOpenRoomLog(app.room.roomID))
        let shared = try app.boardOfPeer()
        #expect(Set(shared.tasks.map(\.title)) == ["Write", "Read"])
        #expect(shared.taskCompletions?.filter(\.done).map(\.taskId) == [task.id])
    }

    @Test @MainActor
    func markClearedAfterTheLogCouldNotStartStaysCleared() async throws {
        let app = try BoardApp(hasLog: false)
        defer { app.cleanUp() }
        let task = try #require(FocusTask(title: "Write"))
        try app.captureOldRecords(task: task, focusMs: 60_000)
        app.clock.advance(100)
        try app.saveDoneMark(of: task)
        let model = try app.withBlockedRoomFile {
            let model = app.launch()
            app.clock.advance(1)
            model.setTaskBoardDone(false, id: task.id)
            return model
        }
        #expect(!app.room.store.hasOpenRoomLog(app.room.roomID))
        app.clock.advance(1)
        #expect(await model.addTask("Read"))

        #expect(app.room.store.hasOpenRoomLog(app.room.roomID))
        #expect(model.taskBoardDone.isEmpty)
        #expect(try app.boardOfPeer().taskCompletions?.filter(\.done).isEmpty ?? true)
    }

    @Test(arguments: [true, false]) @MainActor
    func boardEditStartsTheLogThatCouldNotStartAtLaunch(editsThePlan: Bool) throws {
        let app = try BoardApp(hasLog: false)
        defer { app.cleanUp() }
        let task = try #require(FocusTask(title: "Write"))
        try app.captureOldRecords(task: task, focusMs: 60_000)
        app.clock.advance(100)
        let model = try app.withBlockedRoomFile { app.launch() }
        #expect(!app.room.store.hasOpenRoomLog(app.room.roomID))
        app.clock.advance(1)

        if editsThePlan {
            #expect(model.setPlanEstimate(3, for: task.id))
        } else {
            model.setTaskBoardDone(true, id: task.id)
        }

        #expect(app.room.store.hasOpenRoomLog(app.room.roomID))
        #expect(!model.hasPendingDayPlanEdits)
        #expect(model.dayPlanState.plans.map(\.estimate) == (editsThePlan ? [3] : []))
        #expect(model.taskBoardDone == (editsThePlan ? [] : [task.id]))
        let shared = try app.boardOfPeer()
        #expect((shared.taskPlans ?? []).map(\.estimate) == (editsThePlan ? [3] : []))
        #expect((shared.taskCompletions ?? []).filter(\.done).map(\.taskId) == (editsThePlan ? [] : [task.id]))
    }

    @Test @MainActor
    func planEditThatStillCannotStartTheLogIsKeptForTheNextOne() throws {
        let app = try BoardApp(hasLog: false)
        defer { app.cleanUp() }
        let task = try #require(FocusTask(title: "Write"))
        try app.captureOldRecords(task: task, focusMs: 60_000)
        app.clock.advance(100)
        let model = try app.withBlockedRoomFile {
            let model = app.launch()
            app.clock.advance(1)
            #expect(model.setPlanEstimate(3, for: task.id))
            return model
        }
        #expect(model.hasPendingDayPlanEdits)
        #expect(model.dayPlanState.plans.map(\.estimate) == [3])
        app.clock.advance(1)

        model.setTaskBoardDone(true, id: task.id)

        #expect(!model.hasPendingDayPlanEdits)
        #expect(model.dayPlanState.plans.map(\.estimate) == [3])
        #expect(try app.boardOfPeer().taskPlans?.map(\.estimate) == [3])
    }

    @Test @MainActor
    func planEditThatStartsTheLogDoesNotBringBackAReplacedEdit() throws {
        let app = try BoardApp(hasLog: false)
        defer { app.cleanUp() }
        let replaced = try #require(FocusTask(title: "Write"))
        let edited = try #require(FocusTask(title: "Read"))
        try app.captureOldRecords(task: replaced, others: [edited], focusMs: 60_000)
        app.clock.advance(100)
        try app.saveReplacedPlanEdit(of: replaced, editEstimate: 3, planEstimate: 5)
        let model = try app.withBlockedRoomFile { app.launch() }
        #expect(model.hasPendingDayPlanEdits)
        app.clock.advance(1)

        #expect(model.setPlanEstimate(2, for: edited.id))

        let expected = [replaced.id.uuidString.lowercased(): 5, edited.id.uuidString.lowercased(): 2]
        func estimates(_ plans: [TaskPlan]) -> [String: Int?] {
            Dictionary(uniqueKeysWithValues: plans.map { ($0.taskId, $0.estimate) })
        }
        #expect(!model.hasPendingDayPlanEdits)
        #expect(estimates(model.dayPlanState.plans) == expected)
        #expect(estimates(try app.boardOfPeer().taskPlans ?? []) == expected)
    }

    @Test @MainActor
    func olderRoomWithAFinishedBreakKeepsTheMarksOfTheBoard() throws {
        let app = try BoardApp(hasLog: false)
        defer { app.cleanUp() }
        let task = try #require(FocusTask(title: "Write"))
        try app.captureOldRecords(task: task, focusMs: 60_000)
        app.clock.advance(100)
        try app.finishBreakInOldRoom()
        try app.saveDoneMark(of: task)

        let model = app.launch()

        #expect(model.selectedPhase == .focus)
        #expect(app.room.store.activeRoomState?.settings.selectedPhase == .focus)
        #expect(model.taskBoardDone == [task.id])
        #expect(try app.boardOfPeer().taskCompletions?.filter(\.done).map(\.taskId) == [task.id])
        #expect(app.launch().taskBoardDone == [task.id])
    }

    @Test @MainActor
    func openRoomWithOldRecordsStartsItsLogWithTheMarksOfTheBoard() async throws {
        let app = try BoardApp(hasLog: false)
        defer { app.cleanUp() }
        let task = try #require(FocusTask(title: "Write"))
        try app.captureOldRecords(task: task, focusMs: 60_000)
        // The mark is newer than the end of the focus that ran out meanwhile.
        app.clock.advance(100)
        try app.saveDoneMark(of: task)

        let model = app.launch()

        let room = try app.room.store.openRoom(app.room.roomID)
        #expect(room.roomLog != nil)
        #expect(model.tasks.map(\.title) == ["Write"])
        #expect(model.taskBoardDone == [task.id])
        #expect(try app.boardOfPeer().taskCompletions?.map(\.done) == [true])

        // The new log leaves the end to the app, which then owes the break.
        let focus = try #require(room.roomState.canonicalTimer)
        #expect(focus.status == .running)
        model.completeIfNeeded(timerID: focus.id, at: app.clock.now)
        #expect(model.history.map(\.status) == ["completed"])
        #expect(model.canonicalTimer?.phase == .shortBreak)
        #expect(model.canonicalTimer?.status == .running)
    }
}

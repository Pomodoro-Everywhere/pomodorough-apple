import Foundation
import os
import XCTest
@testable import Pomodorough

final class EventLogRuntimeTests: XCTestCase {
    private func coreCall(_ operation: String, _ inputJSON: String) throws -> String {
        try SharedCore.bundled().dispatchRawJSON(operation, inputJSON: inputJSON)
    }

    func testSSEEventLogHeadDecoderParsesHeadAndIgnoresOtherEvents() throws {
        var decoder = SSEEventLogHeadDecoder()
        let stream = [
            ": keepalive\r\n\r\n",
            "event: revision\ndata: {\"revision\":42}\n\n",
            "event: head\r\ndata: {\"logEpoch\":2,\"headSeq\":19}\r\n\r\n",
            "data: {\"logEpoch\":2,\"headSeq\":20}\n\n",
            "event: head\ndata: {\"logEpoch\":0,\"headSeq\":5}\n\n",
            "event: head\ndata: {\"logEpoch\":true,\"headSeq\":5}\n\n",
        ].joined()
        var hints: [EventLogHeadHint] = []
        for byte in stream.utf8 {
            if let hint = try decoder.consume(byte: byte) {
                hints.append(hint)
            }
        }
        XCTAssertEqual(hints, [
            EventLogHeadHint(logEpoch: 2, headSeq: 19),
            EventLogHeadHint(logEpoch: 2, headSeq: 20),
        ])
    }

    func testBeginAdoptionClearsEmptyClaimAndFailsClosedWhenDirty() throws {
        var dirty = PersistedTimerState.fresh()
        dirty.pendingDurationOperations.append(DurationOperation(
            id: "dur-1", phase: .focus, durationMs: 1_800_000,
            occurredAt: Date(timeIntervalSince1970: 1_750_000_000),
            hlcWallMs: 1_750_000_000_000, hlcCounter: 0
        ))
        XCTAssertThrowsError(try EventLogRuntime.beginAdoption(
            state: &dirty, cutoverRevision: 5, hasPendingBoardEdits: false
        ))
        XCTAssertNil(dirty.eventLogState)

        var dirtyBoard = PersistedTimerState.fresh()
        XCTAssertThrowsError(try EventLogRuntime.beginAdoption(
            state: &dirtyBoard, cutoverRevision: 5, hasPendingBoardEdits: true
        ))
        XCTAssertNil(dirtyBoard.eventLogState)

        var clean = PersistedTimerState.fresh()
        clean.outgoingSyncClaim = SyncRequest(
            deviceId: clean.deviceId,
            lastRevision: 7,
            commands: [],
            taskOperations: [],
            durationOperations: [],
            autoStartOperations: [],
            selectedTaskOperations: []
        )
        try EventLogRuntime.beginAdoption(
            state: &clean, cutoverRevision: 7, hasPendingBoardEdits: false
        )
        XCTAssertNil(clean.outgoingSyncClaim)
        XCTAssertEqual(clean.eventLogState?.active, false)
        XCTAssertEqual(clean.eventLogState?.cutoverRevision, 7)
    }

    func testPaginatedAdoptionProjectsAndRoundTripsPersistedState() throws {
        let taskID = FocusTask(title: "Ship Apple v2")!.id.uuidString.lowercased()
        var state = PersistedTimerState.fresh()
        try EventLogRuntime.beginAdoption(state: &state, cutoverRevision: 3, hasPendingBoardEdits: false)

        let built1 = try EventLogRuntime.buildSyncRequestData(state: state, coreCall: coreCall)
        XCTAssertEqual(built1.request["cutoverRevision"] as? Int64, 3)
        let page1: [String: Any] = [
            "logEpoch": 1,
            "baseSeq": 0,
            "headSeq": 2,
            "serverTimeMs": 1_750_000_000_000,
            "hasMore": true,
            "reset": false,
            "acks": [],
            "events": [[
                "id": "ev-1", "seq": 1, "deviceId": "peer-1", "originSeq": 1,
                "atMs": 1_750_000_000_000, "hlcCounter": 0,
                "action": ["type": "task.upsert", "taskId": taskID, "title": "Ship Apple v2"],
            ]],
        ]
        let out1 = try EventLogRuntime.applySyncResponse(
            try JSONSerialization.data(withJSONObject: page1),
            request: built1.request, state: &state, coreCall: coreCall
        )
        XCTAssertTrue(out1.hasMore)
        XCTAssertFalse(out1.activated)
        XCTAssertEqual(state.eventLogState?.active, false)

        let built2 = try EventLogRuntime.buildSyncRequestData(state: state, coreCall: coreCall)
        let page2: [String: Any] = [
            "logEpoch": 1,
            "baseSeq": 1,
            "headSeq": 2,
            "serverTimeMs": 1_750_000_005_000,
            "hasMore": false,
            "reset": false,
            "acks": [],
            "events": [[
                "id": "ev-2", "seq": 2, "deviceId": "peer-1", "originSeq": 2,
                "atMs": 1_750_000_005_000, "hlcCounter": 0,
                "action": ["type": "task.complete", "taskId": taskID, "done": true],
            ]],
        ]
        let out2 = try EventLogRuntime.applySyncResponse(
            try JSONSerialization.data(withJSONObject: page2),
            request: built2.request, state: &state, coreCall: coreCall
        )
        XCTAssertFalse(out2.hasMore)
        XCTAssertTrue(out2.activated)
        XCTAssertEqual(state.eventLogState?.active, true)
        XCTAssertEqual(state.tasks.map(\.title), ["Ship Apple v2"])
        XCTAssertEqual(out2.taskCompletions.count, 1)
        XCTAssertTrue(out2.taskCompletions[0].done)

        let encoded = try JSONEncoder().encode(state)
        let decoded = try JSONDecoder().decode(PersistedTimerState.self, from: encoded)
        XCTAssertEqual(decoded.eventLogState, state.eventLogState)
    }

    @MainActor
    func testWorkspaceMutationsBlockDuringCutoverAndRouteToEventLogWhenActive() throws {
        let session = TimerSessionController(sharedCoreProvider: { try SharedCore.bundled() })
        let controller = SynchronizedWorkspaceMutationController(
            timerSessionController: session,
            timerIDProvider: { "timer-apple-v2" }
        )
        let now = Date(timeIntervalSince1970: 1_750_000_100)
        var state = PersistedTimerState.fresh()
        try EventLogRuntime.beginAdoption(state: &state, cutoverRevision: 0, hasPendingBoardEdits: false)

        func makeSnapshot(_ s: PersistedTimerState, at date: Date) -> SynchronizedWorkspaceMutationController.Snapshot {
            .init(
                state: s,
                canonicalTimer: s.canonicalTimer,
                tasks: s.tasks,
                projectedAutoStartBreaks: s.autoStartBreaks,
                projectedSelectedTaskID: s.selectedTaskID,
                replicationMode: .centralized,
                localDate: date,
                trustedClockUptime: 100,
                isWorkspaceMutationBlocked: false,
                history: s.history
            )
        }

        // In-progress cutover must block mutations.
        XCTAssertThrowsError(try controller.plan(.setAutoStartBreaks(true), from: makeSnapshot(state, at: now)))

        // Activate v2.
        let req = try EventLogRuntime.buildSyncRequestData(state: state, coreCall: coreCall)
        let emptyPage: [String: Any] = [
            "logEpoch": 1, "baseSeq": 0, "headSeq": 0,
            "serverTimeMs": 1_750_000_100_000, "hasMore": false, "reset": false,
            "acks": [], "events": [],
        ]
        _ = try EventLogRuntime.applySyncResponse(
            try JSONSerialization.data(withJSONObject: emptyPage),
            request: req.request, state: &state, coreCall: coreCall
        )
        XCTAssertEqual(state.eventLogState?.active, true)

        // Task upsert -> rename -> autoStart -> start -> pause -> resume -> finish+autoBreak.
        let draft = try XCTUnwrap(FocusTask(title: "Draft v2"))
        state = try XCTUnwrap(controller.plan(.task(.upsert, draft), from: makeSnapshot(state, at: now))).state
        state = try XCTUnwrap(controller.plan(.renameTask(draft, "Focus v2"), from: makeSnapshot(state, at: now.addingTimeInterval(0.5)))).state
        let task = try XCTUnwrap(state.tasks.first(where: { $0.title == "Focus v2" }))
        state = try XCTUnwrap(controller.plan(.setAutoStartBreaks(true), from: makeSnapshot(state, at: now.addingTimeInterval(1)))).state
        state = try XCTUnwrap(controller.plan(.selectTask(task.id), from: makeSnapshot(state, at: now.addingTimeInterval(2)))).state
        state = try XCTUnwrap(controller.plan(.startTimer, from: makeSnapshot(state, at: now.addingTimeInterval(3)))).state
        XCTAssertEqual(state.canonicalTimer?.status, .running)
        state = try XCTUnwrap(controller.plan(.pauseTimer(at: now.addingTimeInterval(8)), from: makeSnapshot(state, at: now.addingTimeInterval(8)))).state
        XCTAssertEqual(state.canonicalTimer?.status, .paused)
        state = try XCTUnwrap(controller.plan(.resumeTimer(at: now.addingTimeInterval(10)), from: makeSnapshot(state, at: now.addingTimeInterval(10)))).state
        XCTAssertEqual(state.canonicalTimer?.status, .running)

        // Finish + centralized automatic break in one atomic transition.
        let finishDate = now.addingTimeInterval(1_510)
        let runningTimer = try XCTUnwrap(state.canonicalTimer)
        let finish = try session.prepareFinish(
            timer: runningTimer,
            completionDate: finishDate,
            occurredAt: finishDate,
            localDate: finishDate,
            state: state,
            replicationMode: .centralized,
            physicalNow: finishDate
        )
        let autoBreak = session.makeAutomaticBreak(phase: .shortBreak, state: finish.state, history: finish.state.history)
        let breakTransition = try session.prepareCentralizedAutomaticBreak(autoBreak, after: runningTimer, finish: finish)
        let prepared = SynchronizedWorkspaceMutationController.PreparedMutation(
            state: breakTransition.state,
            requirements: .init(timerCommandIDs: [finish.command.id, breakTransition.command.id])
        )
        state = try XCTUnwrap(controller.plan(.commit(prepared), from: makeSnapshot(state, at: finishDate))).state

        XCTAssertEqual(state.canonicalTimer?.phase, .shortBreak)
        XCTAssertEqual(state.canonicalTimer?.status, .running)
        XCTAssertTrue(state.pendingCommands.isEmpty)
        XCTAssertTrue(state.pendingTaskOperations.isEmpty)
        XCTAssertTrue(state.pendingAutoStartOperations.isEmpty)
        XCTAssertTrue(state.pendingSelectedTaskOperations.isEmpty)
        XCTAssertTrue(state.provisionalBreaks.isEmpty)

        // Record task.complete and task.plan via EventLogRuntime.recordActions.
        let boardProj = try EventLogRuntime.recordActions(
            [
                EventLogRuntime.taskCompletionAction(taskID: task.id, done: true),
                (nil, ["type": "task.plan", "taskId": task.id.uuidString.lowercased(), "day": "2026-12-29", "rank": 1000, "estimate": 2]),
            ],
            state: &state,
            coreCall: coreCall,
            nowMs: 1_750_002_000_000
        )
        var boardPlan = TaskBoardPlan()
        EventLogRuntime.applyTaskCompletions(boardProj.taskCompletions ?? [], liveTaskIDs: [task.id], to: &boardPlan)
        XCTAssertTrue(boardPlan.done.contains(task.id))
        var dayPlan = DayPlanState()
        EventLogRuntime.applyTaskPlans(boardProj.taskPlans ?? [], to: &dayPlan)
        XCTAssertEqual(dayPlan.plans.count, 1)
        XCTAssertEqual(dayPlan.plans[0].day, "2026-12-29")

        let pushReq = try EventLogRuntime.buildSyncRequestData(state: state, coreCall: coreCall).request
        let push = try XCTUnwrap(pushReq["push"] as? [[String: Any]])
        let types = push.compactMap { ($0["action"] as? [String: Any])?["type"] as? String }
        XCTAssertTrue(types.contains("task.rename"))
        XCTAssertTrue(types.contains("task.complete"))
        XCTAssertTrue(types.contains("task.plan"))
        let breakAction = try XCTUnwrap(push.compactMap { $0["action"] as? [String: Any] }.last(where: { $0["type"] as? String == "timer.start" }))
        XCTAssertEqual(breakAction["phase"] as? String, "short_break")
        XCTAssertEqual(breakAction["afterTimerId"] as? String, "timer-apple-v2")
    }

    @MainActor
    func testRoomReplicationControllerStreamsEventLogHeadsWhenActive() async {
        var operations: [RoomReplicationOperation] = []
        let stateBox = MainActorBox(RoomReplicationCentralizedState(
            sessionGeneration: 1,
            isSignedIn: true,
            isWorkspaceMutationBlocked: false,
            isSessionVerified: true,
            localRevision: 0,
            isSyncing: false,
            isTimerActive: false,
            isHistoryResolutionBlocking: false,
            eventLogActive: true,
            eventLogEpoch: 2,
            eventLogLastSeq: 10
        ))
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("EventLogRuntimeTests-\(UUID().uuidString).json")
        let roomStore = IrohRoomStore(fileURL: tempURL, secretStore: InMemoryRoomSecretStore())
        let controller = RoomReplicationController(
            mode: .centralized,
            dependencies: .init(
                roomStore: roomStore,
                retryDelay: .seconds(60),
                centralizedState: { stateBox.value },
                workspaceSnapshot: {
                    let s = PersistedTimerState.fresh()
                    return .init(state: s, seed: RoomLogSeed(
                        canonicalTimer: nil, history: [], tasks: [],
                        durationsMs: s.settings.durationsMs, autoStartBreaks: false,
                        selectedTaskId: nil
                    ))
                },
                revisionEvents: { AsyncThrowingStream { $0.finish() } },
                sleep: { _ in try await Task.sleep(for: .seconds(60)) },
                secureRandomBytes: { Data(repeating: 1, count: $0) },
                encodeInvite: { _, _, _, _ in "" },
                makeService: { _ in IrohReplicationService(store: roomStore, keyStore: InMemoryEndpointKeyStore(), network: .directOnly, statusHandler: { _ in }, projectionHandler: { _, _ in }) },
                eventLogHeadEvents: { AsyncThrowingStream { $0.finish() } }
            ),
            eventHandler: { _ in },
            operationHandler: { operations.append($0) }
        )

        // Stale head hint (same epoch, seq <= lastSeq) is ignored.
        await controller.receiveEventLogHeadHint(EventLogHeadHint(logEpoch: 2, headSeq: 10))
        XCTAssertTrue(operations.isEmpty)

        // Newer head hint triggers sync.
        await controller.receiveEventLogHeadHint(EventLogHeadHint(logEpoch: 2, headSeq: 11))
        XCTAssertEqual(operations, [.synchronize(force: true, showsActivity: true)])

        // While syncing, newer head hint coalesces follow-up instead of launching another sync.
        stateBox.value.isSyncing = true
        await controller.receiveEventLogHeadHint(EventLogHeadHint(logEpoch: 3, headSeq: 1))
        XCTAssertEqual(operations.count, 1)
        XCTAssertTrue(controller.consumeRevisionFollowUp())
        XCTAssertFalse(controller.consumeRevisionFollowUp())
    }

    @MainActor
    func testAppModelAdoptsSyncV2On409PullsPeerAndPushesLocalMutations() async throws {
        let scenario = "appmodel-v2-\(UUID().uuidString)"
        let suite = "EventLogAppModel-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            EventLogV2URLProtocol.remove(scenario)
            defaults.removePersistentDomain(forName: suite)
        }

        let peerTask = try XCTUnwrap(FocusTask(title: "Peer Draft"))
        let peerTaskID = peerTask.id.uuidString.lowercased()
        let baseMs: Int64 = 1_750_000_000_000
        let nowDate = Date(timeIntervalSince1970: 1_750_000_020)

        var seed = PersistedTimerState.fresh()
        seed.cachedUser = TestFixtures.user
        seed.revision = 4
        defaults.set(try JSONEncoder.api.encode(seed), forKey: PersistedStateLoader.storageKey)
        defaults.set(ReplicationMode.centralized.rawValue, forKey: "replication-mode-v1")

        var v2Calls: [[String: Any]] = []
        let peerEvents: [[String: Any]] = [
            [
                "id": UUID().uuidString.lowercased(), "seq": 1, "deviceId": "peer-mac", "originSeq": 1,
                "atMs": baseMs + 1_000, "hlcCounter": 0,
                "action": ["type": "task.upsert", "taskId": peerTaskID, "title": "Peer Draft"],
            ],
            [
                "id": UUID().uuidString.lowercased(), "seq": 2, "deviceId": "peer-mac", "originSeq": 2,
                "atMs": baseMs + 2_000, "hlcCounter": 0,
                "action": ["type": "task.complete", "taskId": peerTaskID, "done": true],
            ],
            [
                "id": UUID().uuidString.lowercased(), "seq": 3, "deviceId": "peer-mac", "originSeq": 3,
                "atMs": baseMs + 3_000, "hlcCounter": 0,
                "action": ["type": "task.plan", "taskId": peerTaskID, "day": "2026-12-29", "rank": 1000, "estimate": 2],
            ],
            [
                "id": UUID().uuidString.lowercased(), "seq": 4, "deviceId": "peer-mac", "originSeq": 4,
                "atMs": baseMs + 5_000, "hlcCounter": 0,
                "action": [
                    "type": "timer.start", "timerId": "peer-timer-1", "phase": "focus",
                    "plannedDurationMs": 1_500_000, "taskId": peerTaskID,
                ],
            ],
        ]

        let session = EventLogV2URLProtocol.session(for: scenario) { request in
            let path = request.url?.path ?? ""
            if path == "/api/v1/me" {
                let body = Data("""
                {"user":{"id":"\(TestFixtures.user.id)","email":"\(TestFixtures.user.email)","name":"\(TestFixtures.user.name)","avatarUrl":"\(TestFixtures.user.avatarUrl)"},"csrfToken":"csrf"}
                """.utf8)
                return (200, body)
            }
            if path == "/api/v1/sync" {
                return (409, Data(#"{"error":"sync v2 required"}"#.utf8))
            }
            if path == "/api/v2/sync" {
                let rawBody = EventLogV2URLProtocol.bodyData(from: request)
                let reqObj = (try JSONSerialization.jsonObject(with: rawBody) as? [String: Any]) ?? [:]
                v2Calls.append(reqObj)
                if v2Calls.count == 1 {
                    let page: [String: Any] = [
                        "logEpoch": 1, "baseSeq": 0, "headSeq": 4,
                        "serverTimeMs": baseMs + 10_000, "hasMore": false, "reset": false,
                        "acks": [], "events": peerEvents,
                    ]
                    return (200, try JSONSerialization.data(withJSONObject: page))
                }
                let pushed = (reqObj["push"] as? [[String: Any]]) ?? []
                var seq: Int64 = 4
                var acks: [[String: Any]] = []
                var events: [[String: Any]] = []
                for var ev in pushed {
                    seq += 1
                    ev["seq"] = seq
                    events.append(ev)
                    acks.append(["id": ev["id"] as? String ?? "", "status": "accepted", "seq": seq])
                }
                let page: [String: Any] = [
                    "logEpoch": 1, "baseSeq": 4, "headSeq": seq,
                    "serverTimeMs": baseMs + 30_000, "hasMore": false, "reset": false,
                    "acks": acks, "events": events,
                ]
                return (200, try JSONSerialization.data(withJSONObject: page))
            }
            return (404, Data(#"{"error":"not found"}"#.utf8))
        }

        let uptimeLock = OSAllocatedUnfairLock<TimeInterval>(initialState: 100)
        let model = AppModel(
            api: APIClient(
                session: session,
                keychain: StaticTokenStore(),
                wallNow: { nowDate },
                uptime: { uptimeLock.withLock { $0 } }
            ),
            defaults: defaults,
            alarmScheduler: RecordingAlarmScheduler(),
            googleIdentityProvider: RecordingGoogleIdentityProvider(),
            now: { nowDate },
            uptime: { uptimeLock.withLock { $0 } }
        )
        await model.restore()
        _ = await model.sync(force: true)

        // Adoption succeeded on 409 and projected peer task, completion, plan, and running timer.
        XCTAssertTrue(model.hasEventLogState)
        XCTAssertEqual(v2Calls.first?["cutoverRevision"] as? Int64, 4)
        XCTAssertEqual(model.tasks.map(\.title), ["Peer Draft"])
        XCTAssertTrue(model.taskBoardDone.contains(peerTask.id))
        XCTAssertEqual(model.dayPlanState.plans.first?.day, "2026-12-29")
        XCTAssertEqual(model.activeTimer?.id, "peer-timer-1")
        XCTAssertEqual(model.activeTimer?.status, .running)

        // Act locally on peer-pulled timer and task: pause + rename (preserving done & dayPlan).
        model.pause()
        XCTAssertEqual(model.activeTimer?.status, .paused)
        uptimeLock.withLock { $0 += 1 }
        let renamed = await model.renameTask(id: peerTask.id, title: "Peer Shipped")
        XCTAssertTrue(renamed)
        let newTask = try XCTUnwrap(model.tasks.first(where: { $0.title == "Peer Shipped" }))
        XCTAssertTrue(model.taskBoardDone.contains(newTask.id))
        XCTAssertEqual(model.dayPlanState.plans.first?.taskId.lowercased(), newTask.id.uuidString.lowercased())

        // Toggle board done + unplan in active v2.
        model.setTaskBoardDone(false, id: newTask.id)
        XCTAssertFalse(model.taskBoardDone.contains(newTask.id))
        XCTAssertTrue(model.unplanTask(newTask.id))
        XCTAssertGreaterThan(model.pendingChangeCount, 0)

        // Push local v2 events and verify clean ack drain.
        _ = await model.sync(force: true)
        XCTAssertEqual(model.pendingChangeCount, 0)
        let pushedActions = v2Calls.dropFirst().flatMap { ($0["push"] as? [[String: Any]]) ?? [] }
            .compactMap { ($0["action"] as? [String: Any])?["type"] as? String }
        XCTAssertTrue(pushedActions.contains("timer.pause"))
        XCTAssertTrue(pushedActions.contains("task.rename"))
        XCTAssertTrue(pushedActions.contains("task.complete"))
        XCTAssertTrue(pushedActions.contains("task.plan"))
    }

    @MainActor
    func testActiveV2MultiPageHasMoreDrainsInSingleSync() async throws {
        let scenario = "appmodel-v2-pages-\(UUID().uuidString)"
        let suite = "EventLogPages-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            EventLogV2URLProtocol.remove(scenario)
            defaults.removePersistentDomain(forName: suite)
        }
        let task1 = try XCTUnwrap(FocusTask(title: "Page One"))
        let task2 = try XCTUnwrap(FocusTask(title: "Page Two"))
        let baseMs: Int64 = 1_750_000_000_000
        let nowDate = Date(timeIntervalSince1970: 1_750_000_020)

        var seed = PersistedTimerState.fresh()
        seed.cachedUser = TestFixtures.user
        seed.eventLogState = PersistedEventLogState(
            ownerID: TestFixtures.user.id, active: true, cutoverRevision: nil,
            deviceID: seed.deviceId, logEpoch: 1, lastSeq: 0, nextOriginSeq: 1,
            maxAtMs: 0, snapshotJSON: nil, syncedEventsJSON: "{}",
            pendingEventsJSON: "{}", peerCursorsJSON: "{}"
        )
        defaults.set(try JSONEncoder.api.encode(seed), forKey: PersistedStateLoader.storageKey)
        defaults.set(ReplicationMode.centralized.rawValue, forKey: "replication-mode-v1")

        var v2CallCount = 0
        let session = EventLogV2URLProtocol.session(for: scenario) { request in
            let path = request.url?.path ?? ""
            if path == "/api/v1/me" {
                let body = Data("""
                {"user":{"id":"\(TestFixtures.user.id)","email":"\(TestFixtures.user.email)","name":"\(TestFixtures.user.name)","avatarUrl":"\(TestFixtures.user.avatarUrl)"},"csrfToken":"csrf"}
                """.utf8)
                return (200, body)
            }
            if path == "/api/v2/sync" {
                v2CallCount += 1
                if v2CallCount == 1 {
                    let page: [String: Any] = [
                        "logEpoch": 1, "baseSeq": 0, "headSeq": 2,
                        "serverTimeMs": baseMs + 1_000, "hasMore": true, "reset": false,
                        "acks": [], "events": [[
                            "id": UUID().uuidString.lowercased(), "seq": 1, "deviceId": "peer",
                            "originSeq": 1, "atMs": baseMs + 1_000, "hlcCounter": 0,
                            "action": ["type": "task.upsert", "taskId": task1.id.uuidString.lowercased(), "title": "Page One"],
                        ]],
                    ]
                    return (200, try JSONSerialization.data(withJSONObject: page))
                }
                let page: [String: Any] = [
                    "logEpoch": 1, "baseSeq": 1, "headSeq": 2,
                    "serverTimeMs": baseMs + 2_000, "hasMore": false, "reset": false,
                    "acks": [], "events": [[
                        "id": UUID().uuidString.lowercased(), "seq": 2, "deviceId": "peer",
                        "originSeq": 2, "atMs": baseMs + 2_000, "hlcCounter": 0,
                        "action": ["type": "task.upsert", "taskId": task2.id.uuidString.lowercased(), "title": "Page Two"],
                    ]],
                ]
                return (200, try JSONSerialization.data(withJSONObject: page))
            }
            return (404, Data(#"{"error":"not found"}"#.utf8))
        }

        let model = AppModel(
            api: APIClient(
                session: session,
                keychain: StaticTokenStore(),
                wallNow: { nowDate },
                uptime: { 100 }
            ),
            defaults: defaults,
            alarmScheduler: RecordingAlarmScheduler(),
            googleIdentityProvider: RecordingGoogleIdentityProvider(),
            now: { nowDate },
            uptime: { 100 }
        )
        await model.restore()

        XCTAssertEqual(v2CallCount, 2)
        XCTAssertEqual(Set(model.tasks.map(\.title)), ["Page One", "Page Two"])
    }

    /// 1, 8 and 11 ms after this second a date built from 1970 seconds lies
    /// just below its millisecond.
    @MainActor
    func testServerTimeKeepsItsMillisecondInTheTrustedClock() async throws {
        let nowMs: Int64 = 1_750_000_020_000
        let now = try XCTUnwrap(WireBounds.date(milliseconds: nowMs))
        for offset in [0, 1, 8, 11, 12] as [Int64] {
            let scenario = "server-millisecond-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: scenario))
            defer {
                EventLogV2URLProtocol.remove(scenario)
                defaults.removePersistentDomain(forName: scenario)
            }
            try Self.seedActiveEventLog(in: defaults)
            let session = EventLogV2URLProtocol.session(for: scenario) { request in
                let body: [String: Any] = request.url?.path == "/api/v2/sync"
                    ? ["logEpoch": 1, "baseSeq": 0, "headSeq": 0, "serverTimeMs": nowMs + offset,
                       "hasMore": false, "reset": false, "acks": [], "events": []]
                    : ["user": ["id": TestFixtures.user.id, "email": TestFixtures.user.email,
                                "name": TestFixtures.user.name, "avatarUrl": TestFixtures.user.avatarUrl],
                       "csrfToken": "csrf"]
                return (200, try JSONSerialization.data(withJSONObject: body))
            }
            let model = AppModel(
                api: APIClient(session: session, keychain: StaticTokenStore(), wallNow: { now }, uptime: { 100 }),
                defaults: defaults, alarmScheduler: RecordingAlarmScheduler(),
                googleIdentityProvider: RecordingGoogleIdentityProvider(), now: { now }, uptime: { 100 })
            await model.restore()

            let data = try XCTUnwrap(defaults.data(forKey: PersistedStateLoader.storageKey))
            let saved = try JSONDecoder.api.decode(PersistedTimerState.self, from: data)
            XCTAssertEqual(saved.serverTimeOffsetMs, offset)
        }
    }

    @MainActor
    static func seedActiveEventLog(in defaults: UserDefaults) throws {
        var seed = PersistedTimerState.fresh()
        seed.cachedUser = TestFixtures.user
        seed.eventLogState = PersistedEventLogState(
            ownerID: TestFixtures.user.id, active: true, cutoverRevision: nil,
            deviceID: seed.deviceId, logEpoch: 1, lastSeq: 0, nextOriginSeq: 1,
            maxAtMs: 0, snapshotJSON: nil, syncedEventsJSON: "{}",
            pendingEventsJSON: "{}", peerCursorsJSON: "{}"
        )
        defaults.set(try JSONEncoder.api.encode(seed), forKey: PersistedStateLoader.storageKey)
        defaults.set(ReplicationMode.centralized.rawValue, forKey: "replication-mode-v1")
    }

    private static func persistedPendingEvents(in defaults: UserDefaults) throws -> String? {
        let data = try XCTUnwrap(defaults.data(forKey: PersistedStateLoader.storageKey))
        return try JSONDecoder.api.decode(PersistedTimerState.self, from: data).eventLogState?.pendingEventsJSON
    }

    /// The pause of another device may be on the page that fails. Core shows the
    /// expired timer as completed until then, but nothing may record a finish.
    @MainActor
    func testFailedLaterPageKeepsForegroundGateUntilRemotePauseArrives() async throws {
        let scenario = "appmodel-page-failure-\(UUID().uuidString)"
        let suite = "EventLogPageFailure-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            EventLogV2URLProtocol.remove(scenario)
            defaults.removePersistentDomain(forName: suite)
        }
        try Self.seedActiveEventLog(in: defaults)

        let elapsed = LockedTestValue<TimeInterval>(20)
        let lastPageAvailable = LockedTestValue(false)
        let server = PagedTimerServer(elapsed: elapsed, lastPageAvailable: lastPageAvailable)
        let now: @Sendable () -> Date = { PagedTimerServer.start.addingTimeInterval(elapsed.value) }
        let model = AppModel(
            api: APIClient(
                session: EventLogV2URLProtocol.session(for: scenario, handler: server.respond),
                keychain: StaticTokenStore(), wallNow: now, uptime: { elapsed.value }
            ),
            defaults: defaults,
            alarmScheduler: RecordingAlarmScheduler(),
            googleIdentityProvider: RecordingGoogleIdentityProvider(),
            now: now,
            uptime: { elapsed.value }
        )
        model.setSceneActive(false)
        await model.restore()
        XCTAssertEqual(model.tasks, [])
        XCTAssertEqual(model.canonicalTimer?.status, .running)

        elapsed.value = 90
        model.setSceneActive(true)
        await model.refreshAfterForeground()

        XCTAssertEqual(model.tasks.map(\.title), ["Page One"])
        XCTAssertTrue(model.testForegroundSyncPending)
        XCTAssertEqual(try Self.persistedPendingEvents(in: defaults), "{}")

        lastPageAvailable.value = true
        _ = await model.sync(force: true)

        XCTAssertFalse(model.testForegroundSyncPending)
        XCTAssertEqual(model.canonicalTimer?.status, .paused)
        XCTAssertEqual(model.completedFocusCount, 0)
        await model.stopCentralizedReplicationForTesting()
    }

    /// This device ends its own focus itself. A sync that answers after the end
    /// must not show the focus as over before the device has ended it.
    @MainActor
    func testSyncAfterTheEndOfOwnFocusStillStartsTheAutomaticBreak() async throws {
        for leavesForeground in [false, true] {
            let fixture = try OwnFocusFixture()
            let model = fixture.model
            await model.restore()
            model.autoStartBreaks = true
            XCTAssertTrue(model.start(plannedDurationMs: 60_000))
            let focusID = try XCTUnwrap(model.canonicalTimer?.id)
            _ = await model.sync(force: true)
            XCTAssertEqual(model.pendingChangeCount, 0)
            XCTAssertEqual(model.canonicalTimer?.status, .running)

            if leavesForeground { model.setSceneActive(false) }
            fixture.elapsed.value += 65
            if leavesForeground {
                model.setSceneActive(true)
                await model.refreshAfterForeground()
            } else {
                _ = await model.sync(force: true)
                model.completeIfNeeded(timerID: focusID)
            }

            let shown = "leaves foreground: \(leavesForeground)"
            XCTAssertEqual(model.canonicalTimer?.phase, .shortBreak, shown)
            XCTAssertEqual(model.canonicalTimer?.status, .running, shown)
            XCTAssertEqual(model.completedFocusCount, 1, shown)
            await model.stopCentralizedReplicationForTesting()
            fixture.cleanUp()
        }
    }

    @MainActor
    func testEditAfterTheEndOfOwnFocusStillStartsTheAutomaticBreak() async throws {
        let fixture = try OwnFocusFixture()
        defer { fixture.cleanUp() }
        let model = fixture.model
        await model.restore()
        model.autoStartBreaks = true
        XCTAssertTrue(model.start(plannedDurationMs: 60_000))
        let focusID = try XCTUnwrap(model.canonicalTimer?.id)

        fixture.elapsed.value += 65
        let added = await model.addTask("Written at the end")
        XCTAssertTrue(added)
        model.completeIfNeeded(timerID: focusID)

        XCTAssertEqual(model.tasks.map(\.title), ["Written at the end"])
        XCTAssertEqual(model.canonicalTimer?.phase, .shortBreak)
        XCTAssertEqual(model.canonicalTimer?.status, .running)
        XCTAssertEqual(model.completedFocusCount, 1)
        await model.stopCentralizedReplicationForTesting()
    }

    @MainActor
    func testAFocusFinishedLateStartsItsBreakWhenItEnded() async throws {
        let fixture = try OwnFocusFixture()
        defer { fixture.cleanUp() }
        let model = fixture.model
        let focusEnd = try await fixture.startFocusThatEndsUnattended()

        fixture.elapsed.value += 60 + 120
        model.completeIfNeeded(timerID: try XCTUnwrap(model.canonicalTimer?.id))

        let breakTimer = try XCTUnwrap(model.canonicalTimer)
        XCTAssertEqual(breakTimer.phase, .shortBreak)
        XCTAssertEqual(breakTimer.status, .running)
        XCTAssertEqual(breakTimer.anchorAt.timeIntervalSince(focusEnd), 0.001, accuracy: 0.0001)
        XCTAssertEqual(model.history.map(\.date), [focusEnd])
        for _ in 0..<1_000 where fixture.scheduledDurations(of: breakTimer.id).isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(fixture.scheduledDurations(of: breakTimer.id).count, 1)
        XCTAssertEqual(
            try XCTUnwrap(fixture.scheduledDurations(of: breakTimer.id).first), 5 * 60 - 120, accuracy: 0.01
        )
        await model.stopCentralizedReplicationForTesting()
    }

    @MainActor
    func testABreakThatRanOutBeforeTheAppWasOpenedIsOnlyRecorded() async throws {
        let fixture = try OwnFocusFixture()
        defer { fixture.cleanUp() }
        let model = fixture.model
        let focusEnd = try await fixture.startFocusThatEndsUnattended()

        fixture.elapsed.value += 60 + 30 * 60
        model.completeIfNeeded(timerID: try XCTUnwrap(model.canonicalTimer?.id))
        XCTAssertEqual(model.pendingChangeCount, 2)
        XCTAssertEqual(model.canonicalTimer?.phase, .shortBreak)
        try await fixture.assertBreakIsOver(model, focusEnd: focusEnd, "recorded")
        // The sync that the action started may still run, and it takes the place of this one.
        for _ in 0..<1_000 where model.pendingChangeCount > 0 {
            _ = await model.sync(force: true)
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.pendingChangeCount, 0)
        try await fixture.assertBreakIsOver(model, focusEnd: focusEnd, "synced")
        // The finish of the focus is then no longer in the log to show that the break is over.
        fixture.server.compacts.value = true
        _ = await model.sync(force: true)
        try await fixture.assertBreakIsOver(model, focusEnd: focusEnd, "compacted")
        XCTAssertEqual(model.pendingChangeCount, 0)
        await model.stopCentralizedReplicationForTesting()

        let restarted = fixture.makeModel()
        try await fixture.assertBreakIsOver(restarted, focusEnd: focusEnd, "restarted")
        await restarted.restore()
        _ = await restarted.sync(force: true)
        try await fixture.assertBreakIsOver(restarted, focusEnd: focusEnd, "restarted and synced")
        await restarted.stopCentralizedReplicationForTesting()
    }

    @MainActor
    func testALogTheServerCompactedAfterTheEndLeavesTheOwnFocusToThisDevice() async throws {
        let fixture = try OwnFocusFixture()
        defer { fixture.cleanUp() }
        let model = fixture.model
        let focusEnd = try await fixture.startFocusThatEndsUnattended()
        for _ in 0..<1_000 where model.pendingChangeCount > 0 {
            _ = await model.sync(force: true)
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.pendingChangeCount, 0)

        fixture.elapsed.value += 60 + 120
        try fixture.server.appendEditFromAnotherDevice()
        fixture.server.compacts.value = true
        _ = await model.sync(force: true)
        XCTAssertEqual(model.canonicalTimer?.status, .running)
        model.completeIfNeeded(timerID: try XCTUnwrap(model.canonicalTimer?.id))

        XCTAssertEqual(model.canonicalTimer?.phase, .shortBreak)
        XCTAssertEqual(model.canonicalTimer?.status, .running)
        XCTAssertEqual(model.history.map(\.date), [focusEnd])
        await model.stopCentralizedReplicationForTesting()
    }

    @MainActor
    func testIrohRoomClearsEventLogStateAndIgnoresV2Routing() throws {
        var centralized = PersistedTimerState.fresh()
        try EventLogRuntime.beginAdoption(state: &centralized, cutoverRevision: 1, hasPendingBoardEdits: false)
        XCTAssertNotNil(centralized.eventLogState)

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("EventLogIroh-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let roomStore = IrohRoomStore(fileURL: tempURL, secretStore: InMemoryRoomSecretStore())
        let secret = Data(repeating: 7, count: 32)
        let roomID = try IrohProtocolV1.roomID(for: secret)
        let roomState = try roomStore.createRoom(
            roomID: roomID, roomSecret: secret, name: "Desk", returnState: centralized,
            seed: RoomLogSeed(
                canonicalTimer: nil, history: [], tasks: [],
                durationsMs: centralized.settings.durationsMs, autoStartBreaks: false,
                selectedTaskId: nil
            )
        )
        XCTAssertEqual(roomState.eventLogState?.belongsToRoom, true)
        XCTAssertNotEqual(roomState.eventLogState?.ownerID, centralized.eventLogState?.ownerID)

        // Even if a state carries eventLogState, .iroh mode must not block or divert mutations.
        let session = TimerSessionController(sharedCoreProvider: { try SharedCore.bundled() })
        let controller = SynchronizedWorkspaceMutationController(timerSessionController: session)
        let task = try XCTUnwrap(FocusTask(title: "Iroh Task"))
        let snap = SynchronizedWorkspaceMutationController.Snapshot(
            state: centralized,
            canonicalTimer: nil,
            tasks: [],
            projectedAutoStartBreaks: false,
            projectedSelectedTaskID: nil,
            replicationMode: .iroh,
            localDate: Date(timeIntervalSince1970: 1_750_000_100),
            trustedClockUptime: 100,
            isWorkspaceMutationBlocked: false
        )
        let transition = try XCTUnwrap(controller.plan(.task(.upsert, task), from: snap))
        XCTAssertEqual(transition.state.pendingTaskOperations.count, 1)

        // Legacy backfilled plan editId ("legacy:plan:...") normalizes to canonical UUIDv4 for task.planDay.v1.
        var dayPlan = DayPlanState()
        EventLogRuntime.applyTaskPlans([
            TaskPlan(
                taskId: task.id.uuidString.lowercased(),
                day: "2026-12-29",
                rank: 1000,
                estimate: 2,
                editId: "legacy:plan:\(task.id.uuidString.lowercased()):legacy-edit-1",
                updatedAtMs: 1_750_000_000_000
            ),
        ], to: &dayPlan)
        let normalizedID = try XCTUnwrap(dayPlan.plans.first?.editId)
        XCTAssertNotNil(UUID(uuidString: normalizedID))
        let planOut = try SharedCore.bundled().planDay(CorePlanDayInput(
            today: "2026-12-29",
            tasks: [CorePlanDayTask(id: task.id.uuidString.lowercased(), done: false)],
            plans: dayPlan.plans,
            change: nil
        ))
        XCTAssertEqual(planOut.today.map(\.taskId), [task.id.uuidString.lowercased()])
    }

    func testSnapshotOnlyPageAdvancingBaseSeqWithHasMoreValidates() throws {
        let request: [String: Any] = ["afterSeq": 0, "expectedLogEpoch": 1, "push": []]
        let page: [String: Any] = [
            "logEpoch": 1, "baseSeq": 10, "headSeq": 25,
            "serverTimeMs": 1_750_000_000_000, "hasMore": true, "reset": false,
            "snapshot": ["vectorClock": ["peer": 10]], "acks": [], "events": [],
        ]
        XCTAssertNoThrow(try EventLogRuntime.validatePage(page, request: request))

        // Non-object snapshot must be rejected.
        let badSnap: [String: Any] = [
            "logEpoch": 2, "baseSeq": 10, "headSeq": 10,
            "serverTimeMs": 1_750_000_000_000, "hasMore": false, "reset": true,
            "snapshot": "invalid", "acks": [], "events": [],
        ]
        XCTAssertThrowsError(try EventLogRuntime.validatePage(badSnap, request: request))

        // Reset advancing baseSeq without a snapshot must be rejected.
        let missingResetSnap: [String: Any] = [
            "logEpoch": 2, "baseSeq": 10, "headSeq": 10,
            "serverTimeMs": 1_750_000_000_000, "hasMore": false, "reset": true,
            "acks": [], "events": [],
        ]
        XCTAssertThrowsError(try EventLogRuntime.validatePage(missingResetSnap, request: request))

        // Event missing string id must be rejected before engine application.
        let missingEventID: [String: Any] = [
            "logEpoch": 1, "baseSeq": 0, "headSeq": 2,
            "serverTimeMs": 1_750_000_000_000, "hasMore": false, "reset": false,
            "acks": [], "events": [
                ["seq": 1, "deviceId": "peer", "originSeq": 1, "atMs": 1_750_000_000_000, "action": ["type": "pref.autoStart", "enabled": true]],
                ["id": "ev-2", "seq": 2, "deviceId": "peer", "originSeq": 2, "atMs": 1_750_000_001_000, "action": ["type": "pref.autoStart", "enabled": false]],
            ],
        ]
        XCTAssertThrowsError(try EventLogRuntime.validatePage(missingEventID, request: request))
    }

    @MainActor
    func testStartupRestoresBoardProjectionFromPersistedEventLogAndSurfacesRejections() async throws {
        let suite = "EventLogStartup-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let task = try XCTUnwrap(FocusTask(title: "Persisted Board Task"))
        let taskID = task.id.uuidString.lowercased()
        let engine = EventLogSyncEngine(deviceID: "dev-boot", coreCall: coreCall)
        engine.recordLocalAction(["type": "task.upsert", "taskId": taskID, "title": "Persisted Board Task"], wallNowMs: 1_750_000_001_000)
        engine.recordLocalAction(["type": "task.complete", "taskId": taskID, "done": true], wallNowMs: 1_750_000_002_000)
        engine.recordLocalAction(["type": "task.plan", "taskId": taskID, "day": "2026-12-29", "rank": 1000, "estimate": 3], wallNowMs: 1_750_000_003_000)

        var seed = PersistedTimerState.fresh()
        seed.cachedUser = TestFixtures.user
        seed.tasks = [task]
        seed.knownTasks = [task]
        seed.eventLogState = try engine.persistedState(
            ownerID: TestFixtures.user.id,
            active: true,
            cutoverRevision: nil,
            divergenceHealing: false,
            healingStagingJSON: nil
        )
        defaults.set(try JSONEncoder.api.encode(seed), forKey: PersistedStateLoader.storageKey)
        defaults.set(ReplicationMode.centralized.rawValue, forKey: "replication-mode-v1")
        // Intentionally leave TaskBoardPlan & DayPlanState empty/stale in defaults.

        let model = AppModel(
            defaults: defaults,
            alarmScheduler: RecordingAlarmScheduler(),
            googleIdentityProvider: RecordingGoogleIdentityProvider(),
            now: { Date(timeIntervalSince1970: 1_750_000_010) },
            uptime: { 100 }
        )
        XCTAssertTrue(model.taskBoardDone.contains(task.id))
        XCTAssertEqual(model.dayPlanState.plans.first?.day, "2026-12-29")
    }

    @MainActor
    func testFreshSignInAdoptsSyncV2WhenBootstrapReturns409() async throws {
        let scenario = "appmodel-bootstrap-409-\(UUID().uuidString)"
        let suite = "EventLogBootstrap409-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            EventLogV2URLProtocol.remove(scenario)
            defaults.removePersistentDomain(forName: suite)
        }

        let peerTask = try XCTUnwrap(FocusTask(title: "Cloud V2 Task"))
        let baseMs: Int64 = 1_750_000_000_000
        let nowDate = Date(timeIntervalSince1970: 1_750_000_020)
        var seed = PersistedTimerState.fresh()
        seed.bootstrapUser = TestFixtures.user
        defaults.set(try JSONEncoder.api.encode(seed), forKey: PersistedStateLoader.storageKey)
        defaults.set(ReplicationMode.centralized.rawValue, forKey: "replication-mode-v1")

        let session = EventLogV2URLProtocol.session(for: scenario) { request in
            let path = request.url?.path ?? ""
            if path == "/api/v1/me" {
                let body = Data("""
                {"user":{"id":"\(TestFixtures.user.id)","email":"\(TestFixtures.user.email)","name":"\(TestFixtures.user.name)","avatarUrl":"\(TestFixtures.user.avatarUrl)"},"csrfToken":"csrf"}
                """.utf8)
                return (200, body)
            }
            if path == "/api/v1/bootstrap" {
                return (409, Data(#"{"error":"sync v2 required"}"#.utf8))
            }
            if path == "/api/v2/sync" {
                let page: [String: Any] = [
                    "logEpoch": 1, "baseSeq": 0, "headSeq": 1,
                    "serverTimeMs": baseMs + 10_000, "hasMore": false, "reset": false,
                    "acks": [], "events": [[
                        "id": UUID().uuidString.lowercased(), "seq": 1, "deviceId": "peer-mac",
                        "originSeq": 1, "atMs": baseMs + 1_000, "hlcCounter": 0,
                        "action": ["type": "task.upsert", "taskId": peerTask.id.uuidString.lowercased(), "title": "Cloud V2 Task"],
                    ]],
                ]
                return (200, try JSONSerialization.data(withJSONObject: page))
            }
            return (404, Data(#"{"error":"not found"}"#.utf8))
        }

        let model = AppModel(
            api: APIClient(session: session, keychain: StaticTokenStore(), wallNow: { nowDate }, uptime: { 100 }),
            defaults: defaults,
            alarmScheduler: RecordingAlarmScheduler(),
            googleIdentityProvider: RecordingGoogleIdentityProvider(),
            now: { nowDate },
            uptime: { 100 }
        )
        await model.restore()

        XCTAssertTrue(model.hasEventLogState)
        XCTAssertEqual(model.tasks.map(\.title), ["Cloud V2 Task"])
        XCTAssertNil(model.errorMessage)
    }
}

/// A signed-in device on the event log, with a server that accepts every event.
@MainActor
private struct OwnFocusFixture {
    let scenario = "own-focus-\(UUID().uuidString)"
    let defaults: UserDefaults
    let elapsed: LockedTestValue<TimeInterval>
    let alarms: RecordingAlarmScheduler
    let model: AppModel
    let server: AcceptingServer

    init() throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: scenario))
        try EventLogRuntimeTests.seedActiveEventLog(in: defaults)
        elapsed = LockedTestValue(0)
        alarms = RecordingAlarmScheduler()
        server = AcceptingServer(elapsed: elapsed)
        model = Self.makeModel(scenario, defaults, server, alarms)
    }

    /// The app after a restart, with the same stored state and the same server.
    func makeModel() -> AppModel { Self.makeModel(scenario, defaults, server, alarms) }

    private static func makeModel(
        _ scenario: String, _ defaults: UserDefaults, _ server: AcceptingServer, _ alarms: RecordingAlarmScheduler
    ) -> AppModel {
        let elapsed = server.elapsed
        let now: @Sendable () -> Date = { PagedTimerServer.start.addingTimeInterval(elapsed.value) }
        return AppModel(
            api: APIClient(
                session: EventLogV2URLProtocol.session(for: scenario, handler: server.respond),
                keychain: StaticTokenStore(), wallNow: now, uptime: { elapsed.value }
            ),
            defaults: defaults,
            alarmScheduler: alarms,
            googleIdentityProvider: RecordingGoogleIdentityProvider(),
            now: now,
            uptime: { elapsed.value }
        )
    }

    /// Starts a one-minute focus with automatic breaks. Returns when it ends.
    func startFocusThatEndsUnattended() async throws -> Date {
        await model.restore()
        model.autoStartBreaks = true
        XCTAssertTrue(model.start(plannedDurationMs: 60_000))
        _ = await model.sync(force: true)
        return try XCTUnwrap(model.canonicalTimer?.anchorAt).addingTimeInterval(60)
    }

    func scheduledDurations(of timerID: String) -> [TimeInterval] {
        alarms.operations.compactMap {
            guard case .schedule(timerID, _, let duration) = $0 else { return nil }
            return duration
        }
    }

    /// The focus and its break are in the history, nothing runs or rings, and focus comes next.
    func assertBreakIsOver(_ model: AppModel, focusEnd: Date, _ moment: String) async throws {
        let breakID = try XCTUnwrap(model.history.first?.timerId, moment)
        XCTAssertNotEqual(model.canonicalTimer?.status, .running, moment)
        model.completeIfNeeded(timerID: breakID)
        XCTAssertNotEqual(model.canonicalTimer?.status, .running, moment)
        XCTAssertEqual(model.selectedPhase, .focus, moment)
        XCTAssertEqual(model.history.map(\.phase), [.shortBreak, .focus], moment)
        XCTAssertEqual(model.history.map { $0.date?.timeIntervalSince(focusEnd).rounded() }, [5 * 60, 0], moment)
        for _ in 1...20 { await Task.yield() }
        XCTAssertEqual(scheduledDurations(of: breakID), [], moment)
    }

    func cleanUp() {
        EventLogV2URLProtocol.remove(scenario)
        defaults.removePersistentDomain(forName: scenario)
    }
}

private struct AcceptingServer {
    let elapsed: LockedTestValue<TimeInterval>
    let log = LockedTestValue<[Data]>([])
    /// Whether the server has folded its whole log into the snapshot.
    let compacts = LockedTestValue(false)

    private var nowMs: Int64 { Int64((PagedTimerServer.start.timeIntervalSince1970 + elapsed.value) * 1_000) }

    func appendEditFromAnotherDevice() throws {
        log.value.append(try JSONSerialization.data(withJSONObject: [
            "id": "edit", "deviceId": "another-device", "originSeq": 1, "seq": log.value.count + 1, "atMs": nowMs,
            "action": ["type": "pref.selectedTask", "taskId": NSNull()],
        ]))
    }

    func respond(to request: URLRequest) throws -> (Int, Data) {
        guard request.url?.path == "/api/v2/sync" else {
            return try PagedTimerServer(elapsed: elapsed, lastPageAvailable: LockedTestValue(false))
                .respond(to: request)
        }
        let body = EventLogV2URLProtocol.bodyData(from: request)
        let input = try JSONSerialization.jsonObject(with: body) as? [String: Any] ?? [:]
        let afterSeq = (input["afterSeq"] as? NSNumber)?.intValue ?? 0
        var acks: [[String: Any]] = []
        for var event in input["push"] as? [[String: Any]] ?? [] {
            let seq = log.value.count + 1
            event["seq"] = seq
            log.value.append(try JSONSerialization.data(withJSONObject: event))
            acks.append(["id": event["id"] as? String ?? "", "status": "accepted", "seq": seq])
        }
        return (200, try JSONSerialization.data(withJSONObject: [
            "logEpoch": 1, "baseSeq": afterSeq, "headSeq": log.value.count,
            "serverTimeMs": nowMs, "hasMore": false, "reset": false,
            "acks": acks, "compactedSeq": compacts.value ? log.value.count : 0,
            "events": try log.value.dropFirst(afterSeq).map { try JSONSerialization.jsonObject(with: $0) },
        ]))
    }
}

/// Serves a running 60-second timer and, once it has expired, a page that
/// promises more. The last page pauses the timer, and its request fails until
/// `lastPageAvailable`.
private struct PagedTimerServer {
    static let start = Date(timeIntervalSince1970: 1_750_000_000)
    let elapsed: LockedTestValue<TimeInterval>
    let lastPageAvailable: LockedTestValue<Bool>

    func respond(to request: URLRequest) throws -> (Int, Data) {
        switch request.url?.path {
        case "/api/v1/me":
            let user = TestFixtures.user
            return (200, Data("""
            {"user":{"id":"\(user.id)","email":"\(user.email)","name":"\(user.name)","avatarUrl":"\(user.avatarUrl)"},"csrfToken":"csrf"}
            """.utf8))
        case "/api/v2/sync":
            let body = EventLogV2URLProtocol.bodyData(from: request)
            let input = try JSONSerialization.jsonObject(with: body) as? [String: Any]
            return (200, try page(after: (input?["afterSeq"] as? NSNumber)?.int64Value ?? 0))
        default:
            return (404, Data(#"{"error":"not found"}"#.utf8))
        }
    }

    private func page(after seq: Int64) throws -> Data {
        let action: [String: Any]
        switch seq {
        case 0:
            action = [
                "type": "timer.start", "timerId": "paged-timer", "phase": "focus",
                "plannedDurationMs": 60_000, "taskId": NSNull(),
            ]
        case 1 where elapsed.value >= 60:
            let task = try XCTUnwrap(FocusTask(title: "Page One"))
            action = ["type": "task.upsert", "taskId": task.id.uuidString.lowercased(), "title": task.title]
        case 2 where lastPageAvailable.value:
            action = ["type": "timer.pause", "timerId": "paged-timer", "observedElapsedMs": 2_000]
        default:
            throw URLError(.networkConnectionLost)
        }
        let startMs = Int64(Self.start.timeIntervalSince1970 * 1_000)
        return try JSONSerialization.data(withJSONObject: [
            "logEpoch": 1, "baseSeq": seq, "headSeq": seq == 0 ? 1 : 3,
            "serverTimeMs": startMs + Int64(elapsed.value * 1_000), "hasMore": seq == 1, "reset": false,
            "acks": [], "events": [[
                "id": UUID().uuidString.lowercased(), "seq": seq + 1, "deviceId": "peer-mac",
                "originSeq": seq + 1, "atMs": startMs + 1_000 * (seq + 1), "hlcCounter": 0, "action": action,
            ]],
        ])
    }
}

final class EventLogV2URLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = (URLRequest) throws -> (Int, Data)
    private static let header = "X-EventLogV2-Test"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]

    static func session(for scenario: String, handler: @escaping Handler) -> URLSession {
        lock.withLock { handlers[scenario] = handler }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [EventLogV2URLProtocol.self]
        config.httpAdditionalHeaders = [header: scenario]
        return URLSession(configuration: config)
    }

    static func remove(_ scenario: String) {
        lock.withLock { _ = handlers.removeValue(forKey: scenario) }
    }

    static func bodyData(from request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count > 0 { data.append(buffer, count: count) } else { break }
        }
        return data
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.value(forHTTPHeaderField: header) != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let scenario = request.value(forHTTPHeaderField: Self.header) ?? ""
        let handler = Self.lock.withLock { Self.handlers[scenario] }
        guard let handler, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (status, data) = try handler(request)
            let response = HTTPURLResponse(
                url: url, statusCode: status, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
}

@MainActor
private final class MainActorBox<Value> {
    var value: Value
    init(_ value: Value) { self.value = value }
}

private final class InMemoryEndpointKeyStore: IrohEndpointKeyStoring, @unchecked Sendable {
    var key: Data?
    func load() throws -> Data? { key }
    func save(_ key: Data) throws { self.key = key }
}

private final class InMemoryRoomSecretStore: IrohRoomSecretStoring, @unchecked Sendable {
    var secrets: [String: Data] = [:]
    func load(roomID: String) throws -> Data? { secrets[roomID] }
    func save(_ secret: Data, roomID: String) throws { secrets[roomID] = secret }
    func delete(roomID: String) throws { secrets.removeValue(forKey: roomID) }
    func accountDeletionAccounts() throws -> [String] { Array(secrets.keys) }
    func deleteAccount(named account: String) throws { secrets.removeValue(forKey: account) }
}

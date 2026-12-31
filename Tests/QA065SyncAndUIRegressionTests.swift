import Foundation
import IrohLib
import Testing
@testable import Pomodorough

@Suite("QA v0.65.0 sync and UI regressions", .sentryCaptureScope)
struct QA065SyncAndUIRegressionTests {
    // MARK: - S1 & S3: Live inbound exchange, gossip and concurrent peer sync

    @Test func inboundAuthenticatedPeerSharesItsChangesAndKnownPeers() async throws {
        let secret = Data(0...31)
        let roomID = try IrohProtocolV1.roomID(for: secret)
        let (storeA, _, cleanupA) = try makeRoomStore(secret: secret, genesis: emptyGenesis())
        defer { cleanupA() }
        let (storeB, _, cleanupB) = try makeRoomStore(secret: secret, genesis: emptyGenesis())
        defer { cleanupB() }

        let task = try #require(FocusTask(title: "Inbound NAT write"))
        var stateB = try #require(storeB.activeRoomState)
        stateB.pendingTaskOperations = [TaskOperation(
            id: "task-op-inbound01", taskId: task.id.uuidString.lowercased(), type: .upsert, title: task.title,
            occurredAt: Date(timeIntervalSince1970: 1_780_000_100), hlcWallMs: 1_780_000_100_000, hlcCounter: 1
        )]
        _ = try storeB.captureLocalOperations(from: stateB)

        let (gossipID, gossipTicket) = try makeTicket(seed: 99)
        try storeB.upsertPeer(
            IrohPeer(endpointID: gossipID, endpointTicket: gossipTicket, deviceID: "device-gossip01", displayName: "Peer C", lastSeenAt: .now),
            roomID: roomID
        )

        let projected = LockedTestValue<[String]>([])
        let serviceA = IrohReplicationService(
            store: storeA,
            keyStore: StaticTestEndpointKeyStore(secret: Data(repeating: 11, count: 32)),
            network: .directOnly,
            statusHandler: { _ in },
            projectionHandler: { _, state in projected.value = state.tasks.map(\.title) }
        )
        let serviceB = IrohReplicationService(
            store: storeB,
            keyStore: StaticTestEndpointKeyStore(secret: Data(repeating: 12, count: 32)),
            network: .directOnly,
            statusHandler: { _ in },
            projectionHandler: { _, _ in }
        )
        defer { Task { await serviceA.stop(); await serviceB.stop() } }

        let ticketA = try await serviceA.start(serviceContext(roomID: roomID, secret: secret, deviceID: "device-apple-a01"))
        let addrA = try EndpointTicket.fromString(str: ticketA).endpointAddr().localTestPeer()
        let localTicketA = try EndpointTicket.fromAddr(addr: addrA).description
        try storeB.upsertPeer(
            IrohPeer(endpointID: addrA.id().description, endpointTicket: localTicketA, deviceID: "device-apple-a01", displayName: "A", lastSeenAt: nil),
            roomID: roomID
        )
        _ = try await serviceB.start(serviceContext(roomID: roomID, secret: secret, deviceID: "device-peer-b001"))

        _ = await serviceB.foregroundSync()
        await waitUntil(timeout: .seconds(5)) {
            projected.value.contains("Inbound NAT write")
                && ((try? storeA.peers(roomID: roomID).contains { $0.endpointID == gossipID }) == true)
        }
        #expect(projected.value.contains("Inbound NAT write"))
        #expect(try storeA.peers(roomID: roomID).contains { $0.endpointID == gossipID })
        await serviceA.stop()
        await serviceB.stop()
    }

    @Test func unreachablePeerDoesNotBlockConcurrentSyncWithHealthyPeer() async throws {
        let secret = Data(2...33)
        let roomID = try IrohProtocolV1.roomID(for: secret)
        let (storeA, _, cleanupA) = try makeRoomStore(secret: secret, genesis: emptyGenesis())
        defer { cleanupA() }
        let (storeHealthy, _, cleanupH) = try makeRoomStore(secret: secret, genesis: emptyGenesis())
        defer { cleanupH() }

        let task = try #require(FocusTask(title: "Healthy peer write"))
        var stateH = try #require(storeHealthy.activeRoomState)
        stateH.pendingTaskOperations = [TaskOperation(
            id: "task-op-healthy01", taskId: task.id.uuidString.lowercased(), type: .upsert, title: task.title,
            occurredAt: Date(timeIntervalSince1970: 1_780_000_200), hlcWallMs: 1_780_000_200_000, hlcCounter: 1
        )]
        _ = try storeHealthy.captureLocalOperations(from: stateH)

        let (deadID, deadTicket) = try makeUnreachableTicket(seed: 77)
        try storeA.upsertPeer(
            IrohPeer(endpointID: deadID, endpointTicket: deadTicket, deviceID: "device-dead0001", displayName: "Dead", lastSeenAt: nil),
            roomID: roomID
        )

        let projected = LockedTestValue<[String]>([])
        let serviceA = IrohReplicationService(
            store: storeA,
            keyStore: StaticTestEndpointKeyStore(secret: Data(repeating: 31, count: 32)),
            network: .directOnly,
            statusHandler: { _ in },
            projectionHandler: { _, state in projected.value = state.tasks.map(\.title) }
        )
        let serviceHealthy = IrohReplicationService(
            store: storeHealthy,
            keyStore: StaticTestEndpointKeyStore(secret: Data(repeating: 32, count: 32)),
            network: .directOnly,
            statusHandler: { _ in },
            projectionHandler: { _, _ in }
        )
        defer { Task { await serviceA.stop(); await serviceHealthy.stop() } }

        let healthyTicket = try await serviceHealthy.start(serviceContext(roomID: roomID, secret: secret, deviceID: "device-healthy1"))
        let healthyAddr = try EndpointTicket.fromString(str: healthyTicket).endpointAddr().localTestPeer()
        try storeA.upsertPeer(
            IrohPeer(
                endpointID: healthyAddr.id().description,
                endpointTicket: try EndpointTicket.fromAddr(addr: healthyAddr).description,
                deviceID: "device-healthy1",
                displayName: "Healthy",
                lastSeenAt: nil
            ),
            roomID: roomID
        )
        _ = try await serviceA.start(serviceContext(roomID: roomID, secret: secret, deviceID: "device-client01"))

        let syncTask = Task { _ = await serviceA.foregroundSync() }
        await waitUntil(timeout: .seconds(5)) { projected.value.contains("Healthy peer write") }
        #expect(projected.value.contains("Healthy peer write"))
        syncTask.cancel()
        await serviceA.stop()
        await serviceHealthy.stop()
    }

    // MARK: - S4: Reset selectedPhase from joined room genesis/projection

    @Test @MainActor func joiningRoomWithCompletedShortBreakGenesisResetsStalePreJoinPhaseToFocus() throws {
        let secret = Data(3...34)
        let roomID = try IrohProtocolV1.roomID(for: secret)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("qa065-s4-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = IrohRoomStore(fileURL: dir.appendingPathComponent("rooms.json"), secretStore: MemoryIrohRoomSecretStore())

        var preJoin = PersistedTimerState.fresh()
        preJoin.settings.selectedPhase = .shortBreak
        preJoin.hasExplicitPhaseSelection = true
        let (peerID, peerTicket) = try makeTicket(seed: 55)
        _ = try store.prepareJoinedRoom(
            roomID: roomID,
            roomSecret: secret,
            name: "Android Genesis",
            returnState: preJoin,
            initialPeer: IrohPeer(endpointID: peerID, endpointTicket: peerTicket, deviceID: nil, displayName: nil, lastSeenAt: nil)
        )

        let completedBreak = CanonicalTimer(
            id: "timer-android-break",
            taskId: nil,
            phase: .shortBreak,
            status: .completed,
            plannedDurationMs: 300_000,
            elapsedAtAnchorMs: 300_000,
            anchorAt: Date(timeIntervalSince1970: 1_780_000_000),
            startedByDeviceId: "device-android01",
            lastIntent: nil
        )
        let focusHistory = HistoryItem(
            id: "hist-earlier-focus",
            timerId: "timer-earlier-focus",
            commandId: "cmd-earlier-focus",
            taskId: nil,
            phase: .focus,
            status: "completed",
            plannedDurationMs: 1_500_000,
            completedAt: Date(timeIntervalSince1970: 1_779_999_000),
            endedAt: Date(timeIntervalSince1970: 1_779_999_000)
        )
        let genesis = IrohGenesis(
            canonicalTimer: completedBreak,
            history: [focusHistory],
            tasks: [],
            durationsMs: .defaults,
            autoStartBreaks: false,
            hlcWallMs: 1_780_000_000_000,
            hlcCounter: 1
        )
        _ = try store.insertRemoteRecords(
            [IrohOperationRecord(domain: .genesis, deviceId: "device-android01", payload: .genesis(genesis))],
            roomID: roomID
        )

        let joined = try store.activateJoinedRoom(roomID: roomID, returnState: preJoin)
        #expect(joined.settings.selectedPhase == .focus)
        #expect(!joined.hasExplicitPhaseSelection)

        let bootstrapped = RoomReplicationController.bootstrapRoomState(
            mode: .iroh,
            localState: preJoin,
            roomStore: store
        )
        #expect(bootstrapped.state.settings.selectedPhase == .focus)
    }

    @Test func joinedSelectedPhaseCoversBreakFocusActiveAndEmptyCases() {
        var empty = PersistedTimerState.fresh()
        empty.settings.selectedPhase = .longBreak
        #expect(IrohRoomStore.joinedSelectedPhase(for: empty) == .focus)

        var completedFocus = PersistedTimerState.fresh()
        completedFocus.canonicalTimer = TestFixtures.terminalTimer(status: .completed, elapsed: 60_000)
        #expect(IrohRoomStore.joinedSelectedPhase(for: completedFocus) == .shortBreak)

        var completedLongBreak = PersistedTimerState.fresh()
        completedLongBreak.canonicalTimer = CanonicalTimer(
            id: "timer-lb", taskId: nil, phase: .longBreak, status: .completed,
            plannedDurationMs: 900_000, elapsedAtAnchorMs: 900_000, anchorAt: TestFixtures.anchor, lastIntent: nil
        )
        #expect(IrohRoomStore.joinedSelectedPhase(for: completedLongBreak) == .focus)

        var runningBreak = PersistedTimerState.fresh()
        runningBreak.canonicalTimer = CanonicalTimer(
            id: "timer-sb-run", taskId: nil, phase: .shortBreak, status: .running,
            plannedDurationMs: 300_000, elapsedAtAnchorMs: 0, anchorAt: TestFixtures.anchor, lastIntent: nil
        )
        #expect(IrohRoomStore.joinedSelectedPhase(for: runningBreak) == .shortBreak)
    }

    // MARK: - U2: Completion chime auto-clear and stale cold-launch suppression

    @Test @MainActor func completionChimeControllerNotifiesOnFinishAndFailureButNotExplicitStop() {
        final class FakeSession: CompletionChimeSession, @unchecked Sendable {
            func activate() throws {}
            func deactivate() {}
        }
        final class FakeSound: CompletionChimeSound, @unchecked Sendable {
            var onFinish: (@MainActor () -> Void)?
            var playResult = true
            func play() -> Bool { playResult }
            func stop() {}
        }

        let sound = FakeSound()
        let controller = CompletionChimeController(
            resourceURL: { URL(fileURLWithPath: "/tmp/chime.wav") },
            makeSession: { FakeSession() },
            makePlayer: { _ in sound },
            report: { _ in }
        )

        var finishes = 0
        controller.play { finishes += 1 }
        #expect(controller.isPlaying)
        sound.onFinish?()
        #expect(!controller.isPlaying)
        #expect(finishes == 1)

        controller.play { finishes += 1 }
        controller.stop()
        #expect(finishes == 1)

        sound.playResult = false
        controller.play { finishes += 1 }
        #expect(finishes == 1)
        #expect(!controller.isPlaying)
    }

    @Test @MainActor func staleColdLaunchCompletionDoesNotStickStopSoundAndClearMatchesTimerID() async throws {
        let suite = "PomodoroughTests.QA065U2.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var state = PersistedTimerState.fresh()
        let staleFocus = TestFixtures.timer(status: .running, elapsed: 0, timerID: "timer-stale-0729")
        state.canonicalTimer = staleFocus
        state.localTimerOwners[staleFocus.id] = state.deviceId
        defaults.set(try JSONEncoder.api.encode(state), forKey: "timer-state-v2")
        let scheduler = RecordingAlarmScheduler()
        let model = AppModel(defaults: defaults, alarmScheduler: scheduler)

        let threeHoursLater = staleFocus.anchorAt.addingTimeInterval(staleFocus.plannedDuration + 3 * 3600)
        model.completeIfNeeded(timerID: staleFocus.id, at: threeHoursLater)
        await model.waitForAlarmOperations()

        #expect(model.canonicalTimer?.status == .completed)
        #expect(!model.hasActiveCompletionAlert)
        #expect(scheduler.operations.contains(.cancel(timerID: staleFocus.id)))

        var freshState = PersistedTimerState.fresh()
        let freshFocus = TestFixtures.timer(status: .running, elapsed: 0, timerID: "timer-fresh-1121")
        freshState.canonicalTimer = freshFocus
        freshState.localTimerOwners[freshFocus.id] = freshState.deviceId
        let freshSuite = "PomodoroughTests.QA065U2Fresh.\(UUID().uuidString)"
        let freshDefaults = try #require(UserDefaults(suiteName: freshSuite))
        defer { freshDefaults.removePersistentDomain(forName: freshSuite) }
        freshDefaults.set(try JSONEncoder.api.encode(freshState), forKey: "timer-state-v2")
        let freshModel = AppModel(defaults: freshDefaults, alarmScheduler: RecordingAlarmScheduler())

        freshModel.completeIfNeeded(timerID: freshFocus.id, at: freshFocus.anchorAt.addingTimeInterval(freshFocus.plannedDuration))
        #expect(freshModel.completionAlertTimerID == freshFocus.id)
        freshModel.clearCompletionAlert(for: "timer-unrelated")
        #expect(freshModel.completionAlertTimerID == freshFocus.id)
        freshModel.clearCompletionAlert(for: freshFocus.id)
        #expect(!freshModel.hasActiveCompletionAlert)
    }

    // MARK: - U4: Join another room disabled while active in room

    @Test @MainActor func joinAnotherRoomDisabledWhileInRoomAndEnabledAfterLeaving() {
        #expect(!RoomMembershipActions.canJoinAnotherRoom(canLeave: true))
        #expect(RoomMembershipActions.canJoinAnotherRoom(canLeave: false))
        #expect(RoomMembershipActions.leaveBeforeJoiningGuidance == "Leave the current room before joining another room.")
        #expect(RoomMembershipActions.joinAccessibilityHint(canLeave: false, hasConflict: false).isEmpty)
        #expect(
            RoomMembershipActions.joinAccessibilityHint(canLeave: true, hasConflict: false)
                == RoomMembershipActions.leaveBeforeJoiningGuidance
        )
        #expect(
            RoomMembershipActions.joinAccessibilityHint(canLeave: true, hasConflict: true)
                == RoomMembershipActions.joinDisabledGuidance(hasConflict: true)
        )
        #expect(
            RoomMembershipActions.joinDisabledGuidance(hasConflict: true)
                != RoomMembershipActions.leaveBeforeJoiningGuidance
        )
    }

    // MARK: - Helpers

    private func emptyGenesis() -> IrohGenesis {
        IrohGenesis(
            canonicalTimer: nil, history: [], tasks: [], durationsMs: .defaults,
            autoStartBreaks: false, hlcWallMs: 0, hlcCounter: 0
        )
    }

    private func serviceContext(roomID: String, secret: Data, deviceID: String) -> IrohServiceContext {
        IrohServiceContext(roomID: roomID, roomSecret: secret, displayName: deviceID)
    }

    private func makeRoomStore(
        secret: Data = Data(0...31),
        genesis: IrohGenesis,
        onRecords: Bool = false
    ) throws -> (IrohRoomStore, String, () -> Void) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("qa065-\(UUID().uuidString)")
        let store = IrohRoomStore(fileURL: dir.appendingPathComponent("rooms.json"), secretStore: MemoryIrohRoomSecretStore())
        let roomID = try IrohProtocolV1.roomID(for: secret)
        var returnState = PersistedTimerState.fresh()
        returnState.deviceId = "device-genesis01"
        let create = onRecords ? store.createRecordRoom : store.createRoom
        _ = try create(roomID, secret, "QA Room", returnState, genesis, .now)
        return (store, roomID, { try? FileManager.default.removeItem(at: dir) })
    }

    private func makeTicket(seed: UInt8) throws -> (String, String) {
        let key = try SecretKey.fromBytes(bytes: Data(repeating: seed, count: 32))
        let addr = EndpointAddr(id: key.public(), relayUrl: nil, addresses: [])
        return (key.public().description, try EndpointTicket.fromAddr(addr: addr).description)
    }

    private func makeUnreachableTicket(seed: UInt8) throws -> (String, String) {
        let key = try SecretKey.fromBytes(bytes: Data(repeating: seed, count: 32))
        let addr = EndpointAddr(id: key.public(), relayUrl: nil, addresses: ["192.0.2.1:9"])
        return (key.public().description, try EndpointTicket.fromAddr(addr: addr).description)
    }

    private func waitUntil(timeout: Duration, condition: @Sendable () -> Bool) async {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }
}

private struct StaticTestEndpointKeyStore: IrohEndpointKeyStoring {
    let secret: Data
    func load() throws -> Data? { secret }
    func save(_ secret: Data) throws {}
}

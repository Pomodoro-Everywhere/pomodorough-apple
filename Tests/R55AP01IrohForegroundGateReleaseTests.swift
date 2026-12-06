import Foundation
import Testing
@testable import Pomodorough

// R55-AP01: in a room with a saved peer, the foreground gate must not stay
// set after a return to the app. The fake below returns what the real room
// service returns: a start that a newer start superseded, a periodic sync
// that already owns the sync slot, and saved peers that do not answer.

private actor R55AP01RoomService: RoomReplicationServing {
    private var observer: RoomSyncObserver?
    private var runningRoomID: String?
    private var runningSyncs = RunningRoomSyncs()
    private var periodicSyncID: UUID?
    private var foregroundAttemptWaits = false
    private var startIsSuperseded = false
    private var periodicSyncOwnsSlotAfterStart = false
    private var ownSyncOutcome = RoomSyncOutcome.synchronizedWithPeer

    func start(_ context: IrohServiceContext) async throws -> String {
        if startIsSuperseded {
            throw IrohEndpointStartNotOwned.superseded
        }
        runningRoomID = context.roomID
        // The real periodic loop takes the sync slot before start returns.
        if periodicSyncOwnsSlotAfterStart, periodicSyncID == nil {
            let syncID = UUID()
            periodicSyncID = syncID
            runningSyncs.begin(syncID)
        }
        return "endpoint-ticket"
    }

    func stop() async {}
    func currentEndpointTicket() async throws -> String { "endpoint-ticket" }
    func markConflict(roomID: String?) async {}
    func join(invite: IrohRoomInvite) async throws {}

    func syncNow() async {
        guard let runningRoomID else { return }
        await observer?(runningRoomID, ownSyncOutcome)
    }

    func foregroundSync() async -> RoomSyncOutcome {
        guard let runningRoomID else { return .startFailed }
        if let periodicSyncID, runningSyncs.isRunning(periodicSyncID) {
            return await withCheckedContinuation { waiter in
                runningSyncs.addWaiter(waiter, to: periodicSyncID)
                foregroundAttemptWaits = true
            }
        }
        await observer?(runningRoomID, ownSyncOutcome)
        return ownSyncOutcome
    }

    func observeSyncOutcomes(_ observer: @escaping RoomSyncObserver) async {
        self.observer = observer
    }
}

extension R55AP01RoomService {
    func setStartIsSuperseded(_ value: Bool) { startIsSuperseded = value }
    func setPeriodicSyncOwnsSlotAfterStart() { periodicSyncOwnsSlotAfterStart = true }
    func setOwnSyncOutcome(_ value: RoomSyncOutcome) { ownSyncOutcome = value }

    func foregroundAttemptIsWaiting() -> Bool { foregroundAttemptWaits }

    /// Ends a periodic sync the way the real service does: the observer
    /// first, then the callers that wait for this sync.
    func finishPeriodicSync(roomID: String, outcome: RoomSyncOutcome) async {
        let syncID = periodicSyncID
        periodicSyncID = nil
        await observer?(roomID, outcome)
        if let syncID { runningSyncs.finish(syncID, outcome: outcome) }
    }
}

@MainActor
private final class R55AP01Clock {
    let anchor = Date(timeIntervalSince1970: 1_784_620_800)
    var elapsed: TimeInterval = 0
    var now: Date { anchor.addingTimeInterval(elapsed) }
}

@MainActor
private final class R55AP01Sleeper {
    private var continuations: [CheckedContinuation<Void, any Error>?] = []
    func sleep(_ duration: Duration) async throws {
        try await withCheckedThrowingContinuation { c in continuations.append(c) }
    }
    func releaseAll() {
        for i in continuations.indices { continuations[i]?.resume(); continuations[i] = nil }
    }
}

@MainActor
private struct R55AP01Fixture {
    let suite: String
    let defaults: UserDefaults
    let directory: URL
    let clock = R55AP01Clock()
    let sleeper = R55AP01Sleeper()
    let roomStore: IrohRoomStore
    let service = R55AP01RoomService()
    let roomID: String

    /// A room with one saved peer and a 60 s focus that runs.
    init() throws {
        suite = "PomodoroughTests.R55AP01.\(UUID().uuidString)"
        defaults = try #require(UserDefaults(suiteName: suite))
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let clock = clock
        roomStore = IrohRoomStore(
            fileURL: directory.appendingPathComponent("iroh-rooms.json"),
            secretStore: MemoryIrohRoomSecretStore(),
            now: { clock.now }
        )
        let secret = Data(0...31)
        roomID = try IrohProtocolV1.roomID(for: secret)
        try seedRoom(secret: secret)
        defaults.set(ReplicationMode.iroh.rawValue, forKey: "replication-mode-v1")
    }

    private func seedRoom(secret: Data) throws {
        var base = PersistedTimerState.fresh()
        base.autoStartBreaks = true
        let timer = CanonicalTimer(
            id: "iroh-ap01-focus", taskId: nil, phase: .focus,
            status: .running, plannedDurationMs: 60_000,
            elapsedAtAnchorMs: 0, anchorAt: clock.anchor,
            startedByDeviceId: base.deviceId,
            lastIntent: TimerIntent(
                type: .start, commandId: "iroh-ap01-start",
                occurredAt: clock.anchor, deviceId: base.deviceId
            )
        )
        _ = try roomStore.createRoom(
            roomID: roomID, roomSecret: secret, name: nil, returnState: base,
            genesis: IrohGenesis(
                canonicalTimer: timer, history: [], tasks: [],
                durationsMs: .defaults, autoStartBreaks: true,
                hlcWallMs: 0, hlcCounter: 0
            ),
            now: clock.anchor
        )
        try roomStore.upsertPeer(
            IrohPeer(
                endpointID: "peer-ap01-0001", endpointTicket: "not-a-ticket",
                deviceID: nil, displayName: nil, lastSeenAt: nil
            ),
            roomID: roomID
        )
    }

    func makeModel() -> AppModel {
        let clock = clock
        let sleeper = sleeper
        let service = service
        return AppModel(
            api: APIClient(
                session: TestFixtures.session(for: suite),
                keychain: StaticTokenStore()
            ),
            defaults: defaults,
            roomStore: roomStore,
            roomServiceFactory: { _ in service },
            alarmScheduler: RecordingAlarmScheduler(),
            completionScheduler: TimerCompletionScheduler(sleep: { try await sleeper.sleep($0) }),
            googleIdentityProvider: RecordingGoogleIdentityProvider(),
            now: { clock.now },
            uptime: { clock.elapsed }
        )
    }

    /// Leaves the app, lets the focus run past its end, and returns.
    func returnAfterTimerEnd(_ model: AppModel) {
        model.setSceneActive(false)
        clock.elapsed = 90
        model.setSceneActive(true)
    }

    func cleanUp() {
        sleeper.releaseAll()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }
}

@MainActor
private func expectFocusCompletedOnce(_ model: AppModel) async {
    await model.waitForAlarmOperations()
    #expect(model.testForegroundSyncPending == false)
    #expect(model.history.count == 1)
    #expect(model.history.first?.phase == .focus)
    #expect(model.history.first?.status == "completed")
    #expect(model.canonicalTimer?.phase == .shortBreak)
}

@MainActor
private func expectGateKept(_ model: AppModel) {
    #expect(model.testForegroundSyncPending == true)
    #expect(model.finish() == false)
    #expect(model.history.isEmpty)
    #expect(model.canonicalTimer?.status == .running)
}

@Suite("R55-AP01 Iroh foreground gate release")
struct R55AP01IrohForegroundGateReleaseTests {
    @Test @MainActor
    func foregroundAttemptSharesRunningPeriodicSync() async throws {
        let fixture = try R55AP01Fixture()
        defer { fixture.cleanUp() }
        await fixture.service.setPeriodicSyncOwnsSlotAfterStart()
        let model = fixture.makeModel()
        fixture.returnAfterTimerEnd(model)
        let refresh = Task { await model.refreshAfterForeground() }
        await waitUntil { await fixture.service.foregroundAttemptIsWaiting() }
        #expect(model.testForegroundSyncPending == true)
        await fixture.service.finishPeriodicSync(roomID: fixture.roomID, outcome: .synchronizedWithPeer)
        await refresh.value
        await expectFocusCompletedOnce(model)
    }

    @Test @MainActor
    func unreachablePeerReleasesGateAndCompletesTimer() async throws {
        let fixture = try R55AP01Fixture()
        defer { fixture.cleanUp() }
        await fixture.service.setOwnSyncOutcome(.noPeerReachable)
        let model = fixture.makeModel()
        fixture.returnAfterTimerEnd(model)
        await model.refreshAfterForeground()
        await expectFocusCompletedOnce(model)
    }

    @Test @MainActor
    func unreachablePeerLetsFinishSucceed() async throws {
        let fixture = try R55AP01Fixture()
        defer { fixture.cleanUp() }
        await fixture.service.setOwnSyncOutcome(.noPeerReachable)
        let model = fixture.makeModel()
        model.setSceneActive(false)
        fixture.clock.elapsed = 30
        model.setSceneActive(true)
        await model.refreshAfterForeground()
        #expect(model.testForegroundSyncPending == false)
        #expect(model.finish(at: fixture.clock.now) == true)
        #expect(model.history.count == 1)
    }

    @Test @MainActor
    func supersededStartKeepsGateUntilWinnerSyncs() async throws {
        let fixture = try R55AP01Fixture()
        defer { fixture.cleanUp() }
        await fixture.service.setStartIsSuperseded(true)
        let model = fixture.makeModel()
        fixture.returnAfterTimerEnd(model)
        await model.refreshAfterForeground()
        expectGateKept(model)
        // The winning start's periodic loop finishes its first sync.
        await fixture.service.finishPeriodicSync(roomID: fixture.roomID, outcome: .noPeerReachable)
        await expectFocusCompletedOnce(model)
    }

    @Test(arguments: [RoomSyncOutcome.conflict, .roomUnavailable])
    @MainActor
    func retainingOutcomeKeepsGateUntilManualSync(outcome: RoomSyncOutcome) async throws {
        let fixture = try R55AP01Fixture()
        defer { fixture.cleanUp() }
        await fixture.service.setOwnSyncOutcome(outcome)
        let model = fixture.makeModel()
        fixture.returnAfterTimerEnd(model)
        await model.refreshAfterForeground()
        expectGateKept(model)
        await model.refreshForPull()
        expectGateKept(model)
        await fixture.service.setOwnSyncOutcome(.synchronizedWithPeer)
        await model.refreshForPull()
        await expectFocusCompletedOnce(model)
    }

    @Test @MainActor
    func laterSyncDoesNotReleaseGateWhileSceneIsInactive() async throws {
        let fixture = try R55AP01Fixture()
        defer { fixture.cleanUp() }
        await fixture.service.setOwnSyncOutcome(.roomUnavailable)
        let model = fixture.makeModel()
        fixture.returnAfterTimerEnd(model)
        await model.refreshAfterForeground()
        model.setSceneActive(false)
        await fixture.service.finishPeriodicSync(roomID: fixture.roomID, outcome: .synchronizedWithPeer)
        #expect(model.testForegroundSyncPending == true)
        #expect(model.history.isEmpty)
    }

    @Test @MainActor
    func syncOfAnotherRoomDoesNotReleaseGate() async throws {
        let fixture = try R55AP01Fixture()
        defer { fixture.cleanUp() }
        await fixture.service.setOwnSyncOutcome(.roomUnavailable)
        let model = fixture.makeModel()
        fixture.returnAfterTimerEnd(model)
        await model.refreshAfterForeground()
        await fixture.service.finishPeriodicSync(roomID: "another-room", outcome: .synchronizedWithPeer)
        expectGateKept(model)
    }
}

@Suite("R55-AP01 running room syncs")
struct R55AP01RunningRoomSyncsTests {
    private actor SyncSlot {
        private var runningSyncs = RunningRoomSyncs()
        private var waiterCount = 0

        func begin(_ syncID: UUID) { runningSyncs.begin(syncID) }
        func isRunning(_ syncID: UUID) -> Bool { runningSyncs.isRunning(syncID) }
        func finish(_ syncID: UUID, outcome: RoomSyncOutcome) {
            runningSyncs.finish(syncID, outcome: outcome)
        }
        func outcome(of syncID: UUID) async -> RoomSyncOutcome {
            await withCheckedContinuation {
                runningSyncs.addWaiter($0, to: syncID)
                waiterCount += 1
            }
        }
        func waiters() -> Int { waiterCount }
    }

    @Test
    func waitersShareTheOutcomeOfTheirSyncOnly() async {
        let slot = SyncSlot()
        let periodic = UUID()
        let other = UUID()
        await slot.begin(periodic)
        await slot.begin(other)
        async let first = slot.outcome(of: periodic)
        async let second = slot.outcome(of: periodic)
        await waitUntil { await slot.waiters() >= 2 }
        await slot.finish(other, outcome: .conflict)
        #expect(await slot.isRunning(periodic))
        await slot.finish(periodic, outcome: .noPeerReachable)
        #expect(await first == .noPeerReachable)
        #expect(await second == .noPeerReachable)
        #expect(await slot.isRunning(periodic) == false)
    }

    @Test
    func waiterForSyncThatIsNotRunningGetsNoAnswerAtOnce() async {
        let slot = SyncSlot()
        #expect(await slot.outcome(of: UUID()) == .roomUnavailable)
    }

    @Test
    func onlyAnsweredSyncsReleaseTheForegroundGate() {
        let releasing: [RoomSyncOutcome] = [.synchronizedWithPeer, .noSavedPeer, .noPeerReachable]
        let retaining: [RoomSyncOutcome] = [.conflict, .startFailed, .roomUnavailable]
        #expect(releasing.map(\.releasesForegroundGate) == [true, true, true])
        #expect(retaining.map(\.releasesForegroundGate) == [false, false, false])
    }
}

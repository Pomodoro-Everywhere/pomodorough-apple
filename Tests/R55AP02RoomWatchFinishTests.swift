import Foundation
import Testing
@testable import Pomodorough

// R55-AP02, room mode: a Watch Finish that meets the foreground gate runs one
// typed room sync for the command (the R55-AP01 outcome, not its observer
// safety net). Synchronized, or no peer reachable without a conflict, lets
// the Finish apply to the timer the Watch named; a conflict or a failed start
// records a typed refusal.

private enum R55AP02RoomError: Error {
    case endpointUnavailable
}

private actor R55AP02RoomService: RoomReplicationServing {
    private(set) var started = 0
    private(set) var stopped = 0
    private(set) var synced = 0
    private var startError: R55AP02RoomError?
    private var syncOutcome = RoomSyncOutcome.synchronizedWithPeer
    private var holdsSync = false
    private var heldSyncs: [CheckedContinuation<Void, Never>] = []

    func configure(outcome: RoomSyncOutcome, startError: R55AP02RoomError? = nil, holdsSync: Bool = false) {
        syncOutcome = outcome
        self.startError = startError
        self.holdsSync = holdsSync
    }

    func releaseHeldSyncs() {
        holdsSync = false
        heldSyncs.forEach { $0.resume() }
        heldSyncs.removeAll()
    }

    func start(_ context: IrohServiceContext) async throws -> String {
        started += 1
        if let startError { throw startError }
        return "endpoint-ticket"
    }

    func stop() async { stopped += 1 }
    func currentEndpointTicket() async throws -> String { "endpoint-ticket" }
    func syncNow() async {}
    func foregroundSync() async -> RoomSyncOutcome {
        synced += 1
        if holdsSync { await withCheckedContinuation { heldSyncs.append($0) } }
        return syncOutcome
    }
    func markConflict(roomID: String?) async {}
    func join(invite: IrohRoomInvite) async throws {}
}

@MainActor
private final class R55AP02RoomClock {
    let anchor = Date(timeIntervalSince1970: 1_784_620_800)
    var elapsed: TimeInterval = 5
    var now: Date { anchor.addingTimeInterval(elapsed) }
}

/// A room phone with a running focus timer whose scene is inactive, so the
/// foreground gate is set. On iOS the room service is stopped. On macOS an
/// inactive scene keeps the room service running, so the scene change
/// starts it once before a test runs.
@MainActor
private struct R55AP02RoomPhone {
    static let timerID = "r55-ap02-room-focus"
#if os(iOS)
    static let sceneStarts = 0
#else
    static let sceneStarts = 1
#endif
    let suite = "PomodoroughTests.R55AP02Room.\(UUID().uuidString)"
    let defaults: UserDefaults
    let directory: URL
    let clock = R55AP02RoomClock()
    let roomStore: IrohRoomStore
    let service = R55AP02RoomService()

    init() throws {
        defaults = try #require(UserDefaults(suiteName: suite))
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let clock = clock
        roomStore = IrohRoomStore(
            fileURL: directory.appendingPathComponent("iroh-rooms.json"),
            secretStore: MemoryIrohRoomSecretStore(),
            now: { clock.now }
        )
    }

    func inactivePhone() async throws -> AppModel {
        try seedRunningFocus()
        let model = makeModel()
        model.setSceneActive(false)
        let service = service
        try await r55ap02Eventually { await service.started == Self.sceneStarts }
        try #require(model.replicationMode == .iroh)
        try #require(model.testForegroundSyncPending)
        try #require(model.finish() == false, "the gate refuses a plain finish")
        return model
    }

    private func seedRunningFocus() throws {
        let base = PersistedTimerState.fresh()
        let timer = CanonicalTimer(
            id: Self.timerID, taskId: nil, phase: .focus,
            status: .running, plannedDurationMs: 60_000,
            elapsedAtAnchorMs: 0, anchorAt: clock.anchor,
            startedByDeviceId: base.deviceId,
            lastIntent: TimerIntent(
                type: .start, commandId: "r55-ap02-room-start",
                occurredAt: clock.anchor, deviceId: base.deviceId
            )
        )
        let secret = Data(0...31)
        _ = try roomStore.createRoom(
            roomID: IrohProtocolV1.roomID(for: secret), roomSecret: secret,
            name: nil, returnState: base,
            genesis: IrohGenesis(
                canonicalTimer: timer, history: [], tasks: [],
                durationsMs: .defaults, autoStartBreaks: false,
                hlcWallMs: 0, hlcCounter: 0
            ),
            now: clock.anchor
        )
        defaults.set(ReplicationMode.iroh.rawValue, forKey: "replication-mode-v1")
    }

    private func makeModel() -> AppModel {
        let clock = clock
        let service = service
        return AppModel(
            api: APIClient(session: TestFixtures.session(for: suite), keychain: StaticTokenStore()),
            defaults: defaults,
            roomStore: roomStore,
            roomServiceFactory: { _ in service },
            alarmScheduler: RecordingAlarmScheduler(),
            completionScheduler: TimerCompletionScheduler(sleep: { _ in try await Task.sleep(for: .seconds(3_600)) }),
            googleIdentityProvider: RecordingGoogleIdentityProvider(),
            now: { clock.now },
            uptime: { clock.elapsed }
        )
    }

    func cleanUp() async {
        await service.releaseHeldSyncs()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }
}

@Suite("R55-AP02 room Watch Finish under the foreground gate")
struct R55AP02RoomWatchFinishTests {
    @Test(arguments: [RoomSyncOutcome.synchronizedWithPeer, .noPeerReachable])
    @MainActor
    func releasingOutcomeAppliesFinish(outcome: RoomSyncOutcome) async throws {
        let phone = try R55AP02RoomPhone()
        let model = try await phone.inactivePhone()
        await phone.service.configure(outcome: outcome)
        let command = r55ap02WatchFinish(for: model)
        let applied = await model.applyWatchFinish(command)
        await phone.cleanUp()
        #expect(applied)
        #expect(await phone.service.synced == 1, "one typed sync for the command")
        #expect(model.history.count == 1)
        #expect(model.history.first?.timerId == R55AP02RoomPhone.timerID)
        #expect(model.makeWatchSnapshot().commandRefusal == nil)
        #expect(model.testForegroundSyncPending, "the gate stays set while the scene is inactive")
#if os(iOS)
        #expect(await phone.service.stopped >= 1, "the room service stops again while inactive")
#else
        #expect(await phone.service.stopped == 0, "macOS keeps the room service running while inactive")
#endif
    }

    @Test(arguments: [RoomSyncOutcome.conflict, .startFailed])
    @MainActor
    func retainingOutcomeRefusesWithTypedReason(outcome: RoomSyncOutcome) async throws {
        let phone = try R55AP02RoomPhone()
        let model = try await phone.inactivePhone()
        let startError: R55AP02RoomError? = outcome == .startFailed ? .endpointUnavailable : nil
        await phone.service.configure(outcome: outcome, startError: startError)
        let command = r55ap02WatchFinish(for: model)
        let applied = await model.applyWatchFinish(command)
        await phone.cleanUp()
        #expect(!applied)
        #expect(
            await phone.service.started == R55AP02RoomPhone.sceneStarts + 1,
            "one sync attempt for the command"
        )
        #expect(model.history.isEmpty)
        #expect(model.canonicalTimer?.status == .running)
        #expect(model.makeWatchSnapshot().commandRefusal == WatchCommandRefusal(
            commandId: command.id, reason: .finishNeedsPhoneSync
        ))
        #expect(model.testForegroundSyncPending)
    }

    @Test @MainActor
    func timerChangedDuringSyncIsIgnored() async throws {
        let phone = try R55AP02RoomPhone()
        let model = try await phone.inactivePhone()
        await phone.service.configure(outcome: .synchronizedWithPeer, holdsSync: true)
        let command = r55ap02WatchFinish(for: model)
        let finishTask = Task { await model.applyWatchFinish(command) }
        try await r55ap02Eventually { await phone.service.synced == 1 }
        #expect(model.pause(at: phone.clock.now), "Pause is not gated")
        await phone.service.releaseHeldSyncs()
        let applied = await finishTask.value
        await phone.cleanUp()
        #expect(!applied)
        #expect(model.history.isEmpty)
        #expect(model.canonicalTimer?.status == .paused)
        #expect(model.makeWatchSnapshot().commandRefusal == nil, "stale target: ignored, not refused")
    }

    @Test @MainActor
    func secondFinishDuringSyncJoinsIt() async throws {
        let phone = try R55AP02RoomPhone()
        let model = try await phone.inactivePhone()
        await phone.service.configure(outcome: .synchronizedWithPeer, holdsSync: true)
        let first = r55ap02WatchFinish(for: model)
        let second = r55ap02WatchFinish(for: model)
        let firstTask = Task { await model.applyWatchFinish(first) }
        try await r55ap02Eventually { await phone.service.synced == 1 }
        let secondTask = Task { await model.applyWatchFinish(second) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await phone.service.synced == 1, "the second Finish starts no second sync")
        #expect(await phone.service.started == R55AP02RoomPhone.sceneStarts + 1)
        await phone.service.releaseHeldSyncs()
        let results = [await firstTask.value, await secondTask.value]
        await phone.cleanUp()
        #expect(results == [true, true])
        #expect(await phone.service.synced == 1)
        #expect(model.history.count == 1)
    }
}

import Foundation
import IrohLib
import Testing
@testable import Pomodorough

// R55-AP04: one return to the foreground asks the room service to start
// twice (scene active, then the foreground attempt). The real service must
// bind one endpoint, and a start that a stop or another room replaced is an
// expected outcome, not a failure report.

/// Endpoint keys for the real service. It can hold one `load()` call, which
/// keeps the service actor busy just before `Endpoint.bind`, so a test can
/// queue a competing call behind a start that is in flight. It can also fail
/// one `load()` call, which fails that start before its first suspension.
private final class R55AP04EndpointKeys: IrohEndpointKeyStoring, @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private var holdsNextLoad = false
    private var failsNextLoad = false
    private var holding = false
    private var heldLoads = 0

    func holdNextLoad() {
        lock.withLock { holdsNextLoad = true }
    }

    func failNextLoad() {
        lock.withLock { failsNextLoad = true }
    }

    var isHoldingLoad: Bool { lock.withLock { holding } }

    /// The loads that have held so far, the one holding now included.
    var heldLoadCount: Int { lock.withLock { heldLoads } }

    func release() { gate.signal() }

    func load() throws -> Data? {
        let (holds, fails) = lock.withLock {
            defer { (holdsNextLoad, failsNextLoad) = (false, false) }
            holding = holdsNextLoad
            if holdsNextLoad { heldLoads += 1 }
            return (holdsNextLoad, failsNextLoad)
        }
        if holds {
            // Bounded so a broken test cannot hang the run.
            _ = gate.wait(timeout: .now() + 10)
            lock.withLock { holding = false }
        }
        if fails { throw R55AP04EndpointFailure.keysUnavailable }
        return Data(repeating: 4, count: 32)
    }

    func save(_ key: Data) throws {}
}

/// Forwards to the real service and counts the start calls on the main
/// actor, so a test can wait until every caller has seen its outcome.
@MainActor
private final class R55AP04CountingService: RoomReplicationServing {
    let real: IrohReplicationService
    private(set) var startCalls = 0
    private(set) var startsSettled = 0

    init(real: IrohReplicationService) { self.real = real }

    func start(_ context: IrohServiceContext) async throws -> String {
        startCalls += 1
        defer { startsSettled += 1 }
        return try await real.start(context)
    }

    func stop() async { await real.stop() }
    func currentEndpointTicket() async throws -> String { try await real.currentEndpointTicket() }
    func syncNow() async { await real.syncNow() }
    func foregroundSync() async -> RoomSyncOutcome { await real.foregroundSync() }
    func observeSyncOutcomes(_ observer: @escaping RoomSyncObserver) async {
        await real.observeSyncOutcomes(observer)
    }
    func markConflict(roomID: String?) async { await real.markConflict(roomID: roomID) }
    func join(invite: IrohRoomInvite) async throws { try await real.join(invite: invite) }
}

private func r55AP04RecordCaptures() -> LockedTestValue<[String]> {
    let recorded = LockedTestValue<[String]>([])
    SentryCapture.setTestBackend { error in
        var current = recorded.value
        current.append(error.localizedDescription)
        recorded.value = current
    }
    return recorded
}

private func r55AP04Context(secretByte: UInt8) throws -> IrohServiceContext {
    let secret = Data(repeating: secretByte, count: 32)
    return IrohServiceContext(
        roomID: try IrohProtocolV1.roomID(for: secret), roomSecret: secret,
        deviceID: "device-r55-ap04", displayName: nil, platform: "ios"
    )
}

private func r55AP04StartingCount(_ statuses: LockedTestValue<[IrohConnectionStatus]>) -> Int {
    statuses.value.filter { $0 == .starting }.count
}

/// Holds the main actor inside one status. The service then waits for the
/// main actor at that status while its own actor stays free, so a test that
/// runs off the main actor can run a competing call at exactly that point.
private final class R55AP04MainActorStatusHold: @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private var matches: (@Sendable (IrohConnectionStatus) -> Bool)?
    private var holding = false

    func hold(when matches: @escaping @Sendable (IrohConnectionStatus) -> Bool) {
        lock.withLock { self.matches = matches }
    }

    var isHolding: Bool { lock.withLock { holding } }

    func release() { gate.signal() }

    /// Runs on the main actor for every status the service reports.
    func pass(_ status: IrohConnectionStatus) {
        let holds = lock.withLock {
            guard let matches, matches(status) else { return false }
            self.matches = nil
            holding = true
            return true
        }
        guard holds else { return }
        // Bounded so a broken test cannot hang the run.
        _ = gate.wait(timeout: .now() + 10)
        lock.withLock { holding = false }
    }
}

/// `waitUntil` for a test that holds the main actor: the condition runs off it.
private func r55AP04PollOffMain(
    sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: @Sendable () async -> Bool
) async {
    let deadline = ContinuousClock.now.advanced(by: .seconds(10))
    while ContinuousClock.now < deadline {
        if await condition() { return }
        await Task.yield()
    }
    Issue.record("Condition not met within 10 seconds", sourceLocation: sourceLocation)
}

@MainActor
private struct R55AP04ModelFixture {
    let suite = "PomodoroughTests.R55AP04.\(UUID().uuidString)"
    let defaults: UserDefaults
    let directory: URL
    let roomStore: IrohRoomStore
    let statuses = LockedTestValue<[IrohConnectionStatus]>([])
    let counting = LockedTestValue<R55AP04CountingService?>(nil)

    /// An active room with no saved peer, in room mode.
    init() throws {
        defaults = try #require(UserDefaults(suiteName: suite))
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        roomStore = IrohRoomStore(
            fileURL: directory.appendingPathComponent("iroh-rooms.json"),
            secretStore: MemoryIrohRoomSecretStore()
        )
        let context = try r55AP04Context(secretByte: 11)
        let base = PersistedTimerState.fresh()
        _ = try roomStore.createRoom(
            roomID: context.roomID, roomSecret: context.roomSecret, name: nil, returnState: base,
            genesis: IrohGenesis(
                canonicalTimer: nil, history: [], tasks: [], durationsMs: .defaults,
                autoStartBreaks: false, hlcWallMs: 0, hlcCounter: 0
            )
        )
        defaults.set(ReplicationMode.iroh.rawValue, forKey: "replication-mode-v1")
    }

    /// The model drives the real room service on direct addresses only.
    func makeModel() -> AppModel {
        let (roomStore, statuses, counting) = (roomStore, statuses, counting)
        return AppModel(
            api: APIClient(session: TestFixtures.session(for: suite), keychain: StaticTokenStore()),
            defaults: defaults,
            roomStore: roomStore,
            roomServiceFactory: { handlers in
                let real = IrohReplicationService(
                    store: roomStore, keyStore: R55AP04EndpointKeys(), network: .directOnly,
                    statusHandler: { status in
                        statuses.value.append(status)
                        handlers.status(status)
                    },
                    projectionHandler: handlers.projection
                )
                let service = R55AP04CountingService(real: real)
                counting.value = service
                return service
            },
            alarmScheduler: RecordingAlarmScheduler(),
            googleIdentityProvider: RecordingGoogleIdentityProvider()
        )
    }

    func cleanUp() async {
        await counting.value?.real.stop()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }
}

@Suite("R55-AP04 one room service start per foreground return", .serialized, .sentryCaptureScope)
struct R55AP04ForegroundSingleStartTests {
    // As `PomodoroughApp.onChange(of: scenePhase)` does: the scene becomes
    // active, then a task runs the foreground attempt.
    @Test @MainActor
    func foregroundReturnBindsOnceAndReportsNothing() async throws {
        let recorded = r55AP04RecordCaptures()
        defer { SentryCapture.resetForTesting() }
        let fixture = try R55AP04ModelFixture()
        let model = fixture.makeModel()
        model.setSceneActive(false)
#if os(iOS)
        let expectedStartCalls = 2
        // The app was in the background: its stop has run.
        await waitUntil { fixture.statuses.value.contains(.stopped) }
#else
        // On macOS the inactive scene also keeps the room service running.
        let expectedStartCalls = 3
        await waitUntil { fixture.counting.value?.startsSettled == 1 }
#endif
        model.setSceneActive(true)
        await Task { await model.refreshAfterForeground() }.value
        #expect(model.testForegroundSyncPending == false)
        await waitUntil {
            guard let service = fixture.counting.value else { return false }
            return service.startCalls >= expectedStartCalls
                && service.startsSettled == service.startCalls
        }
        #expect(fixture.counting.value?.startCalls == expectedStartCalls)
        #expect(r55AP04StartingCount(fixture.statuses) == 1)
        #expect(recorded.value.isEmpty)
        if case .unavailable = model.irohStatus {
            Issue.record("The room shows unavailable while its service runs")
        }
        await fixture.cleanUp()
    }
}

/// The real service on direct addresses only, with gated endpoint keys.
private struct R55AP04ServiceFixture {
    let keys = R55AP04EndpointKeys()
    let mainHold = R55AP04MainActorStatusHold()
    let statuses = LockedTestValue<[IrohConnectionStatus]>([])
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("R55AP04Service-\(UUID().uuidString)")
    let service: IrohReplicationService

    init() {
        let (statuses, mainHold) = (statuses, mainHold)
        service = IrohReplicationService(
            store: IrohRoomStore(
                fileURL: directory.appendingPathComponent("rooms.json"),
                secretStore: MemoryIrohRoomSecretStore()
            ),
            keyStore: keys, network: .directOnly,
            statusHandler: { status in
                statuses.value.append(status)
                mainHold.pass(status)
            },
            projectionHandler: { _, _ in }
        )
    }

    var startingCount: Int { r55AP04StartingCount(statuses) }
    var stoppedCount: Int { statuses.value.filter { $0 == .stopped }.count }

    /// Starts `context` and waits until its endpoint start holds the service
    /// actor just before it binds.
    @MainActor
    func startHeld(_ context: IrohServiceContext) async -> Task<String, any Error> {
        keys.holdNextLoad()
        let service = service
        let started = Task { try await service.start(context) }
        await waitUntil { keys.isHoldingLoad }
        return started
    }

    /// Runs `call` so that it queues behind the held start. The call enters
    /// the service actor straight from the main actor, in the same main-actor
    /// job that marks it entered. So once this test sees it entered, the call
    /// already waits in the service actor's queue.
    @MainActor
    func queue<T: Sendable>(
        _ call: @escaping @MainActor @Sendable () async throws -> T
    ) async -> Task<T, any Error> {
        let entered = LockedTestValue(false)
        let queued = Task { @MainActor in
            entered.value = true
            return try await call()
        }
        await waitUntil { entered.value }
        return queued
    }

    func cleanUp() async {
        keys.release()
        mainHold.release()
        await service.stop()
        try? FileManager.default.removeItem(at: directory)
    }
}

@Suite("R55-AP04 room service start in flight", .serialized, .sentryCaptureScope)
struct R55AP04StartInFlightTests {
    @Test(.mainActorTimeBounded) @MainActor
    func sameRoomStartSharesTheBindInFlight() async throws {
        let fixture = R55AP04ServiceFixture()
        let context = try r55AP04Context(secretByte: 21)
        let service = fixture.service
        let first = await fixture.startHeld(context)
        let second = await fixture.queue { try await service.start(context) }
        fixture.keys.release()
        let firstTicket = try await first.value
        #expect(try await second.value == firstTicket)
        #expect(fixture.startingCount == 1)
        await fixture.cleanUp()
    }

    // A room change during the start is a real reason to restart.
    @Test(.mainActorTimeBounded) @MainActor
    func startForAnotherRoomReplacesTheStartInFlight() async throws {
        let fixture = R55AP04ServiceFixture()
        let roomA = try r55AP04Context(secretByte: 22)
        let roomB = try r55AP04Context(secretByte: 23)
        let service = fixture.service
        let first = await fixture.startHeld(roomA)
        let second = await fixture.queue { try await service.start(roomB) }
        fixture.keys.release()
        let ticketB = try await second.value
        await #expect(throws: IrohEndpointStartNotOwned.superseded) { try await first.value }
        // Room B runs: starting it again binds nothing new.
        #expect(try await service.start(roomB) == ticketB)
        #expect(try await service.currentEndpointTicket() == ticketB)
        #expect(fixture.startingCount == 2)
        await fixture.cleanUp()
    }

    // Leaving the foreground (or the room) during the start, then coming
    // back, must bind again instead of sharing the start that the stop ended.
    @Test(.mainActorTimeBounded) @MainActor
    func startAfterStopDuringBindBindsAgain() async throws {
        let fixture = R55AP04ServiceFixture()
        let context = try r55AP04Context(secretByte: 24)
        let service = fixture.service
        let first = await fixture.startHeld(context)
        let stopped = await fixture.queue { await service.stop() }
        let restarted = await fixture.queue { try await service.start(context) }
        fixture.keys.release()
        try await stopped.value
        let ticket = try await restarted.value
        await #expect(throws: IrohEndpointStartNotOwned.superseded) { try await first.value }
        #expect(try await service.currentEndpointTicket() == ticket)
        #expect(fixture.startingCount == 2)
        await fixture.cleanUp()
    }

    // A stop during the start ends that start: nothing stays bound, and the
    // start reports that it was replaced.
    @Test(.mainActorTimeBounded) @MainActor
    func stopDuringStartLeavesNothingBound() async throws {
        let fixture = R55AP04ServiceFixture()
        let context = try r55AP04Context(secretByte: 19)
        let service = fixture.service
        let started = await fixture.startHeld(context)
        let stopped = await fixture.queue { await service.stop() }
        fixture.keys.release()
        try await stopped.value
        await #expect(throws: IrohEndpointStartNotOwned.superseded) { try await started.value }
        await #expect(throws: (any Error).self) { try await service.currentEndpointTicket() }
        #expect(fixture.startingCount == 1)
        await fixture.cleanUp()
    }

    // A failed start is no longer in flight: the next start for the same
    // room binds again instead of sharing the failure.
    @Test @MainActor
    func startAfterAFailedStartBindsAgain() async throws {
        let fixture = R55AP04ServiceFixture()
        let context = try r55AP04Context(secretByte: 20)
        let service = fixture.service
        fixture.keys.failNextLoad()
        await #expect(throws: R55AP04EndpointFailure.keysUnavailable) { try await service.start(context) }
        let ticket = try await service.start(context)
        #expect(try await service.currentEndpointTicket() == ticket)
        #expect(fixture.startingCount == 2)
        await fixture.cleanUp()
    }

    // Two starts queue behind a start in flight, so the second replaces the
    // first before the first one's task runs. The replaced start must not
    // touch the service (no stop is reported) and must not end the newer
    // start in flight that a later same-room start shares.
    @Test(.mainActorTimeBounded) @MainActor
    func replacedStartLeavesTheNewerStartAlone() async throws {
        let fixture = R55AP04ServiceFixture()
        let (roomX, roomA, roomB) = try (
            r55AP04Context(secretByte: 25), r55AP04Context(secretByte: 26), r55AP04Context(secretByte: 27)
        )
        let service = fixture.service
        let first = await fixture.startHeld(roomX)
        let replaced = await fixture.queue { try await service.start(roomA) }
        let newer = await fixture.queue { try await service.start(roomB) }
        fixture.keys.holdNextLoad()
        fixture.keys.release()
        // The newer start holds just before its bind; the replaced one ended.
        await waitUntil { fixture.keys.heldLoadCount == 2 }
        let shared = await fixture.queue { try await service.start(roomB) }
        fixture.keys.release()
        let ticket = try await newer.value
        #expect(try await shared.value == ticket)
        await #expect(throws: IrohEndpointStartNotOwned.superseded) { try await replaced.value }
        await #expect(throws: IrohEndpointStartNotOwned.superseded) { try await first.value }
        #expect(fixture.startingCount == 2)
        #expect(fixture.stoppedCount == 2, "only the starts that ran close the endpoint")
        await fixture.cleanUp()
    }

    // One failed start is one failure. A bind failure (the only failure
    // left after the shared start's first suspension) reaches the calls
    // that shared it as not owned; a superseded start stays superseded.
    @Test func sharedStartOutcomeKeepsOneOwner() async throws {
        let bound = PendingEndpointStart(id: UUID(), roomID: "room", task: Task { "ticket" })
        #expect(try await bound.sharedTicket() == "ticket")
        let failed = PendingEndpointStart(
            id: UUID(), roomID: "room", task: Task { throw R55AP04EndpointFailure.bindFailed }
        )
        await #expect(throws: IrohEndpointStartNotOwned.sharedStartFailed) { try await failed.sharedTicket() }
        let superseded = PendingEndpointStart(
            id: UUID(), roomID: "room", task: Task { throw IrohEndpointStartNotOwned.superseded }
        )
        await #expect(throws: IrohEndpointStartNotOwned.superseded) { try await superseded.sharedTicket() }
    }
}

// The real service with the main actor held inside one status, so a
// competing call runs while a start waits at that status. These tests run
// off the main actor.
@Suite("R55-AP04 room service start replaced at a status", .serialized, .sentryCaptureScope)
struct R55AP04StartReplacedAtStatusTests {
    // The stop runs after the start has stored its endpoint and while it
    // reports listening. The caller must not get the stopped endpoint's ticket.
    @Test
    func stopWhileTheStartReportsListeningEndsIt() async throws {
        let fixture = R55AP04ServiceFixture()
        let context = try r55AP04Context(secretByte: 28)
        let service = fixture.service
        fixture.mainHold.hold { status in
            if case .listening = status { return true }
            return false
        }
        let started = Task.detached { try await service.start(context) }
        await r55AP04PollOffMain { fixture.mainHold.isHolding }
        let stopped = Task.detached { await service.stop() }
        // The stop has cleared the stored endpoint.
        await r55AP04PollOffMain { (try? await service.currentEndpointTicket()) == nil }
        fixture.mainHold.release()
        await #expect(throws: IrohEndpointStartNotOwned.superseded) { try await started.value }
        await stopped.value
        await #expect(throws: (any Error).self) { try await service.currentEndpointTicket() }
        await fixture.cleanUp()
    }

    // The stop runs while the start closes the previous endpoint, after its
    // first ownership check. The start must end there, before it reports
    // starting or binds.
    @Test @available(iOS 26.0, macOS 26.0, *)
    func stopWhileTheStartClosesTheOldEndpointEndsIt() async throws {
        let fixture = R55AP04ServiceFixture()
        let context = try r55AP04Context(secretByte: 29)
        let service = fixture.service
        fixture.mainHold.hold { $0 == .stopped }
        let started = Task.detached { try await service.start(context) }
        await r55AP04PollOffMain { fixture.mainHold.isHolding }
        // An immediate task has entered the service actor's queue when it
        // returns, ahead of the start that resumes after the release.
        let stopped = Task.immediate(priority: .high) { await service.stop() }
        fixture.mainHold.release()
        await #expect(throws: IrohEndpointStartNotOwned.superseded) { try await started.value }
        await stopped.value
        #expect(fixture.startingCount == 0, "the replaced start reports nothing after its close")
        await fixture.cleanUp()
    }
}

/// A room service whose start always fails with the error it holds. It runs
/// on the main actor like the controller, so the catch block of a start site
/// has run by the time a test on the main actor sees the start counted.
@MainActor
private final class R55AP04FailingStartService: RoomReplicationServing {
    private var error: any Error
    private(set) var startCalls = 0

    init(error: any Error) { self.error = error }

    func failStarts(with error: any Error) { self.error = error }

    func start(_ context: IrohServiceContext) async throws -> String {
        startCalls += 1
        throw error
    }

    func stop() async {}
    func currentEndpointTicket() async throws -> String { "endpoint-ticket" }
    func syncNow() async {}
    func markConflict(roomID: String?) async {}
    func join(invite: IrohRoomInvite) async throws {}
}

private enum R55AP04EndpointFailure: Error {
    case bindFailed
    case keysUnavailable
}

private func r55AP04IsFailure(_ transition: RoomReplicationTransition) -> Bool {
    if case .failed = transition { return true }
    return false
}

@MainActor
private struct R55AP04ControllerFixture {
    let controller: RoomReplicationController
    let service: R55AP04FailingStartService
    let events = LockedTestValue<[RoomReplicationEvent]>([])
    let environment = RoomReplicationEnvironment(deviceID: "device-r55-ap04", displayName: nil, platform: "ios")

    /// In room mode the store holds an active room. In centralized mode it
    /// holds no room, so a test can create or join one.
    init(startError: any Error, mode: ReplicationMode = .iroh) throws {
        let store = IrohRoomStore(
            fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("R55AP04Controller-\(UUID().uuidString)")
                .appendingPathComponent("rooms.json"),
            secretStore: MemoryIrohRoomSecretStore()
        )
        let context = try r55AP04Context(secretByte: 31)
        let base = PersistedTimerState.fresh()
        let genesis = IrohGenesis(
            canonicalTimer: nil, history: [], tasks: [], durationsMs: .defaults,
            autoStartBreaks: false, hlcWallMs: 0, hlcCounter: 0
        )
        if mode == .iroh {
            _ = try store.createRoom(
                roomID: context.roomID, roomSecret: context.roomSecret, name: nil,
                returnState: base, genesis: genesis
            )
        }
        let service = R55AP04FailingStartService(error: startError)
        self.service = service
        let events = events
        controller = RoomReplicationController(
            mode: mode,
            dependencies: Self.dependencies(store: store, service: service, base: base, genesis: genesis),
            eventHandler: { event in events.value.append(event) },
            operationHandler: { _ in }
        )
    }

    private static func dependencies(
        store: IrohRoomStore, service: R55AP04FailingStartService,
        base: PersistedTimerState, genesis: IrohGenesis
    ) -> RoomReplicationController.Dependencies {
        RoomReplicationController.Dependencies(
            roomStore: store,
            retryDelay: .seconds(5),
            centralizedState: {
                RoomReplicationCentralizedState(
                    sessionGeneration: 0, isSignedIn: false, isWorkspaceMutationBlocked: false,
                    isSessionVerified: false, localRevision: 0, isSyncing: false,
                    isTimerActive: false, isHistoryResolutionBlocking: false
                )
            },
            workspaceSnapshot: { RoomReplicationWorkspaceSnapshot(state: base, genesis: genesis) },
            revisionEvents: { AsyncThrowingStream { $0.finish() } },
            sleep: { _ in throw CancellationError() },
            secureRandomBytes: { _ in Data(repeating: 7, count: 32) },
            encodeInvite: { _, _, _, _ in "encoded-invite" },
            makeService: { _ in service }
        )
    }

    var unavailableEvents: Int {
        events.value.filter {
            if case .statusChanged(.unavailable) = $0 { return true }
            return false
        }.count
    }

    /// Every start site of a foreground return: the scene becomes active,
    /// the foreground attempt, then the scheduled start. The scene and the
    /// scheduled start run in their own tasks. The service throws on the
    /// main actor without a suspension, so each catch block has run once its
    /// start is counted.
    func runEveryStartSite() async -> RoomReplicationForegroundAction {
        controller.setSceneActive(true, environment: environment)
        let action = await controller.refreshAfterForeground(environment: environment)
        controller.scheduleIrohStartup(environment: environment)
        let service = service
        await waitUntil { service.startCalls == 3 }
        return action
    }

    func createRoom() async -> RoomReplicationTransition {
        await controller.createRoom(name: "", environment: environment)
    }

    func joinRoom() async throws -> RoomReplicationTransition {
        let invited = try r55AP04Context(secretByte: 32)
        let identity = try SecretKey.fromBytes(bytes: Data(repeating: 41, count: 32))
        let address = EndpointAddr(id: identity.public(), relayUrl: nil, addresses: [])
        let invite = try IrohRoomInvite(
            roomID: invited.roomID, roomName: nil,
            endpointTicket: try EndpointTicket.fromAddr(addr: address).description,
            roomSecret: invited.roomSecret
        ).encoded()
        return await controller.joinRoom(inviteText: invite, environment: environment)
    }
}

@Suite("R55-AP04 start outcome reports", .serialized, .sentryCaptureScope)
struct R55AP04StartReportTests {
    @Test(arguments: [IrohEndpointStartNotOwned.superseded, .sharedStartFailed])
    @MainActor
    func startThatIsNotOwnedIsExpected(reason: IrohEndpointStartNotOwned) async throws {
        let recorded = r55AP04RecordCaptures()
        defer { SentryCapture.resetForTesting() }
        let fixture = try R55AP04ControllerFixture(startError: reason)
        #expect(await fixture.runEveryStartSite() == .none)
        #expect(fixture.service.startCalls == 3)
        #expect(fixture.unavailableEvents == 0)
        #expect(recorded.value.isEmpty)
        // The owner's failure is still reported by the same controller.
        fixture.service.failStarts(with: R55AP04EndpointFailure.bindFailed)
        #expect(await fixture.controller.refreshAfterForeground(environment: fixture.environment) == .none)
        #expect(fixture.unavailableEvents == 1)
        #expect(recorded.value.count == 1)
    }

    @Test @MainActor
    func ownedStartFailureIsReportedAtEverySite() async throws {
        let recorded = r55AP04RecordCaptures()
        defer { SentryCapture.resetForTesting() }
        let fixture = try R55AP04ControllerFixture(startError: R55AP04EndpointFailure.bindFailed)
        #expect(await fixture.runEveryStartSite() == .none)
        #expect(fixture.service.startCalls == 3)
        #expect(fixture.unavailableEvents == 3)
        #expect(recorded.value.count == 3)
    }

    // A create or a join whose start a stop or another start replaced still
    // fails for the user, but it sends no report. The owner's failure does.
    @Test(arguments: [IrohEndpointStartNotOwned.superseded, .sharedStartFailed])
    @MainActor
    func createOrJoinThatIsNotOwnedSendsNoReport(reason: IrohEndpointStartNotOwned) async throws {
        let recorded = r55AP04RecordCaptures()
        defer { SentryCapture.resetForTesting() }
        let fixture = try R55AP04ControllerFixture(startError: reason, mode: .centralized)
        #expect(r55AP04IsFailure(await fixture.createRoom()))
        #expect(r55AP04IsFailure(try await fixture.joinRoom()))
        #expect(fixture.service.startCalls == 2)
        #expect(recorded.value.isEmpty)
        fixture.service.failStarts(with: R55AP04EndpointFailure.bindFailed)
        #expect(r55AP04IsFailure(await fixture.createRoom()))
        #expect(r55AP04IsFailure(try await fixture.joinRoom()))
        #expect(fixture.service.startCalls == 4)
        #expect(recorded.value.count == 2)
    }
}

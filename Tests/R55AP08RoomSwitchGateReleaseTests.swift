import Foundation
import IrohLib
import Testing
@testable import Pomodorough

// R55-AP08: a signed-in device is offline, leaves the app and comes back.
// The centralized foreground sync fails and keeps the gate. In the same
// foreground session the person creates, joins or switches to a room. The
// first later room sync with a releasing outcome must release that gate,
// even though no Iroh foreground attempt ran in this session.

/// Answers `/api/v1/me` and fails every sync POST, as an offline network.
final class R55AP08OfflineProtocol: URLProtocol, @unchecked Sendable {
    static let header = "X-R55AP08-Scenario"

    override class func canInit(with request: URLRequest) -> Bool {
        request.value(forHTTPHeaderField: header) != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard request.url?.path == "/api/v1/me" else {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: R48AP04StubProtocol.meBody)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Room service fake. A sync ends only when the test calls
/// `finishPeriodicSync`, which reports through the registered observer as
/// the real periodic loop does. The foreground attempt never answers.
@MainActor
private final class R55AP08RoomService: RoomReplicationServing {
    private var observer: RoomSyncObserver?
    private(set) var observeCount = 0
    private(set) var startedRoomIDs: [String] = []
    private(set) var handlers: RoomReplicationController.ServiceHandlers?
    // Stands in for the peer sync of a real join, which stores the room
    // genesis before `join` returns.
    var deliverJoinedRoom: ((IrohRoomInvite) throws -> Void)?
    let ticket: String

    init() throws {
        let identity = try SecretKey.fromBytes(bytes: Data(repeating: 58, count: 32))
        let address = EndpointAddr(id: identity.public(), relayUrl: nil, addresses: [])
        ticket = try EndpointTicket.fromAddr(addr: address).description
    }

    func adopt(_ handlers: RoomReplicationController.ServiceHandlers) -> R55AP08RoomService {
        self.handlers = handlers
        return self
    }

    func start(_ context: IrohServiceContext) async throws -> String {
        startedRoomIDs.append(context.roomID)
        return ticket
    }

    func stop() async {}
    func currentEndpointTicket() async throws -> String { ticket }
    func syncNow() async {}
    func markConflict(roomID: String?) async {}
    func foregroundSync() async -> RoomSyncOutcome { .roomUnavailable }

    func join(invite: IrohRoomInvite) async throws {
        try deliverJoinedRoom?(invite)
    }

    func observeSyncOutcomes(_ observer: @escaping RoomSyncObserver) async {
        observeCount += 1
        self.observer = observer
    }

    func finishPeriodicSync(roomID: String, outcome: RoomSyncOutcome) {
        observer?(roomID, outcome)
    }
}

@MainActor
private final class R55AP08Clock {
    let anchor = Date(timeIntervalSince1970: 1_784_620_800)
    var elapsed: TimeInterval = 0
    var now: Date { anchor.addingTimeInterval(elapsed) }
}

@MainActor
private final class R55AP08Sleeper {
    private var continuations: [CheckedContinuation<Void, any Error>?] = []
    func sleep(_ duration: Duration) async throws {
        try await withCheckedThrowingContinuation { c in continuations.append(c) }
    }
    func releaseAll() {
        for i in continuations.indices { continuations[i]?.resume(); continuations[i] = nil }
    }
}

@MainActor
private struct R55AP08Fixture {
    static let inviteSecret = Data(repeating: 8, count: 32)
    let scenario = "R55AP08.\(UUID().uuidString)"
    let suite = "PomodoroughTests.R55AP08.\(UUID().uuidString)"
    let defaults: UserDefaults
    let directory: URL
    let clock = R55AP08Clock()
    let sleeper = R55AP08Sleeper()
    let roomStore: IrohRoomStore
    let service: R55AP08RoomService

    /// Signed in, centralized, with a 60 s focus that runs.
    init() throws {
        defaults = try #require(UserDefaults(suiteName: suite))
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let clock = clock
        roomStore = IrohRoomStore(
            fileURL: directory.appendingPathComponent("iroh-rooms.json"),
            secretStore: MemoryIrohRoomSecretStore(),
            now: { clock.now }
        )
        service = try R55AP08RoomService()
        defaults.set(ReplicationMode.centralized.rawValue, forKey: "replication-mode-v1")
        var initial = TestFixtures.syncContractState(includesPendingOperations: false)
        initial.history = []
        initial.canonicalTimer = runningFocus(id: "r55ap08-account-focus", deviceID: initial.deviceId)
        defaults.set(try JSONEncoder.api.encode(initial), forKey: "timer-state-v2")
    }

    func runningFocus(id: String, deviceID: String) -> CanonicalTimer {
        CanonicalTimer(
            id: id, taskId: nil, phase: .focus, status: .running,
            plannedDurationMs: 60_000, elapsedAtAnchorMs: 10_000, anchorAt: clock.anchor,
            startedByDeviceId: deviceID,
            lastIntent: TimerIntent(
                type: .start, commandId: "\(id)-start", occurredAt: clock.anchor, deviceId: deviceID
            )
        )
    }

    func makeModel() -> AppModel {
        let clock = clock
        let sleeper = sleeper
        let service = service
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [R55AP08OfflineProtocol.self]
        config.httpAdditionalHeaders = [R55AP08OfflineProtocol.header: scenario]
        return AppModel(
            api: APIClient(session: URLSession(configuration: config), keychain: StaticTokenStore()),
            defaults: defaults,
            roomStore: roomStore,
            roomServiceFactory: { service.adopt($0) },
            alarmScheduler: RecordingAlarmScheduler(),
            completionScheduler: TimerCompletionScheduler(sleep: { try await sleeper.sleep($0) }),
            googleIdentityProvider: RecordingGoogleIdentityProvider(),
            now: { clock.now },
            uptime: { clock.elapsed }
        )
    }

    func cleanUp() {
        sleeper.releaseAll()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }
}

extension R55AP08Fixture {
    /// Restores the signed-in session, leaves the app, and returns while
    /// the network is down: the centralized foreground sync keeps the gate.
    func keepGateAfterOfflineReturn(_ model: AppModel) async throws {
        await model.restore()
        try #require(model.isSignedIn)
        try #require(model.replicationMode == .centralized)
        model.setSceneActive(false)
        clock.elapsed = 30
        model.setSceneActive(true)
        await model.refreshAfterForeground()
        try #require(model.testForegroundSyncPending == true)
    }

    func invite() throws -> String {
        try IrohRoomInvite(
            roomID: IrohProtocolV1.roomID(for: Self.inviteSecret), roomName: nil,
            endpointTicket: service.ticket, roomSecret: Self.inviteSecret
        ).encoded()
    }

    /// The joined room's genesis carries a running focus, as a peer sends it.
    func deliverPeerGenesisOnJoin() throws {
        let genesis = IrohGenesis(
            canonicalTimer: runningFocus(id: "r55ap08-peer-focus", deviceID: "r55ap08-peer"),
            history: [], tasks: [], durationsMs: .defaults, autoStartBreaks: false,
            hlcWallMs: 0, hlcCounter: 0
        )
        let record = IrohOperationRecord(domain: .genesis, deviceId: "r55ap08-peer", payload: .genesis(genesis))
        service.deliverJoinedRoom = { [roomStore] invite in
            _ = try roomStore.insertRemoteRecords([record], roomID: invite.roomID)
        }
    }

    /// A saved room that is not active, so Iroh mode can be selected.
    func seedSuspendedRoom() throws -> String {
        let secret = Data(0...31)
        let roomID = try IrohProtocolV1.roomID(for: secret)
        let roomState = try roomStore.createRoom(
            roomID: roomID, roomSecret: secret, name: nil, returnState: .fresh(),
            genesis: IrohGenesis(
                canonicalTimer: runningFocus(id: "r55ap08-room-focus", deviceID: "r55ap08-peer"),
                history: [], tasks: [], durationsMs: .defaults, autoStartBreaks: false,
                hlcWallMs: 0, hlcCounter: 0
            ),
            now: clock.anchor
        )
        _ = try roomStore.captureAndSuspendActiveRoom(from: roomState)
        return roomID
    }

    func activeRoomID() throws -> String {
        try #require(roomStore.activeSnapshot?.roomID)
    }

    func expectGateKept(_ model: AppModel, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(model.testForegroundSyncPending == true, sourceLocation: sourceLocation)
        #expect(model.finish(at: clock.now) == false, sourceLocation: sourceLocation)
        #expect(model.history.isEmpty, sourceLocation: sourceLocation)
    }

    func expectGateReleased(_ model: AppModel, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(model.testForegroundSyncPending == false, sourceLocation: sourceLocation)
        #expect(model.finish(at: clock.now) == true, sourceLocation: sourceLocation)
        #expect(model.history.count == 1, sourceLocation: sourceLocation)
    }
}

@Suite("R55-AP08 gate release after a switch to a room")
struct R55AP08RoomSwitchGateReleaseTests {
    @Test @MainActor
    func firstSyncOfCreatedRoomReleasesKeptGate() async throws {
        let fixture = try R55AP08Fixture()
        defer { fixture.cleanUp() }
        let model = fixture.makeModel()
        try await fixture.keepGateAfterOfflineReturn(model)
        #expect(await model.createIrohRoom(name: "Created room"))
        #expect(model.replicationMode == .iroh)
        let roomID = try fixture.activeRoomID()
        fixture.expectGateKept(model)
        fixture.service.finishPeriodicSync(roomID: roomID, outcome: .synchronizedWithPeer)
        fixture.expectGateReleased(model)
    }

    @Test @MainActor
    func firstSyncOfJoinedRoomReleasesKeptGate() async throws {
        let fixture = try R55AP08Fixture()
        defer { fixture.cleanUp() }
        try fixture.deliverPeerGenesisOnJoin()
        let model = fixture.makeModel()
        try await fixture.keepGateAfterOfflineReturn(model)
        #expect(await model.joinIrohRoom(inviteText: try fixture.invite()))
        #expect(model.replicationMode == .iroh)
        let roomID = try fixture.activeRoomID()
        fixture.expectGateKept(model)
        fixture.service.finishPeriodicSync(roomID: roomID, outcome: .noPeerReachable)
        fixture.expectGateReleased(model)
    }

    @Test @MainActor
    func firstSyncAfterSwitchToSavedRoomReleasesKeptGate() async throws {
        let fixture = try R55AP08Fixture()
        defer { fixture.cleanUp() }
        let roomID = try fixture.seedSuspendedRoom()
        let model = fixture.makeModel()
        try await fixture.keepGateAfterOfflineReturn(model)
        await model.setReplicationMode(.iroh)
        #expect(model.replicationMode == .iroh)
        await waitUntil { fixture.service.startedRoomIDs.contains(roomID) }
        fixture.expectGateKept(model)
        fixture.service.finishPeriodicSync(roomID: roomID, outcome: .noSavedPeer)
        fixture.expectGateReleased(model)
    }

    @Test(arguments: [RoomSyncOutcome.conflict, .roomUnavailable, .startFailed])
    @MainActor
    func failedRoomSyncKeepsGateUntilSyncSucceeds(outcome: RoomSyncOutcome) async throws {
        let fixture = try R55AP08Fixture()
        defer { fixture.cleanUp() }
        let model = fixture.makeModel()
        try await fixture.keepGateAfterOfflineReturn(model)
        #expect(await model.createIrohRoom(name: "Created room"))
        let roomID = try fixture.activeRoomID()
        fixture.service.finishPeriodicSync(roomID: roomID, outcome: outcome)
        fixture.expectGateKept(model)
        fixture.service.finishPeriodicSync(roomID: roomID, outcome: .synchronizedWithPeer)
        fixture.expectGateReleased(model)
    }

    @Test @MainActor
    func roomStatusWithoutSyncKeepsGate() async throws {
        let fixture = try R55AP08Fixture()
        defer { fixture.cleanUp() }
        let model = fixture.makeModel()
        try await fixture.keepGateAfterOfflineReturn(model)
        #expect(await model.createIrohRoom(name: "Created room"))
        let handlers = try #require(fixture.service.handlers)
        handlers.status(.syncing(peerMark: "peer01"))
        handlers.status(.listening(endpointMark: "ticket"))
        handlers.status(.waitingForPeers)
        fixture.expectGateKept(model)
    }

    @Test @MainActor
    func observerIsRegisteredOnceAcrossStarts() async throws {
        let fixture = try R55AP08Fixture()
        defer { fixture.cleanUp() }
        let model = fixture.makeModel()
        try await fixture.keepGateAfterOfflineReturn(model)
        #expect(await model.createIrohRoom(name: "Created room"))
        let roomID = try fixture.activeRoomID()
        model.setSceneActive(false)
        model.setSceneActive(true)
        await model.refreshAfterForeground()
        await model.setReplicationMode(.iroh)
        await waitUntil { fixture.service.startedRoomIDs.count >= 3 }
        #expect(fixture.service.startedRoomIDs.allSatisfy { $0 == roomID })
        #expect(fixture.service.observeCount == 1)
        fixture.service.finishPeriodicSync(roomID: roomID, outcome: .synchronizedWithPeer)
        fixture.expectGateReleased(model)
    }
}

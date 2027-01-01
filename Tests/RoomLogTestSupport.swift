import CryptoKit
import Foundation
import IrohLib
import Testing
@testable import Pomodorough

/// A device with one open room. The room is on the event log unless `hasLog` is false.
struct LogRoom {
    static let secret = Data(0...31)

    let deviceID: String
    let roomID: String
    let store: IrohRoomStore
    let fileURL: URL
    let core: SharedCore

    init(
        _ deviceID: String, hasLog: Bool = true, now: @escaping @Sendable () -> Date = { Date() }
    ) throws {
        self.deviceID = deviceID
        core = try SharedCore.bundled()
        roomID = try IrohProtocolV1.roomID(for: Self.secret)
        fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("room-log-\(UUID().uuidString)").appendingPathComponent("rooms.json")
        store = IrohRoomStore(fileURL: fileURL, secretStore: MemoryIrohRoomSecretStore(), now: now)
        var returnState = PersistedTimerState.fresh()
        returnState.deviceId = deviceID
        let seed = RoomLogSeed(
            canonicalTimer: nil, history: [], tasks: [], durationsMs: .defaults,
            autoStartBreaks: false
        )
        if hasLog {
            _ = try store.createRoom(
                roomID: roomID, roomSecret: Self.secret, name: "Room", returnState: returnState, seed: seed
            )
        } else {
            _ = try store.createRecordRoom(
                roomID: roomID, roomSecret: Self.secret, name: "Room", returnState: returnState, seed: seed
            )
        }
    }

    func remove() { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }

    var state: PersistedTimerState { get throws { try store.openRoom(roomID).roomState } }

    var context: IrohServiceContext {
        IrohServiceContext(
            roomID: roomID, roomSecret: Self.secret, displayName: deviceID
        )
    }

    /// Records an action of this device.
    func record(_ action: [String: Any], at date: Date) throws {
        let nowMs = try #require(WireBounds.physicalMilliseconds(for: date))
        try store.changeOpenRoom(roomID) { room in
            _ = try EventLogRuntime.recordActions(
                [(nil, action)], state: &room.roomState, coreCall: EventLogRuntime.makeCoreCall(core), nowMs: nowMs
            )
            return .durable
        }
    }

    /// Takes over what `peer` has and this device does not.
    @discardableResult
    func pull(from peer: LogRoom, at date: Date) throws -> PersistedTimerState? {
        try store.pullRoomLog(from: peer, at: date)
    }

    func service(
        seed: UInt8,
        shown: @escaping @MainActor @Sendable (PersistedTimerState) -> Void = { _ in }
    ) -> IrohReplicationService {
        store.localService(seed: seed, shown: shown)
    }

    /// Starts the service and returns its route over loopback.
    func startLocally(_ service: IrohReplicationService) async throws -> IrohPeer {
        let ticket = try await service.start(context)
        let address = try EndpointTicket.fromString(str: ticket).endpointAddr().localTestPeer()
        return IrohPeer(
            endpointID: address.id().description,
            endpointTicket: try EndpointTicket.fromAddr(addr: address).description,
            deviceID: deviceID, displayName: nil, lastSeenAt: nil
        )
    }

    func exchange(
        over stream: any RoomLogStream,
        peerID: String,
        routes: any RoomRouteBook = NoRoutes(),
        secret: Data = LogRoom.secret,
        keyEpoch: UInt64 = RoomLogExchange.roomKeyEpoch
    ) -> RoomLogExchange {
        RoomLogExchange(
            roomID: roomID, roomSecret: secret, keyEpoch: keyEpoch, peerID: peerID, stream: stream,
            log: OpenRoomLog(store: store, roomID: roomID, core: core) { _ in }, routes: routes, core: core
        )
    }
}

extension IrohRoomStore {
    /// A service for this store that never leaves the machine.
    func localService(
        seed: UInt8,
        shown: @escaping @MainActor @Sendable (PersistedTimerState) -> Void = { _ in }
    ) -> IrohReplicationService {
        IrohReplicationService(
            store: self, keyStore: FixedEndpointKeyStore(secret: Data(repeating: seed, count: 32)),
            network: .directOnly, statusHandler: { _ in }, projectionHandler: { _, state in shown(state) }
        )
    }

    /// The IDs of the changes in the log of a room, open or not.
    func eventIDs(roomID: String) throws -> Set<String> {
        let room = try activeRoomID == roomID ? openRoom(roomID) : joiningRoom(roomID)
        return try #require(room.roomLog).eventIDs()
    }

    /// The changes that this device recorded in the log of an open room.
    func logActions(roomID: String) throws -> [[String: Any]] {
        let log = try #require(try openRoom(roomID).roomLog)
        let events = try #require(
            JSONSerialization.jsonObject(with: Data(log.pendingEventsJSON.utf8)) as? [String: [String: Any]]
        )
        let recorded = events.values.sorted { ($0["originSeq"] as? Int ?? 0) < ($1["originSeq"] as? Int ?? 0) }
        return try recorded.map { try #require($0["action"] as? [String: Any]) }
    }

    func openRoomEventCount() throws -> Int { try eventIDs(roomID: #require(activeRoomID)).count }

    /// Creates a room the way app versions before the event log stored it.
    @discardableResult
    func createRecordRoom(
        roomID: String, roomSecret: Data, name: String?, returnState: PersistedTimerState,
        seed: RoomLogSeed, now: Date = .now
    ) throws -> PersistedTimerState {
        _ = try createRoom(
            roomID: roomID, roomSecret: roomSecret, name: name, returnState: returnState, seed: seed, now: now
        )
        try dropRoomLog(roomID)
        return try openRoom(roomID).roomState
    }

    /// Leaves only what app versions before the event log showed of the room.
    func dropRoomLog(_ roomID: String) throws {
        try changeRoom(roomID) { room in
            room.startsFromSavedState = true
            room.roomState.eventLogState = nil
            return .durable
        }
    }

    /// Takes over what `peer` has in the same open room and this device does not.
    @discardableResult
    func pullRoomLog(from peer: LogRoom, at date: Date) throws -> PersistedTimerState? {
        try pullRoomLog(from: peer.store, roomID: peer.roomID, core: peer.core, at: date)
    }

    @discardableResult
    func pullRoomLog(
        from peer: IrohRoomStore, roomID: String, core: SharedCore, at date: Date
    ) throws -> PersistedTimerState? {
        let epoch = RoomLogExchange.roomKeyEpoch
        let hello = try roomLogEngine(roomID, core: core).roomHello(roomID: roomID, keyEpoch: epoch)
        let delta = try peer.roomLogEngine(roomID, core: core)
            .roomDelta(roomID: roomID, remoteHello: hello, keyEpoch: epoch)
        return try applyRoomLogDelta(delta, roomID: roomID, core: core, now: date)
    }

    /// Gives a room that this device is joining the state its peers share.
    func receiveSharedState(_ seed: RoomLogSeed, roomID: String, now: Date = .now) throws {
        var joined = try joiningRoom(roomID)
        try joined.startLog(from: seed, core: SharedCore.bundled(), now: now)
        try finishJoin(joined)
    }
}

extension RoomLogExchange {
    /// The answering side from its first byte on.
    func answer() async throws { try await asResponder(to: receiveHello()) }
}

struct NoRoutes: RoomRouteBook {
    func helloFields() -> [String: Any] { [:] }
    func save(_ routes: PeerRoutes, peerID: String) {}
}

private struct FixedEndpointKeyStore: IrohEndpointKeyStoring {
    let secret: Data
    func load() throws -> Data? { secret }
    func save(_ secret: Data) throws {}
}

/// Two ends of a stream in memory.
struct MemoryLogStream: RoomLogStream {
    actor Pipe {
        private var bytes = Data()
        private var ended = false

        func append(_ data: Data) { bytes.append(data) }
        func end() { ended = true }

        func read(_ count: Int) async throws -> Data {
            while bytes.count < count {
                guard !ended else { throw IrohProtocolError.invalidFrame }
                try await Task.sleep(for: .milliseconds(1))
            }
            defer { bytes = Data(bytes.dropFirst(count)) }
            return Data(bytes.prefix(count))
        }

        func waitForEnd() async throws {
            while !ended { try await Task.sleep(for: .milliseconds(1)) }
        }
    }

    let incoming: Pipe
    let outgoing: Pipe

    static func pair() -> (MemoryLogStream, MemoryLogStream) {
        let first = Pipe(), second = Pipe()
        return (MemoryLogStream(incoming: first, outgoing: second), MemoryLogStream(incoming: second, outgoing: first))
    }

    func readExact(_ count: Int) async throws -> Data { try await incoming.read(count) }
    func awaitPeerFinish() async throws { try await incoming.waitForEnd() }
    func write(_ data: Data) async throws { await outgoing.append(data) }
    func finish() async throws { await outgoing.end() }
}

/// A frame with a body exactly as given, signed like a member of the room would.
func signedRoomFrame(_ body: Data, epoch: UInt64) -> Data {
    let size = withUnsafeBytes(of: UInt32(body.count).bigEndian) { Data($0) }
    let epochBytes = withUnsafeBytes(of: epoch.bigEndian) { Data($0) }
    let signed = Data("pomodorough-iroh-frame-v3\0".utf8) + epochBytes + body
    let code = HMAC<SHA256>.authenticationCode(for: signed, using: SymmetricKey(data: LogRoom.secret))
    return size + Data(code) + body
}

/// Whether `error` is the protocol error `expected`, by name.
func isProtocolError(_ error: any Error, _ expected: IrohProtocolError) -> Bool {
    error is IrohProtocolError && String(describing: error) == String(describing: expected)
}

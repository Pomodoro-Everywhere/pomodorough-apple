import Foundation

extension IrohRoomWorkspace {
    /// The room's event log. A log of an account is never the log of a room.
    var roomLog: PersistedEventLogState? {
        guard let log = roomState.eventLogState, log.active,
              log.ownerID == Self.logOwner(roomID: roomID) else { return nil }
        return log
    }

    static func logOwner(roomID: String) -> String { "room:\(roomID)" }
}

/// The event log of the open room. The store owns it, so an edit on this
/// device and a delta from a peer can never overwrite each other.
extension IrohRoomStore {
    func hasOpenRoomLog(_ roomID: String) -> Bool {
        guard let room = try? openRoom(roomID) else { return false }
        return room.roomLog != nil
    }

    func roomLogEngine(_ roomID: String, core: SharedCore) throws -> EventLogSyncEngine {
        guard let log = try openRoom(roomID).roomLog else { throw IrohProtocolError.notFound }
        return try EventLogSyncEngine(persisted: log, coreCall: EventLogRuntime.makeCoreCall(core))
    }

    /// Applies what a peer sent. Returns the new room state, or nil if the
    /// delta changed nothing a user can see.
    func applyRoomLogDelta(
        _ delta: [String: Any],
        roomID: String,
        core: SharedCore,
        now: Date = .now
    ) throws -> PersistedTimerState? {
        guard let nowMs = WireBounds.physicalMilliseconds(for: now) else { throw AppError.invalidResponse }
        var shown: PersistedTimerState?
        try changeOpenRoom(roomID) { room in
            guard let log = room.roomLog else { throw IrohProtocolError.notFound }
            let coreCall = EventLogRuntime.makeCoreCall(core)
            let engine = try EventLogSyncEngine(persisted: log, coreCall: coreCall)
            try engine.applyRoomDelta(delta, nowMs: nowMs)
            try engine.maybeCompactLocal(nowMs: nowMs)
            let next = try engine.persistedState(
                ownerID: log.ownerID, active: true, cutoverRevision: nil,
                divergenceHealing: log.divergenceHealing ?? false,
                healingStagingJSON: log.healingStagingJSON
            )
            var withOldCursors = next
            withOldCursors.peerCursorsJSON = log.peerCursorsJSON
            guard withOldCursors != log else {
                // Older cursors only make compaction keep more.
                room.roomState.eventLogState = next
                return .inMemory
            }
            try RoomLogProjection.install(next, into: &room.roomState, coreCall: coreCall, nowMs: nowMs)
            shown = room.roomState
            return .durable
        }
        return shown
    }

    /// Keeps the routes of an authenticated and authorized peer.
    func savePeerRoutes(
        _ routes: PeerRoutes,
        peerID: String,
        localEndpointID: String,
        roomID: String,
        now: Date = .now
    ) throws {
        guard try IrohEndpointIdentity.ticket(routes.own.endpointTicket, identifies: peerID) else {
            throw IrohProtocolError.authenticationFailed
        }
        try upsertPeer(IrohPeer(
            endpointID: peerID, endpointTicket: routes.own.endpointTicket,
            deviceID: routes.own.deviceID, displayName: routes.own.displayName, lastSeenAt: now
        ), roomID: roomID)
        try changeOpenRoom(roomID) { room in
            let peers = routes.addingKnownPeers(to: room.peers, localEndpointID: localEndpointID)
            guard peers != room.peers else { return .unchanged }
            room.peers = peers
            return .durable
        }
    }
}

struct OpenRoomLog: RoomLogPort {
    let store: IrohRoomStore
    let roomID: String
    let core: SharedCore
    let onChange: @Sendable (PersistedTimerState) async -> Void

    func hello(keyEpoch: UInt64) throws -> [String: Any] {
        try store.roomLogEngine(roomID, core: core).roomHello(roomID: roomID, keyEpoch: keyEpoch)
    }

    func delta(answering hello: [String: Any], keyEpoch: UInt64) throws -> [String: Any] {
        try store.roomLogEngine(roomID, core: core)
            .roomDelta(roomID: roomID, remoteHello: hello, keyEpoch: keyEpoch)
    }

    func apply(_ delta: [String: Any]) async throws {
        guard let shown = try store.applyRoomLogDelta(delta, roomID: roomID, core: core) else { return }
        await onChange(shown)
    }
}

struct OpenRoomRoutes: RoomRouteBook {
    let store: IrohRoomStore
    let roomID: String
    let displayName: String?
    let endpointTicket: String
    let localEndpointID: String

    func helloFields() throws -> [String: Any] {
        PeerRoutes.helloFields(
            endpointTicket: endpointTicket, displayName: displayName, peers: try store.peers(roomID: roomID)
        )
    }

    func save(_ routes: PeerRoutes, peerID: String) throws {
        try store.savePeerRoutes(routes, peerID: peerID, localEndpointID: localEndpointID, roomID: roomID)
    }
}

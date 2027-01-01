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
        try openRoom(roomID).roomLogEngine(core: core)
    }

    /// Moves the open room to the event log. Returns the new room state, or
    /// nil if the room has a log or nothing to show.
    func startOpenRoomLog(
        completions: [TaskCompletionEdit], plans: [TaskPlan], core: SharedCore, now: Date = .now
    ) throws -> PersistedTimerState? {
        guard let roomID = activeRoomID else { return nil }
        keepOlderRoomBoard(completions: completions, plans: plans)
        var shown: PersistedTimerState?
        try changeOpenRoom(roomID) { room in
            guard room.roomLog == nil, room.hasSharedState else { return .unchanged }
            try room.startLog(completions: completions, plans: plans, core: core, now: now)
            shown = room.roomState
            return .durable
        }
        return shown
    }

    /// Applies what a peer sent. Returns the new room state, or nil if the
    /// delta changed nothing a user can see.
    func applyRoomLogDelta(
        _ delta: [String: Any],
        roomID: String,
        core: SharedCore,
        now: Date = .now
    ) throws -> PersistedTimerState? {
        var shown: PersistedTimerState?
        try changeOpenRoom(roomID) { room in
            // Older cursors only make compaction keep more.
            guard try room.applyLogDelta(delta, core: core, now: now) else { return .inMemory }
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
        // The room is not open yet while this device joins it.
        try changeRoom(roomID) { room in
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

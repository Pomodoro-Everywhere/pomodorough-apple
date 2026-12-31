import Foundation

/// The log of a room that this device joins. It lives in memory, so a join
/// that fails halfway stores nothing that a peer sent.
final class JoiningRoomLog: RoomLogPort, @unchecked Sendable {
    private let lock = NSLock()
    private let core: SharedCore
    private var room: IrohRoomWorkspace

    /// `prepared` is the stored room: an empty one on a first join, or one
    /// this device left before.
    init(_ prepared: IrohRoomWorkspace, core: SharedCore, now: Date = .now) throws {
        var room = prepared
        try room.startLog(core: core, now: now)
        self.room = room
        self.core = core
    }

    var joined: IrohRoomWorkspace { lock.withLock { room } }

    func hello(keyEpoch: UInt64) throws -> [String: Any] {
        let room = joined
        return try room.roomLogEngine(core: core).roomHello(roomID: room.roomID, keyEpoch: keyEpoch)
    }

    func delta(answering hello: [String: Any], keyEpoch: UInt64) throws -> [String: Any] {
        let room = joined
        return try room.roomLogEngine(core: core)
            .roomDelta(roomID: room.roomID, remoteHello: hello, keyEpoch: keyEpoch)
    }

    func apply(_ delta: [String: Any]) async throws {
        try lock.withLock { _ = try room.applyLogDelta(delta, core: core, now: .now) }
    }
}

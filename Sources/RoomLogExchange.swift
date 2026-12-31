import Foundation
import IrohLib

/// The byte stream of one exchange.
protocol RoomLogStream: Sendable {
    func readExact(_ count: Int) async throws -> Data
    /// Returns when the peer has ended its side of the stream.
    func awaitPeerFinish() async throws
    func write(_ data: Data) async throws
    func finish() async throws
}

/// The room log, as an exchange sees it.
protocol RoomLogPort: Sendable {
    func hello(keyEpoch: UInt64) throws -> [String: Any]
    func delta(answering hello: [String: Any], keyEpoch: UInt64) throws -> [String: Any]
    func apply(_ delta: [String: Any]) async throws
}

/// The address book of the room, as it travels in a hello next to the clocks.
protocol RoomRouteBook: Sendable {
    func helloFields() throws -> [String: Any]
    func save(_ routes: PeerRoutes, peerID: String) throws
}

/// The first hello of a peer that has proven to hold the room's key.
/// Its JSON values are only read.
struct RoomLogHello: @unchecked Sendable {
    fileprivate let message: [String: Any]
}

/// One v3 exchange over one stream. Each side sends its hello and answers the
/// other's hello with the events the other is missing.
struct RoomLogExchange: Sendable {
    /// Rooms do not rotate their key yet.
    static let roomKeyEpoch: UInt64 = 1

    let roomID: String
    let roomSecret: Data
    let keyEpoch: UInt64
    /// The endpoint ID the connection authenticated.
    let peerID: String
    let stream: any RoomLogStream
    let log: any RoomLogPort
    let routes: any RoomRouteBook
    let core: SharedCore

    func asInitiator() async throws {
        try await sendHello()
        try await applyDelta()
        try await answer(receiveHello())
        try await stream.finish()
        // Closing the connection before the peer has read everything would
        // drop the delta that is still in flight.
        try await stream.awaitPeerFinish()
    }

    func receiveHello() async throws -> RoomLogHello {
        try await RoomLogHello(message: receive("event_log_hello"))
    }

    func asResponder(to hello: RoomLogHello) async throws {
        try await answer(hello)
        try await sendHello()
        try await applyDelta()
        try await stream.finish()
    }

    private func sendHello() async throws {
        let hello = try routes.helloFields().merging(log.hello(keyEpoch: keyEpoch)) { _, core in core }
        try await send(hello)
    }

    private func answer(_ hello: RoomLogHello) async throws {
        if let peerRoutes = try PeerRoutes(hello: hello.message) {
            try routes.save(peerRoutes, peerID: peerID)
        }
        try await send(log.delta(answering: hello.message, keyEpoch: keyEpoch))
    }

    private func applyDelta() async throws {
        try await log.apply(receive("event_log_delta"))
    }

    private func send(_ message: [String: Any]) async throws {
        try await stream.write(IrohV3Protocol.encodeEpochFrame(
            secret: roomSecret, keyEpoch: keyEpoch, payload: message
        ))
    }

    private func receive(_ type: String) async throws -> [String: Any] {
        let header = try await stream.readExact(IrohV3Protocol.frameHeaderBytes)
        let body = try await stream.readExact(IrohV3Protocol.frameBodySize(header))
        let message = try IrohV3Protocol.decodeEpochFrame(
            header + body, secret: roomSecret, keyEpoch: keyEpoch
        )
        guard message["type"] as? String == type else {
            throw IrohProtocolError.invalidMessage("expected \(type)")
        }
        guard message["roomId"] as? String == roomID else { throw IrohProtocolError.wrongRoom }
        guard let peerEpoch = IrohV3Protocol.strictUInt64(message["keyEpoch"]), peerEpoch >= 1,
              try isAuthorized(peerEpoch: peerEpoch) else {
            throw IrohProtocolError.authenticationFailed
        }
        return message
    }

    /// Whoever holds the room's key is a member. Core still refuses a peer
    /// that sends with the key of another epoch.
    private func isAuthorized(peerEpoch: UInt64) throws -> Bool {
        let input = try JSONSerialization.data(withJSONObject: [
            "state": [
                "roomId": roomID, "keyEpoch": keyEpoch,
                "activePeerIds": [peerID], "revokedPeerIds": [String](),
            ] as [String: Any],
            "peerId": peerID,
            "peerKeyEpoch": peerEpoch,
        ])
        let output = try core.dispatchRawJSON(
            "iroh.authorizePeer.v1", inputJSON: String(decoding: input, as: UTF8.self)
        )
        return try StrictJSON.object(from: Data(output.utf8))?["authorized"] as? Bool ?? false
    }
}

struct IrohRoomLogStream: RoomLogStream {
    private let sending: SendStream
    private let receiving: RecvStream

    init(_ stream: BiStream) {
        sending = stream.send()
        receiving = stream.recv()
    }

    func readExact(_ count: Int) async throws -> Data {
        try await receiving.readExact(size: UInt32(count))
    }

    func awaitPeerFinish() async throws {
        while try await !receiving.read(sizeLimit: 16).isEmpty {}
    }

    func write(_ data: Data) async throws { try await sending.writeAll(buf: data) }

    func finish() async throws { try await sending.finish() }
}

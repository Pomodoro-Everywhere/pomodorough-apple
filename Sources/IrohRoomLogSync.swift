import Foundation
import IrohLib

/// Event log exchanges of the open room over the v3 protocol.
extension IrohReplicationService {
    private static let logExchangeTimeout: Duration = .seconds(30)
    private static let peerCloseTimeout: Duration = .seconds(5)

    static let logALPN = Data(IrohV3Protocol.alpn.utf8)

    func synchronizeLog(
        peer: IrohPeer,
        endpoint: Endpoint,
        ticket: EndpointTicket,
        context: IrohServiceContext,
        generation owner: Int
    ) async throws {
        let connection = try await verifiedConnection(
            endpoint: endpoint, ticket: ticket, expectedEndpointID: peer.endpointID,
            alpn: Self.logALPN, context: context, generation: owner
        )
        defer { try? connection.close(errorCode: 0, reason: Data("done".utf8)) }
        try await exchangeLog(on: connection, context: context) { try await connection.openBi() } run: {
            try await $0.asInitiator()
        }
        guard owns(owner, roomID: context.roomID) else { throw CancellationError() }
    }

    func serveLogExchange(on connection: Connection, stream: BiStream, context: IrohServiceContext) async throws {
        try await exchangeLog(on: connection, context: context) { stream } run: {
            try await $0.asResponder()
        }
        // The initiator closes when it has read everything. Closing earlier
        // here could drop the end of the stream on its way.
        _ = try? await withTimeout(after: Self.peerCloseTimeout) {
            await connection.closed()
        } onTimeout: {
            try? connection.close(errorCode: 0, reason: Data("done".utf8))
        }
    }

    /// The first stream of a v3 connection, if this device has a log to offer.
    func acceptLogStream(on connection: Connection, generation owner: Int) async throws -> (BiStream, IrohServiceContext) {
        guard let context, owns(owner, roomID: context.roomID), store.hasOpenRoomLog(context.roomID) else {
            try? connection.close(errorCode: 1, reason: Data("v3 session unavailable".utf8))
            throw IrohProtocolError.unavailable("v3 session unavailable")
        }
        return (try await connection.acceptBi(), context)
    }

    private func exchangeLog(
        on connection: Connection,
        context: IrohServiceContext,
        open: @escaping @Sendable () async throws -> BiStream,
        run: @escaping @Sendable (RoomLogExchange) async throws -> Void
    ) async throws {
        let core = try SharedCore.bundled()
        let endpointTicket = try currentEndpointTicket()
        let routes = OpenRoomRoutes(
            store: store, roomID: context.roomID, displayName: context.displayName,
            endpointTicket: endpointTicket,
            localEndpointID: try IrohEndpointIdentity.endpointID(from: endpointTicket)
        )
        let log = OpenRoomLog(store: store, roomID: context.roomID, core: core) { [projectionHandler] shown in
            await projectionHandler(context.roomID, shown)
        }
        try await withTimeout(after: Self.logExchangeTimeout) {
            try await run(RoomLogExchange(
                roomID: context.roomID, roomSecret: context.roomSecret,
                keyEpoch: RoomLogExchange.roomKeyEpoch, peerID: connection.remoteId().description,
                stream: IrohRoomLogStream(open()), log: log, routes: routes, core: core
            ))
        } onTimeout: {
            try? connection.close(errorCode: 1, reason: Data("log exchange timed out".utf8))
        }
    }
}

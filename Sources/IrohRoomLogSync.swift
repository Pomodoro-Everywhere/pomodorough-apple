import Foundation
import IrohLib

/// Event log exchanges of the open room over the v3 protocol.
extension IrohReplicationService {
    private static let logExchangeTimeout: Duration = .seconds(30)
    private static let peerCloseTimeout: Duration = .seconds(5)

    static let logALPN = Data(IrohV3Protocol.alpn.utf8)

    /// Runs one exchange with the peer behind `ticket`. `log` replaces the log
    /// of the open room while this device joins.
    func synchronizeLog(
        _ log: (any RoomLogPort)? = nil,
        endpoint: Endpoint,
        ticket: EndpointTicket,
        context: IrohServiceContext,
        generation owner: Int
    ) async throws {
        let connection = try await verifiedConnection(
            endpoint: endpoint, ticket: ticket, expectedEndpointID: ticket.endpointAddr().id().description,
            alpn: Self.logALPN, context: context, generation: owner
        )
        defer { try? connection.close(errorCode: 0, reason: Data("done".utf8)) }
        try await withTimeout(after: Self.logExchangeTimeout) { [self] in
            let stream = try await connection.openBi()
            try await logExchange(log, on: connection, stream: stream, context: context).asInitiator()
        } onTimeout: {
            try? connection.close(errorCode: 1, reason: Data("log exchange timed out".utf8))
        }
        guard owns(owner, roomID: context.roomID) else { throw CancellationError() }
    }

    func serveLogExchange(
        _ exchange: RoomLogExchange, answering hello: RoomLogHello, on connection: Connection
    ) async throws {
        try await withTimeout(after: Self.logExchangeTimeout) {
            try await exchange.asResponder(to: hello)
        } onTimeout: {
            try? connection.close(errorCode: 1, reason: Data("log exchange timed out".utf8))
        }
        // The initiator closes when it has read everything. Closing earlier
        // here could drop the end of the stream on its way.
        _ = try? await withTimeout(after: Self.peerCloseTimeout) {
            await connection.closed()
        } onTimeout: {
            try? connection.close(errorCode: 0, reason: Data("done".utf8))
        }
    }

    /// Waits for the hello of a member, if this device has a log to offer.
    func acceptLogHello(
        on connection: Connection, generation owner: Int
    ) async throws -> (RoomLogExchange, RoomLogHello) {
        guard let context, owns(owner, roomID: context.roomID), store.hasOpenRoomLog(context.roomID) else {
            try? connection.close(errorCode: 1, reason: Data("v3 session unavailable".utf8))
            throw IrohProtocolError.unavailable("v3 session unavailable")
        }
        let exchange = try await logExchange(on: connection, stream: connection.acceptBi(), context: context)
        return (exchange, try await exchange.receiveHello())
    }

    private func logExchange(
        _ joining: (any RoomLogPort)? = nil, on connection: Connection, stream: BiStream, context: IrohServiceContext
    ) throws -> RoomLogExchange {
        let core = try SharedCore.bundled()
        let endpointTicket = try currentEndpointTicket()
        let routes = OpenRoomRoutes(
            store: store, roomID: context.roomID, displayName: context.displayName,
            endpointTicket: endpointTicket,
            localEndpointID: try IrohEndpointIdentity.endpointID(from: endpointTicket)
        )
        let open = OpenRoomLog(store: store, roomID: context.roomID, core: core) { [projectionHandler] shown in
            await projectionHandler(context.roomID, shown)
        }
        return RoomLogExchange(
            roomID: context.roomID, roomSecret: context.roomSecret,
            keyEpoch: RoomLogExchange.roomKeyEpoch, peerID: connection.remoteId().description,
            stream: IrohRoomLogStream(stream), log: joining ?? open, routes: routes, core: core
        )
    }
}

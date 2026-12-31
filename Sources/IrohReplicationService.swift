import Foundation
import IrohLib
import OSLog

struct IrohServiceContext: Sendable {
    let roomID: String
    let roomSecret: Data
    let deviceID: String
    let displayName: String?
    let platform: String
}

/// R55-AP04: thrown to a start call that does not own the outcome of the
/// endpoint start it waited for. The owner reports the outcome, so this
/// caller logs it as expected and reports nothing.
enum IrohEndpointStartNotOwned: Error, Equatable, Sendable {
    /// A stop or a start for another room replaced this start.
    case superseded
    /// This call shared a start for the same room, and that start failed.
    case sharedStartFailed

    var diagnosticReason: String {
        switch self {
        case .superseded: "superseded"
        case .sharedStartFailed: "shared-start-failed"
        }
    }
}

/// One endpoint start in flight. Later starts for the same room share it.
struct PendingEndpointStart {
    let id: UUID
    let roomID: String
    let task: Task<String, any Error>

    func sharedTicket() async throws -> String {
        do {
            return try await task.value
        } catch let notOwned as IrohEndpointStartNotOwned {
            throw notOwned
        } catch {
            throw IrohEndpointStartNotOwned.sharedStartFailed
        }
    }
}

actor IrohReplicationService {
    private static let logger = Logger(
        subsystem: "me.egigoka.pomodorough",
        category: "IrohReplication"
    )

    typealias StatusHandler = @MainActor @Sendable (IrohConnectionStatus) -> Void
    typealias ProjectionHandler = @MainActor @Sendable (String, PersistedTimerState) -> Void
    typealias TicketHandler = @MainActor @Sendable (String, String) -> Void

    private struct PeerCapabilities: Sendable {
        let supportsTaskPlans: Bool
        let supportsPeerGossip: Bool
    }

    private struct AuthenticatedPeerSession: Sendable {
        let context: IrohServiceContext
        let capabilities: PeerCapabilities
    }

    private enum PeerSyncOutcome: Sendable {
        case synchronized
        case conflict
        case failed
    }

    // AP33 triage: endpoint close failures capture (resource leak affects the
    // user-visible listening state). Per-connection close / ignore / stop /
    // reset try? sites below stay silent by design: best-effort teardown of a
    // single peer stream where the peer is often already gone, retry covers
    // the sync, and no user surface changes.
    let store: IrohRoomStore
    private let keyStore: any IrohEndpointKeyStoring
    private let network: IrohEndpointNetwork
    private let statusHandler: StatusHandler
    let projectionHandler: ProjectionHandler
    private let ticketHandler: TicketHandler?
    private var endpoint: Endpoint?
    private(set) var context: IrohServiceContext?
    private var endpointTicket: String?
    private var publishedTicket: String?
    private var acceptTask: Task<Void, Never>?
    private var syncTask: Task<Void, Never>?
    private var relayWatchTask: Task<Void, Never>?
    private var incomingTasks: [UUID: Task<Void, Never>] = [:]
    private(set) var pendingHandshakeIDs: Set<UUID> = []
    private(set) var authenticatedConnectionIDs: Set<UUID> = []
    private var syncOwner: UUID?
    private var runningSyncs = RunningRoomSyncs()
    private var syncObserver: RoomSyncObserver?
    private var generation = 0
    private var pendingStart: PendingEndpointStart?

    private static let maxPendingHandshakes = 8
    private static let maxAuthenticatedConnections = 16
    private static let maxConcurrentPeerSyncs = 4
    private static let handshakeTimeout: Duration = .seconds(10)
    private static let requestTimeout: Duration = .seconds(30)
    private static let connectionIdleTimeout: Duration = .seconds(2)
    private static let onlineWaitTimeout: Duration = .seconds(6)

    private enum IncomingHandshakeResult: Sendable {
        case connected(Connection)
        case failed(String)
        case timedOut
    }

    init(
        store: IrohRoomStore,
        keyStore: any IrohEndpointKeyStoring = IrohEndpointKeychainStore(),
        network: IrohEndpointNetwork = IrohEndpointNetworkDefault.resolve(),
        statusHandler: @escaping StatusHandler,
        projectionHandler: @escaping ProjectionHandler,
        ticketHandler: TicketHandler? = nil
    ) {
        self.store = store
        self.keyStore = keyStore
        self.network = network
        self.statusHandler = statusHandler
        self.projectionHandler = projectionHandler
        self.ticketHandler = ticketHandler
    }

    deinit {
        acceptTask?.cancel()
        syncTask?.cancel()
        relayWatchTask?.cancel()
        incomingTasks.values.forEach { $0.cancel() }
    }

    @discardableResult
    func start(_ context: IrohServiceContext) async throws -> String {
        if self.context?.roomID == context.roomID,
           let endpoint,
           !endpoint.isClosed(),
           let endpointTicket {
            return endpointTicket
        }
        // R55-AP04: a return to the foreground asks twice (scene active and
        // the foreground attempt). A second start for the same room shares
        // the bind in flight instead of replacing it.
        if let pending = pendingStart, pending.roomID == context.roomID {
            return try await pending.sharedTicket()
        }
        // Raised before the first suspension, so the newest start wins.
        generation += 1
        let owner = generation
        let startID = UUID()
        let bind = Task { try await self.bindEndpoint(context, owner: owner, startID: startID) }
        pendingStart = PendingEndpointStart(id: startID, roomID: context.roomID, task: bind)
        return try await bind.value
    }

    private func bindEndpoint(
        _ context: IrohServiceContext,
        owner: Int,
        startID: UUID
    ) async throws -> String {
        defer { if pendingStart?.id == startID { pendingStart = nil } }
        // A start that a stop or a newer start replaced before this task ran
        // must not close or report anything: the endpoint may be the newer
        // one. Closing suspends, so ownership is checked again after it.
        guard owner == generation else { throw IrohEndpointStartNotOwned.superseded }
        await closeEndpoint()
        guard owner == generation else { throw IrohEndpointStartNotOwned.superseded }
        await statusHandler(.starting)
        let secret = try endpointSecret()
        let endpoint = try await Endpoint.bind(options: network.endpointOptions(
            secretKey: secret,
            alpns: [IrohProtocolV1.alpn, Self.logALPN]
        ))
        try await waitForInitialRelay(endpoint: endpoint, owner: owner)
        let ticket = try EndpointTicket.fromAddr(addr: endpoint.addr()).description
        self.endpoint = endpoint
        self.context = context
        endpointTicket = ticket
        publishedTicket = ticket
        acceptTask = Task { [weak self, endpoint] in
            await self?.acceptLoop(endpoint: endpoint, generation: owner)
        }
        syncTask = Task { [weak self] in
            await self?.periodicSyncLoop(generation: owner)
        }
        watchRelayDiscoveryIfNeeded(endpoint: endpoint, context: context, owner: owner)
        await statusHandler(.listening(endpointMark: endpoint.id().fmtShort()))
        guard owner == generation else { throw IrohEndpointStartNotOwned.superseded }
        return ticket
    }

    private func waitForInitialRelay(endpoint: Endpoint, owner: Int) async throws {
        if network == .n0, endpoint.addr().relayUrl() == nil {
            _ = await Self.awaitOnline(
                hasRelayURL: { endpoint.addr().relayUrl() != nil },
                online: { await endpoint.online() },
                timeout: Self.onlineWaitTimeout
            )
        }
        guard owner == generation else {
            do {
                try await endpoint.close()
            } catch {
                Self.endpointCloseFailed(error)
            }
            throw IrohEndpointStartNotOwned.superseded
        }
    }

    private func watchRelayDiscoveryIfNeeded(
        endpoint: Endpoint,
        context: IrohServiceContext,
        owner: Int
    ) {
        guard network == .n0 else { return }
        let needsWait = endpoint.addr().relayUrl() == nil
        relayWatchTask = Task { [weak self, endpoint] in
            if needsWait { await endpoint.online() }
            await self?.publishDiscoveredRelayTicket(
                endpoint: endpoint,
                roomID: context.roomID,
                owner: owner
            )
        }
    }

    private func publishDiscoveredRelayTicket(
        endpoint: Endpoint,
        roomID: String,
        owner: Int
    ) async {
        guard owns(owner, roomID: roomID), !endpoint.isClosed(),
              endpoint.addr().relayUrl() != nil,
              let ticket = try? EndpointTicket.fromAddr(addr: endpoint.addr()).description,
              Self.shouldPublishRelayTicket(ticket, lastPublished: publishedTicket) else { return }
        endpointTicket = ticket
        publishedTicket = ticket
        await ticketHandler?(roomID, ticket)
    }

    nonisolated static func shouldPublishRelayTicket(
        _ discoveredTicket: String,
        lastPublished: String?
    ) -> Bool {
        discoveredTicket != lastPublished
    }

    /// Waits up to `timeout` for a home relay URL without blocking on an
    /// un-cancellable FFI future if the relay takes longer than the bound.
    nonisolated static func awaitOnline(
        hasRelayURL: @escaping @Sendable () -> Bool,
        online: @escaping @Sendable () async -> Void,
        timeout: Duration
    ) async -> Bool {
        if hasRelayURL() { return true }
        let stream = AsyncStream<Bool> { continuation in
            Task {
                await online()
                continuation.yield(true)
                continuation.finish()
            }
            Task {
                try? await Task.sleep(for: timeout)
                continuation.yield(false)
                continuation.finish()
            }
        }
        var iterator = stream.makeAsyncIterator()
        return await iterator.next() ?? hasRelayURL()
    }

    private func endpointSecret() throws -> Data {
        if let stored = try keyStore.load() {
            guard stored.count == 32 else {
                throw IrohProtocolError.unavailable("Saved Iroh endpoint identity is invalid.")
            }
            return stored
        }
        let secret = SecretKey.generate().toBytes()
        try keyStore.save(secret)
        return secret
    }

    func stop() async {
        // A stop replaces the start in flight; the next start binds again.
        pendingStart = nil
        generation += 1
        await closeEndpoint()
    }

    private func closeEndpoint() async {
        acceptTask?.cancel()
        syncTask?.cancel()
        relayWatchTask?.cancel()
        incomingTasks.values.forEach { $0.cancel() }
        acceptTask = nil
        syncTask = nil
        relayWatchTask = nil
        incomingTasks.removeAll()
        pendingHandshakeIDs.removeAll()
        authenticatedConnectionIDs.removeAll()
        syncOwner = nil
        let closing = endpoint
        endpoint = nil
        endpointTicket = nil
        publishedTicket = nil
        context = nil
        if let closing, !closing.isClosed() {
            do {
                try await closing.close()
            } catch {
                Self.endpointCloseFailed(error)
            }
        }
        await statusHandler(.stopped)
    }

    func currentEndpointTicket() throws -> String {
        guard let endpoint, !endpoint.isClosed() else {
            throw IrohProtocolError.unavailable("Iroh endpoint is not running.")
        }
        let ticket = try EndpointTicket.fromAddr(addr: endpoint.addr()).description
        endpointTicket = ticket
        return ticket
    }

    func syncNow() async {
        guard let context else { return }
        _ = await syncKnownPeers(context: context, generation: generation)
    }

    func foregroundSync() async -> RoomSyncOutcome {
        guard let context else { return .startFailed }
        // R55-AP01: the periodic loop takes the sync slot right after start.
        // The foreground attempt shares that sync's outcome instead of failing.
        if let running = syncOwner, runningSyncs.isRunning(running) {
            return await withCheckedContinuation { runningSyncs.addWaiter($0, to: running) }
        }
        return await syncKnownPeers(context: context, generation: generation)
    }

    func observeSyncOutcomes(_ observer: @escaping RoomSyncObserver) {
        syncObserver = observer
    }

    func markConflict(roomID: String?) async {
        guard let roomID, context?.roomID == roomID else { return }
        await stopForConflict(generation: generation)
    }

    func join(invite: IrohRoomInvite) async throws {
        guard let endpoint, let context, context.roomID == invite.roomID else {
            throw IrohProtocolError.unavailable("Iroh endpoint is not ready for this room.")
        }
        let owner = generation
        let joinID = try await acquireSyncOwnership(roomID: invite.roomID, generation: owner)
        defer {
            if syncOwner == joinID { syncOwner = nil }
        }
        let ticket = try validatedInviteTicket(invite)
        try saveInvitedPeer(invite)
        let (connection, capabilities) = try await connectAndPerformHello(
            endpoint: endpoint,
            ticket: ticket,
            expectedEndpointID: invite.endpointID,
            context: context,
            generation: owner
        )
        try await synchronizeJoinedConnection(
            connection,
            invite: invite,
            context: context,
            capabilities: capabilities,
            generation: owner
        )
    }

    private func acquireSyncOwnership(roomID: String, generation owner: Int) async throws -> UUID {
        while syncOwner != nil {
            try await Task.sleep(for: .milliseconds(25))
            guard owns(owner, roomID: roomID) else { throw CancellationError() }
        }
        let joinID = UUID()
        syncOwner = joinID
        return joinID
    }

    private func validatedInviteTicket(_ invite: IrohRoomInvite) throws -> EndpointTicket {
        let ticket = try EndpointTicket.fromString(str: invite.endpointTicket)
        guard ticket.endpointAddr().id().description == invite.endpointID else {
            throw IrohProtocolError.invalidInvite("endpoint ticket identity changed")
        }
        return ticket
    }

    private func saveInvitedPeer(_ invite: IrohRoomInvite) throws {
        try store.upsertPeer(
            IrohPeer(
                endpointID: invite.endpointID,
                endpointTicket: invite.endpointTicket,
                deviceID: nil,
                displayName: invite.roomName,
                lastSeenAt: nil
            ),
            roomID: invite.roomID
        )
    }

    private func synchronizeJoinedConnection(
        _ connection: Connection,
        invite: IrohRoomInvite,
        context: IrohServiceContext,
        capabilities: PeerCapabilities,
        generation owner: Int
    ) async throws {
        let serving = serveAuthenticatedDial(
            connection,
            context: context,
            supportsTaskPlans: capabilities.supportsTaskPlans,
            idleTimeout: Self.requestTimeout,
            generation: owner
        )
        defer {
            serving.cancel()
            try? connection.close(errorCode: 0, reason: Data("sync complete".utf8))
        }
        try await pullUntilConverged(connection: connection, context: context, generation: owner)
        if capabilities.supportsPeerGossip {
            await pullPeersBestEffort(connection: connection, context: context, generation: owner)
        }
        guard owns(owner, roomID: context.roomID),
              store.roomSnapshot(roomID: invite.roomID)?.operationCount ?? 0 > 0 else {
            throw IrohProtocolError.invalidMessage("room returned no genesis")
        }
    }

    private func acceptLoop(endpoint: Endpoint, generation owner: Int) async {
        while !Task.isCancelled, owner == generation, !endpoint.isClosed() {
            guard let incoming = await endpoint.acceptNext() else { return }
            guard pendingHandshakeIDs.count < Self.maxPendingHandshakes else {
                try? await incoming.ignore()
                continue
            }
            let id = UUID()
            pendingHandshakeIDs.insert(id)
            incomingTasks[id] = Task { [weak self] in
                await self?.processIncoming(incoming, id: id, generation: owner)
            }
        }
    }

    private func processIncoming(
        _ incoming: Incoming,
        id: UUID,
        generation owner: Int
    ) async {
        var connection: Connection?
        do {
            // Do not answer with a QUIC Retry. A dialing peer sends its first
            // packets to every address in our ticket, and a Retry is valid for
            // one address only, so a copy on another path aborts the dial.
            let accepting = try await incoming.accept()
            let accepted = try await connectIncoming(accepting)
            connection = accepted
            if accepted.alpn() == Self.logALPN {
                try await serveIncomingLogExchange(accepted, id: id, generation: owner)
            } else {
                try await serveIncomingRecords(accepted, id: id, generation: owner)
            }
        } catch {
            if connection == nil { try? await incoming.ignore() }
        }
        pendingHandshakeIDs.remove(id)
        authenticatedConnectionIDs.remove(id)
        if let connection {
            try? connection.close(errorCode: 0, reason: Data("connection ended".utf8))
        }
        incomingTasks[id] = nil
    }

    private func serveIncomingLogExchange(_ connection: Connection, id: UUID, generation owner: Int) async throws {
        let (exchange, hello) = try await withTimeout(after: Self.handshakeTimeout) { [self] in
            try await acceptLogHello(on: connection, generation: owner)
        } onTimeout: {
            try? connection.close(errorCode: 1, reason: Data("hello timed out".utf8))
        }
        try admitConnection(id)
        try await serveLogExchange(exchange, answering: hello, on: connection)
    }

    private func serveIncomingRecords(_ connection: Connection, id: UUID, generation owner: Int) async throws {
        let session = try await withTimeout(after: Self.handshakeTimeout) { [self] in
            try await authenticateIncoming(connection: connection, generation: owner)
        } onTimeout: {
            try? connection.close(errorCode: 1, reason: Data("hello timed out".utf8))
        }
        try admitConnection(id)
        try await handleAuthenticatedConnection(connection, session: session, generation: owner)
    }

    /// Moves a connection from the handshake limit to the connection limit.
    private func admitConnection(_ id: UUID) throws {
        pendingHandshakeIDs.remove(id)
        guard authenticatedConnectionIDs.count < Self.maxAuthenticatedConnections else {
            throw IrohProtocolError.limit("too many authenticated connections")
        }
        authenticatedConnectionIDs.insert(id)
    }

    private func connectIncoming(_ accepting: Accepting) async throws -> Connection {
        let events = AsyncStream<IncomingHandshakeResult> { continuation in
            Task {
                do {
                    let connection = try await accepting.connect()
                    switch continuation.yield(.connected(connection)) {
                    case .terminated:
                        try? connection.close(errorCode: 1, reason: Data("hello timed out".utf8))
                    case .enqueued, .dropped:
                        break
                    @unknown default:
                        try? connection.close(errorCode: 1, reason: Data("handshake ended".utf8))
                    }
                    continuation.finish()
                } catch {
                    _ = continuation.yield(.failed(error.localizedDescription))
                    continuation.finish()
                }
            }
            Task {
                try? await Task.sleep(for: Self.handshakeTimeout)
                _ = continuation.yield(.timedOut)
                continuation.finish()
            }
        }
        var iterator = events.makeAsyncIterator()
        guard let result = await iterator.next() else {
            throw IrohProtocolError.unavailable("Iroh handshake did not complete.")
        }
        switch result {
        case .connected(let connection):
            return connection
        case .failed(let message):
            throw IrohProtocolError.unavailable(message)
        case .timedOut:
            throw IrohProtocolError.unavailable("Iroh handshake timed out.")
        }
    }

    private func authenticateIncoming(
        connection: Connection,
        generation owner: Int
    ) async throws -> AuthenticatedPeerSession {
        guard owner == generation, let context, connection.alpn() == IrohProtocolV1.alpn,
              !store.hasOpenRoomLog(context.roomID) else {
            try? connection.close(errorCode: 1, reason: Data("wrong protocol".utf8))
            throw IrohProtocolError.authenticationFailed
        }
        let helloStream = try await connection.acceptBi()
        let helloMessage = try await readMessage(from: helloStream.recv(), secret: context.roomSecret)
        guard owns(owner, roomID: context.roomID) else { throw CancellationError() }
        guard case .hello(let hello) = helloMessage else {
            try? connection.close(errorCode: 1, reason: Data("hello required".utf8))
            throw IrohProtocolError.authenticationFailed
        }
        try validateHello(hello, context: context, remoteID: connection.remoteId().description)
        try store.upsertPeer(
            IrohPeer(
                endpointID: connection.remoteId().description,
                endpointTicket: hello.endpointTicket,
                deviceID: hello.deviceId,
                displayName: hello.displayName,
                lastSeenAt: .now,
                capabilities: hello.capabilities
            ),
            roomID: context.roomID
        )
        try await writeMessage(
            .hello(try localHello(
                context: context,
                requestID: hello.requestId,
                includeCapabilities: Self.shouldAdvertiseCapabilitiesInReply(to: hello)
            )),
            to: helloStream.send(),
            secret: context.roomSecret
        )
        guard owns(owner, roomID: context.roomID) else { throw CancellationError() }
        if let endpoint, !endpoint.isClosed() {
            await statusHandler(.listening(endpointMark: endpoint.id().fmtShort()))
        }
        return AuthenticatedPeerSession(
            context: context,
            capabilities: PeerCapabilities(
                supportsTaskPlans: hello.supportsTaskPlans,
                supportsPeerGossip: hello.supportsPeerGossip
            )
        )
    }

    private func handleAuthenticatedConnection(
        _ connection: Connection,
        session: AuthenticatedPeerSession,
        generation owner: Int
    ) async throws {
        let reversePullDone = OutboundCompletionSignal()
        let pullTask = Task { [weak self] in
            defer { reversePullDone.signal() }
            await self?.pullFromIncomingPeer(
                connection,
                session: session,
                generation: owner
            )
        }
        defer {
            reversePullDone.signal()
            pullTask.cancel()
        }
        await serveIncomingRequests(
            connection,
            context: session.context,
            supportsTaskPlans: session.capabilities.supportsTaskPlans,
            idleTimeout: Self.requestTimeout,
            waitBeforeIdleTimeout: { try await reversePullDone.wait() },
            generation: owner
        )
        await pullTask.value
    }

    private func pullFromIncomingPeer(
        _ connection: Connection,
        session: AuthenticatedPeerSession,
        generation owner: Int
    ) async {
        do {
            try await pullUntilConverged(
                connection: connection,
                context: session.context,
                generation: owner
            )
            if session.capabilities.supportsPeerGossip {
                await pullPeersBestEffort(
                    connection: connection,
                    context: session.context,
                    generation: owner
                )
            }
        } catch IrohProtocolError.immutableConflict {
            await stopForConflict(generation: owner)
            try? connection.close(errorCode: 1, reason: Data("immutable conflict".utf8))
        } catch {
            // Expected if peer closes after its own pull or does not serve inbound streams.
        }
    }

    private func serveIncomingRequests(
        _ connection: Connection,
        context: IrohServiceContext,
        supportsTaskPlans: Bool,
        idleTimeout: Duration,
        waitBeforeIdleTimeout: (@Sendable () async throws -> Void)? = nil,
        generation owner: Int
    ) async {
        while !Task.isCancelled, owner == generation, connection.closeReason() == nil {
            do {
                let stream = try await withTimeout(
                    after: idleTimeout,
                    waitBeforeTimeout: waitBeforeIdleTimeout
                ) {
                    try await connection.acceptBi()
                } onTimeout: {
                    try? connection.close(errorCode: 0, reason: Data("idle timeout".utf8))
                }
                try await withTimeout(after: Self.requestTimeout) { [self] in
                    try await handleAuthenticatedRequest(
                        stream,
                        context: context,
                        supportsTaskPlans: supportsTaskPlans
                    )
                } onTimeout: {
                    try? connection.close(errorCode: 0, reason: Data("request timeout".utf8))
                }
            } catch {
                try? connection.close(errorCode: 0, reason: Data("connection ended".utf8))
                return
            }
        }
    }

    func withTimeout<Value: Sendable>(
        after timeout: Duration,
        waitBeforeTimeout: (@Sendable () async throws -> Void)? = nil,
        operation: @escaping @Sendable () async throws -> Value,
        onTimeout: @escaping @Sendable () async -> Void
    ) async throws -> Value {
        try await withThrowingTaskGroup(of: Value.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                if let waitBeforeTimeout { try await waitBeforeTimeout() }
                try await Task.sleep(for: timeout)
                await onTimeout()
                throw IrohProtocolError.unavailable("Iroh hello timed out.")
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else {
                throw IrohProtocolError.unavailable("Iroh hello did not complete.")
            }
            return result
        }
    }

    private func handleAuthenticatedRequest(
        _ stream: BiStream,
        context: IrohServiceContext,
        supportsTaskPlans: Bool
    ) async throws {
        let message: IrohRPCMessage
        do {
            message = try await readMessage(from: stream.recv(), secret: context.roomSecret)
        } catch IrohProtocolError.authenticationFailed, IrohProtocolError.invalidFrame {
            try? await stream.recv().stop(errorCode: 1)
            try? await stream.send().reset(errorCode: 1)
            return
        }
        let reply: IrohRPCMessage
        do {
            reply = try response(
                to: message,
                context: context,
                supportsTaskPlans: supportsTaskPlans
            )
        } catch let error as IrohProtocolError {
            reply = .error(errorResponse(for: error, requestID: message.requestID, roomID: context.roomID))
        }
        try await writeMessage(reply, to: stream.send(), secret: context.roomSecret)
    }

    private func response(
        to message: IrohRPCMessage,
        context: IrohServiceContext,
        supportsTaskPlans: Bool
    ) throws -> IrohRPCMessage {
        switch message {
        case .inventory(let request):
            guard request.roomId == context.roomID else { throw IrohProtocolError.wrongRoom }
            let result = try store.inventory(
                roomID: context.roomID,
                after: request.after,
                limit: request.limit,
                includeTaskPlans: supportsTaskPlans
            )
            return .inventoryResult(IrohInventoryResult(
                protocolVersion: IrohProtocolV1.version,
                roomId: context.roomID,
                requestId: request.requestId,
                kind: "inventoryResult",
                entries: result.entries,
                next: result.next
            ))
        case .operations(let request):
            guard request.roomId == context.roomID else { throw IrohProtocolError.wrongRoom }
            return .operationsResult(IrohOperationsResult(
                protocolVersion: IrohProtocolV1.version,
                roomId: context.roomID,
                requestId: request.requestId,
                kind: "operationsResult",
                records: try store.operations(
                    roomID: context.roomID,
                    references: request.refs,
                    includeTaskPlans: supportsTaskPlans
                )
            ))
        case .peers(let request):
            return try peersResultResponse(for: request, context: context)
        default:
            throw IrohProtocolError.invalidMessage("request kind is not accepted after hello")
        }
    }

    private func peersResultResponse(
        for request: IrohPeersRequest,
        context: IrohServiceContext
    ) throws -> IrohRPCMessage {
        guard request.roomId == context.roomID else { throw IrohProtocolError.wrongRoom }
        let descriptors = try store.peers(roomID: context.roomID)
            .compactMap(Self.peerDescriptor(from:))
            .prefix(IrohProtocolV1.maxPeers)
        return .peersResult(IrohPeersResult(
            protocolVersion: IrohProtocolV1.version,
            roomId: context.roomID,
            requestId: request.requestId,
            kind: "peersResult",
            peers: Array(descriptors)
        ))
    }

    nonisolated static func peerDescriptor(from peer: IrohPeer) -> IrohPeerDescriptor? {
        guard !peer.endpointID.isEmpty,
              let deviceID = peer.deviceID,
              IrohProtocolV1.isValidIdentifier(deviceID),
              peer.endpointTicket.utf8.count <= IrohProtocolV1.maxEndpointTicketBytes,
              IrohProtocolV1.isValidDisplayName(peer.displayName) else {
            return nil
        }
        return IrohPeerDescriptor(
            endpointId: peer.endpointID,
            endpointTicket: peer.endpointTicket,
            deviceId: deviceID,
            displayName: peer.displayName
        )
    }

    nonisolated static func validatedGossipPeers(
        _ descriptors: [IrohPeerDescriptor],
        localEndpointID: String?
    ) -> [IrohPeer] {
        var accepted: [IrohPeer] = []
        var seen: Set<String> = []
        for descriptor in descriptors {
            guard descriptor.endpointId != localEndpointID,
                  let ticket = try? EndpointTicket.fromString(str: descriptor.endpointTicket),
                  ticket.endpointAddr().id().description == descriptor.endpointId,
                  seen.insert(descriptor.endpointId).inserted else {
                continue
            }
            accepted.append(IrohPeer(
                endpointID: descriptor.endpointId,
                endpointTicket: descriptor.endpointTicket,
                deviceID: descriptor.deviceId,
                displayName: descriptor.displayName,
                lastSeenAt: nil,
                capabilities: nil
            ))
        }
        return accepted
    }

    private func periodicSyncLoop(generation owner: Int) async {
        var delaySeconds = 2.0
        while !Task.isCancelled, owner == generation {
            guard let context else { return }
            let outcome = await syncKnownPeers(context: context, generation: owner)
            delaySeconds = outcome.keepsPeriodicInterval ? 15 : min(60, delaySeconds * 2)
            let sleepSeconds = Self.retryDelaySeconds(
                base: delaySeconds,
                jitterUnit: Double.random(in: 0...1)
            )
            do {
                try await Task.sleep(for: .seconds(sleepSeconds))
            } catch {
                return
            }
        }
    }

    nonisolated static func retryDelaySeconds(base: Double, jitterUnit: Double) -> Double {
        min(60, max(0, base) * (1 + min(1, max(0, jitterUnit)) * 0.2))
    }

    // Test seam: endpoint-close failure body shared so the unit-test bundle
    // drives the same log + capture logic. Error-only (Iroh close error,
    // never tickets, IDs, or secrets); outcome at call sites is unchanged.
    nonisolated static func endpointCloseFailed(_ error: Error) {
        logger.error("endpoint close failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
        SentryCapture.capture(error)
    }

    // AP83: per-peer sync failure body shared so the unit-test bundle
    // drives the same deduped log + capture logic. Error-only (sync error,
    // never tickets, IDs, or secrets); the peer loop still continues.
    nonisolated static func peerSyncFailed(_ error: Error) {
        logger.error("peer sync failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
        SentryCapture.captureOnce(key: "iroh-peer-sync", error: error)
    }

    // AP87: duplicate inventory references would trap in
    // Dictionary(uniqueKeysWithValues:). Reject with invalidMessage instead.
    // Internal so tests drive duplicate vs distinct entries directly.
    nonisolated static func advertisedDigests(
        for entries: [IrohInventoryEntry]
    ) throws -> [IrohInventoryReference: String] {
        let references = entries.map(\.reference)
        guard Set(references).count == references.count else {
            throw IrohProtocolError.invalidMessage("peer returned duplicate inventory entries")
        }
        return Dictionary(uniqueKeysWithValues: entries.map { ($0.reference, $0.digest) })
    }

    private func syncKnownPeers(
        context: IrohServiceContext,
        generation owner: Int
    ) async -> RoomSyncOutcome {
        guard owns(owner, roomID: context.roomID), syncOwner == nil, let endpoint else {
            return .roomUnavailable
        }
        let syncID = UUID()
        syncOwner = syncID
        runningSyncs.begin(syncID)
        let outcome = await exchangeWithSavedPeers(context: context, endpoint: endpoint, generation: owner)
        if syncOwner == syncID { syncOwner = nil }
        // The observer hears the outcome before any waiting caller resumes,
        // so a shared sync and a caller's own sync report in the same order.
        await syncObserver?(context.roomID, outcome)
        runningSyncs.finish(syncID, outcome: outcome)
        return outcome
    }

    private func exchangeWithSavedPeers(
        context: IrohServiceContext,
        endpoint: Endpoint,
        generation owner: Int
    ) async -> RoomSyncOutcome {
        let peers: [IrohPeer]
        do {
            peers = try store.peers(roomID: context.roomID)
        } catch {
            Self.logger.error("syncKnownPeers peers failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.capture(error)
            await statusHandler(.unavailable(error.localizedDescription))
            return .roomUnavailable
        }
        guard !peers.isEmpty else {
            await statusHandler(.waitingForPeers)
            return .noSavedPeer
        }
        let (synchronized, hadConflict) = await synchronizeAllPeers(
            peers,
            endpoint: endpoint,
            context: context,
            generation: owner
        )
        if hadConflict { return .conflict }
        // A stopped or superseded sync is no answer, even after an exchange:
        // what it read predates the stop.
        let answered = owns(owner, roomID: context.roomID) && !Task.isCancelled
        if synchronized || !authenticatedConnectionIDs.isEmpty {
            await statusHandler(.listening(endpointMark: endpoint.id().fmtShort()))
            return answered ? (synchronized ? .synchronizedWithPeer : .noPeerReachable) : .roomUnavailable
        }
        await statusHandler(.waitingForPeers)
        return answered ? .noPeerReachable : .roomUnavailable
    }

    private func synchronizeAllPeers(
        _ peers: [IrohPeer],
        endpoint: Endpoint,
        context: IrohServiceContext,
        generation owner: Int
    ) async -> (synchronized: Bool, conflict: Bool) {
        await withTaskGroup(of: PeerSyncOutcome.self) { group in
            var iterator = peers.makeIterator()
            var synchronized = false
            for _ in 0..<Self.maxConcurrentPeerSyncs {
                guard !Task.isCancelled, owner == generation, let peer = iterator.next() else { break }
                group.addTask { [self] in
                    await self.synchronizeSinglePeer(
                        peer, endpoint: endpoint, context: context, generation: owner
                    )
                }
            }
            while let outcome = await group.next() {
                if outcome == .conflict {
                    group.cancelAll()
                    await stopForConflict(generation: owner)
                    return (false, true)
                }
                if outcome == .synchronized { synchronized = true }
                if !Task.isCancelled, owner == generation, let peer = iterator.next() {
                    group.addTask { [self] in
                        await self.synchronizeSinglePeer(
                            peer, endpoint: endpoint, context: context, generation: owner
                        )
                    }
                }
            }
            return (synchronized, false)
        }
    }

    private func synchronizeSinglePeer(
        _ peer: IrohPeer,
        endpoint: Endpoint,
        context: IrohServiceContext,
        generation owner: Int
    ) async -> PeerSyncOutcome {
        do {
            try await synchronize(
                peer: peer,
                endpoint: endpoint,
                context: context,
                generation: owner
            )
            return .synchronized
        } catch IrohProtocolError.immutableConflict {
            return .conflict
        } catch is CancellationError {
            return .failed
        } catch {
            Self.peerSyncFailed(error)
            return .failed
        }
    }

    private func synchronize(
        peer: IrohPeer,
        endpoint: Endpoint,
        context: IrohServiceContext,
        generation owner: Int
    ) async throws {
        let ticket = try EndpointTicket.fromString(str: peer.endpointTicket)
        guard ticket.endpointAddr().id().description == peer.endpointID else {
            throw IrohProtocolError.invalidMessage("saved peer ticket identity changed")
        }
        await statusHandler(.syncing(peerMark: ticket.endpointAddr().id().fmtShort()))
        if store.hasOpenRoomLog(context.roomID) {
            try await synchronizeLog(
                peer: peer, endpoint: endpoint, ticket: ticket, context: context, generation: owner
            )
            return
        }
        let (connection, capabilities) = try await connectAndPerformHello(
            endpoint: endpoint,
            ticket: ticket,
            expectedEndpointID: peer.endpointID,
            context: context,
            generation: owner
        )
        let outboundDone = OutboundCompletionSignal()
        let serving = serveAuthenticatedDial(
            connection,
            context: context,
            supportsTaskPlans: capabilities.supportsTaskPlans,
            idleTimeout: Self.connectionIdleTimeout,
            waitBeforeIdleTimeout: { try await outboundDone.wait() },
            generation: owner
        )
        defer {
            outboundDone.signal()
            serving.cancel()
            try? connection.close(errorCode: 0, reason: Data("sync complete".utf8))
        }
        try await pullUntilConverged(connection: connection, context: context, generation: owner)
        if capabilities.supportsPeerGossip {
            await pullPeersBestEffort(connection: connection, context: context, generation: owner)
        }
        outboundDone.signal()
        await serving.value
        guard owns(owner, roomID: context.roomID) else { throw CancellationError() }
    }

    /// Connects and sends hello with capabilities first; if a pre-fix Apple v2
    /// peer rejects the `capabilities` field (invalidRequest or abrupt hello
    /// close), retries once on a fresh connection without `capabilities`.
    private func connectAndPerformHello(
        endpoint: Endpoint,
        ticket: EndpointTicket,
        expectedEndpointID: String,
        context: IrohServiceContext,
        generation owner: Int
    ) async throws -> (Connection, PeerCapabilities) {
        let connection = try await verifiedConnection(
            endpoint: endpoint, ticket: ticket, expectedEndpointID: expectedEndpointID,
            context: context, generation: owner
        )
        do {
            let capabilities = try await performHello(
                connection: connection, context: context, generation: owner, includeCapabilities: true
            )
            return (connection, capabilities)
        } catch {
            try? connection.close(errorCode: 0, reason: Data("retry legacy hello".utf8))
            guard owns(owner, roomID: context.roomID), Self.shouldRetryLegacyHello(after: error) else {
                throw error
            }
            let retry = try await verifiedConnection(
                endpoint: endpoint, ticket: ticket, expectedEndpointID: expectedEndpointID,
                context: context, generation: owner
            )
            do {
                let capabilities = try await performHello(
                    connection: retry, context: context, generation: owner, includeCapabilities: false
                )
                return (retry, capabilities)
            } catch {
                try? retry.close(errorCode: 0, reason: Data("hello failed".utf8))
                throw error
            }
        }
    }

    func verifiedConnection(
        endpoint: Endpoint,
        ticket: EndpointTicket,
        expectedEndpointID: String,
        alpn: Data = IrohProtocolV1.alpn,
        context: IrohServiceContext,
        generation owner: Int
    ) async throws -> Connection {
        let connection = try await connect(
            endpoint: endpoint,
            ticket: ticket,
            alpn: alpn,
            generation: owner,
            roomID: context.roomID
        )
        guard owns(owner, roomID: context.roomID),
              connection.remoteId().description == expectedEndpointID else {
            try? connection.close(errorCode: 1, reason: Data("ticket identity mismatch".utf8))
            throw IrohProtocolError.authenticationFailed
        }
        return connection
    }

    nonisolated static func shouldAdvertiseCapabilitiesInReply(to remoteHello: IrohHello) -> Bool {
        remoteHello.capabilities != nil
    }

    nonisolated static func shouldRetryLegacyHello(after error: Error) -> Bool {
        if error is CancellationError { return false }
        if let proto = error as? IrohProtocolError {
            switch proto {
            case .invalidMessage: return true
            case .authenticationFailed, .wrongRoom, .immutableConflict, .invalidInvite,
                 .outdatedInvite, .limit, .notFound, .roomAlreadyActive, .invalidFrame, .unavailable:
                return false
            }
        }
        return true
    }

    private func performHello(
        connection: Connection,
        context: IrohServiceContext,
        generation owner: Int,
        includeCapabilities: Bool = true
    ) async throws -> PeerCapabilities {
        let requestID = try IrohProtocolV1.makeRequestID()
        let response = try await request(
            .hello(try localHello(
                context: context,
                requestID: requestID,
                includeCapabilities: includeCapabilities
            )),
            on: connection,
            secret: context.roomSecret
        )
        guard case .hello(let hello) = response, hello.requestId == requestID else {
            throw IrohProtocolError.invalidMessage("peer did not return hello")
        }
        guard owns(owner, roomID: context.roomID) else { throw CancellationError() }
        try validateHello(hello, context: context, remoteID: connection.remoteId().description)
        try store.upsertPeer(
            IrohPeer(
                endpointID: connection.remoteId().description,
                endpointTicket: hello.endpointTicket,
                deviceID: hello.deviceId,
                displayName: hello.displayName,
                lastSeenAt: .now,
                capabilities: hello.capabilities
            ),
            roomID: context.roomID
        )
        return PeerCapabilities(
            supportsTaskPlans: hello.supportsTaskPlans,
            supportsPeerGossip: hello.supportsPeerGossip
        )
    }

    private func serveAuthenticatedDial(
        _ connection: Connection,
        context: IrohServiceContext,
        supportsTaskPlans: Bool,
        idleTimeout: Duration,
        waitBeforeIdleTimeout: (@Sendable () async throws -> Void)? = nil,
        generation owner: Int
    ) -> Task<Void, Never> {
        Task { [weak self] in
            await self?.serveIncomingRequests(
                connection,
                context: context,
                supportsTaskPlans: supportsTaskPlans,
                idleTimeout: idleTimeout,
                waitBeforeIdleTimeout: waitBeforeIdleTimeout,
                generation: owner
            )
        }
    }

    private func pullPeersBestEffort(
        connection: Connection,
        context: IrohServiceContext,
        generation owner: Int
    ) async {
        do {
            try await pullPeers(connection: connection, context: context, generation: owner)
        } catch is CancellationError {
            return
        } catch {
            Self.logger.notice("peer gossip pull failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
        }
    }

    private func pullPeers(
        connection: Connection,
        context: IrohServiceContext,
        generation owner: Int
    ) async throws {
        let requestID = try IrohProtocolV1.makeRequestID()
        let response = try await request(
            .peers(IrohPeersRequest(
                protocolVersion: IrohProtocolV1.version,
                roomId: context.roomID,
                requestId: requestID,
                kind: "peers"
            )),
            on: connection,
            secret: context.roomSecret
        )
        guard case .peersResult(let result) = response,
              result.requestId == requestID,
              result.roomId == context.roomID else {
            throw IrohProtocolError.invalidMessage("peer returned the wrong peers result")
        }
        guard owns(owner, roomID: context.roomID) else { throw CancellationError() }
        let localID = endpoint?.id().description
        let discovered = Self.validatedGossipPeers(result.peers, localEndpointID: localID)
        try store.upsertGossipPeers(discovered, roomID: context.roomID)
    }

    private func pullUntilConverged(
        connection: Connection,
        context: IrohServiceContext,
        generation owner: Int
    ) async throws {
        var foundChanges: Bool
        repeat {
            foundChanges = false
            var cursor: String?
            repeat {
                let inventory = try await requestInventoryPage(
                    after: cursor,
                    connection: connection,
                    context: context,
                    generation: owner
                )
                foundChanges = try await pullMissingOperations(
                    advertisedBy: inventory,
                    connection: connection,
                    context: context,
                    generation: owner
                ) || foundChanges
                cursor = inventory.next
            } while cursor != nil
        } while foundChanges
    }

    private func requestInventoryPage(
        after cursor: String?,
        connection: Connection,
        context: IrohServiceContext,
        generation owner: Int
    ) async throws -> IrohInventoryResult {
        let requestID = try IrohProtocolV1.makeRequestID()
        let response = try await request(
            .inventory(IrohInventoryRequest(
                protocolVersion: IrohProtocolV1.version,
                roomId: context.roomID,
                requestId: requestID,
                kind: "inventory",
                after: cursor,
                limit: IrohProtocolV1.maxInventoryEntries
            )),
            on: connection,
            secret: context.roomSecret
        )
        guard case .inventoryResult(let inventory) = response,
              inventory.requestId == requestID,
              inventory.roomId == context.roomID else {
            throw IrohProtocolError.invalidMessage("peer returned the wrong inventory result")
        }
        guard owns(owner, roomID: context.roomID), validInventoryPage(inventory, after: cursor) else {
            throw IrohProtocolError.invalidMessage("peer returned an invalid inventory cursor")
        }
        return inventory
    }

    private func pullMissingOperations(
        advertisedBy inventory: IrohInventoryResult,
        connection: Connection,
        context: IrohServiceContext,
        generation owner: Int
    ) async throws -> Bool {
        let missing = try store.missingReferences(
            roomID: context.roomID,
            remoteEntries: inventory.entries
        )
        let digests = try Self.advertisedDigests(for: inventory.entries)
        for start in stride(from: 0, to: missing.count, by: IrohProtocolV1.maxOperationReferences) {
            let end = min(missing.count, start + IrohProtocolV1.maxOperationReferences)
            let references = Array(missing[start..<end])
            let result = try await requestOperations(
                references,
                advertisedDigests: digests,
                connection: connection,
                context: context
            )
            try await applyRemoteRecords(result.records, context: context, generation: owner)
        }
        return !missing.isEmpty
    }

    private func requestOperations(
        _ references: [IrohInventoryReference],
        advertisedDigests: [IrohInventoryReference: String],
        connection: Connection,
        context: IrohServiceContext
    ) async throws -> IrohOperationsResult {
        let requestID = try IrohProtocolV1.makeRequestID()
        let response = try await request(
            .operations(IrohOperationsRequest(
                protocolVersion: IrohProtocolV1.version,
                roomId: context.roomID,
                requestId: requestID,
                kind: "operations",
                refs: references
            )),
            on: connection,
            secret: context.roomSecret
        )
        guard case .operationsResult(let result) = response,
              result.requestId == requestID,
              result.roomId == context.roomID,
              result.records.count == references.count,
              Set(result.records.map { IrohInventoryReference(domain: $0.domain, id: $0.id) })
                == Set(references),
              result.records.allSatisfy({ record in
                  advertisedDigests[IrohInventoryReference(domain: record.domain, id: record.id)]
                    == (try? record.digest())
              }) else {
            throw IrohProtocolError.invalidMessage("peer returned a partial operation set")
        }
        return result
    }

    private func applyRemoteRecords(
        _ records: [IrohOperationRecord],
        context: IrohServiceContext,
        generation owner: Int
    ) async throws {
        guard owns(owner, roomID: context.roomID) else { throw CancellationError() }
        let projected = try store.insertRemoteRecords(records, roomID: context.roomID)
        guard owns(owner, roomID: context.roomID) else { throw CancellationError() }
        await projectionHandler(context.roomID, projected)
    }

    private func request(
        _ message: IrohRPCMessage,
        on connection: Connection,
        secret: Data
    ) async throws -> IrohRPCMessage {
        let response = try await withTimeout(after: Self.requestTimeout) { [self] in
            let stream = try await connection.openBi()
            try await writeMessage(message, to: stream.send(), secret: secret)
            return try await readMessage(from: stream.recv(), secret: secret)
        } onTimeout: {
            try? connection.close(errorCode: 1, reason: Data("request timed out".utf8))
        }
        guard response.requestID == message.requestID else {
            throw IrohProtocolError.invalidMessage("response request ID does not match")
        }
        if case .error(let error) = response {
            if error.code == .immutableConflict { throw IrohProtocolError.immutableConflict }
            if error.code == .notFound { throw IrohProtocolError.notFound }
            throw IrohProtocolError.invalidMessage(error.message)
        }
        return response
    }

    private func connect(
        endpoint: Endpoint,
        ticket: EndpointTicket,
        alpn: Data = IrohProtocolV1.alpn,
        generation owner: Int,
        roomID: String
    ) async throws -> Connection {
        let connection = try await withTimeout(after: Self.requestTimeout) {
            try await endpoint.connect(addr: ticket.endpointAddr(), alpn: alpn)
        } onTimeout: {}
        guard owns(owner, roomID: roomID) else {
            try? connection.close(errorCode: 1, reason: Data("connection superseded".utf8))
            throw CancellationError()
        }
        return connection
    }

    func owns(_ owner: Int, roomID: String) -> Bool {
        owner == generation && context?.roomID == roomID
    }

    private func stopForConflict(generation owner: Int) async {
        guard owner == generation else { return }
        generation += 1
        let stoppedGeneration = generation
        acceptTask?.cancel()
        syncTask?.cancel()
        relayWatchTask?.cancel()
        incomingTasks.values.forEach { $0.cancel() }
        acceptTask = nil
        syncTask = nil
        relayWatchTask = nil
        incomingTasks.removeAll()
        pendingHandshakeIDs.removeAll()
        authenticatedConnectionIDs.removeAll()
        syncOwner = nil
        let closing = endpoint
        endpoint = nil
        endpointTicket = nil
        publishedTicket = nil
        context = nil
        if let closing, !closing.isClosed() {
            do {
                try await closing.close()
            } catch {
                Self.endpointCloseFailed(error)
            }
        }
        guard stoppedGeneration == generation else { return }
        await statusHandler(.conflict)
    }

    private func validInventoryPage(_ inventory: IrohInventoryResult, after: String?) -> Bool {
        guard !inventory.entries.isEmpty else { return inventory.next == nil }
        if let next = inventory.next {
            guard let last = inventory.entries.last,
                  next == Self.cursor(last),
                  next != after else { return false }
        }
        guard let after else { return true }
        let parts = after.split(separator: "\0", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let domain = IrohDomain(rawValue: String(parts[0])),
              let first = inventory.entries.first else { return false }
        return IrohRoomStore.referencePrecedesForProtocol(
            IrohInventoryReference(domain: domain, id: String(parts[1])),
            first.reference
        )
    }

    private static func cursor(_ entry: IrohInventoryEntry) -> String {
        entry.domain.rawValue + "\0" + entry.id
    }

    private func readMessage(from stream: RecvStream, secret: Data) async throws -> IrohRPCMessage {
        let header = try await stream.readExact(size: 36)
        let length = header.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard length <= IrohProtocolV1.maxFrameBodyBytes else {
            throw IrohProtocolError.invalidFrame
        }
        let body = try await stream.readExact(size: length)
        let trailing = try await stream.read(sizeLimit: 1)
        guard trailing.isEmpty else { throw IrohProtocolError.invalidFrame }
        var frame = header
        frame.append(body)
        return try IrohMessageCodec.decode(IrohFrameCodec.decode(frame, roomSecret: secret))
    }

    private func writeMessage(_ message: IrohRPCMessage, to stream: SendStream, secret: Data) async throws {
        try await stream.writeAll(buf: IrohFrameCodec.encode(body: try message.encoded(), roomSecret: secret))
        try await stream.finish()
    }

    private func localHello(
        context: IrohServiceContext,
        requestID: String,
        includeCapabilities: Bool = true
    ) throws -> IrohHello {
        let endpointTicket = try currentEndpointTicket()
        return IrohHello(
            protocolVersion: IrohProtocolV1.version,
            roomId: context.roomID,
            requestId: requestID,
            kind: "hello",
            deviceId: context.deviceID,
            endpointTicket: endpointTicket,
            platform: context.platform,
            displayName: context.displayName,
            capabilities: includeCapabilities ? IrohCapabilities.advertised : nil
        )
    }

    private func validateHello(_ hello: IrohHello, context: IrohServiceContext, remoteID: String) throws {
        guard hello.protocolVersion == IrohProtocolV1.version,
              hello.kind == "hello",
              hello.roomId == context.roomID,
              IrohProtocolV1.isValidRequestID(hello.requestId),
              IrohProtocolV1.isValidIdentifier(hello.deviceId),
              IrohProtocolV1.isValidDisplayName(hello.displayName),
              IrohCapabilities.isValidList(hello.capabilities),
              hello.endpointTicket.utf8.count <= IrohProtocolV1.maxEndpointTicketBytes else {
            throw IrohProtocolError.invalidMessage("hello fields are invalid")
        }
        let ticket = try EndpointTicket.fromString(str: hello.endpointTicket)
        guard ticket.endpointAddr().id().description == remoteID else {
            throw IrohProtocolError.authenticationFailed
        }
    }

    private func errorResponse(
        for error: IrohProtocolError,
        requestID: String,
        roomID: String
    ) -> IrohErrorResponse {
        let code: IrohErrorCode
        switch error {
        case .immutableConflict: code = .immutableConflict
        case .notFound: code = .notFound
        case .limit: code = .limit
        case .authenticationFailed: code = .unauthorized
        case .wrongRoom: code = .wrongRoom
        case .invalidFrame: code = .badFrame
        case .outdatedInvite: code = .unsupportedVersion
        case .invalidInvite, .invalidMessage, .roomAlreadyActive: code = .invalidRequest
        case .unavailable: code = .internal
        }
        return IrohErrorResponse(
            protocolVersion: IrohProtocolV1.version,
            roomId: roomID,
            requestId: requestID,
            kind: "error",
            code: code,
            message: error.diagnosticDetail,
            retryable: code == .internal
        )
    }
}

private final class OutboundCompletionSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]

    func signal() {
        let pending: [CheckedContinuation<Void, Error>] = lock.withLock {
            guard !completed else { return [] }
            completed = true
            let values = Array(waiters.values)
            waiters.removeAll()
            return values
        }
        pending.forEach { $0.resume() }
    }

    func wait() async throws {
        let token = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let immediate: Result<Void, Error>? = lock.withLock {
                    if completed { return .success(()) }
                    if Task.isCancelled { return .failure(CancellationError()) }
                    waiters[token] = continuation
                    return nil
                }
                if let immediate { continuation.resume(with: immediate) }
            }
        } onCancel: {
            let continuation: CheckedContinuation<Void, Error>? = lock.withLock {
                waiters.removeValue(forKey: token)
            }
            continuation?.resume(throwing: CancellationError())
        }
    }
}

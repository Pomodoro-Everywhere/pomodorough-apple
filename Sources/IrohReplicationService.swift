import Foundation
import IrohLib
import OSLog

struct IrohServiceContext: Sendable {
    let roomID: String
    let roomSecret: Data
    let displayName: String?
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
            alpns: [Self.logALPN]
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
        let log = try JoiningRoomLog(store.joiningRoom(invite.roomID), core: SharedCore.bundled())
        try await synchronizeLog(log, endpoint: endpoint, ticket: ticket, context: context, generation: owner)
        try store.finishJoin(log.joined)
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
            try await serveIncomingLogExchange(accepted, id: id, generation: owner)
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

    func withTimeout<Value: Sendable>(
        after timeout: Duration,
        operation: @escaping @Sendable () async throws -> Value,
        onTimeout: @escaping @Sendable () async -> Void
    ) async throws -> Value {
        try await withThrowingTaskGroup(of: Value.self) { group in
            group.addTask { try await operation() }
            group.addTask {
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
        try await synchronizeLog(endpoint: endpoint, ticket: ticket, context: context, generation: owner)
    }

    func verifiedConnection(
        endpoint: Endpoint,
        ticket: EndpointTicket,
        expectedEndpointID: String,
        context: IrohServiceContext,
        generation owner: Int
    ) async throws -> Connection {
        let connection = try await connect(
            endpoint: endpoint,
            ticket: ticket,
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

    private func connect(
        endpoint: Endpoint,
        ticket: EndpointTicket,
        generation owner: Int,
        roomID: String
    ) async throws -> Connection {
        let connection = try await withTimeout(after: Self.requestTimeout) {
            try await endpoint.connect(addr: ticket.endpointAddr(), alpn: Self.logALPN)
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
}

import Foundation
import IrohLib
import Testing
@testable import Pomodorough

@Suite("Iroh service positive unit")
struct IrohServicePositiveUnitCoverageTests {
    @Test func retryDelayClampsNegativeInputsAndOversizedJitter() {
        #expect(IrohReplicationService.retryDelaySeconds(base: -10, jitterUnit: 0.5) == 0)
        #expect(IrohReplicationService.retryDelaySeconds(base: 10, jitterUnit: -1) == 10)
        #expect(IrohReplicationService.retryDelaySeconds(base: 10, jitterUnit: 2) == 12)
    }
}

@Suite("Iroh service negative unit")
@MainActor
struct IrohServiceNegativeUnitCoverageTests {
    @Test func invalidSavedEndpointIdentityFailsBeforeBinding() async throws {
        let fixture = try IrohServiceFixture(
            keyStore: FixedEndpointKeyStore(secret: Data(repeating: 1, count: 31))
        )

        await #expect(throws: IrohProtocolError.self) {
            try await fixture.service.start(fixture.context)
        }
        #expect(fixture.statuses == [.stopped, .starting])
        await #expect(throws: IrohProtocolError.self) {
            try await fixture.service.currentEndpointTicket()
        }
    }

    @Test func endpointIdentityPersistenceFailureStopsBeforeBinding() async throws {
        let fixture = try IrohServiceFixture(keyStore: FailingEndpointKeyStore())

        await #expect(throws: EndpointKeyStoreTestError.self) {
            try await fixture.service.start(fixture.context)
        }
        #expect(fixture.statuses == [.stopped, .starting])
        await #expect(throws: IrohProtocolError.self) {
            try await fixture.service.currentEndpointTicket()
        }
    }
}

@Suite("Iroh service positive integration")
@MainActor
struct IrohServicePositiveIntegrationCoverageTests {
    @Test func endpointLifecycleReusesIdentityWaitsForPeersAndStopsCleanly() async throws {
        let fixture = try IrohServiceFixture()

        let ticket = try await fixture.service.start(fixture.context)
        #expect(try await fixture.service.start(fixture.context) == ticket)
        #expect(try await fixture.service.currentEndpointTicket() == ticket)
        let address = try EndpointTicket.fromString(str: ticket).endpointAddr()
        #expect(address.relayUrl() == nil, "the service endpoint is not direct-only")
        #expect(!address.directAddresses().isEmpty)
        await fixture.service.syncNow()
        await fixture.service.stop()

        #expect(fixture.statuses.contains { status in
            if case .listening = status { return true }
            return false
        })
        #expect(fixture.statuses.contains(.waitingForPeers))
        #expect(fixture.statuses.last == .stopped)
        await #expect(throws: IrohProtocolError.self) {
            try await fixture.service.currentEndpointTicket()
        }
    }

    @Test func generatedIdentityIsPersistedAndReusedAcrossRestart() async throws {
        let keyStore = RecordingEndpointKeyStore()
        let fixture = try IrohServiceFixture(keyStore: keyStore)

        _ = try await fixture.service.start(fixture.context)
        let generated = try #require(keyStore.savedSecret)
        #expect(generated.count == 32)
        await fixture.service.stop()
        _ = try await fixture.service.start(fixture.context)

        #expect(keyStore.savedSecrets.count == 1)
        #expect(try keyStore.load() == generated)
        await fixture.service.stop()
    }

    @Test func incomingMacPeerAuthenticatesAndServesRoomRecords() async throws {
        let fixture = try IrohServiceFixture()
        let session = try await IncomingMacPeerSession.connect(to: fixture)
        do {
            let inventory = try await session.requestInventory(roomID: fixture.context.roomID)
            let genesis = try #require(inventory.entries.first { entry in
                entry.reference == .init(domain: .genesis, id: "genesis")
            })
            let operations = try await session.requestOperations(
                [genesis.reference],
                roomID: fixture.context.roomID
            )

            #expect(operations.records.count == 1)
            #expect(operations.records.first?.domain == .genesis)
            #expect(try operations.records.first?.digest() == genesis.digest)
            let peers = try fixture.store.peers(roomID: fixture.context.roomID)
            #expect(peers.first?.deviceID == "device-macos-peer")
            #expect(peers.first?.displayName == "Mac peer")
        } catch {
            await session.close(service: fixture.service)
            throw error
        }
        await session.close(service: fixture.service)
    }

    /// A dialing peer sends its first packet to every address in the ticket.
    /// Here the first address answers first and then slows down past the resend
    /// timer, so the resent packet arrives through the second address. A QUIC
    /// Retry is valid for one address only and would abort this dial. Each
    /// address waits for the other, so a finished dial has used both.
    @Test func dialSurvivesHandshakePacketsFromTwoAddresses() async throws {
        let fixture = try IrohServiceFixture()
        let dial = await Task { try await dialThroughTwoAddresses(fixture) }.result
        await fixture.service.stop()

        #expect(throws: Never.self) { try dial.get() }
    }

    private func dialThroughTwoAddresses(_ fixture: IrohServiceFixture) async throws {
        let ticket = try await fixture.service.start(fixture.context)
        let service = try EndpointTicket.fromString(str: ticket).endpointAddr()
        let port = try #require(LoopbackUDPPath.localIPv4Port(of: service), "the service has no local IPv4 address")
        let steady = try LoopbackUDPPath(servicePort: port, delay: 0.1)
        let slowing = try LoopbackUDPPath(servicePort: port, delayAfterFirstReply: 2)
        steady.onFirstPacket { slowing.open() }
        slowing.onFirstReply { steady.open() }
        defer {
            slowing.close()
            steady.close()
        }
        let peer = try await Endpoint.bind(options: EndpointOptions(
            preset: presetMinimal(),
            relayMode: RelayMode.disabled()
        ))
        let address = EndpointAddr(id: service.id(), relayUrl: nil, addresses: [slowing.address, steady.address])
        let dial = await Task {
            try await peer.connect(addr: address, alpn: IrohProtocolV1.alpn)
                .close(errorCode: 0, reason: Data("dial complete".utf8))
        }.result
        try? await peer.close()
        try dial.get()
    }
}

/// One extra network path to a service on this host. It forwards UDP packets
/// between a peer and the service, each path from its own loopback port. A
/// path holds its packets until it is opened.
private final class LoopbackUDPPath: @unchecked Sendable {
    let address: String
    private let front: UDPSocket
    private let back: UDPSocket
    private let queue = DispatchQueue(label: "LoopbackUDPPath")
    private let delay: TimeInterval
    private let delayAfterFirstReply: TimeInterval
    private var firstPacketAction: (@Sendable () -> Void)?
    private var firstReplyAction: (@Sendable () -> Void)?
    private var sources: [DispatchSourceRead] = []
    private var peer: sockaddr_in?
    private var heldPackets: [[UInt8]] = []
    private var isOpen = false
    private var hasForwardedReply = false

    init(servicePort: UInt16, delay: TimeInterval = 0, delayAfterFirstReply: TimeInterval? = nil) throws {
        self.delay = delay
        self.delayAfterFirstReply = delayAfterFirstReply ?? delay
        front = try UDPSocket(host: "127.0.0.1")
        back = try UDPSocket(host: "127.0.0.1")
        address = "127.0.0.1:\(front.port)"
        try back.connect(to: servicePort)
        sources = [read(from: front) { $0.forwardToService() }, read(from: back) { $0.forwardToPeer() }]
    }

    deinit { sources.forEach { $0.cancel() } }

    /// The port of the first advertised IPv4 address that belongs to this Mac.
    /// A router can add a public address with a different port.
    static func localIPv4Port(of service: EndpointAddr) -> UInt16? {
        for address in service.directAddresses() {
            let parts = address.split(separator: ":")
            guard parts.count == 2, (try? UDPSocket(host: String(parts[0]))) != nil else { continue }
            return UInt16(parts[1])
        }
        return nil
    }

    func onFirstPacket(_ action: @escaping @Sendable () -> Void) {
        queue.sync { firstPacketAction = action }
    }

    func onFirstReply(_ action: @escaping @Sendable () -> Void) {
        queue.sync { firstReplyAction = action }
    }

    func open() {
        queue.async { [self] in
            isOpen = true
            heldPackets.forEach(send)
            heldPackets = []
        }
    }

    func close() {
        queue.sync {
            sources.forEach { $0.cancel() }
            firstPacketAction = nil
            firstReplyAction = nil
        }
    }

    private func read(from socket: UDPSocket, _ handle: @escaping (LoopbackUDPPath) -> Void) -> DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: socket.descriptor, queue: queue)
        source.setEventHandler { [weak self] in self.map(handle) }
        // The socket must stay open until the source has stopped reading it.
        source.setCancelHandler { withExtendedLifetime(socket) {} }
        source.resume()
        return source
    }

    private func forwardToService() {
        var packet = [UInt8](repeating: 0, count: 65_536)
        var sender = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let count = sender.withSockaddr { pointer, _ in
            recvfrom(front.descriptor, &packet, packet.count, 0, pointer, &length)
        }
        guard count > 0 else { return }
        peer = sender
        let received = Array(packet.prefix(count))
        if isOpen { send(received) } else { heldPackets.append(received) }
        firstPacketAction?()
        firstPacketAction = nil
    }

    private func send(_ packet: [UInt8]) {
        let wait = hasForwardedReply ? delayAfterFirstReply : delay
        queue.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, !sources.contains(where: \.isCancelled) else { return }
            _ = Darwin.send(back.descriptor, packet, packet.count, 0)
        }
    }

    private func forwardToPeer() {
        var packet = [UInt8](repeating: 0, count: 65_536)
        let count = recv(back.descriptor, &packet, packet.count, 0)
        guard count > 0, var peer else { return }
        hasForwardedReply = true
        _ = peer.withSockaddr { sendto(front.descriptor, packet, count, 0, $0, $1) }
        firstReplyAction?()
        firstReplyAction = nil
    }
}

/// A UDP socket on a free port of `host`. It closes when it is released.
private final class UDPSocket: Sendable {
    let descriptor: Int32
    let port: UInt16

    init(host: String) throws {
        let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        self.descriptor = descriptor
        var address = sockaddr_in(host: host, port: 0)
        let isBound = address.withSockaddr { pointer, length in
            var length = length
            return bind(descriptor, pointer, length) == 0 && getsockname(descriptor, pointer, &length) == 0
        }
        port = UInt16(bigEndian: address.sin_port)
        guard isBound else { throw Self.lastError }
    }

    deinit { close(descriptor) }

    func connect(to port: UInt16) throws {
        var service = sockaddr_in(host: "127.0.0.1", port: port)
        guard service.withSockaddr({ Darwin.connect(descriptor, $0, $1) }) == 0 else { throw Self.lastError }
    }

    private static var lastError: POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

private extension sockaddr_in {
    init(host: String, port: UInt16) {
        self.init()
        sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin_family = sa_family_t(AF_INET)
        sin_port = port.bigEndian
        sin_addr.s_addr = inet_addr(host)
    }

    mutating func withSockaddr<Result>(_ body: (UnsafeMutablePointer<sockaddr>, socklen_t) -> Result) -> Result {
        withUnsafeMutablePointer(to: &self) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }
}

@Suite("Iroh service negative integration")
@MainActor
struct IrohServiceNegativeIntegrationCoverageTests {
    @Test func conflictCancellationIgnoresStaleRoomsThenQuarantinesCurrentRoom() async throws {
        let fixture = try IrohServiceFixture()
        let ticket = try await fixture.service.start(fixture.context)

        await fixture.service.markConflict(roomID: nil)
        await fixture.service.markConflict(roomID: "stale-room")
        #expect(try await fixture.service.currentEndpointTicket() == ticket)

        await fixture.service.markConflict(roomID: fixture.context.roomID)
        #expect(fixture.statuses.last == .conflict)
        await #expect(throws: IrohProtocolError.self) {
            try await fixture.service.currentEndpointTicket()
        }
    }

    @Test func authenticatedMacPeerGetsTypedErrorsAndConnectionRecovers() async throws {
        let fixture = try IrohServiceFixture()
        let session = try await IncomingMacPeerSession.connect(to: fixture)
        do {
            let wrongRoom = try await session.request(.inventory(.init(
                protocolVersion: IrohProtocolV1.version,
                roomId: try IrohProtocolV1.roomID(for: Data(repeating: 42, count: 32)),
                requestId: IrohProtocolV1.makeRequestID(),
                kind: "inventory",
                after: nil,
                limit: 1
            )))
            let rejectedKind = try await session.request(.hello(try session.peerHello(
                roomID: fixture.context.roomID,
                requestID: IrohProtocolV1.makeRequestID()
            )))
            let missing = try await session.requestOperationsMessage(
                [.init(domain: .timer, id: "missing-operation")],
                roomID: fixture.context.roomID
            )

            #expect(errorCode(in: wrongRoom) == .wrongRoom)
            #expect(errorCode(in: rejectedKind) == .invalidRequest)
            #expect(errorCode(in: missing) == .notFound)
            let recovered = try await session.requestInventory(roomID: fixture.context.roomID)
            #expect(recovered.entries.contains { $0.domain == .genesis })
        } catch {
            await session.close(service: fixture.service)
            throw error
        }
        await session.close(service: fixture.service)
    }

    private func errorCode(in message: IrohRPCMessage) -> IrohErrorCode? {
        guard case .error(let response) = message else { return nil }
        return response.code
    }
}

@MainActor
private final class IrohServiceFixture {
    let context: IrohServiceContext
    let service: IrohReplicationService
    let store: IrohRoomStore
    private let statusRecorder: IrohStatusRecorder
    var statuses: [IrohConnectionStatus] { statusRecorder.statuses }

    init(keyStore: any IrohEndpointKeyStoring = FixedEndpointKeyStore()) throws {
        let secret = Data(0...31)
        let roomID = try IrohProtocolV1.roomID(for: secret)
        store = IrohRoomStore(
            fileURL: Self.temporaryURL(),
            secretStore: MemoryIrohRoomSecretStore()
        )
        _ = try store.createRecordRoom(
            roomID: roomID,
            roomSecret: secret,
            name: "Coverage room",
            returnState: .fresh(),
            genesis: Self.emptyGenesis()
        )
        let recorder = IrohStatusRecorder()
        context = IrohServiceContext(
            roomID: roomID,
            roomSecret: secret,
            deviceID: "device-service01",
            displayName: "Service",
            platform: "macos"
        )
        service = IrohReplicationService(
            store: store,
            keyStore: keyStore,
            network: .directOnly,
            statusHandler: { [weak recorder] status in recorder?.statuses.append(status) },
            projectionHandler: { _, _ in }
        )
        statusRecorder = recorder
    }

    private static func temporaryURL() -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PomodoroughTests", isDirectory: true)
            .appendingPathComponent("IrohService-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("rooms.json")
    }

    private static func emptyGenesis() -> IrohGenesis {
        IrohGenesis(
            canonicalTimer: nil,
            history: [],
            tasks: [],
            durationsMs: .defaults,
            autoStartBreaks: false,
            hlcWallMs: 0,
            hlcCounter: 0
        )
    }
}

@MainActor
private final class IrohStatusRecorder {
    var statuses: [IrohConnectionStatus] = []
}

private struct FixedEndpointKeyStore: IrohEndpointKeyStoring {
    let secret: Data?

    init(secret: Data? = Data(repeating: 7, count: 32)) {
        self.secret = secret
    }

    func load() throws -> Data? { secret }
    func save(_ secret: Data) throws {}
}

private final class RecordingEndpointKeyStore: IrohEndpointKeyStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var secret: Data?
    private var saved: [Data] = []
    var savedSecret: Data? { lock.withLock { saved.last } }
    var savedSecrets: [Data] { lock.withLock { saved } }

    func load() throws -> Data? { lock.withLock { secret } }

    func save(_ secret: Data) throws {
        lock.withLock {
            self.secret = secret
            saved.append(secret)
        }
    }
}

private enum EndpointKeyStoreTestError: Error { case saveFailed }

private struct FailingEndpointKeyStore: IrohEndpointKeyStoring {
    func load() throws -> Data? { nil }
    func save(_ secret: Data) throws { throw EndpointKeyStoreTestError.saveFailed }
}

private final class IncomingMacPeerSession: @unchecked Sendable {
    let endpoint: Endpoint
    let connection: Connection
    let endpointTicket: String
    let secret: Data

    private init(endpoint: Endpoint, connection: Connection, endpointTicket: String, secret: Data) {
        self.endpoint = endpoint
        self.connection = connection
        self.endpointTicket = endpointTicket
        self.secret = secret
    }

    static func connect(to fixture: IrohServiceFixture) async throws -> IncomingMacPeerSession {
        var endpoint: Endpoint?
        var connection: Connection?
        do {
            let serviceTicket = try await fixture.service.start(fixture.context)
            let bound = try await Endpoint.bind(options: EndpointOptions(
                preset: presetMinimal(),
                relayMode: RelayMode.disabled()
            ))
            endpoint = bound
            let endpointTicket = try EndpointTicket.fromAddr(addr: bound.addr()).description
            let ticket = try EndpointTicket.fromString(str: serviceTicket)
            let connected = try await bound.connect(
                addr: ticket.endpointAddr().localTestPeer(),
                alpn: IrohProtocolV1.alpn
            )
            connection = connected
            let session = IncomingMacPeerSession(
                endpoint: bound,
                connection: connected,
                endpointTicket: endpointTicket,
                secret: fixture.context.roomSecret
            )
            try await session.authenticate(roomID: fixture.context.roomID, platform: fixture.context.platform)
            return session
        } catch {
            try? connection?.close(errorCode: 0, reason: Data("connect failed".utf8))
            try? await endpoint?.close()
            await fixture.service.stop()
            throw error
        }
    }

    func peerHello(roomID: String, requestID: String) throws -> IrohHello {
        IrohHello(
            protocolVersion: IrohProtocolV1.version,
            roomId: roomID,
            requestId: requestID,
            kind: "hello",
            deviceId: "device-macos-peer",
            endpointTicket: endpointTicket,
            platform: "macos",
            displayName: "Mac peer"
        )
    }

    func requestInventory(roomID: String) async throws -> IrohInventoryResult {
        let response = try await request(.inventory(.init(
            protocolVersion: IrohProtocolV1.version,
            roomId: roomID,
            requestId: IrohProtocolV1.makeRequestID(),
            kind: "inventory",
            after: nil,
            limit: IrohProtocolV1.maxInventoryEntries
        )))
        guard case .inventoryResult(let inventory) = response else {
            throw IrohProtocolError.invalidMessage("expected inventory result")
        }
        return inventory
    }

    func requestOperations(
        _ references: [IrohInventoryReference],
        roomID: String
    ) async throws -> IrohOperationsResult {
        let response = try await requestOperationsMessage(references, roomID: roomID)
        guard case .operationsResult(let operations) = response else {
            throw IrohProtocolError.invalidMessage("expected operations result")
        }
        return operations
    }

    func requestOperationsMessage(
        _ references: [IrohInventoryReference],
        roomID: String
    ) async throws -> IrohRPCMessage {
        try await request(.operations(.init(
            protocolVersion: IrohProtocolV1.version,
            roomId: roomID,
            requestId: IrohProtocolV1.makeRequestID(),
            kind: "operations",
            refs: references
        )))
    }

    func request(_ message: IrohRPCMessage) async throws -> IrohRPCMessage {
        let stream = try await connection.openBi()
        try await write(message, to: stream.send())
        return try await read(from: stream.recv())
    }

    func close(service: IrohReplicationService) async {
        try? connection.close(errorCode: 0, reason: Data("coverage complete".utf8))
        try? await endpoint.close()
        await service.stop()
    }

    private func authenticate(roomID: String, platform: String) async throws {
        let requestID = try IrohProtocolV1.makeRequestID()
        let response = try await request(.hello(try peerHello(roomID: roomID, requestID: requestID)))
        guard case .hello(let hello) = response,
              hello.requestId == requestID,
              hello.platform == platform else {
            throw IrohProtocolError.authenticationFailed
        }
    }

    private func read(from stream: RecvStream) async throws -> IrohRPCMessage {
        let header = try await stream.readExact(size: 36)
        let length = header.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let body = try await stream.readExact(size: length)
        var frame = header
        frame.append(body)
        return try IrohMessageCodec.decode(IrohFrameCodec.decode(frame, roomSecret: secret))
    }

    private func write(_ message: IrohRPCMessage, to stream: SendStream) async throws {
        let frame = try IrohFrameCodec.encode(body: message.encoded(), roomSecret: secret)
        try await stream.writeAll(buf: frame)
        try await stream.finish()
    }
}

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
            try await peer.connect(addr: address, alpn: IrohReplicationService.logALPN)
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
            displayName: "Service"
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

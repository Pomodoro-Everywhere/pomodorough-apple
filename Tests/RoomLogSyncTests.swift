import Foundation
import IrohLib
import Testing
@testable import Pomodorough

/// Exchanges of the room log between real services on this machine.
@Suite(.serialized)
struct RoomLogSyncTests {
    private static let now = Date(timeIntervalSince1970: 1_780_000_000)

    @Test func twoRoomsExchangeEverythingInOneConnection() async throws {
        let a = try LogRoom("device-room-a001"), b = try LogRoom("device-room-b001")
        defer { a.remove(); b.remove() }
        try a.record(upsertTask("From A"), at: Self.now)
        try b.record(upsertTask("From B"), at: Self.now)
        let third = try unusedPeer(seed: 99)
        try b.store.upsertPeer(third, roomID: b.roomID)

        let shownA = LockedTestValue<[String]>([]), shownB = LockedTestValue<[String]>([])
        let serviceA = a.service(seed: 41) { shownA.value = $0.tasks.map(\.title).sorted() }
        let serviceB = b.service(seed: 42) { shownB.value = $0.tasks.map(\.title).sorted() }
        let peerA = try await a.startLocally(serviceA)
        try b.store.upsertPeer(peerA, roomID: b.roomID)
        _ = try await serviceB.start(b.context)
        _ = await serviceB.foregroundSync()

        await waitUntil { shownA.value.count == 2 && shownB.value.count == 2 }
        #expect(shownA.value == ["From A", "From B"])
        #expect(shownB.value == ["From A", "From B"])
        let peersOfA = try a.store.peers(roomID: a.roomID)
        #expect(peersOfA.contains { $0.deviceID == b.deviceID && $0.lastSeenAt != nil })
        #expect(try #require(peersOfA.first { $0.endpointID == third.endpointID }).lastSeenAt == nil)
        await serviceA.stop()
        await serviceB.stop()
    }

    @Test func answeringDeviceLeavesTheClosingToTheInitiator() async throws {
        let room = try LogRoom("device-room-a001"), peer = try LogRoom("device-room-b001")
        defer { room.remove(); peer.remove() }
        let service = room.service(seed: 44)
        try await withDialer(alpn: IrohReplicationService.logALPN, to: room, service) { connection in
            let stream = IrohRoomLogStream(try await connection.openBi())
            try await peer.exchange(over: stream, peerID: connection.remoteId().description).asInitiator()
            try await Task.sleep(for: .milliseconds(500))
            #expect(connection.closeReason() == nil)
        }
        await service.stop()
    }

    @Test func aStreamWithoutAHelloKeepsTheHandshakeSlot() async throws {
        let room = try LogRoom("device-room-a001")
        defer { room.remove() }
        let service = room.service(seed: 47)
        try await withDialer(alpn: IrohReplicationService.logALPN, to: room, service) { connection in
            // The peer sees a stream when its first bytes arrive.
            let stream = try await connection.openBi()
            try await stream.send().writeAll(buf: Data([0]))
            try await Task.sleep(for: .milliseconds(500))
            let pending = await service.pendingHandshakeIDs.count
            let authenticated = await service.authenticatedConnectionIDs.count
            withExtendedLifetime(stream) {
                #expect(pending == 1)
                #expect(authenticated == 0)
            }
        }
        await service.stop()
    }

    @Test func roomWithoutALogRefusesTheLogProtocol() async throws {
        let room = try LogRoom("device-room-a001", hasLog: false)
        defer { room.remove() }
        let service = room.service(seed: 45)
        try await withDialer(alpn: IrohReplicationService.logALPN, to: room, service) { connection in
            #expect(await connection.closed().contains("v3 session unavailable"))
        }
        await service.stop()
    }

    @Test func roomOnTheLogRefusesTheRecordProtocol() async throws {
        let room = try LogRoom("device-room-a001")
        defer { room.remove() }
        let service = room.service(seed: 46)
        try await withDialer(alpn: IrohProtocolV1.alpn, to: room, service) { connection in
            let closed = LockedTestValue(false)
            Task { _ = await connection.closed(); closed.value = true }
            await waitUntil(timeout: .seconds(5)) { closed.value }
        }
        #expect {
            let task = try #require(FocusTask(title: "From an old version"))
            try room.store.insertRemoteRecords([IrohOperationRecord(
                domain: .task, deviceId: "device-old-0001",
                payload: .task(TaskOperation(
                    id: "task-op-old00001", taskId: task.id.uuidString.lowercased(), type: .upsert,
                    title: task.title, occurredAt: Self.now, hlcWallMs: 1_780_000_000_000, hlcCounter: 1
                ))
            )], roomID: room.roomID)
        } throws: { isProtocolError($0, .wrongRoom) }
        await service.stop()
    }

    private func withDialer(
        alpn: Data,
        to room: LogRoom,
        _ service: IrohReplicationService,
        _ body: (Connection) async throws -> Void
    ) async throws {
        let peer = try await room.startLocally(service)
        let endpoint = try await Endpoint.bind(options: EndpointOptions(
            preset: presetMinimal(), alpns: [alpn], relayMode: RelayMode.disabled()
        ))
        let address = try EndpointTicket.fromString(str: peer.endpointTicket).endpointAddr()
        let connection = try await endpoint.connect(addr: address, alpn: alpn)
        do {
            try await body(connection)
        } catch {
            Issue.record(error)
        }
        try? connection.close(errorCode: 0, reason: Data("done".utf8))
        try? await endpoint.close()
    }
}

func upsertTask(_ title: String) throws -> [String: Any] {
    let task = try #require(FocusTask(title: title))
    return ["type": "task.upsert", "taskId": task.id.uuidString.lowercased(), "title": task.title]
}

func unusedPeer(seed: UInt8) throws -> IrohPeer {
    let key = try SecretKey.fromBytes(bytes: Data(repeating: seed, count: 32))
    let address = EndpointAddr(id: key.public(), relayUrl: nil, addresses: [])
    return IrohPeer(
        endpointID: key.public().description, endpointTicket: try EndpointTicket.fromAddr(addr: address).description,
        deviceID: "device-unused-\(seed)", displayName: "Peer \(seed)", lastSeenAt: .now
    )
}

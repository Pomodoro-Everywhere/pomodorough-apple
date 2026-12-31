import Foundation
import Testing
@testable import Pomodorough

/// Joining a room through one exchange of its log between real services.
@Suite(.serialized)
struct RoomLogJoinTests {
    private static let now = Date(timeIntervalSince1970: 1_780_000_000)

    @Test func joinedRoomHasTheLogOfTheHostAndNothingOfThisDevice() async throws {
        let host = try LogRoom("device-room-a001"), guest = try JoiningDevice()
        defer { host.remove(); guest.remove() }
        try host.record(upsertTask("From the host"), at: Self.now)

        try await withHost(host) { invite, peer in
            let opened = try await guest.join(invite, peer: peer)

            #expect(opened.tasks.map(\.title) == ["From the host"])
            #expect(opened.eventLogState?.ownerID == IrohRoomWorkspace.logOwner(roomID: host.roomID))
            let room = try guest.store.openRoom(host.roomID)
            #expect(room.records.isEmpty)
            #expect(room.returnState.tasks.map(\.title) == ["Own work"])
            #expect(room.peers.map(\.deviceID) == [host.deviceID])
        }
        #expect(try host.state.tasks.map(\.title) == ["From the host"])
    }

    @Test func joiningAgainKeepsWhatThisDeviceAddedAndSendsIt() async throws {
        let host = try LogRoom("device-room-a001"), guest = try JoiningDevice()
        defer { host.remove(); guest.remove() }
        try await withHost(host) { invite, peer in
            var opened = try await guest.join(invite, peer: peer)
            opened = try guest.store.recordInOpenRoom([(nil, upsertTask("Added by the guest"))])
            _ = try guest.store.captureAndSuspendActiveRoom(from: opened)
            try host.record(upsertTask("Added meanwhile"), at: Self.now)

            opened = try await guest.join(invite, peer: peer)

            #expect(opened.tasks.map(\.title).sorted() == ["Added by the guest", "Added meanwhile"])
            await waitUntil { (try? host.state.tasks.count) == 2 }
            #expect(try host.state.tasks.map(\.title).sorted() == ["Added by the guest", "Added meanwhile"])
        }
    }

    @Test func joinThatFailsLeavesNothingBehind() async throws {
        // A host that still has old records refuses the protocol of the log.
        let host = try LogRoom("device-room-a001", hasLog: false), guest = try JoiningDevice()
        defer { host.remove(); guest.remove() }
        try await withHost(host) { invite, peer in
            await #expect(throws: (any Error).self) { try await guest.join(invite, peer: peer) }
        }
        #expect(guest.store.activeRoomID == nil)
        #expect(guest.store.roomSnapshot(roomID: host.roomID) == nil)
    }

    @Test(arguments: [false, true])
    func roomWithOldRecordsOpensOnTheLog(hasConflict: Bool) throws {
        let room = try LogRoom("device-room-a001", hasLog: false)
        defer { room.remove() }
        var state = try room.state
        let task = try #require(FocusTask(title: "Before the log"))
        state.pendingTaskOperations = [TaskOperation(
            id: UUID().uuidString.lowercased(), taskId: task.id.uuidString.lowercased(), type: .upsert,
            title: task.title, occurredAt: Self.now, hlcWallMs: 1_780_000_000_000, hlcCounter: 1
        )]
        state = try room.store.captureLocalOperations(from: state)
        let returnState = try room.store.captureAndSuspendActiveRoom(from: state)
        if hasConflict {
            try room.store.changeRoom(room.roomID) {
                $0.conflict = IrohConflictEvidence(
                    domain: .task, id: "task-op-conflict", localDigest: "a", receivedDigest: "b", detectedAt: Self.now
                )
                return .durable
            }
        }

        let opened = try room.store.activateExistingRoom(roomID: room.roomID, returnState: returnState)

        #expect(opened.tasks.map(\.title) == ["Before the log"])
        let stored = try room.store.openRoom(room.roomID)
        #expect(stored.roomLog != nil)
        #expect(stored.records.isEmpty)
        #expect(stored.conflict == nil)
    }

    private func withHost(
        _ host: LogRoom, _ body: (IrohRoomInvite, IrohPeer) async throws -> Void
    ) async throws {
        let service = host.service(seed: 51)
        let peer = try await host.startLocally(service)
        do {
            try await body(
                IrohRoomInvite(
                    roomID: host.roomID, roomName: "Room", endpointTicket: peer.endpointTicket,
                    roomSecret: LogRoom.secret
                ),
                peer
            )
        } catch {
            Issue.record(error)
        }
        await service.stop()
    }
}

/// A device with work of its own that joins a room the way the app does.
private struct JoiningDevice {
    private static let deviceID = "device-room-c001"

    let store: IrohRoomStore
    private let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("room-join-\(UUID().uuidString)")
    private let own: PersistedTimerState

    init() throws {
        store = IrohRoomStore(
            fileURL: folder.appendingPathComponent("rooms.json"), secretStore: MemoryIrohRoomSecretStore()
        )
        var own = PersistedTimerState.fresh()
        own.deviceId = Self.deviceID
        own.tasks = [try #require(FocusTask(title: "Own work"))]
        self.own = own
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }

    func join(_ invite: IrohRoomInvite, peer: IrohPeer) async throws -> PersistedTimerState {
        let preparation = try store.prepareJoinedRoom(
            roomID: invite.roomID, roomSecret: invite.roomSecret, name: invite.roomName,
            returnState: own, initialPeer: peer
        )
        let service = store.localService(seed: 52)
        do {
            _ = try await service.start(IrohServiceContext(
                roomID: invite.roomID, roomSecret: invite.roomSecret, deviceID: Self.deviceID,
                displayName: nil, platform: "macos"
            ))
            try await service.join(invite: invite)
        } catch {
            await service.stop()
            try store.rollbackJoinedRoom(preparation)
            throw error
        }
        await service.stop()
        return try store.activateJoinedRoom(roomID: invite.roomID, returnState: own)
    }
}

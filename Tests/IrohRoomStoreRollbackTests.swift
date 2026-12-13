import Foundation
import Testing
@testable import Pomodorough

// AP54: a failed createRoom must not orphan its keychain secret silently.
@Suite("Room store create rollback", .sentryCaptureScope)
struct IrohRoomStoreRollbackTests {
    @Test
    func rollbackDeleteFailureCapturesAndLeavesOrphanVisible() throws {
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var current = recorded.value
            current.append(error.localizedDescription)
            recorded.value = current
        }
        defer { SentryCapture.resetForTesting() }
        let directory = try Self.scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let blocker = directory.appendingPathComponent("blocker")
        try Data("block".utf8).write(to: blocker)
        let secrets = MemoryIrohRoomSecretStore()
        let store = IrohRoomStore(
            fileURL: blocker.appendingPathComponent("rooms.json"),
            secretStore: secrets
        )
        let secret = Data(0...31)
        let roomID = try IrohProtocolV1.roomID(for: secret)
        secrets.setDeleteFailure(true, roomID: roomID)
        #expect(throws: (any Error).self) {
            try store.createRoom(
                roomID: roomID,
                roomSecret: secret,
                name: "Rollback room",
                returnState: .fresh(),
                genesis: Self.genesis()
            )
        }
        #expect(secrets.contains(roomID: roomID))
        #expect(recorded.value.count == 1)
    }

    @Test
    func rollbackDeleteSuccessLeavesNoOrphanAndNoCapture() throws {
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var current = recorded.value
            current.append(error.localizedDescription)
            recorded.value = current
        }
        defer { SentryCapture.resetForTesting() }
        let directory = try Self.scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let blocker = directory.appendingPathComponent("blocker")
        try Data("block".utf8).write(to: blocker)
        let secrets = MemoryIrohRoomSecretStore()
        let store = IrohRoomStore(
            fileURL: blocker.appendingPathComponent("rooms.json"),
            secretStore: secrets
        )
        let secret = Data(0...31)
        let roomID = try IrohProtocolV1.roomID(for: secret)
        #expect(throws: (any Error).self) {
            try store.createRoom(
                roomID: roomID,
                roomSecret: secret,
                name: "Rollback room",
                returnState: .fresh(),
                genesis: Self.genesis()
            )
        }
        #expect(!secrets.contains(roomID: roomID))
        #expect(recorded.value.isEmpty)
    }

    private static func scratchDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("IrohRollback-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private static func genesis() -> IrohGenesis {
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

// R56-AP12: peer lastSeenAt throttling must measure against the last persisted
// timestamp so periodic sync ticks still persist once the interval elapses.
@Suite("Room store peer lastSeenAt persistence")
struct IrohRoomStorePeerLastSeenPersistenceTests {
    private static let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

    @Test
    func activeSyncTicksPersistOnceIntervalElapses() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let roomID = try fixture.seedRoom()
        try fixture.store.upsertPeer(Self.peer(lastSeenAt: Self.baseDate), roomID: roomID)
        #expect(fixture.writes.value == 2)

        for step in 1...19 {
            let tick = Self.baseDate.addingTimeInterval(Double(step * 15))
            try fixture.store.upsertPeer(Self.peer(lastSeenAt: tick), roomID: roomID)
        }
        #expect(fixture.writes.value == 2)
        #expect(try fixture.store.peers(roomID: roomID).first?.lastSeenAt == Self.baseDate.addingTimeInterval(285))
        #expect(try fixture.reopen().peers(roomID: roomID).first?.lastSeenAt == Self.baseDate)

        let persistTick = Self.baseDate.addingTimeInterval(300)
        try fixture.store.upsertPeer(Self.peer(lastSeenAt: persistTick), roomID: roomID)
        #expect(fixture.writes.value == 3)
        #expect(try fixture.reopen().peers(roomID: roomID).first?.lastSeenAt == persistTick)

        let nextThrottledTick = Self.baseDate.addingTimeInterval(315)
        try fixture.store.upsertPeer(Self.peer(lastSeenAt: nextThrottledTick), roomID: roomID)
        #expect(fixture.writes.value == 3)
        #expect(try fixture.store.peers(roomID: roomID).first?.lastSeenAt == nextThrottledTick)
        #expect(try fixture.reopen().peers(roomID: roomID).first?.lastSeenAt == persistTick)
    }

    @Test
    func metadataChangePersistsImmediatelyAndResetsThrottleBaseline() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let roomID = try fixture.seedRoom()
        try fixture.store.upsertPeer(Self.peer(lastSeenAt: Self.baseDate), roomID: roomID)
        try fixture.store.upsertPeer(Self.peer(lastSeenAt: Self.baseDate.addingTimeInterval(15)), roomID: roomID)
        #expect(fixture.writes.value == 2)

        let renamedAt = Self.baseDate.addingTimeInterval(60)
        try fixture.store.upsertPeer(Self.peer(displayName: "Renamed Peer", lastSeenAt: renamedAt), roomID: roomID)
        #expect(fixture.writes.value == 3)
        let reopenedAfterRename = try fixture.reopen().peers(roomID: roomID).first
        #expect(reopenedAfterRename?.displayName == "Renamed Peer")
        #expect(reopenedAfterRename?.lastSeenAt == renamedAt)

        try fixture.store.upsertPeer(Self.peer(displayName: "Renamed Peer", lastSeenAt: Self.baseDate.addingTimeInterval(300)), roomID: roomID)
        try fixture.store.upsertPeer(Self.peer(displayName: "Renamed Peer", lastSeenAt: Self.baseDate.addingTimeInterval(345)), roomID: roomID)
        #expect(fixture.writes.value == 3)

        let nextPersistAt = Self.baseDate.addingTimeInterval(360)
        try fixture.store.upsertPeer(Self.peer(displayName: "Renamed Peer", lastSeenAt: nextPersistAt), roomID: roomID)
        #expect(fixture.writes.value == 4)
        #expect(try fixture.reopen().peers(roomID: roomID).first?.lastSeenAt == nextPersistAt)
    }

    @Test
    func reopenedStoreUsesLoadedLastSeenAsThrottleBaseline() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let roomID = try fixture.seedRoom()
        try fixture.store.upsertPeer(Self.peer(lastSeenAt: Self.baseDate), roomID: roomID)

        let reopenedWrites = LockedTestValue(0)
        let reopened = fixture.reopen(writeCounter: reopenedWrites)
        for step in 1...19 {
            let tick = Self.baseDate.addingTimeInterval(Double(step * 15))
            try reopened.upsertPeer(Self.peer(lastSeenAt: tick), roomID: roomID)
        }
        #expect(reopenedWrites.value == 0)

        let persistTick = Self.baseDate.addingTimeInterval(300)
        try reopened.upsertPeer(Self.peer(lastSeenAt: persistTick), roomID: roomID)
        #expect(reopenedWrites.value == 1)
        #expect(try fixture.reopen().peers(roomID: roomID).first?.lastSeenAt == persistTick)
    }

    @Test
    func purgeClearsPersistedPeerThrottleBaseline() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let roomID = try fixture.seedRoom()
        try fixture.store.upsertPeer(Self.peer(lastSeenAt: Self.baseDate), roomID: roomID)
        try fixture.store.purgeAccountData(retainedRoomIDs: [roomID], roomSecretAccounts: [])

        _ = try fixture.seedRoom()
        try fixture.store.upsertPeer(Self.peer(lastSeenAt: nil), roomID: roomID)
        let writesBeforeSeen = fixture.writes.value

        let seenAt = Self.baseDate.addingTimeInterval(10)
        try fixture.store.upsertPeer(Self.peer(lastSeenAt: seenAt), roomID: roomID)
        #expect(fixture.writes.value == writesBeforeSeen + 1)
        #expect(try fixture.reopen().peers(roomID: roomID).first?.lastSeenAt == seenAt)
    }

    @Test
    func thresholdCrossingWriteFailureRollsBackAndPreservesBaseline() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let roomID = try fixture.seedRoom()
        try fixture.store.upsertPeer(Self.peer(lastSeenAt: Self.baseDate), roomID: roomID)
        let throttledTick = Self.baseDate.addingTimeInterval(285)
        try fixture.store.upsertPeer(Self.peer(lastSeenAt: throttledTick), roomID: roomID)
        #expect(fixture.writes.value == 2)

        try fixture.setWritable(false)
        let failedTick = Self.baseDate.addingTimeInterval(300)
        #expect {
            try fixture.store.upsertPeer(Self.peer(lastSeenAt: failedTick), roomID: roomID)
        } throws: { error in
            Self.isUnavailableError(error)
        }
        #expect(fixture.writes.value == 2)
        #expect(try fixture.store.peers(roomID: roomID) == [Self.peer(lastSeenAt: throttledTick)])
        #expect(try fixture.reopen().peers(roomID: roomID) == [Self.peer(lastSeenAt: Self.baseDate)])

        try fixture.setWritable(true)
        let retryTick = Self.baseDate.addingTimeInterval(315)
        try fixture.store.upsertPeer(Self.peer(lastSeenAt: retryTick), roomID: roomID)
        #expect(fixture.writes.value == 3)
        #expect(try fixture.store.peers(roomID: roomID) == [Self.peer(lastSeenAt: retryTick)])
        #expect(try fixture.reopen().peers(roomID: roomID) == [Self.peer(lastSeenAt: retryTick)])
    }

    @Test
    func metadataChangeWriteFailureRollsBackAndPreservesBaseline() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let roomID = try fixture.seedRoom()
        let initialPeer = Self.peer(lastSeenAt: Self.baseDate)
        try fixture.store.upsertPeer(initialPeer, roomID: roomID)
        #expect(fixture.writes.value == 2)

        try fixture.setWritable(false)
        let failedRenameAt = Self.baseDate.addingTimeInterval(120)
        #expect {
            try fixture.store.upsertPeer(
                Self.peer(displayName: "Renamed Peer", lastSeenAt: failedRenameAt),
                roomID: roomID
            )
        } throws: { error in
            Self.isUnavailableError(error)
        }
        #expect(fixture.writes.value == 2)
        #expect(try fixture.store.peers(roomID: roomID) == [initialPeer])
        #expect(try fixture.reopen().peers(roomID: roomID) == [initialPeer])

        try fixture.setWritable(true)
        let thresholdTick = Self.baseDate.addingTimeInterval(300)
        try fixture.store.upsertPeer(Self.peer(lastSeenAt: thresholdTick), roomID: roomID)
        #expect(fixture.writes.value == 3)
        #expect(try fixture.reopen().peers(roomID: roomID) == [Self.peer(lastSeenAt: thresholdTick)])

        let retryRenameAt = Self.baseDate.addingTimeInterval(315)
        let renamedPeer = Self.peer(displayName: "Renamed Peer", lastSeenAt: retryRenameAt)
        try fixture.store.upsertPeer(renamedPeer, roomID: roomID)
        #expect(fixture.writes.value == 4)
        #expect(try fixture.store.peers(roomID: roomID) == [renamedPeer])
        #expect(try fixture.reopen().peers(roomID: roomID) == [renamedPeer])
    }

    private struct Fixture {
        let directory: URL
        let fileURL: URL
        let secrets = MemoryIrohRoomSecretStore()
        let writes = LockedTestValue(0)
        let store: IrohRoomStore

        init() throws {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("IrohPeerLastSeen-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            fileURL = directory.appendingPathComponent("rooms.json")
            let counter = writes
            store = IrohRoomStore(
                fileURL: fileURL,
                secretStore: secrets,
                durableStore: AtomicDurableFileStore(fileURL: fileURL) {
                    counter.value += 1
                }
            )
        }

        func seedRoom() throws -> String {
            let secret = Data(0...31)
            let roomID = try IrohProtocolV1.roomID(for: secret)
            _ = try store.createRoom(
                roomID: roomID,
                roomSecret: secret,
                name: "Sync room",
                returnState: .fresh(),
                genesis: IrohGenesis(
                    canonicalTimer: nil,
                    history: [],
                    tasks: [],
                    durationsMs: .defaults,
                    autoStartBreaks: false,
                    hlcWallMs: 0,
                    hlcCounter: 0
                )
            )
            return roomID
        }

        func reopen(writeCounter: LockedTestValue<Int>? = nil) -> IrohRoomStore {
            let durableStore = writeCounter.map { counter in
                AtomicDurableFileStore(fileURL: fileURL) { counter.value += 1 }
            }
            return IrohRoomStore(fileURL: fileURL, secretStore: secrets, durableStore: durableStore)
        }

        func setWritable(_ writable: Bool) throws {
            try FileManager.default.setAttributes(
                [.posixPermissions: writable ? 0o700 : 0o500],
                ofItemAtPath: directory.path
            )
        }

        func cleanup() {
            try? setWritable(true)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private static func isUnavailableError(_ error: any Error) -> Bool {
        if case .unavailable = error as? IrohProtocolError {
            return true
        }
        return false
    }

    private static func peer(
        displayName: String = "Sync Peer",
        lastSeenAt: Date?
    ) -> IrohPeer {
        IrohPeer(
            endpointID: "endpoint-peer-01",
            endpointTicket: "ticket-peer-01",
            deviceID: "device-peer-01",
            displayName: displayName,
            lastSeenAt: lastSeenAt
        )
    }
}

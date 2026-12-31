import Foundation
import OSLog

struct AccountDeletionRoomTopology: Equatable, Sendable {
    let roomIDs: [String]
    let roomSecretAccounts: [String]
}

final class IrohRoomStore: @unchecked Sendable {
    private static let logger = Logger(
        subsystem: "me.egigoka.pomodorough",
        category: "IrohRoomStore"
    )

    struct JoinPreparation: Sendable {
        fileprivate let roomID: String
        fileprivate let original: IrohRoomWorkspace?
        fileprivate let installedSecret: Bool
        let alreadyActive: Bool
    }

    private struct PeerLastSeenKey: Hashable {
        let roomID: String
        let endpointID: String
    }

    private let lock = NSLock()
    private let fileURL: URL
    private let secretStore: any IrohRoomSecretStoring
    private let now: () -> Date
    private let durableStore: AtomicDurableFileStore
    private var state: IrohReplicationState
    private var persistedPeerLastSeen: [PeerLastSeenKey: Date] = [:]
    private var loadError: String?
    private var unrecordedLegacyDoneTasks: Set<UUID> = []

    init(
        fileURL: URL = IrohRoomStore.defaultFileURL(),
        secretStore: any IrohRoomSecretStoring = IrohRoomSecretKeychainStore(),
        now: @escaping () -> Date = { .now },
        durableStore: AtomicDurableFileStore? = nil
    ) {
        self.fileURL = fileURL
        self.secretStore = secretStore
        self.now = now
        self.durableStore = durableStore ?? AtomicDurableFileStore(fileURL: fileURL)
        state = .empty
        do {
            state = try loadPersistedState()
            persistedPeerLastSeen = Self.persistedPeerLastSeen(from: state)
        } catch {
            Self.logger.error("IrohRoomStore load failed, starting empty: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.capture(error)
            state = .empty
            persistedPeerLastSeen = [:]
            loadError = Self.loadFailureMessage(error)
        }
    }

    private func loadPersistedState() throws -> IrohReplicationState {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return .empty
        }
        let data = try Data(contentsOf: fileURL)
        var loaded = try JSONDecoder.api.decode(IrohReplicationState.self, from: data)
        var migratedLegacySecret = false
        for index in loaded.rooms.indices {
            let roomID = loaded.rooms[index].roomID
            let legacySecret = loaded.rooms[index].roomSecret
            let storedSecret = try secretStore.load(roomID: roomID)
            let secret: Data
            if let storedSecret {
                guard legacySecret == nil || legacySecret == storedSecret else {
                    throw IrohProtocolError.immutableConflict
                }
                secret = storedSecret
                migratedLegacySecret = legacySecret != nil
            } else if let legacySecret {
                try secretStore.save(legacySecret, roomID: roomID)
                secret = legacySecret
                migratedLegacySecret = true
            } else {
                throw IrohProtocolError.unavailable("Saved room secret is missing from this device.")
            }
            guard try IrohProtocolV1.roomID(for: secret) == roomID else {
                throw IrohProtocolError.invalidMessage("saved room secret does not match its room")
            }
            loaded.rooms[index].roomSecret = secret
        }
        if migratedLegacySecret { try persistLocked(loaded) }
        return loaded
    }

    var activeSnapshot: IrohRoomSnapshot? {
        lock.withLock {
            guard let room = activeWorkspaceLocked else { return nil }
            return snapshot(of: room)
        }
    }

    var activeRoomID: String? {
        lock.withLock { state.activeRoomID }
    }

    var activeRoomState: PersistedTimerState? {
        lock.withLock { activeWorkspaceLocked?.roomState }
    }

    func committedLegacyTaskMigration(source: Data) throws -> IrohLegacyTaskMigration? {
        try lock.withLock {
            try ensureAvailableLocked()
            guard let workspace = activeWorkspaceLocked, workspace.conflict == nil else {
                throw IrohProtocolError.unavailable("No writable Iroh room is active.")
            }
            guard let migration = workspace.roomState.irohLegacyTaskMigration else { return nil }
            guard migration.source == source else {
                throw IrohProtocolError.invalidMessage("legacy task migration source changed")
            }
            try migration.validate(in: workspace)
            return migration
        }
    }

    var activeReturnState: PersistedTimerState? {
        lock.withLock { activeWorkspaceLocked?.returnState }
    }

    var activeRoomSecret: Data? {
        lock.withLock { activeWorkspaceLocked?.roomSecret }
    }

    var preferredRoomID: String? {
        lock.withLock {
            state.activeRoomID ?? state.rooms.max(by: { $0.createdAt < $1.createdAt })?.roomID
        }
    }

    var roomIDs: [String] {
        lock.withLock { state.rooms.map(\.roomID).sorted() }
    }

    func accountDeletionTopology() throws -> AccountDeletionRoomTopology {
        let metadataRoomIDs = lock.withLock { state.rooms.map(\.roomID) }
        let discoveredAccounts = try secretStore.accountDeletionAccounts()
        let discoveredRoomIDs = discoveredAccounts.compactMap(Self.validRoomID(account:))
        let roomIDs = Array(Set(metadataRoomIDs + discoveredRoomIDs)).sorted()
        let canonicalAccounts = metadataRoomIDs.map { "room-secret-v1.\($0)" }
        return AccountDeletionRoomTopology(
            roomIDs: roomIDs,
            roomSecretAccounts: Array(Set(discoveredAccounts + canonicalAccounts)).sorted()
        )
    }

    func purgeAccountData(
        retainedRoomIDs: [String],
        roomSecretAccounts: [String]
    ) throws {
        try purgeRoomMetadata()
        let discoveredAccounts = try secretStore.accountDeletionAccounts()
        let canonicalAccounts = retainedRoomIDs.map { "room-secret-v1.\($0)" }
        let obligations = Array(Set(
            roomSecretAccounts + discoveredAccounts + canonicalAccounts
        )).sorted()
        var firstError: Error?
        for account in obligations {
            do {
                try secretStore.deleteAccount(named: account)
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        let remainingAccounts = try secretStore.accountDeletionAccounts()
        if let firstError { throw firstError }
        guard remainingAccounts.isEmpty else {
            throw IrohProtocolError.unavailable(
                "Iroh room credential cleanup could not be proven complete."
            )
        }
    }

    private func purgeRoomMetadata() throws {
        try lock.withLock {
            let priorLoadError = loadError
            loadError = nil
            do {
                try committingLocked { state = .empty }
            } catch {
                if loadError == nil { loadError = priorLoadError }
                throw error
            }
        }
    }

    private static func validRoomID(account: String) -> String? {
        let prefix = "room-secret-v1."
        guard account.hasPrefix(prefix) else { return nil }
        let roomID = String(account.dropFirst(prefix.count))
        return IrohProtocolV1.isValidRoomID(roomID) ? roomID : nil
    }

    func roomSnapshot(roomID: String) -> IrohRoomSnapshot? {
        lock.withLock {
            state.rooms.first(where: { $0.roomID == roomID }).map(snapshot)
        }
    }

    func createRoom(
        roomID: String,
        roomSecret: Data,
        name: String?,
        returnState: PersistedTimerState,
        genesis: IrohGenesis,
        now: Date = .now
    ) throws -> PersistedTimerState {
        try lock.withLock {
            try ensureAvailableLocked()
            guard try validRoomMetadata(roomID: roomID, secret: roomSecret, name: name),
                  genesis.isValid else {
                throw IrohProtocolError.invalidMessage("room genesis is invalid")
            }
            guard state.rooms.first(where: { $0.roomID == roomID }) == nil else {
                throw IrohProtocolError.immutableConflict
            }
            let workspace = try makeNewWorkspace(
                roomID: roomID,
                roomSecret: roomSecret,
                name: name,
                returnState: returnState,
                genesis: genesis,
                now: now
            )
            let installedSecret = try installSecretLocked(roomID: roomID, secret: roomSecret)
            do {
                return try committingLocked {
                    state.rooms.append(workspace)
                    state.activeRoomID = roomID
                    return workspace.roomState
                }
            } catch {
                if installedSecret, loadError == nil {
                    do {
                        try secretStore.delete(roomID: roomID)
                    } catch {
                        Self.logger.error(
                            "createRoom rollback could not delete orphaned room secret; secret remains in keychain."
                        )
                        SentryCapture.capture(error)
                    }
                }
                throw error
            }
        }
    }

    private func validRoomMetadata(roomID: String, secret: Data, name: String?) throws -> Bool {
        try IrohProtocolV1.isValidRoomID(roomID)
            && IrohProtocolV1.roomID(for: secret) == roomID
            && IrohProtocolV1.isValidDisplayName(name)
    }

    private func makeNewWorkspace(
        roomID: String,
        roomSecret: Data,
        name: String?,
        returnState: PersistedTimerState,
        genesis: IrohGenesis,
        now: Date
    ) throws -> IrohRoomWorkspace {
        let storedGenesis = try storedGenesis(genesis, deviceID: returnState.deviceId)
        var roomState = Self.makeRoomDeviceState(from: returnState)
        if let timer = genesis.canonicalTimer,
           timer.status == .running || timer.status == .paused,
           timer.startedByDeviceId == returnState.deviceId {
            roomState.localTimerOwners[timer.id] = returnState.deviceId
        }
        var workspace = IrohRoomWorkspace(
            roomID: roomID,
            roomSecret: roomSecret,
            roomName: name,
            returnState: returnState,
            roomState: roomState,
            peers: [],
            records: [storedGenesis],
            conflict: nil,
            createdAt: now
        )
        let projectedAt = self.now()
        workspace.roomState = try IrohRoomProjection.project(workspace, at: projectedAt)
        try workspace.startLog(core: SharedCore.bundled(), now: projectedAt)
        return workspace
    }

    private func storedGenesis(_ genesis: IrohGenesis, deviceID: String) throws -> IrohStoredRecord {
        let record = IrohOperationRecord(
            domain: .genesis,
            deviceId: deviceID,
            payload: .genesis(genesis)
        )
        guard record.isValid,
              try record.operationByteCount() <= IrohProtocolV1.maxOperationBytes else {
            throw IrohProtocolError.invalidMessage("room genesis exceeds operation limits")
        }
        return try IrohStoredRecord(
            record: record,
            digest: try record.digest(),
            canonicalData: try record.canonicalBytes()
        )
    }

    @discardableResult
    func prepareJoinedRoom(
        roomID: String,
        roomSecret: Data,
        name: String?,
        returnState: PersistedTimerState,
        initialPeer: IrohPeer,
        now: Date = .now
    ) throws -> JoinPreparation {
        try lock.withLock {
            try ensureAvailableLocked()
            guard IrohProtocolV1.isValidRoomID(roomID),
                  try IrohProtocolV1.roomID(for: roomSecret) == roomID,
                  IrohProtocolV1.isValidDisplayName(name) else {
                throw IrohProtocolError.invalidInvite("room metadata is invalid")
            }
            let original = roomIndexLocked(roomID).map { state.rooms[$0] }
            try validateJoinLocked(original, roomID: roomID, secret: roomSecret)
            if state.activeRoomID == roomID {
                return JoinPreparation(roomID: roomID, original: original,
                    installedSecret: false, alreadyActive: true)
            }
            var workspace = original ?? Self.makePreparedJoinWorkspace(
                roomID: roomID, roomSecret: roomSecret, name: name, returnState: returnState, now: now
            )
            try refreshJoinPeer(initialPeer, in: &workspace)
            let installedSecret = try installSecretLocked(roomID: roomID, secret: roomSecret)
            do {
                try committingLocked {
                    if let existingIndex = roomIndexLocked(roomID) {
                        state.rooms[existingIndex] = workspace
                    } else {
                        state.rooms.append(workspace)
                    }
                }
            } catch {
                if installedSecret, loadError == nil {
                    throw compensatingJoinSecretLocked(roomID: roomID, after: error)
                }
                throw error
            }
            return JoinPreparation(roomID: roomID, original: original,
                installedSecret: installedSecret, alreadyActive: false)
        }
    }

    private func validateJoinLocked(
        _ original: IrohRoomWorkspace?, roomID: String, secret: Data
    ) throws {
        guard state.activeRoomID == nil || state.activeRoomID == roomID else {
            throw IrohProtocolError.roomAlreadyActive
        }
        if let original {
            guard original.roomSecret == secret else {
                throw IrohProtocolError.immutableConflict
            }
            try Self.validateRecordSet(original.records)
            if let genesis = original.genesis, !genesis.isValid {
                throw IrohProtocolError.invalidMessage("retained room genesis is invalid")
            }
        }
        if let stored = try secretStore.load(roomID: roomID), stored != secret {
            throw IrohProtocolError.immutableConflict
        }
        if state.activeRoomID == roomID, original?.hasSharedState != true {
            throw IrohProtocolError.invalidMessage("active room has no shared state")
        }
    }

    private func refreshJoinPeer(_ peer: IrohPeer, in workspace: inout IrohRoomWorkspace) throws {
        guard peer.endpointTicket.utf8.count <= IrohProtocolV1.maxEndpointTicketBytes,
              IrohProtocolV1.isValidDisplayName(peer.displayName) else {
            throw IrohProtocolError.invalidMessage("peer metadata is invalid")
        }
        if let index = workspace.peers.firstIndex(where: { $0.endpointID == peer.endpointID }) {
            workspace.peers[index].endpointTicket = peer.endpointTicket
            if let deviceID = peer.deviceID { workspace.peers[index].deviceID = deviceID }
            if let displayName = peer.displayName { workspace.peers[index].displayName = displayName }
            if let lastSeenAt = peer.lastSeenAt { workspace.peers[index].lastSeenAt = lastSeenAt }
        } else {
            guard workspace.peers.count < IrohProtocolV1.maxPeers else {
                throw IrohProtocolError.limit("room address book contains 64 peers")
            }
            workspace.peers.append(peer)
        }
    }

    func rollbackJoinedRoom(_ preparation: JoinPreparation) throws {
        try lock.withLock {
            try ensureAvailableLocked()
            guard !preparation.alreadyActive else { return }
            guard state.activeRoomID != preparation.roomID else {
                throw IrohProtocolError.invalidMessage("active room cannot be rolled back")
            }
            guard let index = roomIndexLocked(preparation.roomID) else {
                if preparation.installedSecret { try secretStore.delete(roomID: preparation.roomID) }
                return
            }
            let conflict = state.rooms[index].conflict
            try committingLocked {
                if var original = preparation.original {
                    original.conflict = conflict ?? original.conflict
                    state.rooms[index] = original
                } else if conflict == nil {
                    state.rooms.remove(at: index)
                }
            }
            if preparation.installedSecret, conflict == nil {
                try secretStore.delete(roomID: preparation.roomID)
            }
        }
    }

    /// A room this device is about to join. The open room is not one.
    func joiningRoom(_ roomID: String) throws -> IrohRoomWorkspace {
        try lock.withLock {
            try ensureAvailableLocked()
            guard state.activeRoomID != roomID, let index = roomIndexLocked(roomID) else {
                throw IrohProtocolError.notFound
            }
            return state.rooms[index]
        }
    }

    /// Stores the log that an exchange has completed. The peers stay as they
    /// are, because the exchange has saved new ones meanwhile.
    func finishJoin(_ joined: IrohRoomWorkspace) throws {
        guard joined.roomLog != nil else {
            throw IrohProtocolError.invalidMessage("joined room has no event log")
        }
        try changeRoom(joined.roomID) { room in
            guard state.activeRoomID != room.roomID, room.roomSecret == joined.roomSecret else {
                throw IrohProtocolError.immutableConflict
            }
            room.roomState = joined.roomState
            room.records = []
            room.conflict = nil
            return .durable
        }
    }

    func activateJoinedRoom(
        roomID: String,
        returnState: PersistedTimerState
    ) throws -> PersistedTimerState {
        try lock.withLock {
            try ensureAvailableLocked()
            guard let index = roomIndexLocked(roomID),
                  state.rooms[index].hasSharedState,
                  state.rooms[index].conflict == nil else {
                throw IrohProtocolError.invalidMessage("joined room has no shared state")
            }
            guard state.activeRoomID == nil || state.activeRoomID == roomID else {
                throw IrohProtocolError.roomAlreadyActive
            }
            if state.activeRoomID == roomID { return state.rooms[index].roomState }
            var room = state.rooms[index]
            let openedAt = self.now()
            try room.startLog(core: SharedCore.bundled(), now: openedAt)
            room.roomState = Self.inheritingAccountIdentity(
                try room.projectedState(at: openedAt),
                from: returnState
            )
            room.roomState.hasExplicitPhaseSelection = false
            room.roomState.settings.selectedPhase = Self.joinedSelectedPhase(for: room.roomState)
            room.returnState = returnState
            return try committingLocked {
                state.rooms[index] = room
                state.activeRoomID = roomID
                return room.roomState
            }
        }
    }

    static func joinedSelectedPhase(for state: PersistedTimerState) -> TimerPhase {
        guard let timer = state.canonicalTimer else { return .focus }
        switch timer.status {
        case .running, .paused:
            return timer.phase
        case .completed:
            if timer.phase.isBreak { return .focus }
            return TimerSessionController.derivedNextPhase(
                from: state.history,
                on: timer.anchorAt
            ) ?? .shortBreak
        case .cancelled, .superseded:
            return .focus
        }
    }

    func activateExistingRoom(roomID: String, returnState: PersistedTimerState) throws -> PersistedTimerState {
        try lock.withLock {
            try ensureAvailableLocked()
            guard let index = roomIndexLocked(roomID), state.rooms[index].hasSharedState else {
                throw IrohProtocolError.invalidMessage("room is unavailable or requires repair")
            }
            if state.activeRoomID == roomID { return state.rooms[index].roomState }
            var room = state.rooms[index]
            let openedAt = self.now()
            try room.startLog(core: SharedCore.bundled(), now: openedAt)
            room.roomState = try room.projectedState(at: openedAt)
            room.returnState = returnState
            return try committingLocked {
                state.rooms[index] = room
                state.activeRoomID = roomID
                return room.roomState
            }
        }
    }

    func discardUnconflictedInactiveRoom(roomID: String) throws {
        try lock.withLock {
            try ensureAvailableLocked()
            guard state.activeRoomID != roomID else {
                throw IrohProtocolError.invalidMessage("active room cannot be discarded")
            }
            guard let index = roomIndexLocked(roomID), state.rooms[index].conflict == nil,
                  state.rooms[index].genesis == nil, state.rooms[index].roomLog == nil else { return }
            try committingLocked { _ = state.rooms.remove(at: index) }
            try secretStore.delete(roomID: roomID)
        }
    }

    /// Done marks of legacy tasks that the open room does not have yet.
    /// The capture that adds the tasks to the room records the marks in the same write.
    var legacyDoneTasks: Set<UUID> {
        get { lock.withLock { unrecordedLegacyDoneTasks } }
        set { lock.withLock { unrecordedLegacyDoneTasks = newValue } }
    }

    func captureLocalOperations(from stateToCapture: PersistedTimerState) throws -> PersistedTimerState {
        try lock.withLock {
            try ensureAvailableLocked()
            guard let roomID = state.activeRoomID, let index = roomIndexLocked(roomID) else {
                throw IrohProtocolError.unavailable("No Iroh room is active.")
            }
            let workspace = try capturedWorkspaceLocked(from: stateToCapture, index: index)
            let captured = try committingLocked {
                state.rooms[index] = workspace
                return workspace.roomState
            }
            unrecordedLegacyDoneTasks.subtract(captured.tasks.map(\.id))
            return captured
        }
    }

    func captureAndSuspendActiveRoom(from stateToCapture: PersistedTimerState) throws -> PersistedTimerState {
        try lock.withLock {
            try ensureAvailableLocked()
            guard let roomID = state.activeRoomID, let index = roomIndexLocked(roomID) else {
                throw IrohProtocolError.unavailable("No Iroh room is active.")
            }
            let returnState = state.rooms[index].returnState
            let workspace = try capturedWorkspaceLocked(from: stateToCapture, index: index)
            return try committingLocked {
                state.rooms[index] = workspace
                state.activeRoomID = nil
                return returnState
            }
        }
    }

    @discardableResult
    func insertRemoteRecords(
        _ records: [IrohOperationRecord],
        roomID: String,
        now: Date = .now
    ) throws -> PersistedTimerState {
        try lock.withLock {
            try ensureAvailableLocked()
            guard !records.isEmpty,
                  records.count <= IrohProtocolV1.maxOperationReferences,
                  let index = roomIndexLocked(roomID) else {
                throw IrohProtocolError.invalidMessage("operation batch is invalid")
            }
            guard state.rooms[index].conflict == nil else { throw IrohProtocolError.immutableConflict }
            // A room on the event log takes changes from log exchanges only.
            guard state.rooms[index].roomLog == nil else { throw IrohProtocolError.wrongRoom }

            let original = state.rooms[index]
            let incoming = try storedRecords(from: records)
            try validateUniqueReferences(incoming)
            try detectImmutableConflict(incoming, original: original, index: index, at: now)
            var staged = try insertingStored(incoming, into: original)
            if staged.genesis != nil {
                staged.roomState = try IrohRoomProjection.project(staged, at: self.now())
            }
            return try committingLocked {
                state.rooms[index] = staged
                return staged.roomState
            }
        }
    }

    func captureTaskPlanEdits(_ edits: [TaskPlan], deviceID: String) throws {
        guard !edits.isEmpty else { return }
        try lock.withLock {
            try ensureAvailableLocked()
            guard let roomID = state.activeRoomID, let index = roomIndexLocked(roomID) else {
                throw IrohProtocolError.unavailable("No Iroh room is active.")
            }
            guard state.rooms[index].conflict == nil else { throw IrohProtocolError.immutableConflict }
            guard state.rooms[index].roomLog == nil else {
                _ = try recordLocked(EventLogRuntime.taskPlanActions(from: edits), index: index)
                return
            }
            let records = edits.map {
                IrohOperationRecord(
                    domain: .taskPlan,
                    deviceId: deviceID,
                    payload: .taskPlan(IrohTaskPlanOperation($0))
                )
            }
            let existing = state.rooms[index]
            try detectCapturedConflict(records, existing: existing, index: index)
            let updated = try inserting(records, into: existing)
            try committingLocked { state.rooms[index] = updated }
        }
    }

    /// Records actions of this device in the log of the open room.
    func recordInOpenRoom(_ actions: [(String?, [String: Any])]) throws -> PersistedTimerState {
        try lock.withLock {
            try ensureAvailableLocked()
            guard let roomID = state.activeRoomID, let index = roomIndexLocked(roomID) else {
                throw IrohProtocolError.unavailable("No Iroh room is active.")
            }
            return try recordLocked(actions, index: index)
        }
    }

    private func recordLocked(_ actions: [(String?, [String: Any])], index: Int) throws -> PersistedTimerState {
        var workspace = state.rooms[index]
        try workspace.record(actions, core: SharedCore.bundled(), now: self.now())
        let shown = try committingLocked {
            state.rooms[index] = workspace
            return workspace.roomState
        }
        // A newer choice replaces the saved mark of a legacy task.
        unrecordedLegacyDoneTasks.subtract(EventLogRuntime.completedOrReopenedTaskIDs(in: actions))
        return shown
    }

    func taskPlanOperations(roomID: String? = nil) -> [IrohTaskPlanOperation] {
        lock.withLock {
            let targetID = roomID ?? state.activeRoomID
            guard let targetID,
                  let room = state.rooms.first(where: { $0.roomID == targetID }) else { return [] }
            return room.records
                .compactMap { stored -> (IrohOperationRecord, IrohTaskPlanOperation)? in
                    guard case .taskPlan(let operation) = stored.record.payload else { return nil }
                    return (stored.record, operation)
                }
                .sorted { IrohRoomProjection.precedes($0.0, $1.0) }
                .map(\.1)
        }
    }

    func inventory(
        roomID: String,
        after: String?,
        limit: Int,
        includeTaskPlans: Bool = true
    ) throws -> (entries: [IrohInventoryEntry], next: String?) {
        try lock.withLock {
            try ensureAvailableLocked()
            guard (1...IrohProtocolV1.maxInventoryEntries).contains(limit),
                  let room = state.rooms.first(where: { $0.roomID == roomID }) else {
                throw IrohProtocolError.invalidMessage("inventory request is invalid")
            }
            let ordered = room.records
                .filter { includeTaskPlans || $0.record.domain != .taskPlan }
                .map { IrohInventoryEntry(domain: $0.record.domain, id: $0.record.id, digest: $0.digest) }
                .sorted(by: Self.inventoryPrecedes)
            let start = try inventoryStartIndex(in: ordered, after: after)
            let end = min(ordered.endIndex, start + limit)
            let page = Array(ordered[start..<end])
            let next = end < ordered.endIndex ? page.last.map(Self.cursor) : nil
            return (page, next)
        }
    }

    private func inventoryStartIndex(
        in ordered: [IrohInventoryEntry],
        after: String?
    ) throws -> Int {
        guard let after else { return ordered.startIndex }
        guard let separator = after.firstIndex(of: "\0"),
              let domain = IrohDomain(rawValue: String(after[..<separator])) else {
            throw IrohProtocolError.invalidMessage("inventory cursor is invalid")
        }
        let cursor = IrohInventoryReference(
            domain: domain,
            id: String(after[after.index(after: separator)...])
        )
        return ordered.firstIndex { Self.referencePrecedes(cursor, $0.reference) } ?? ordered.endIndex
    }

    func operations(
        roomID: String,
        references: [IrohInventoryReference],
        includeTaskPlans: Bool = true
    ) throws -> [IrohOperationRecord] {
        try lock.withLock {
            try ensureAvailableLocked()
            guard !references.isEmpty,
                  references.count <= IrohProtocolV1.maxOperationReferences,
                  Set(references).count == references.count,
                  let room = state.rooms.first(where: { $0.roomID == roomID }) else {
                throw IrohProtocolError.invalidMessage("operation request is invalid")
            }
            let byReference = recordLookup(for: room.records)
            let records = try references.map { reference in
                guard includeTaskPlans || reference.domain != .taskPlan else {
                    throw IrohProtocolError.notFound
                }
                guard let stored = byReference[reference] else { throw IrohProtocolError.notFound }
                return stored.record
            }
            guard records.count == references.count else { throw IrohProtocolError.notFound }
            return records
        }
    }

    func missingReferences(
        roomID: String,
        remoteEntries: [IrohInventoryEntry]
    ) throws -> [IrohInventoryReference] {
        try lock.withLock {
            try ensureAvailableLocked()
            guard remoteEntries.count <= IrohProtocolV1.maxInventoryEntries,
                  let room = state.rooms.first(where: { $0.roomID == roomID }) else {
                throw IrohProtocolError.invalidMessage("inventory result is invalid")
            }
            let byReference = recordLookup(for: room.records)
            var missing: [IrohInventoryReference] = []
            for entry in remoteEntries {
                if let local = byReference[entry.reference] {
                    guard local.digest == entry.digest else {
                        guard let index = roomIndexLocked(roomID) else {
                            throw IrohProtocolError.immutableConflict
                        }
                        try committingLocked {
                            state.rooms[index].conflict = IrohConflictEvidence(
                                domain: entry.domain,
                                id: entry.id,
                                localDigest: local.digest,
                                receivedDigest: entry.digest,
                                detectedAt: .now
                            )
                        }
                        throw IrohProtocolError.immutableConflict
                    }
                } else {
                    missing.append(entry.reference)
                }
            }
            return missing
        }
    }

    private static let peerLastSeenPersistInterval: TimeInterval = 300

    func upsertPeer(_ peer: IrohPeer, roomID: String) throws {
        try lock.withLock {
            try ensureAvailableLocked()
            guard peer.endpointTicket.utf8.count <= IrohProtocolV1.maxEndpointTicketBytes,
                  IrohProtocolV1.isValidDisplayName(peer.displayName),
                  IrohCapabilities.isValidList(peer.capabilities),
                  let index = roomIndexLocked(roomID) else {
                throw IrohProtocolError.invalidMessage("peer metadata is invalid")
            }
            var workspace = state.rooms[index]
            if let peerIndex = workspace.peers.firstIndex(where: { $0.endpointID == peer.endpointID }) {
                let existing = workspace.peers[peerIndex]
                if existing == peer { return }
                let key = PeerLastSeenKey(roomID: roomID, endpointID: peer.endpointID)
                if existing.endpointTicket == peer.endpointTicket,
                   existing.deviceID == peer.deviceID,
                   existing.displayName == peer.displayName,
                   existing.capabilities == peer.capabilities,
                   let persistedSeen = persistedPeerLastSeen[key],
                   let updatedSeen = peer.lastSeenAt,
                   abs(updatedSeen.timeIntervalSince(persistedSeen)) < Self.peerLastSeenPersistInterval {
                    state.rooms[index].peers[peerIndex].lastSeenAt = updatedSeen
                    return
                }
                workspace.peers[peerIndex] = peer
            } else {
                guard workspace.peers.count < IrohProtocolV1.maxPeers else {
                    throw IrohProtocolError.limit("room address book contains 64 peers")
                }
                workspace.peers.append(peer)
            }
            try committingLocked { state.rooms[index] = workspace }
        }
    }

    /// The open room. A room that is not open cannot take part in an exchange.
    func openRoom(_ roomID: String) throws -> IrohRoomWorkspace {
        try lock.withLock {
            try ensureAvailableLocked()
            guard let room = activeWorkspaceLocked, room.roomID == roomID else { throw IrohProtocolError.notFound }
            return room
        }
    }

    /// What a change to a room needs from storage.
    enum RoomChange {
        case unchanged
        /// Kept until the next durable change. Losing it does no harm.
        case inMemory
        case durable
    }

    /// Changes the open room as one step, so no other change can slip in between.
    func changeOpenRoom(
        _ roomID: String,
        _ change: (inout IrohRoomWorkspace) throws -> RoomChange
    ) throws {
        try changeRoom(roomID) { room in
            guard state.activeRoomID == roomID else { throw IrohProtocolError.notFound }
            return try change(&room)
        }
    }

    func changeRoom(
        _ roomID: String,
        _ change: (inout IrohRoomWorkspace) throws -> RoomChange
    ) throws {
        try lock.withLock {
            try ensureAvailableLocked()
            guard let index = roomIndexLocked(roomID) else { throw IrohProtocolError.notFound }
            var workspace = state.rooms[index]
            switch try change(&workspace) {
            case .unchanged: return
            case .inMemory: state.rooms[index] = workspace
            case .durable: try committingLocked { state.rooms[index] = workspace }
            }
        }
    }

    func upsertGossipPeers(_ peers: [IrohPeer], roomID: String) throws {
        guard !peers.isEmpty else { return }
        try lock.withLock {
            try ensureAvailableLocked()
            guard let index = roomIndexLocked(roomID) else {
                throw IrohProtocolError.notFound
            }
            var workspace = state.rooms[index]
            let originalPeers = workspace.peers
            for peer in peers {
                mergeGossipPeerLocked(peer, into: &workspace)
            }
            guard workspace.peers != originalPeers else { return }
            try committingLocked { state.rooms[index] = workspace }
        }
    }

    private func mergeGossipPeerLocked(_ peer: IrohPeer, into workspace: inout IrohRoomWorkspace) {
        guard !peer.endpointID.isEmpty,
              peer.endpointTicket.utf8.count <= IrohProtocolV1.maxEndpointTicketBytes,
              IrohProtocolV1.isValidDisplayName(peer.displayName),
              IrohCapabilities.isValidList(peer.capabilities) else { return }
        if let peerIndex = workspace.peers.firstIndex(where: { $0.endpointID == peer.endpointID }) {
            // Never overwrite a peer we have already authenticated with directly.
            guard workspace.peers[peerIndex].lastSeenAt == nil else { return }
            if workspace.peers[peerIndex].deviceID == nil {
                workspace.peers[peerIndex].deviceID = peer.deviceID
            }
            if workspace.peers[peerIndex].displayName == nil {
                workspace.peers[peerIndex].displayName = peer.displayName
            }
            return
        }
        guard workspace.peers.count < IrohProtocolV1.maxPeers else { return }
        workspace.peers.append(peer)
    }

    func replaceActiveReturnState(_ returnState: PersistedTimerState) throws {
        try lock.withLock {
            try ensureAvailableLocked()
            guard let roomID = state.activeRoomID, let index = roomIndexLocked(roomID) else {
                throw IrohProtocolError.notFound
            }
            try committingLocked { state.rooms[index].returnState = returnState }
        }
    }

    func peers(roomID: String) throws -> [IrohPeer] {
        try lock.withLock {
            try ensureAvailableLocked()
            guard let room = state.rooms.first(where: { $0.roomID == roomID }) else {
                throw IrohProtocolError.notFound
            }
            return room.peers
        }
    }

    private func recordLookup(for records: [IrohStoredRecord]) -> [IrohInventoryReference: IrohStoredRecord] {
        var lookup: [IrohInventoryReference: IrohStoredRecord] = [:]
        lookup.reserveCapacity(records.count)
        for stored in records {
            lookup[IrohInventoryReference(domain: stored.record.domain, id: stored.record.id)] = stored
        }
        return lookup
    }

    private func inserting(
        _ records: [IrohOperationRecord],
        into original: IrohRoomWorkspace
    ) throws -> IrohRoomWorkspace {
        guard !records.isEmpty else { return original }
        let prepared = try storedRecords(from: records)
        return try insertingStored(prepared, into: original)
    }

    private struct RecordSetIndex {
        var digestByReference: [IrohInventoryReference: String] = [:]
        var hasGenesis = false
        var sequences: [String: String] = [:]

        init(records: [IrohStoredRecord], additionalCapacity: Int) {
            digestByReference.reserveCapacity(records.count + additionalCapacity)
            for stored in records {
                let ref = IrohInventoryReference(domain: stored.record.domain, id: stored.record.id)
                digestByReference[ref] = stored.digest
                if stored.record.domain == .genesis && stored.record.id == "genesis" { hasGenesis = true }
                if case .timer(let command) = stored.record.payload {
                    sequences[stored.record.deviceId + "\0" + String(command.deviceSequence)] = command.id
                }
            }
        }

        mutating func accept(_ candidate: IrohStoredRecord) throws -> Bool {
            let ref = IrohInventoryReference(domain: candidate.record.domain, id: candidate.record.id)
            if let existingDigest = digestByReference[ref] {
                guard existingDigest == candidate.digest else { throw IrohProtocolError.immutableConflict }
                return false
            }
            if candidate.record.domain == .genesis && candidate.record.id == "genesis" {
                guard !hasGenesis else { throw IrohProtocolError.invalidMessage("room operation set is invalid") }
                hasGenesis = true
            }
            try registerSequence(for: candidate.record)
            digestByReference[ref] = candidate.digest
            return true
        }

        private mutating func registerSequence(for record: IrohOperationRecord) throws {
            guard case .timer(let command) = record.payload else { return }
            let key = record.deviceId + "\0" + String(command.deviceSequence)
            if let existing = sequences[key], existing != command.id {
                throw IrohProtocolError.invalidMessage("device sequence is reused")
            }
            sequences[key] = command.id
        }
    }

    private func insertingStored(
        _ incoming: [IrohStoredRecord],
        into original: IrohRoomWorkspace
    ) throws -> IrohRoomWorkspace {
        guard !incoming.isEmpty else { return original }
        var workspace = original
        var index = RecordSetIndex(records: original.records, additionalCapacity: incoming.count)
        for candidate in incoming where try index.accept(candidate) {
            workspace.records.append(candidate)
        }
        return workspace
    }

    private func storedRecords(from records: [IrohOperationRecord]) throws -> [IrohStoredRecord] {
        let decoder = JSONDecoder.api
        return try records.map { record in
            guard record.isValid else {
                throw IrohProtocolError.invalidMessage("operation record failed validation")
            }
            let canonicalData = try record.canonicalBytes()
            guard canonicalData.count <= IrohProtocolV1.maxOperationBytes else {
                throw IrohProtocolError.invalidMessage("operation record failed validation")
            }
            return try IrohStoredRecord(
                record: record,
                digest: IrohOperationRecord.digest(of: canonicalData),
                canonicalData: canonicalData,
                decoder: decoder
            )
        }
    }

    private func validateUniqueReferences(_ records: [IrohStoredRecord]) throws {
        var seen: Set<IrohInventoryReference> = []
        seen.reserveCapacity(records.count)
        for stored in records {
            let ref = IrohInventoryReference(domain: stored.record.domain, id: stored.record.id)
            guard seen.insert(ref).inserted else {
                throw IrohProtocolError.invalidMessage("operation batch contains duplicate references")
            }
        }
    }

    private func detectImmutableConflict(
        _ incoming: [IrohStoredRecord],
        original: IrohRoomWorkspace,
        index: Int,
        at date: Date
    ) throws {
        let byReference = recordLookup(for: original.records)
        for candidate in incoming {
            let ref = IrohInventoryReference(domain: candidate.record.domain, id: candidate.record.id)
            guard let existing = byReference[ref] else { continue }
            guard existing.digest == candidate.digest else {
                var conflicted = original
                conflicted.conflict = IrohConflictEvidence(
                    domain: candidate.record.domain,
                    id: candidate.record.id,
                    localDigest: existing.digest,
                    receivedDigest: candidate.digest,
                    detectedAt: date
                )
                try committingLocked { state.rooms[index] = conflicted }
                throw IrohProtocolError.immutableConflict
            }
        }
    }

    private func pendingRecords(from timerState: PersistedTimerState) -> [IrohOperationRecord] {
        var records = timerState.pendingCommands.map {
            IrohOperationRecord(domain: .timer, deviceId: timerState.deviceId, payload: .timer($0))
        }
        records += timerState.pendingTaskOperations.map {
            IrohOperationRecord(domain: .task, deviceId: timerState.deviceId, payload: .task($0))
        }
        records += timerState.pendingDurationOperations.map {
            IrohOperationRecord(domain: .duration, deviceId: timerState.deviceId, payload: .duration($0))
        }
        records += timerState.pendingAutoStartOperations.map {
            IrohOperationRecord(
                domain: .autoStart,
                deviceId: timerState.deviceId,
                payload: .autoStart(IrohAutoStartOperation($0))
            )
        }
        records += timerState.pendingSelectedTaskOperations.map {
            IrohOperationRecord(
                domain: .selectedTask,
                deviceId: timerState.deviceId,
                payload: .selectedTask(IrohSelectedTaskOperation($0))
            )
        }
        return records
    }

    private func stateWithoutPendingOperations(
        _ captured: PersistedTimerState,
        published records: [IrohOperationRecord]
    ) -> PersistedTimerState {
        var state = captured
        // Iroh publication makes ops possibly delivered to peers; retire
        // neverSent claims before dropping queues so a later server sync
        // never falsely claims neverSent for Iroh-published work.
        state.retireNeverSentProof(
            commands: records.filter { $0.domain == .timer }.map(\.id),
            taskOperations: records.filter { $0.domain == .task }.map(\.id),
            durationOperations: records.filter { $0.domain == .duration }.map(\.id),
            autoStartOperations: records.filter { $0.domain == .autoStart }.map(\.id),
            selectedTaskOperations: records.filter { $0.domain == .selectedTask }.map(\.id)
        )
        state.pendingCommands = []
        state.legacyTimerDependencyUpgrade = false
        state.legacyUnresolvedCommandIDs = []
        state.pendingTimerDependencies = []
        state.localCommandDates = [:]
        state.pendingTaskOperations = []
        state.pendingDurationOperations = []
        state.pendingAutoStartOperations = []
        state.pendingSelectedTaskOperations = []
        state.provisionalBreaks = []
        state.pruneNeverSentProofToPending()
        return state
    }

    private func capturedWorkspaceLocked(
        from stateToCapture: PersistedTimerState,
        index: Int
    ) throws -> IrohRoomWorkspace {
        guard state.rooms[index].conflict == nil else { throw IrohProtocolError.immutableConflict }
        let existingWorkspace = state.rooms[index]
        guard existingWorkspace.roomLog == nil else {
            var workspace = existingWorkspace
            try workspace.recordPending(
                from: stateToCapture, legacyDoneTasks: unrecordedLegacyDoneTasks,
                core: SharedCore.bundled(), now: self.now()
            )
            try validateCapturedMigration(workspace, existing: existingWorkspace)
            return workspace
        }
        let records = pendingRecords(from: stateToCapture)
        try detectCapturedConflict(records, existing: existingWorkspace, index: index)
        var workspace = existingWorkspace
        workspace.roomState = stateWithoutPendingOperations(stateToCapture, published: records)
        workspace = try inserting(records, into: workspace)
        try validateCapturedMigration(workspace, existing: existingWorkspace)
        if workspace.genesis != nil {
            workspace.roomState = try IrohRoomProjection.project(workspace, at: self.now())
        }
        return workspace
    }

    private func validateCapturedMigration(
        _ workspace: IrohRoomWorkspace,
        existing: IrohRoomWorkspace
    ) throws {
        if let committed = existing.roomState.irohLegacyTaskMigration,
           workspace.roomState.irohLegacyTaskMigration != committed {
            throw IrohProtocolError.invalidMessage("committed legacy task migration cannot be replaced")
        }
        try workspace.roomState.irohLegacyTaskMigration?.validate(in: workspace)
    }

    private func detectCapturedConflict(
        _ records: [IrohOperationRecord],
        existing: IrohRoomWorkspace,
        index: Int
    ) throws {
        guard !records.isEmpty else { return }
        let byReference = recordLookup(for: existing.records)
        for record in records {
            let ref = IrohInventoryReference(domain: record.domain, id: record.id)
            guard let stored = byReference[ref] else { continue }
            let receivedDigest = try record.digest()
            guard stored.digest == receivedDigest else {
                let evidence = IrohConflictEvidence(
                    domain: record.domain,
                    id: record.id,
                    localDigest: stored.digest,
                    receivedDigest: receivedDigest,
                    detectedAt: .now
                )
                try committingLocked { state.rooms[index].conflict = evidence }
                throw IrohProtocolError.immutableConflict
            }
        }
    }

    static func validateRecordSet(_ records: [IrohStoredRecord]) throws {
        let decoder = JSONDecoder.api
        var genesisCount = 0
        var seenReferences: Set<IrohInventoryReference> = []
        seenReferences.reserveCapacity(records.count)
        var sequences: [String: String] = [:]
        for stored in records {
            if stored.record.domain == .genesis && stored.record.id == "genesis" {
                genesisCount += 1
                if genesisCount > 1 { throw IrohProtocolError.invalidMessage("room operation set is invalid") }
            }
            guard stored.record.isValid,
                  stored.canonicalData.count <= IrohProtocolV1.maxOperationBytes,
                  IrohOperationRecord.digest(of: stored.canonicalData) == stored.digest,
                  let decoded = try? decoder.decode(IrohOperationRecord.self, from: stored.canonicalData),
                  decoded == stored.record,
                  seenReferences.insert(IrohInventoryReference(domain: stored.record.domain, id: stored.record.id)).inserted else {
                throw IrohProtocolError.invalidMessage("room operation set is invalid")
            }
            if case .timer(let command) = stored.record.payload {
                let key = stored.record.deviceId + "\0" + String(command.deviceSequence)
                if let existing = sequences[key], existing != command.id {
                    throw IrohProtocolError.invalidMessage("device sequence is reused")
                }
                sequences[key] = command.id
            }
        }
    }

    private func ensureAvailableLocked() throws {
        if let loadError { throw IrohProtocolError.unavailable(loadError) }
    }

    private func installSecretLocked(roomID: String, secret: Data) throws -> Bool {
        if let existing = try secretStore.load(roomID: roomID) {
            guard existing == secret else { throw IrohProtocolError.immutableConflict }
            return false
        }
        do {
            try secretStore.save(secret, roomID: roomID)
        } catch {
            throw compensatingJoinSecretLocked(roomID: roomID, after: error)
        }
        return true
    }

    private func compensatingJoinSecretLocked(roomID: String, after failure: Error) -> Error {
        do {
            try secretStore.delete(roomID: roomID)
            return failure
        } catch {
            let failureMessage = failure.localizedDescription
            let failureSentence = failureMessage.hasSuffix(".") ? failureMessage : failureMessage + "."
            let cleanupDetail = String(localized: "Room secret cleanup failed: \(error.localizedDescription)")
            return IrohProtocolError.unavailable("\(failureSentence) \(cleanupDetail)")
        }
    }

    private func persistLocked(_ proposed: IrohReplicationState) throws {
        try durableStore.write(JSONEncoder.api.encode(proposed))
    }

    private static let durabilityFailureMessage = String(
        localized: "Iroh room storage changed, but durability could not be confirmed. Restart Pomodorough before changing this room."
    )

    private static func loadFailureMessage(_ error: Error) -> String {
        guard error is AtomicDurableFileStore.ReplacementFailure else {
            return String(localized: "Saved Iroh room data could not be decoded. Original file was left unchanged.")
        }
        return durabilityFailureMessage
    }

    private func committingLocked<Value>(_ mutation: () throws -> Value) throws -> Value {
        let original = state
        let value: Value
        do {
            value = try mutation()
        } catch {
            state = original
            throw error
        }
        let proposed = state
        state = original
        do {
            try persistLocked(proposed)
            state = proposed
            persistedPeerLastSeen = Self.persistedPeerLastSeen(from: proposed)
            return value
        } catch is AtomicDurableFileStore.ReplacementFailure {
            loadError = Self.durabilityFailureMessage
            throw IrohProtocolError.unavailable(Self.durabilityFailureMessage)
        } catch {
            throw IrohProtocolError.unavailable(
                String(localized: "Iroh room change was not saved: \(error.localizedDescription)")
            )
        }
    }

    private static func persistedPeerLastSeen(
        from state: IrohReplicationState
    ) -> [PeerLastSeenKey: Date] {
        var timestamps: [PeerLastSeenKey: Date] = [:]
        for room in state.rooms {
            for peer in room.peers {
                if let lastSeenAt = peer.lastSeenAt {
                    timestamps[PeerLastSeenKey(roomID: room.roomID, endpointID: peer.endpointID)] = lastSeenAt
                }
            }
        }
        return timestamps
    }

    private var activeWorkspaceLocked: IrohRoomWorkspace? {
        guard let activeRoomID = state.activeRoomID else { return nil }
        return state.rooms.first(where: { $0.roomID == activeRoomID })
    }

    private func roomIndexLocked(_ roomID: String) -> Int? {
        state.rooms.firstIndex(where: { $0.roomID == roomID })
    }

    private func snapshot(of room: IrohRoomWorkspace) -> IrohRoomSnapshot {
        IrohRoomSnapshot(
            roomID: room.roomID,
            roomName: room.roomName,
            peerCount: room.peers.count,
            operationCount: room.records.count,
            conflict: room.conflict
        )
    }

    // R54-AP06: a join writes its prepared room before the transport join
    // runs, and sign-out may detach the account in that window. The prepared
    // room therefore carries no account identity in either state, so neither
    // the sign-out window nor a relaunch inside it leaves the account user
    // in the room file. Activation stamps the identity back.
    private static func makePreparedJoinWorkspace(
        roomID: String, roomSecret: Data, name: String?, returnState: PersistedTimerState, now: Date
    ) -> IrohRoomWorkspace {
        var anonymous = returnState
        anonymous.cachedUser = nil
        anonymous.pendingAccountSwitchUser = nil
        anonymous.bootstrapUser = nil
        anonymous.pendingBootstrapResolution = nil
        anonymous.projectionCheckpoint = nil
        var roomState = makeRoomDeviceState(from: anonymous)
        roomState.hasExplicitPhaseSelection = false
        roomState.settings.selectedPhase = .focus
        return IrohRoomWorkspace(
            roomID: roomID, roomSecret: roomSecret, roomName: name,
            returnState: anonymous, roomState: roomState,
            peers: [], records: [], conflict: nil, createdAt: now
        )
    }

    // An activated room without an identity takes the account identity of
    // the workspace it replaces, the fields makeRoomDeviceState keeps. A
    // room that already carries an identity keeps its own.
    private static func inheritingAccountIdentity(
        _ roomState: PersistedTimerState, from returnState: PersistedTimerState
    ) -> PersistedTimerState {
        guard roomState.cachedUser == nil, roomState.pendingAccountSwitchUser == nil,
              roomState.bootstrapUser == nil else { return roomState }
        var stamped = roomState
        stamped.cachedUser = returnState.cachedUser
        stamped.pendingAccountSwitchUser = returnState.pendingAccountSwitchUser
        stamped.projectionCheckpoint = nil
        return stamped
    }

    private static func makeRoomDeviceState(from local: PersistedTimerState) -> PersistedTimerState {
        var state = local
        state.revision = 0
        state.serverTimeOffsetMs = nil
        state.serverTimeUncertaintyMs = nil
        state.serverTimeAnchorMs = nil
        state.serverTimeAnchorUptime = nil
        state.serverTimeAnchorUptimeDomain = nil
        state.lastTrustedTimeMs = nil
        state.pendingCommands = []
        state.legacyTimerDependencyUpgrade = false
        state.legacyUnresolvedCommandIDs = []
        state.pendingTimerDependencies = []
        state.localCommandDates = [:]
        state.pendingTaskOperations = []
        state.pendingDurationOperations = []
        state.pendingAutoStartOperations = []
        state.pendingSelectedTaskOperations = []
        state.localTimerOwners = [:]
        state.irohLegacyTaskMigration = nil
        state.provisionalBreaks = []
        state.bootstrapUser = nil
        state.pendingBootstrapResolution = nil
        state.projectionCheckpoint = nil
        state.eventLogState = nil
        // New room device state carries no server delivery claims: pending is
        // empty so proof prunes to empty and head resets for fresh HLC barriers.
        state.pruneNeverSentProofToPending()
        state.canonicalHeadWallMs = nil
        state.canonicalHeadCounter = nil
        return state
    }

    private static func cursor(_ entry: IrohInventoryEntry) -> String {
        entry.domain.rawValue + "\0" + entry.id
    }

    private static func inventoryPrecedes(_ lhs: IrohInventoryEntry, _ rhs: IrohInventoryEntry) -> Bool {
        referencePrecedes(lhs.reference, rhs.reference)
    }

    private static func referencePrecedes(
        _ lhs: IrohInventoryReference,
        _ rhs: IrohInventoryReference
    ) -> Bool {
        if lhs.domain != rhs.domain {
            return IrohProtocolV1.utf8Precedes(lhs.domain.rawValue, rhs.domain.rawValue)
        }
        return IrohProtocolV1.utf8Precedes(lhs.id, rhs.id)
    }

    static func referencePrecedesForProtocol(
        _ lhs: IrohInventoryReference,
        _ rhs: IrohInventoryReference
    ) -> Bool {
        referencePrecedes(lhs, rhs)
    }

    static func resetDefaultStorage() throws {
        let url = defaultFileURL()
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    private static func defaultFileURL() -> URL {
        DefaultStorageLocation.fileURL("iroh-rooms-v1.json")
    }
}

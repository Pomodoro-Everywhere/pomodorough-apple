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
    private var olderRoomBoard: (completions: [TaskCompletionEdit], plans: [TaskPlan]) = ([], [])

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
        loaded.restoreOwnWorkspaces()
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
            guard let workspace = activeWorkspaceLocked else {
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

    /// `current` is the board on screen, which the new room continues. Without
    /// it that is `returnState`.
    func createRoom(
        roomID: String,
        roomSecret: Data,
        name: String?,
        returnState: PersistedTimerState,
        continuing current: PersistedTimerState? = nil,
        seed: RoomLogSeed,
        now: Date = .now
    ) throws -> PersistedTimerState {
        try lock.withLock {
            try ensureAvailableLocked()
            guard try validRoomMetadata(roomID: roomID, secret: roomSecret, name: name),
                  seed.isValid else {
                throw IrohProtocolError.invalidMessage("new room is invalid")
            }
            guard state.rooms.first(where: { $0.roomID == roomID }) == nil else {
                throw IrohProtocolError.immutableConflict
            }
            let workspace = try makeNewWorkspace(
                roomID: roomID,
                roomSecret: roomSecret,
                name: name,
                returnState: returnState,
                current: current ?? returnState,
                seed: seed,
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
        current: PersistedTimerState,
        seed: RoomLogSeed,
        now: Date
    ) throws -> IrohRoomWorkspace {
        var roomState = Self.makeRoomDeviceState(from: current)
        if let timer = seed.canonicalTimer,
           timer.status == .running || timer.status == .paused,
           timer.startedByDeviceId == current.deviceId {
            roomState.localTimerOwners[timer.id] = current.deviceId
        }
        roomState.knownTasks = seed.tasks
        var workspace = IrohRoomWorkspace(
            roomID: roomID,
            roomSecret: roomSecret,
            roomName: name,
            returnState: returnState,
            roomState: roomState,
            peers: [],
            createdAt: now
        )
        try workspace.startLog(from: seed, core: SharedCore.bundled(), now: self.now())
        return workspace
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
            try committingLocked {
                if let original = preparation.original {
                    state.rooms[index] = original
                } else {
                    state.rooms.remove(at: index)
                }
            }
            if preparation.installedSecret {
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
            room.startsFromSavedState = false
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
                  state.rooms[index].hasSharedState else {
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

    /// The stored room can be open while the app shows this device's own
    /// workspace, after a launch that could not read it. That workspace may
    /// have changed since the room was opened.
    func replaceActiveReturnState(with own: PersistedTimerState) throws {
        try lock.withLock {
            try ensureAvailableLocked()
            guard let roomID = state.activeRoomID, let index = roomIndexLocked(roomID) else { return }
            try committingLocked { state.rooms[index].returnState = own }
        }
    }

    /// Done marks of legacy tasks that the open room does not have yet.
    /// The capture that adds the tasks to the room records the marks in the same write.
    var legacyDoneTasks: Set<UUID> {
        get { lock.withLock { unrecordedLegacyDoneTasks } }
        set { lock.withLock { unrecordedLegacyDoneTasks = newValue } }
    }

    /// Keeps the Done marks and the day plans of an open room of an older
    /// version, whose state does not hold them, until its log starts.
    func keepOlderRoomBoard(completions: [TaskCompletionEdit], plans: [TaskPlan]) {
        lock.withLock { olderRoomBoard = (completions, plans) }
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
            try committingLocked {
                state.rooms[index] = workspace
                state.activeRoomID = nil
            }
            unrecordedLegacyDoneTasks.subtract(workspace.roomState.tasks.map(\.id))
            return returnState
        }
    }

    func captureTaskPlanEdits(_ edits: [TaskPlan]) throws {
        guard !edits.isEmpty else { return }
        _ = try recordInOpenRoom(EventLogRuntime.taskPlanActions(from: edits))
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

    private static let peerLastSeenPersistInterval: TimeInterval = 300

    func upsertPeer(_ peer: IrohPeer, roomID: String) throws {
        try lock.withLock {
            try ensureAvailableLocked()
            guard peer.endpointTicket.utf8.count <= IrohProtocolV1.maxEndpointTicketBytes,
                  IrohProtocolV1.isValidDisplayName(peer.displayName),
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

    private func capturedWorkspaceLocked(
        from stateToCapture: PersistedTimerState,
        index: Int
    ) throws -> IrohRoomWorkspace {
        let existing = state.rooms[index]
        var workspace = existing
        // The launch could not start the log of a room of an older version.
        try workspace.startLog(
            completions: olderRoomBoard.completions, plans: olderRoomBoard.plans,
            core: SharedCore.bundled(), now: self.now()
        )
        try workspace.recordPending(
            from: stateToCapture, legacyDoneTasks: unrecordedLegacyDoneTasks,
            core: SharedCore.bundled(), now: self.now()
        )
        try validateCapturedMigration(workspace, existing: existing)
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
            peerCount: room.peers.count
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
            peers: [], createdAt: now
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

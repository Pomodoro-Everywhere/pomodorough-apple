import Foundation

struct RoomReplicationEnvironment: Equatable, Sendable {
    let deviceID: String
    let displayName: String?
    let platform: String
}

struct RoomReplicationCentralizedState: Equatable, Sendable {
    let sessionGeneration: Int
    let isSignedIn: Bool
    let isWorkspaceMutationBlocked: Bool
    let isSessionVerified: Bool
    var localRevision: Int64
    var isSyncing: Bool
    let isTimerActive: Bool
    let isHistoryResolutionBlocking: Bool
    var eventLogActive: Bool = false
    var eventLogEpoch: Int64 = 1
    var eventLogLastSeq: Int64 = 0
}

struct RoomReplicationWorkspaceSnapshot: Equatable, Sendable {
    let state: PersistedTimerState
    let genesis: IrohGenesis
}

struct RoomReplicationOwnership: Equatable, Sendable {
    let sessionGeneration: Int
    let modeGeneration: Int
}

struct RoomReplicationProjection: Equatable, Sendable {
    let roomID: String
    let state: PersistedTimerState
}

enum RoomReplicationEvent: Equatable, Sendable {
    case centralizedQuiesced
    case statusChanged(IrohConnectionStatus)
    case projectionReceived(RoomReplicationProjection)
    case inviteRefreshed(roomID: String, invite: String)
    /// A room sync ended in an outcome that releases the foreground gate.
    case roomSynchronized(roomID: String, modeGeneration: Int)
}

enum RoomReplicationOperation: Equatable, Sendable {
    case synchronize(force: Bool, showsActivity: Bool)
    case unauthorized(sessionGeneration: Int)
    case retry(sessionGeneration: Int, resolvesHistory: Bool)
}

enum RoomReplicationForegroundAction: Equatable, Sendable {
    case none
    case synchronize
    case irohRefreshed(roomID: String, modeGeneration: Int)
}

enum RoomReplicationTransition: Equatable, Sendable {
    case unchanged
    case modeChanged(ReplicationMode, PersistedTimerState)
    case roomCreated(PersistedTimerState, invite: String, status: IrohConnectionStatus)
    case roomJoined(PersistedTimerState)
    case roomLeft(PersistedTimerState)
    case inviteRefreshed(String)
    case projectionApplied(PersistedTimerState, errorMessage: String?)
    case captured(PersistedTimerState)
    case captureFailed(PersistedTimerState?, message: String, quarantined: Bool)
    case failed(String)
    // R54-AP01: sign-out revoked the transition lease while the transition
    // was suspended; the transition rolled back without durable activation.
    case ownershipRevoked
}

struct RoomTransitionRevokedError: Error, LocalizedError, Sendable {
    var errorDescription: String? {
        String(localized: "Sign-out is in progress. Changes are paused until it finishes.")
    }
}

protocol RoomReplicationServing: Sendable {
    func start(_ context: IrohServiceContext) async throws -> String
    func stop() async
    func currentEndpointTicket() async throws -> String
    func syncNow() async
    /// Syncs with the saved peers, or shares the outcome of a sync that is
    /// already running. It never fails only because a sync is running.
    func foregroundSync() async -> RoomSyncOutcome
    /// The observer hears the outcome of every later sync of this service.
    func observeSyncOutcomes(_ observer: @escaping RoomSyncObserver) async
    func markConflict(roomID: String?) async
    func join(invite: IrohRoomInvite) async throws
}

extension RoomReplicationServing {
    func foregroundSync() async -> RoomSyncOutcome {
        await syncNow()
        return .synchronizedWithPeer
    }

    // A service without periodic or manual peer syncs has nothing to report.
    func observeSyncOutcomes(_ observer: @escaping RoomSyncObserver) async {}
}

extension IrohReplicationService: RoomReplicationServing {}

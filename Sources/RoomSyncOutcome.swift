import Foundation

/// How one sync of a room with its saved peers ended.
///
/// R55-AP01: a Boolean could not tell "no peer answered" from "the sync did
/// not run", so every failed foreground attempt kept the completion gate.
enum RoomSyncOutcome: Equatable, Sendable {
    /// At least one saved peer exchanged state with this device.
    case synchronizedWithPeer
    /// The room has no saved peer yet.
    case noSavedPeer
    /// No saved peer completed an exchange, and no conflict was seen.
    case noPeerReachable
    /// A peer holds a different operation under the same immutable ID. The
    /// room stopped.
    case conflict
    /// The room service is not running for the room: its start failed or was
    /// superseded by a newer start.
    case startFailed
    /// The sync gave no answer: the service stopped or restarted during it, a
    /// join owns the sync slot, or the saved peers could not be read.
    case roomUnavailable

    /// True when local state is as current as this device can make it now.
    /// Only then may the foreground gate be released.
    var releasesForegroundGate: Bool {
        switch self {
        case .synchronizedWithPeer, .noSavedPeer, .noPeerReachable: true
        case .conflict, .startFailed, .roomUnavailable: false
        }
    }

    /// True when the periodic loop keeps its regular interval instead of
    /// backing off.
    var keepsPeriodicInterval: Bool {
        self == .synchronizedWithPeer || self == .noSavedPeer
    }
}

/// Receives the outcome of every finished room sync: periodic, manual and
/// foreground.
typealias RoomSyncObserver = @MainActor @Sendable (_ roomID: String, _ outcome: RoomSyncOutcome) -> Void

/// The room syncs that are running, each with the callers that wait to share
/// its outcome instead of starting a second sync.
struct RunningRoomSyncs {
    private var waitersBySyncID: [UUID: [CheckedContinuation<RoomSyncOutcome, Never>]] = [:]

    func isRunning(_ syncID: UUID) -> Bool {
        waitersBySyncID[syncID] != nil
    }

    mutating func begin(_ syncID: UUID) {
        waitersBySyncID[syncID] = []
    }

    /// A waiter for a sync that is not running gets `.roomUnavailable` at
    /// once, so no caller can wait forever.
    mutating func addWaiter(
        _ waiter: CheckedContinuation<RoomSyncOutcome, Never>,
        to syncID: UUID
    ) {
        guard waitersBySyncID[syncID] != nil else {
            waiter.resume(returning: .roomUnavailable)
            return
        }
        waitersBySyncID[syncID]?.append(waiter)
    }

    mutating func finish(_ syncID: UUID, outcome: RoomSyncOutcome) {
        for waiter in waitersBySyncID.removeValue(forKey: syncID) ?? [] {
            waiter.resume(returning: outcome)
        }
    }
}

import Foundation

/// The sync states that need the person. A healthy app says nothing about
/// sync: synced, syncing, waiting to retry and offline with queued changes
/// are not here. Cases are in priority order; only the first is shown.
enum SyncAttention: Equatable, Sendable {
    case signInExpired
    case accountChoice
    case refusedChange(String)
    case storageFailed
    case versionTooOld
    case longWait

    /// Changes older than this are at risk of being lost.
    static let longWaitLimit: TimeInterval = 24 * 60 * 60

    struct Signals: Equatable, Sendable {
        var signInExpired = false
        var needsAccountChoice = false
        var refusedChange: String?
        var storageFailed = false
        var versionTooOld = false
        var oldestPendingChange: Date?
        var now = Date()
    }

    static func current(_ signals: Signals) -> SyncAttention? {
        if signals.signInExpired { return .signInExpired }
        if signals.needsAccountChoice { return .accountChoice }
        if let message = signals.refusedChange { return .refusedChange(message) }
        if signals.storageFailed { return .storageFailed }
        if signals.versionTooOld { return .versionTooOld }
        if let oldest = signals.oldestPendingChange,
           signals.now.timeIntervalSince(oldest) > longWaitLimit {
            return .longWait
        }
        return nil
    }

    var message: String {
        switch self {
        case .signInExpired:
            String(localized: "sync.attention.sign-in-expired", defaultValue: "Your sign-in expired. Sign in again to keep syncing.")
        case .accountChoice:
            String(localized: "sync.attention.account-choice", defaultValue: "Choose which history this device keeps.")
        case .refusedChange(let message):
            message
        case .storageFailed:
            String(localized: "sync.attention.storage-failed", defaultValue: "This device could not save your data.")
        case .versionTooOld:
            String(localized: "sync.attention.version-too-old", defaultValue: "This version is too old to sync. Update the app.")
        case .longWait:
            String(localized: "sync.attention.long-wait", defaultValue: "Some changes have waited more than a day to sync.")
        }
    }

    var actionTitle: String {
        switch self {
        case .signInExpired: String(localized: "sync.attention.action.sign-in", defaultValue: "Sign in")
        case .accountChoice: String(localized: "sync.attention.action.choose", defaultValue: "Choose")
        case .refusedChange: String(localized: "Dismiss")
        case .storageFailed, .versionTooOld, .longWait:
            String(localized: "sync.attention.action.details", defaultValue: "Details")
        }
    }
}

extension PersistedTimerState {
    /// The oldest change still waiting for the server, across every queue.
    var oldestPendingChange: Date? {
        let dates = pendingCommands.map(\.occurredAt)
            + pendingTaskOperations.map(\.occurredAt)
            + pendingDurationOperations.map(\.occurredAt)
            + pendingAutoStartOperations.map(\.occurredAt)
            + pendingSelectedTaskOperations.map(\.occurredAt)
        return dates.min()
    }
}

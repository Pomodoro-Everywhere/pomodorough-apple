import Foundation
import OSLog

enum PersistedStateMigration: Hashable, Sendable {
    case durationSettings
    case autoStartBreaks
    case selectedTask
    case timerOwnership
    case tasks
}

struct PersistedStateLoad: Sendable {
    let storedData: Data?
    let decodedState: PersistedTimerState?
    let localState: PersistedTimerState
    var presence: PersistedStatePresenceBox? = nil
}

enum PersistedStateCorruptionError: LocalizedError, Sendable, FixedTaxonomyDiagnostic {
    case skippedCorruptElements

    var errorDescription: String? {
        String(localized: "Persisted timer state contained corrupt operations that were skipped.")
    }

    var diagnosticIdentity: String {
        switch self {
        case .skippedCorruptElements: "PersistedStateCorruptionError.skippedCorruptElements"
        }
    }

    var diagnosticDescription: String {
        switch self {
        case .skippedCorruptElements: "skipped-corrupt-elements"
        }
    }
}

struct PersistedStateTransition: Sendable {
    let state: PersistedTimerState
    let migrations: Set<PersistedStateMigration>
    let removesLegacyTasksAfterProjection: Bool
    let migrationFailed: Bool
    let stagedStateWasValid: Bool
    var legacyTaskSource: Data? = nil

    var shouldReportInvalidLocalClock: Bool {
        migrationFailed || !state.hasValidPendingWireOperations
    }

    func shouldPersist(projectionSucceeded: Bool) -> Bool {
        !migrationFailed
            && stagedStateWasValid
            && projectionSucceeded
            && !migrations.isEmpty
    }
}

struct PersistedStateLoader {
    private static let logger = Logger(
        subsystem: "me.egigoka.pomodorough",
        category: "Persistence"
    )

    static let storageKey = "timer-state-v2"
    static let legacyStorageKey = "timer-state"
    static let localTaskStorageKey = "local-tasks-v1"

    let defaults: UserDefaults

    func load(preferredStoredData: Data? = nil) -> PersistedStateLoad {
        let storedData = preferredStoredData
            ?? defaults.data(forKey: Self.storageKey)
            ?? defaults.data(forKey: Self.legacyStorageKey)
        var presenceBox: PersistedStatePresenceBox?
        let decodedState: PersistedTimerState? = storedData.flatMap { data in
            let decoder = JSONDecoder.api
            let box = PersistedStatePresenceBox()
            decoder.userInfo[PersistedStatePresenceBox.userInfoKey] = box
            guard let state = try? decoder.decode(PersistedTimerState.self, from: data) else {
                return nil
            }
            presenceBox = box
            Self.reportCorruptSkipIfNeeded(state, persistedCorrupt: box.persistedCorruptPendingOperations)
            return state
        }
        return PersistedStateLoad(
            storedData: storedData,
            decodedState: decodedState,
            localState: decodedState ?? .fresh(),
            presence: presenceBox
        )
    }

    private static func reportCorruptSkipIfNeeded(_ state: PersistedTimerState, persistedCorrupt: Bool) {
        guard state.hasCorruptPendingOperations, !persistedCorrupt else { return }
        logger.error(
            "Persisted state contained corrupt operations; skipped corrupt elements to preserve remaining state."
        )
        SentryCapture.captureOnce(
            key: "persisted-state-corrupt-skip",
            error: PersistedStateCorruptionError.skippedCorruptElements
        )
    }

    func migrating(
        _ stagedState: PersistedTimerState,
        from load: PersistedStateLoad,
        replicationMode: ReplicationMode,
        wallDate: Date,
        uptime: TimeInterval,
        roomStore: IrohRoomStore? = nil
    ) -> PersistedStateTransition {
        let persisted = migratePersistedFields(
            in: stagedState,
            from: load,
            wallDate: wallDate,
            uptime: uptime
        )
        let tasks = migrateLegacyTasks(
            in: persisted, wallDate: wallDate, uptime: uptime,
            roomStore: replicationMode == .iroh ? roomStore : nil
        )
        let hasPersistedSelectedTaskOperations = load.presence?.hasSelectedTaskOperations
            ?? load.storedData.map(Self.hasPersistedSelectedTaskOperations(in:))
            ?? false
        let selectedTask = migrateLegacySelectedTask(
            in: tasks,
            shouldMigrate: replicationMode != .iroh && !hasPersistedSelectedTaskOperations,
            wallDate: wallDate,
            uptime: uptime
        )
        let stagedStateWasValid = selectedTask.state.hasValidPendingWireOperations
        return PersistedStateTransition(
            state: !selectedTask.failed && stagedStateWasValid ? selectedTask.state : stagedState,
            migrations: selectedTask.migrations,
            removesLegacyTasksAfterProjection: selectedTask.removesLegacyTasksAfterProjection,
            migrationFailed: selectedTask.failed,
            stagedStateWasValid: stagedStateWasValid,
            legacyTaskSource: selectedTask.legacyTaskSource
        )
    }

    private struct MigrationProgress {
        var state: PersistedTimerState
        var migrations: Set<PersistedStateMigration> = []
        var removesLegacyTasksAfterProjection = false
        var failed = false
        var legacyTaskSource: Data? = nil
    }

    private func migratePersistedFields(
        in state: PersistedTimerState,
        from load: PersistedStateLoad,
        wallDate: Date,
        uptime: TimeInterval
    ) -> MigrationProgress {
        var progress = MigrationProgress(state: state)
        guard let data = load.storedData, load.decodedState != nil else { return progress }
        let hasDurationOps = load.presence?.hasDurationOperations ?? Self.hasPersistedDurationOperations(in: data)
        if !hasDurationOps {
            progress.state.migrateLegacyDurationSettings()
            progress.migrations.insert(.durationSettings)
        }
        let hasAutoStartOps = load.presence?.hasAutoStartOperations ?? Self.hasPersistedAutoStartOperations(in: data)
        if !hasAutoStartOps {
            do {
                let migrationDate = try progress.state.trustedOccurrenceDate(for: wallDate, uptime: uptime)
                try progress.state.migrateLegacyAutoStartBreaks(
                    explicitlySet: Self.hasExplicitLegacyAutoStartBreaks(in: data),
                    at: migrationDate
                )
                progress.migrations.insert(.autoStartBreaks)
            } catch {
                Self.logger.error("migrateLegacyAutoStartBreaks failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
                SentryCapture.capture(error)
                progress.failed = true
            }
        }
        if progress.state.migrateLegacyTimerOwnership() {
            progress.migrations.insert(.timerOwnership)
        }
        return progress
    }

    private func migrateLegacyTasks(
        in progress: MigrationProgress,
        wallDate: Date,
        uptime: TimeInterval,
        roomStore: IrohRoomStore?
    ) -> MigrationProgress {
        guard let data = defaults.data(forKey: Self.localTaskStorageKey) else {
            return progress
        }
        let legacyState: LocalTaskState
        do {
            legacyState = try JSONDecoder.api.decode(LocalTaskState.self, from: data)
        } catch {
            Self.logger.error("migrateLegacyTasks decode failed, keeping blob: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.captureOnce(key: "legacy-task-decode", error: error)
            return progress
        }
        var progress = progress
        progress.legacyTaskSource = data
        do {
            if let committed = try roomStore?.committedLegacyTaskMigration(source: data) {
                guard progress.state.irohLegacyTaskMigration == committed else {
                    throw IrohProtocolError.invalidMessage("legacy task migration workspace changed")
                }
            } else {
                let migrationDate = try progress.state.trustedOccurrenceDate(for: wallDate, uptime: uptime)
                try progress.state.migrateLegacyTasks(legacyState, at: migrationDate)
                if let roomStore {
                    try prepareRoomMigration(source: data, state: &progress.state, roomStore: roomStore, at: migrationDate)
                }
            }
            progress.migrations.insert(.tasks)
            progress.removesLegacyTasksAfterProjection = true
        } catch {
            Self.logger.error("migrateLegacyTasks failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.capture(error)
            progress.failed = true
        }
        return progress
    }

    private func prepareRoomMigration(
        source: Data,
        state: inout PersistedTimerState,
        roomStore: IrohRoomStore,
        at date: Date
    ) throws {
        guard let roomID = roomStore.activeRoomID else {
            throw IrohProtocolError.unavailable("No Iroh room is active.")
        }
        if state.pendingSelectedTaskOperations.isEmpty {
            _ = try state.migrateLegacySelectedTask(at: date)
        }
        state.irohLegacyTaskMigration = IrohLegacyTaskMigration(roomID: roomID, source: source, state: state)
    }

    private func migrateLegacySelectedTask(
        in progress: MigrationProgress,
        shouldMigrate: Bool,
        wallDate: Date,
        uptime: TimeInterval
    ) -> MigrationProgress {
        guard shouldMigrate else { return progress }
        var progress = progress
        do {
            let migrationDate = try progress.state.trustedOccurrenceDate(for: wallDate, uptime: uptime)
            if try progress.state.migrateLegacySelectedTask(at: migrationDate) {
                progress.migrations.insert(.selectedTask)
            }
        } catch {
            Self.logger.error("migrateLegacySelectedTask failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.capture(error)
            progress.failed = true
        }
        return progress
    }

    private static func hasPersistedDurationOperations(in data: Data) -> Bool {
        topLevelObject(in: data)?.keys.contains("pendingDurationOperations") == true
    }

    private static func hasPersistedAutoStartOperations(in data: Data) -> Bool {
        topLevelObject(in: data)?.keys.contains("pendingAutoStartOperations") == true
    }

    private static func hasPersistedSelectedTaskOperations(in data: Data) -> Bool {
        topLevelObject(in: data)?.keys.contains("pendingSelectedTaskOperations") == true
    }

    private static func hasExplicitLegacyAutoStartBreaks(in data: Data) -> Bool {
        guard let settings = topLevelObject(in: data)?["settings"] as? [String: Any] else {
            return false
        }
        return settings["autoStartBreaksExplicitlySet"] as? Bool == true
    }

    private static func topLevelObject(in data: Data) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}

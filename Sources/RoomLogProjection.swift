import Foundation

/// What a room shows for its event log.
enum RoomLogProjection {
    static func install(
        _ log: PersistedEventLogState,
        into state: inout PersistedTimerState,
        coreCall: @escaping EventLogSyncEngine.CoreCall,
        nowMs: Int64
    ) throws {
        let previousTimer = state.canonicalTimer
        let projection = try EventLogRuntime.projectionKeepingOwnSessionOpen(
            EventLogSyncEngine(persisted: log, coreCall: coreCall),
            owners: state, nowMs: max(nowMs, log.maxAtMs, 1)
        )
        let knownTasks = state.knownTasks
        state.eventLogState = log
        EventLogRuntime.installProjection(projection, into: &state)
        state.legacyTimerDependencyUpgrade = false
        state.legacyUnresolvedCommandIDs = []
        // The history still names tasks that are deleted by now.
        state.knownTasks = knownTasks
        state.mergeKnownTasks(projection.tasks)
        // A peer clearing the completed focus dismisses its suggested break.
        // Never override a phase the user explicitly selected on this device.
        if state.canonicalTimer == nil, !state.hasExplicitPhaseSelection,
           previousTimer?.status == .completed, previousTimer?.phase == .focus {
            state.settings.selectedPhase = .focus
        }
        try state.irohLegacyTaskMigration?.restoreMetadata(to: &state)
    }
}

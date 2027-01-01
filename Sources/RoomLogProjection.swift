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
        let projection = try projectionKeepingOwnSessionOpen(
            log, owners: state, coreCall: coreCall, nowMs: nowMs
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

    /// This device ends its own session itself, with the end signal and the
    /// automatic break. Until it has, the log alone must not show the session
    /// as over because its time has passed.
    private static func projectionKeepingOwnSessionOpen(
        _ log: PersistedEventLogState,
        owners state: PersistedTimerState,
        coreCall: @escaping EventLogSyncEngine.CoreCall,
        nowMs: Int64
    ) throws -> EventLogReduceProjection {
        let projection = try EventLogRuntime.reduceProjection(
            of: log, coreCall: coreCall, atMs: max(nowMs, log.maxAtMs)
        )
        guard let timer = projection.canonicalTimer, timer.status == .completed,
              (state.localTimerOwners[timer.id] ?? timer.startedByDeviceId) == state.deviceId,
              let intent = timer.lastIntent, intent.type == .start || intent.type == .resume,
              let intentMs = WireBounds.physicalMilliseconds(for: intent.occurredAt) else { return projection }
        return try EventLogRuntime.reduceProjection(of: log, coreCall: coreCall, atMs: intentMs)
    }
}

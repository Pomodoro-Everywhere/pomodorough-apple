import Foundation

/// Content on this device that no queued operation would carry to an account.
/// A synchronized workspace that lost its account, such as a stored Iroh room,
/// holds canonical tasks and sessions with empty queues. An automatic bootstrap
/// would replace them with whatever the account has.
struct UncoveredLocalContent: Equatable, Sendable {
    let tasks: [FocusTask]
    /// Sessions travel only as timer commands, so an account never receives these.
    let holdsSessions: Bool
}

extension PersistedTimerState {
    var uncoveredLocalContent: UncoveredLocalContent? {
        let coveredTaskIDs = Set(pendingTaskOperations.compactMap { UUID(uuidString: $0.taskId) })
        let startedTimerIDs = Set(pendingCommands.filter { $0.type == .start }.map(\.timerId))
        let uncoveredTasks = tasks.filter { !coveredTaskIDs.contains($0.id) }
        let holdsSessions = history.contains { !startedTimerIDs.contains($0.timerId) }
            || canonicalTimer.map { !startedTimerIDs.contains($0.id) } == true
        guard !uncoveredTasks.isEmpty || holdsSessions else { return nil }
        return UncoveredLocalContent(tasks: uncoveredTasks, holdsSessions: holdsSessions)
    }

    /// Queues the uncovered content the chosen strategy promises to keep.
    /// The account's copy of a task wins a merge. Settings move only when this
    /// device replaces the account.
    mutating func stageUncoveredContent(
        for strategy: BootstrapResolutionStrategy,
        accountTasks: [FocusTask],
        at date: Date
    ) throws {
        guard strategy != .keepRemote, let content = uncoveredLocalContent else { return }
        let knownTaskIDs = strategy == .merge ? Set(accountTasks.map(\.id)) : []
        _ = try PersistedLegacyMigration.enqueueTasks(
            content.tasks.filter { !knownTaskIDs.contains($0.id) }, state: &self, at: date
        )
        projectionCheckpoint = nil
        guard strategy == .replaceRemote else { return }
        try stageDurations(at: date)
        if pendingAutoStartOperations.isEmpty {
            _ = try PersistedLegacyMigration.migrateAutoStartBreaks(explicitlySet: false, state: &self, at: date)
        }
        if pendingSelectedTaskOperations.isEmpty {
            _ = try PersistedLegacyMigration.migrateSelectedTask(state: &self, at: date)
        }
    }

    private mutating func stageDurations(at date: Date) throws {
        let queuedPhases = Set(pendingDurationOperations.map(\.phase))
        for phase in TimerPhase.allCases where !queuedPhases.contains(phase) {
            let durationMs = settings.durationMs(for: phase)
            guard durationMs != DurationValues.defaults.durationMs(for: phase) else { continue }
            try advanceClock(at: date)
            let id = "duration-operation-\(try reserveUuidV7()[0].uuidString.lowercased())"
            pendingDurationOperations.append(DurationOperation(
                id: id, phase: phase, durationMs: durationMs, occurredAt: date,
                hlcWallMs: hlcWallMs, hlcCounter: hlcCounter
            ))
            recordNeverSentDurationOperation(id: id)
        }
    }
}

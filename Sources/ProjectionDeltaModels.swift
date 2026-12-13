import Foundation

struct CoreProjectionDeltaBase: Encodable, Equatable, Sendable {
    let canonicalTimer: CanonicalTimer?
    let relevantHistory: [HistoryItem]
    let tasks: [FocusTask]
    let durationsMs: DurationValues
    let autoStartBreaks: Bool
    let selectedTaskId: String?
}

struct CoreProjectionDeltaInput: Encodable, Sendable {
    let base: CoreProjectionDeltaBase
    let pending: CoreProjectionPending
    let now: Date
}

struct CoreProjectionDeltaOutput: Decodable, Equatable, Sendable {
    let canonicalTimer: CanonicalTimer?
    let historyDelta: [HistoryItem]
    let tasks: [FocusTask]
    let durationsMs: DurationValues
    let autoStartBreaks: Bool
    let selectedTaskId: String?
    let timerOutcomes: [String: CoreProjectionTimerOutcome]
    let winningOperationIds: CoreProjectionWinningOperationIDs
}

struct CoreCheckpointFoldedIDs: Codable, Equatable, Sendable {
    let commands: [String]
    let taskOperations: [String]
    let durationOperations: [String]
    let autoStartOperations: [String]
    let selectedTaskOperations: [String]
}

struct CoreCheckpointOutput: Decodable, Equatable, Sendable {
    let checkpoint: CoreProjectionBase
    let folded: CoreCheckpointFoldedIDs
}

struct CoreCheckpointDeltaBase: Decodable, Equatable, Sendable {
    let canonicalTimer: CanonicalTimer?
    let tasks: [FocusTask]
    let durationsMs: DurationValues
    let autoStartBreaks: Bool
    let selectedTaskId: String?
}

struct CoreCheckpointDeltaOutput: Decodable, Equatable, Sendable {
    let checkpoint: CoreCheckpointDeltaBase
    let historyDelta: [HistoryItem]
    let folded: CoreCheckpointFoldedIDs
}

enum CoreHistoryDelta {
    static func hasPendingRename(in pending: CoreProjectionPending) -> Bool {
        pending.taskOperations.contains { $0.type == .rename }
    }

    static func relevantTimerIDs(
        base: CoreProjectionBase,
        pending: CoreProjectionPending
    ) -> Set<String> {
        var ids = Set(pending.commands.map(\.timerId))
        if let canonicalID = base.canonicalTimer?.id {
            ids.insert(canonicalID)
        }
        return ids
    }

    static func splitHistory(
        _ history: [HistoryItem],
        relevantIDs: Set<String>
    ) -> (relevant: [HistoryItem], untouched: [HistoryItem]) {
        var relevant: [HistoryItem] = []
        var untouched: [HistoryItem] = []
        for item in history {
            // Legacy pre-0.55 rows without elapsedMs must pass through Core so
            // Core fills elapsedMs by its authoritative rule.
            if item.elapsedMs == nil || relevantIDs.contains(item.timerId) || relevantIDs.contains(item.id) {
                relevant.append(item)
            } else {
                untouched.append(item)
            }
        }
        return (relevant, untouched)
    }

    static func mergeHistory(
        untouched: [HistoryItem],
        delta: [HistoryItem]
    ) -> [HistoryItem] {
        if delta.isEmpty, isSortedHistory(untouched) {
            return untouched
        }
        return (untouched + delta).sorted(by: historyPrecedes)
    }

    private static func isSortedHistory(_ items: [HistoryItem]) -> Bool {
        guard items.count > 1 else { return true }
        for index in 1..<items.count where historyPrecedes(items[index], items[index - 1]) {
            return false
        }
        return true
    }

    private static func historyPrecedes(_ lhs: HistoryItem, _ rhs: HistoryItem) -> Bool {
        let leftDate = lhs.endedAt ?? lhs.completedAt ?? .distantPast
        let rightDate = rhs.endedAt ?? rhs.completedAt ?? .distantPast
        if leftDate != rightDate { return leftDate > rightDate }
        return lhs.timerId.utf8.lexicographicallyPrecedes(rhs.timerId.utf8)
    }

    static func validateCheckpointOutput(
        _ output: CoreCheckpointOutput,
        against pending: CoreProjectionPending
    ) throws -> CoreCheckpointOutput {
        let base = output.checkpoint
        let snapshotValid = IrohSnapshotValidation.isValid(
            timer: base.canonicalTimer,
            history: base.history,
            tasks: base.tasks,
            durations: base.durationsMs
        ) && (base.selectedTaskId.map { selected in
            base.tasks.contains { $0.id.uuidString.lowercased() == selected.lowercased() }
        } ?? true)
        guard snapshotValid, isValidFoldedSubset(output.folded, against: pending) else {
            throw SharedCoreError.invalidResponse("projection.checkpoint output failed structural validation")
        }
        return output
    }

    private static func isValidFoldedSubset(
        _ folded: CoreCheckpointFoldedIDs,
        against pending: CoreProjectionPending
    ) -> Bool {
        isUniqueSubset(folded.commands, of: pending.commands.map(\.id))
            && isUniqueSubset(folded.taskOperations, of: pending.taskOperations.map(\.id))
            && isUniqueSubset(folded.durationOperations, of: pending.durationOperations.map(\.id))
            && isUniqueSubset(folded.autoStartOperations, of: pending.autoStartOperations.map(\.id))
            && isUniqueSubset(folded.selectedTaskOperations, of: pending.selectedTaskOperations.map(\.id))
    }

    private static func isUniqueSubset(_ subset: [String], of full: [String]) -> Bool {
        let subsetSet = Set(subset)
        guard subsetSet.count == subset.count else { return false }
        return subsetSet.isSubset(of: Set(full))
    }
}

extension SharedCore {
    func applyProjectionDelta(_ input: CoreProjectionInput) throws -> CoreProjectionOutput {
        if CoreHistoryDelta.hasPendingRename(in: input.pending) {
            return try applyProjection(input)
        }
        let ids = CoreHistoryDelta.relevantTimerIDs(base: input.base, pending: input.pending)
        let split = CoreHistoryDelta.splitHistory(input.base.history, relevantIDs: ids)
        let deltaInput = CoreProjectionDeltaInput(
            base: CoreProjectionDeltaBase(
                canonicalTimer: input.base.canonicalTimer,
                relevantHistory: split.relevant,
                tasks: input.base.tasks,
                durationsMs: input.base.durationsMs,
                autoStartBreaks: input.base.autoStartBreaks,
                selectedTaskId: input.base.selectedTaskId
            ),
            pending: input.pending,
            now: input.now
        )
        let delta: CoreProjectionDeltaOutput = try dispatch(
            "projection.applyDelta.v1",
            input: deltaInput,
            as: CoreProjectionDeltaOutput.self
        )
        let merged = CoreHistoryDelta.mergeHistory(untouched: split.untouched, delta: delta.historyDelta)
        let output = CoreProjectionOutput(
            canonicalTimer: delta.canonicalTimer,
            history: merged,
            tasks: delta.tasks,
            durationsMs: delta.durationsMs,
            autoStartBreaks: delta.autoStartBreaks,
            selectedTaskId: delta.selectedTaskId,
            timerOutcomes: delta.timerOutcomes,
            winningOperationIds: delta.winningOperationIds
        )
        return try output.validated(for: input)
    }

    func checkpointProjection(_ input: CoreProjectionInput) throws -> CoreCheckpointOutput {
        if CoreHistoryDelta.hasPendingRename(in: input.pending) {
            return try checkpointProjectionFull(input)
        }
        let ids = CoreHistoryDelta.relevantTimerIDs(base: input.base, pending: input.pending)
        let split = CoreHistoryDelta.splitHistory(input.base.history, relevantIDs: ids)
        let deltaInput = CoreProjectionDeltaInput(
            base: CoreProjectionDeltaBase(
                canonicalTimer: input.base.canonicalTimer,
                relevantHistory: split.relevant,
                tasks: input.base.tasks,
                durationsMs: input.base.durationsMs,
                autoStartBreaks: input.base.autoStartBreaks,
                selectedTaskId: input.base.selectedTaskId
            ),
            pending: input.pending,
            now: input.now
        )
        let delta: CoreCheckpointDeltaOutput = try dispatch(
            "projection.checkpointDelta.v1",
            input: deltaInput,
            as: CoreCheckpointDeltaOutput.self
        )
        let merged = CoreHistoryDelta.mergeHistory(untouched: split.untouched, delta: delta.historyDelta)
        let checkpoint = CoreProjectionBase(
            canonicalTimer: delta.checkpoint.canonicalTimer,
            history: merged,
            tasks: delta.checkpoint.tasks,
            durationsMs: delta.checkpoint.durationsMs,
            autoStartBreaks: delta.checkpoint.autoStartBreaks,
            selectedTaskId: delta.checkpoint.selectedTaskId
        )
        return try CoreHistoryDelta.validateCheckpointOutput(
            CoreCheckpointOutput(checkpoint: checkpoint, folded: delta.folded),
            against: input.pending
        )
    }

    func checkpointProjectionFull(_ input: CoreProjectionInput) throws -> CoreCheckpointOutput {
        let output: CoreCheckpointOutput = try dispatch(
            "projection.checkpoint.v1",
            input: input,
            as: CoreCheckpointOutput.self
        )
        return try CoreHistoryDelta.validateCheckpointOutput(output, against: input.pending)
    }
}

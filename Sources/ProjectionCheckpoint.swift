import CryptoKit
import Foundation

/// Fixed-message diagnostic errors for R55-AP14 projection checkpointing.
/// Never embeds raw JSON or user task titles in descriptions.
enum ProjectionCheckpointError: Error, CustomStringConvertible, Equatable, Sendable, FixedTaxonomyDiagnostic {
    case staleCheckpoint
    case foldFailed

    var description: String {
        switch self {
        case .staleCheckpoint:
            "projection-checkpoint-stale"
        case .foldFailed:
            "projection-checkpoint-fold-failed"
        }
    }

    var diagnosticIdentity: String {
        switch self {
        case .staleCheckpoint: "ProjectionCheckpointError.staleCheckpoint"
        case .foldFailed: "ProjectionCheckpointError.foldFailed"
        }
    }

    var diagnosticDescription: String { description }
}

struct PersistedCheckpointIDs: Codable, Equatable, Sendable {
    let commands: [String]
    let taskOperations: [String]
    let autoStartOperations: [String]
    let selectedTaskOperations: [String]

    static let empty = Self(
        commands: [],
        taskOperations: [],
        autoStartOperations: [],
        selectedTaskOperations: []
    )

    var isEmpty: Bool {
        commands.isEmpty
            && taskOperations.isEmpty
            && autoStartOperations.isEmpty
            && selectedTaskOperations.isEmpty
    }

    func appending(_ other: Self) -> Self {
        Self(
            commands: commands + other.commands,
            taskOperations: taskOperations + other.taskOperations,
            autoStartOperations: autoStartOperations + other.autoStartOperations,
            selectedTaskOperations: selectedTaskOperations + other.selectedTaskOperations
        )
    }
}

struct ReducedProjection: Equatable, Sendable {
    let base: CoreProjectionBase
    let pending: CoreProjectionPending
    let foldedCommandIDs: Set<String>
}

/// R55-AP14: persisted Shared Core projection checkpoint for signed-out and
/// on-device centralized queues. Stores only folded/kept operation IDs plus
/// their SHA-256 content digest; all pending operations remain intact for
/// future sign-in or bootstrap upload.
struct PersistedProjectionCheckpoint: Codable, Equatable, Sendable {
    let source: CoreProjectionBase
    let base: CoreProjectionBase
    let foldedIDs: PersistedCheckpointIDs
    let keptIDs: PersistedCheckpointIDs
    let itemsSHA256: String

    static func isEligible(
        state: PersistedTimerState,
        replicationMode: ReplicationMode
    ) -> Bool {
        replicationMode == .centralized
            && state.cachedUser == nil
            && state.bootstrapUser == nil
            && state.pendingAccountSwitchUser == nil
            && state.pendingBootstrapResolution == nil
            && state.outgoingSyncClaim == nil
            && state.eventLogState == nil
            && !state.hasCorruptPendingOperations
    }

    static func make(
        source: CoreProjectionBase,
        base: CoreProjectionBase,
        folded: CoreProjectionPending,
        kept: CoreProjectionPending
    ) throws -> Self {
        let foldedIDs = ids(of: folded)
        let keptIDs = ids(of: kept)
        let sha256 = try contentDigest(folded: folded, kept: kept)
        return Self(
            source: source,
            base: base,
            foldedIDs: foldedIDs,
            keptIDs: keptIDs,
            itemsSHA256: sha256
        )
    }

    func reduce(
        current: CoreProjectionBase,
        pending: CoreProjectionPending
    ) -> ReducedProjection? {
        let selectionQueued = !pending.selectedTaskOperations.isEmpty
        guard !foldedIDs.isEmpty,
              sourceMatches(current: current, selectionQueued: selectionQueued),
              let resolved = resolveCoveredItems(from: pending),
              let digest = try? Self.contentDigest(folded: resolved.folded, kept: resolved.kept),
              digest == itemsSHA256,
              let retainedPending = retainedPending(from: pending, resolved: resolved) else {
            return nil
        }
        return ReducedProjection(
            base: CoreProjectionBase(
                canonicalTimer: base.canonicalTimer,
                history: base.history,
                tasks: base.tasks,
                durationsMs: current.durationsMs,
                autoStartBreaks: base.autoStartBreaks,
                selectedTaskId: base.selectedTaskId
            ),
            pending: retainedPending,
            foldedCommandIDs: Set(foldedIDs.commands)
        )
    }

    private func retainedPending(
        from pending: CoreProjectionPending,
        resolved: (folded: CoreProjectionPending, kept: CoreProjectionPending)
    ) -> CoreProjectionPending? {
        let latestTimed = Self.latestTimedOccurrence(in: resolved.folded)
        guard let commands = Self.retainedDomain(
            pending: pending.commands,
            folded: resolved.folded.commands,
            kept: resolved.kept.commands,
            latestTimed: latestTimed,
            clock: CheckpointClock.init
        ), commandsNameLiveTimers(commands, foldedCommands: resolved.folded.commands),
              let tasks = Self.retainedDomain(
            pending: pending.taskOperations,
            folded: resolved.folded.taskOperations,
            kept: resolved.kept.taskOperations,
            latestTimed: latestTimed,
            clock: CheckpointClock.init
        ), let autoStarts = Self.retainedDomain(
            pending: pending.autoStartOperations,
            folded: resolved.folded.autoStartOperations,
            kept: resolved.kept.autoStartOperations,
            latestTimed: latestTimed,
            clock: CheckpointClock.init
        ), let selected = Self.retainedDomain(
            pending: pending.selectedTaskOperations,
            folded: resolved.folded.selectedTaskOperations,
            kept: resolved.kept.selectedTaskOperations,
            latestTimed: latestTimed,
            clock: CheckpointClock.init
        ) else {
            return nil
        }
        return CoreProjectionPending(
            commands: commands,
            taskOperations: tasks,
            durationOperations: pending.durationOperations,
            autoStartOperations: autoStarts,
            selectedTaskOperations: selected
        )
    }

    private func sourceMatches(current: CoreProjectionBase, selectionQueued: Bool) -> Bool {
        current.canonicalTimer == source.canonicalTimer
            && current.history == source.history
            && current.tasks == source.tasks
            && current.autoStartBreaks == source.autoStartBreaks
            && (selectionQueued || current.selectedTaskId == source.selectedTaskId)
    }

    private func resolveCoveredItems(
        from pending: CoreProjectionPending
    ) -> (folded: CoreProjectionPending, kept: CoreProjectionPending)? {
        guard let folded = Self.pick(ids: foldedIDs, from: pending),
              let kept = Self.pick(ids: keptIDs, from: pending),
              Self.areDisjoint(foldedIDs, keptIDs) else {
            return nil
        }
        return (folded, kept)
    }

    private func commandsNameLiveTimers(
        _ retained: [CoreTimerCommand],
        foldedCommands: [CoreTimerCommand]
    ) -> Bool {
        let keptSet = Set(keptIDs.commands)
        var foldedTimers = Set<String>()
        if let id = source.canonicalTimer?.id { foldedTimers.insert(id) }
        for row in source.history {
            foldedTimers.insert(row.timerId)
            foldedTimers.insert(row.id)
        }
        for row in base.history {
            foldedTimers.insert(row.timerId)
            foldedTimers.insert(row.id)
        }
        for cmd in foldedCommands { foldedTimers.insert(cmd.timerId) }
        let canonical = base.canonicalTimer?.id
        return retained.allSatisfy { cmd in
            keptSet.contains(cmd.id) || cmd.timerId == canonical || !foldedTimers.contains(cmd.timerId)
        }
    }

    private static func latestTimedOccurrence(in folded: CoreProjectionPending) -> Date? {
        let commandDates = folded.commands.map(\.occurredAt)
        let taskDates = folded.taskOperations.map(\.occurredAt)
        return (commandDates + taskDates).max()
    }

    private static func retainedDomain<Item: Equatable>(
        pending: [Item],
        folded: [Item],
        kept: [Item],
        latestTimed: Date?,
        clock: (Item) -> CheckpointClock
    ) -> [Item]? {
        var byID: [String: Item] = [:]
        for item in pending {
            let id = clock(item).id
            if byID[id] != nil { return nil }
            byID[id] = item
        }
        guard folded.allSatisfy({ byID[clock($0).id] == $0 }),
              kept.allSatisfy({ byID[clock($0).id] == $0 }) else {
            return nil
        }
        let foldedSet = Set(folded.map { clock($0).id })
        let keptSet = Set(kept.map { clock($0).id })
        let newestFolded = folded.map(clock).max()
        for item in pending {
            let itemClock = clock(item)
            if foldedSet.contains(itemClock.id) || keptSet.contains(itemClock.id) { continue }
            if let newestFolded, itemClock <= newestFolded { return nil }
            if itemClock.timed, let latestTimed, itemClock.occurredAt < latestTimed { return nil }
        }
        return pending.filter { !foldedSet.contains(clock($0).id) }
    }

    private static func areDisjoint(
        _ lhs: PersistedCheckpointIDs,
        _ rhs: PersistedCheckpointIDs
    ) -> Bool {
        Set(lhs.commands).isDisjoint(with: rhs.commands)
            && Set(lhs.taskOperations).isDisjoint(with: rhs.taskOperations)
            && Set(lhs.autoStartOperations).isDisjoint(with: rhs.autoStartOperations)
            && Set(lhs.selectedTaskOperations).isDisjoint(with: rhs.selectedTaskOperations)
    }

    static func ids(of pending: CoreProjectionPending) -> PersistedCheckpointIDs {
        PersistedCheckpointIDs(
            commands: pending.commands.map(\.id),
            taskOperations: pending.taskOperations.map(\.id),
            autoStartOperations: pending.autoStartOperations.map(\.id),
            selectedTaskOperations: pending.selectedTaskOperations.map(\.id)
        )
    }

    static func pick(
        ids: PersistedCheckpointIDs,
        from pending: CoreProjectionPending
    ) -> CoreProjectionPending? {
        guard let commands = pickAll(ids: ids.commands, from: pending.commands, key: \.id),
              let tasks = pickAll(ids: ids.taskOperations, from: pending.taskOperations, key: \.id),
              let autoStarts = pickAll(ids: ids.autoStartOperations, from: pending.autoStartOperations, key: \.id),
              let selected = pickAll(ids: ids.selectedTaskOperations, from: pending.selectedTaskOperations, key: \.id) else {
            return nil
        }
        return CoreProjectionPending(
            commands: commands,
            taskOperations: tasks,
            durationOperations: [],
            autoStartOperations: autoStarts,
            selectedTaskOperations: selected
        )
    }

    private static func pickAll<Item>(
        ids: [String],
        from items: [Item],
        key: (Item) -> String
    ) -> [Item]? {
        var byID: [String: Item] = [:]
        for item in items {
            let id = key(item)
            if byID[id] != nil { return nil }
            byID[id] = item
        }
        var picked: [Item] = []
        var seen = Set<String>()
        for id in ids {
            guard seen.insert(id).inserted, let item = byID[id] else { return nil }
            picked.append(item)
        }
        return picked
    }

    private static func contentDigest(
        folded: CoreProjectionPending,
        kept: CoreProjectionPending
    ) throws -> String {
        struct Payload: Encodable {
            let folded: CoreProjectionPending
            let kept: CoreProjectionPending
        }
        let data = try JSONEncoder.api.encode(Payload(folded: folded, kept: kept))
        return hexString(SHA256.hash(data: data))
    }

    private static func hexString(_ digest: SHA256.Digest) -> String {
        let hexDigits: StaticString = "0123456789abcdef"
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 64) { buffer in
            var index = 0
            hexDigits.withUTF8Buffer { digits in
                for byte in digest {
                    buffer[index] = digits[Int(byte >> 4)]
                    buffer[index + 1] = digits[Int(byte & 0x0F)]
                    index += 2
                }
            }
            return String(decoding: buffer, as: UTF8.self)
        }
    }
}

struct CheckpointClock: Comparable, Equatable, Sendable {
    let wallMs: Int64
    let counter: Int64
    let deviceID: String
    let id: String
    let occurredAt: Date
    let timed: Bool

    init(_ command: CoreTimerCommand) {
        wallMs = command.hlcWallMs
        counter = command.hlcCounter
        deviceID = command.deviceId
        id = command.id
        occurredAt = command.occurredAt
        timed = true
    }

    init(_ operation: CoreTaskOperation) {
        wallMs = operation.hlcWallMs
        counter = operation.hlcCounter
        deviceID = operation.deviceId
        id = operation.id
        occurredAt = operation.occurredAt
        timed = true
    }

    init(_ operation: CoreAutoStartOperation) {
        wallMs = operation.hlcWallMs
        counter = operation.hlcCounter
        deviceID = operation.deviceId
        id = operation.id
        occurredAt = operation.occurredAt
        timed = false
    }

    init(_ operation: CoreSelectedTaskOperation) {
        wallMs = operation.hlcWallMs
        counter = operation.hlcCounter
        deviceID = operation.deviceId
        id = operation.id
        occurredAt = operation.occurredAt
        timed = false
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.wallMs != rhs.wallMs { return lhs.wallMs < rhs.wallMs }
        if lhs.counter != rhs.counter { return lhs.counter < rhs.counter }
        if lhs.deviceID != rhs.deviceID {
            return lhs.deviceID.utf8.lexicographicallyPrecedes(rhs.deviceID.utf8)
        }
        return lhs.id.utf8.lexicographicallyPrecedes(rhs.id.utf8)
    }
}

/// R55-AP14: bounded checkpoint folder for signed-out / on-device queues.
/// Each interactive mutation folds at most one bounded step (with capped
/// window doubling if a chunk lacks a resting boundary), never an unbounded loop.
final class ProjectionCheckpointFolder {
    static let defaultFoldThreshold = 32
    static let defaultFoldChunk = 32
    static let maxWindowAttemptsPerStep = 3

    let foldThreshold: Int
    let foldChunk: Int
    private var nextFoldAtRetainedCount = 0

    init(
        foldThreshold: Int = defaultFoldThreshold,
        foldChunk: Int = defaultFoldChunk
    ) {
        self.foldThreshold = foldThreshold
        self.foldChunk = foldChunk
    }

    func resetBackoff() {
        nextFoldAtRetainedCount = 0
    }

    @discardableResult
    func foldStep(
        base: CoreProjectionBase,
        pending: CoreProjectionPending,
        now: Date,
        checkpoint: inout PersistedProjectionCheckpoint?,
        using core: SharedCore
    ) throws -> Bool {
        let reduced = checkpoint?.reduce(current: base, pending: pending)
        if checkpoint != nil && reduced == nil {
            checkpoint = nil
            nextFoldAtRetainedCount = 0
        }
        let activeBase = reduced?.base ?? base
        let activePending = reduced?.pending ?? pending
        let retained = foldableCount(activePending)
        guard retained > foldThreshold, retained >= nextFoldAtRetainedCount else { return false }
        let keptIDs = checkpoint?.keptIDs ?? .empty
        var window = foldChunk
        for _ in 0..<Self.maxWindowAttemptsPerStep {
            let chunk = oldestChunk(from: activePending, keptIDs: keptIDs, window: window)
            let isWhole = foldableCount(chunk) >= retained
            if let next = try attemptFold(
                source: checkpoint?.source ?? base,
                previous: checkpoint,
                activeBase: activeBase,
                chunk: chunk,
                fullBase: base,
                fullPending: pending,
                now: now,
                using: core
            ) {
                checkpoint = next
                nextFoldAtRetainedCount = 0
                return true
            }
            if isWhole {
                nextFoldAtRetainedCount = retained + foldThreshold
                return false
            }
            window *= 2
        }
        return false
    }

    private func attemptFold(
        source: CoreProjectionBase,
        previous: PersistedProjectionCheckpoint?,
        activeBase: CoreProjectionBase,
        chunk: CoreProjectionPending,
        fullBase: CoreProjectionBase,
        fullPending: CoreProjectionPending,
        now: Date,
        using core: SharedCore
    ) throws -> PersistedProjectionCheckpoint? {
        let result = try core.checkpointProjection(CoreProjectionInput(
            base: activeBase,
            pending: chunk,
            now: now
        ))
        let newlyFolded = PersistedCheckpointIDs(
            commands: result.folded.commands,
            taskOperations: result.folded.taskOperations,
            autoStartOperations: result.folded.autoStartOperations,
            selectedTaskOperations: result.folded.selectedTaskOperations
        )
        guard !newlyFolded.isEmpty else { return nil }
        let allFoldedIDs = (previous?.foldedIDs ?? .empty).appending(newlyFolded)
        let keptIDs = subtract(ids: newlyFolded, from: chunk)
        guard let allFolded = PersistedProjectionCheckpoint.pick(ids: allFoldedIDs, from: fullPending),
              let kept = PersistedProjectionCheckpoint.pick(ids: keptIDs, from: fullPending) else {
            return nil
        }
        let candidate = try PersistedProjectionCheckpoint.make(
            source: source,
            base: result.checkpoint,
            folded: allFolded,
            kept: kept
        )
        guard candidate.reduce(current: fullBase, pending: fullPending) != nil else { return nil }
        return candidate
    }

    private func foldableCount(_ pending: CoreProjectionPending) -> Int {
        pending.commands.count
            + pending.taskOperations.count
            + pending.autoStartOperations.count
            + pending.selectedTaskOperations.count
    }

    private func oldestChunk(
        from pending: CoreProjectionPending,
        keptIDs: PersistedCheckpointIDs,
        window: Int
    ) -> CoreProjectionPending {
        let keptSet = Set(
            keptIDs.commands + keptIDs.taskOperations
                + keptIDs.autoStartOperations + keptIDs.selectedTaskOperations
        )
        let clocks = pending.commands.map(CheckpointClock.init)
            + pending.taskOperations.map(CheckpointClock.init)
            + pending.autoStartOperations.map(CheckpointClock.init)
            + pending.selectedTaskOperations.map(CheckpointClock.init)
        let room = max(0, window - keptSet.count)
        let extra = clocks.filter { !keptSet.contains($0.id) }.sorted().prefix(room).map(\.id)
        let chosen = keptSet.union(extra)
        return CoreProjectionPending(
            commands: pending.commands.filter { chosen.contains($0.id) },
            taskOperations: pending.taskOperations.filter { chosen.contains($0.id) },
            durationOperations: [],
            autoStartOperations: pending.autoStartOperations.filter { chosen.contains($0.id) },
            selectedTaskOperations: pending.selectedTaskOperations.filter { chosen.contains($0.id) }
        )
    }

    private func subtract(
        ids folded: PersistedCheckpointIDs,
        from chunk: CoreProjectionPending
    ) -> PersistedCheckpointIDs {
        let foldedCmds = Set(folded.commands)
        let foldedTasks = Set(folded.taskOperations)
        let foldedAuto = Set(folded.autoStartOperations)
        let foldedSelected = Set(folded.selectedTaskOperations)
        return PersistedCheckpointIDs(
            commands: chunk.commands.map(\.id).filter { !foldedCmds.contains($0) },
            taskOperations: chunk.taskOperations.map(\.id).filter { !foldedTasks.contains($0) },
            autoStartOperations: chunk.autoStartOperations.map(\.id).filter { !foldedAuto.contains($0) },
            selectedTaskOperations: chunk.selectedTaskOperations.map(\.id).filter { !foldedSelected.contains($0) }
        )
    }
}

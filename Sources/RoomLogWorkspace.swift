import Foundation

/// How a room starts its event log and records the edits of this device in it.
extension IrohRoomWorkspace {
    /// Whether the room has something to show. A room whose join never
    /// finished has neither a log nor a saved state of an older version.
    var hasSharedState: Bool { roomLog != nil || startsFromSavedState }

    /// The room state at `now`.
    func projectedState(at now: Date) throws -> PersistedTimerState {
        guard let roomLog else { return roomState }
        var shown = roomState
        try Self.install(roomLog, into: &shown, core: SharedCore.bundled(), now: now)
        return shown
    }

    /// Starts the event log of the room. A room of an older version starts
    /// from what it showed last. `completions` and `plans` are the Done marks
    /// and the day plans of an open room, which its state does not hold. The
    /// newer one of a plan here and a plan in its old records stays.
    mutating func startLog(
        completions: [TaskCompletionEdit] = [], plans: [TaskPlan] = [], core: SharedCore, now: Date
    ) throws {
        guard roomLog == nil else { return }
        guard startsFromSavedState else {
            // The join never finished, so the room state is still a copy of
            // the workspace of this device. Its tasks are not the room's.
            roomState.knownTasks = []
            return try Self.install(emptyLog, into: &roomState, core: core, now: now)
        }
        let newest = TaskPlan.newest(of: savedPlans + plans)
        try startLog(from: RoomLogSeed(roomState, completions: completions, plans: newest), core: core, now: now)
    }

    mutating func startLog(from seed: RoomLogSeed, core: SharedCore, now: Date) throws {
        try Self.install(seededLog(from: seed, core: core), into: &roomState, core: core, now: now)
        startsFromSavedState = false
        savedPlans = []
    }

    /// Records actions that the log does not have yet. Throws if Core refuses
    /// one of them, and then nothing is recorded.
    mutating func record(_ actions: [(String?, [String: Any])], core: SharedCore, now: Date) throws {
        guard let log = roomLog else { throw IrohProtocolError.notFound }
        guard let nowMs = WireBounds.physicalMilliseconds(for: now) else { throw AppError.invalidResponse }
        let known = try log.eventIDs()
        let next = try EventLogRuntime.recordedLog(
            actions.filter { id, _ in id.map { !known.contains($0) } ?? true },
            in: log, coreCall: EventLogRuntime.makeCoreCall(core), nowMs: nowMs
        ).log
        try Self.install(next, into: &roomState, core: core, now: now)
    }

    /// Records what `captured` still has to publish. The stored log counts,
    /// because a peer can have changed it since `captured` was read.
    mutating func recordPending(
        from captured: PersistedTimerState, legacyDoneTasks: Set<UUID>, core: SharedCore, now: Date
    ) throws {
        guard let log = roomLog else { throw IrohProtocolError.notFound }
        let committed = roomState.irohLegacyTaskMigration
        let coreCall = EventLogRuntime.makeCoreCall(core)
        let doneMarks = captured.tasks.map(\.id).filter(legacyDoneTasks.contains).map {
            EventLogRuntime.taskCompletionAction(taskID: $0, done: true)
        }
        let actions = try EventLogRuntime.extractActions(from: captured, coreCall: coreCall) + doneMarks
        roomState = captured
        // A new install identity must not write under the old one, whose
        // sequence numbers another device can still use.
        roomState.eventLogState = log.deviceID == captured.deviceId
            ? log
            : try DeviceInstallIdentity.rotated(log, to: captured.deviceId, coreCall: coreCall)
        try record(actions, core: core, now: now)
        EventLogRuntime.showFocusAfterEndedBreak(actions, in: &roomState)
        guard let migration = roomState.irohLegacyTaskMigration, migration != committed else { return }
        guard migration.holdsOnlyPendingOperations(of: captured),
              try roomLog?.eventIDs().isSuperset(of: migration.operationIDs) == true else {
            throw IrohProtocolError.invalidMessage("legacy tasks are missing from the room log")
        }
    }

    /// Applies what a peer sent. Returns whether a user can see a change.
    mutating func applyLogDelta(_ delta: [String: Any], core: SharedCore, now: Date) throws -> Bool {
        guard let nowMs = WireBounds.physicalMilliseconds(for: now) else { throw AppError.invalidResponse }
        guard let log = roomLog else { throw IrohProtocolError.notFound }
        let engine = try roomLogEngine(core: core)
        try engine.applyRoomDelta(delta, nowMs: nowMs)
        try engine.maybeCompactLocal(nowMs: nowMs)
        let next = try engine.persistedState(
            ownerID: log.ownerID, active: true, cutoverRevision: nil,
            divergenceHealing: log.divergenceHealing ?? false,
            healingStagingJSON: log.healingStagingJSON
        )
        var withOldCursors = next
        withOldCursors.peerCursorsJSON = log.peerCursorsJSON
        guard withOldCursors != log else {
            roomState.eventLogState = next
            return false
        }
        try Self.install(next, into: &roomState, core: core, now: now)
        return true
    }

    func roomLogEngine(core: SharedCore) throws -> EventLogSyncEngine {
        guard let log = roomLog else { throw IrohProtocolError.notFound }
        return try EventLogSyncEngine(persisted: log, coreCall: EventLogRuntime.makeCoreCall(core))
    }

    private static func install(
        _ log: PersistedEventLogState, into state: inout PersistedTimerState, core: SharedCore, now: Date
    ) throws {
        guard let nowMs = WireBounds.physicalMilliseconds(for: now) else { throw AppError.invalidResponse }
        try RoomLogProjection.install(
            log, into: &state, coreCall: EventLogRuntime.makeCoreCall(core), nowMs: nowMs
        )
    }

    // MARK: - Seed

    private var emptyLog: PersistedEventLogState {
        var log = PersistedEventLogState.initial(
            ownerID: Self.logOwner(roomID: roomID), deviceID: roomState.deviceId, cutoverRevision: 0
        )
        log.active = true
        log.cutoverRevision = nil
        return log
    }

    /// Later events have to be dated after the seed, or Core would sort them
    /// behind it.
    private func seededLog(from seed: RoomLogSeed, core: SharedCore) throws -> PersistedEventLogState {
        let input = try JSONEncoder.api.encode(["state": seed])
        let output = try core.dispatchRawJSON(
            "eventLog.seedSnapshot.v1", inputJSON: String(decoding: input, as: UTF8.self)
        )
        guard let object = try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any],
              let snapshot = object["snapshot"] as? [String: Any],
              let latestMs = (snapshot["compactedAtMs"] as? NSNumber)?.int64Value else {
            throw AppError.invalidResponse
        }
        var log = emptyLog
        log.snapshotJSON = String(decoding: try JSONSerialization.data(withJSONObject: snapshot, options: .sortedKeys), as: UTF8.self)
        log.maxAtMs = latestMs
        return log
    }
}

extension PersistedEventLogState {
    /// Whether this is the log of a sync room and not of an account.
    var belongsToRoom: Bool { active && ownerID?.hasPrefix(IrohRoomWorkspace.logOwner(roomID: "")) == true }

    /// The events that the log still lists. Compacted events are not among them.
    func eventIDs() throws -> Set<String> {
        var ids: Set<String> = []
        for json in [syncedEventsJSON, pendingEventsJSON] {
            guard let events = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
                throw AppError.invalidResponse
            }
            ids.formUnion(events.keys)
        }
        return ids
    }
}

extension IrohReplicationState {
    /// A room that an older version created inside another room holds the
    /// workspace of that other room as the one to return to. The other room
    /// still has the workspace of this device, unless it has the same mistake
    /// and is repaired first.
    mutating func restoreOwnWorkspaces() {
        let oldestFirst = rooms.indices.sorted { rooms[$0].createdAt < rooms[$1].createdAt }
        var visited: Set<Int> = []
        func restore(_ index: Int) {
            guard visited.insert(index).inserted else { return }
            let held = rooms[index].returnState
            // A name is exact, even if the clock moved back between the two rooms.
            let named = oldestFirst.first { $0 != index && rooms[$0].isNamed(by: held) }
            let earlier = oldestFirst.prefix { $0 != index }
            guard let outer = named ?? earlier.last(where: { rooms[$0].hasBoard(of: held) }) else { return }
            restore(outer)
            // If this device had the same board, `held` can be its newer workspace.
            guard !rooms[outer].hasBoard(of: rooms[outer].returnState) else { return }
            rooms[index].returnState = rooms[outer].returnState
        }
        oldestFirst.forEach(restore)
    }
}

private extension IrohRoomWorkspace {
    /// Whether `other` is a workspace that this room showed on its log.
    func isNamed(by other: PersistedTimerState) -> Bool {
        other.eventLogState.map { $0.active && $0.ownerID == Self.logOwner(roomID: roomID) } ?? false
    }

    /// Whether `other` can be a workspace that this room showed before it had
    /// a log. Only a board that stayed the same can tell.
    func hasBoard(of other: PersistedTimerState) -> Bool {
        other.eventLogState == nil
            && startsFromSavedState && other.cachedUser == returnState.cachedUser
            && other.revision == 0 && !other.hasPendingOperations
            && !(other.tasks.isEmpty && other.history.isEmpty)
            && other.tasks == roomState.tasks && other.history == roomState.history
            && other.canonicalTimer == roomState.canonicalTimer
    }
}

private extension PersistedTimerState {
    var hasPendingOperations: Bool {
        !(pendingCommands.isEmpty && pendingTaskOperations.isEmpty && pendingDurationOperations.isEmpty
            && pendingAutoStartOperations.isEmpty && pendingSelectedTaskOperations.isEmpty)
    }
}

/// What a room shows before its log has an event.
struct RoomLogSeed: Encodable, Equatable, Sendable {
    let canonicalTimer: CanonicalTimer?
    let history: [HistoryItem]
    let tasks: [FocusTask]
    let taskCompletions: [TaskCompletionEdit]
    let taskPlans: [TaskPlan]
    let durationsMs: DurationValues
    let autoStartBreaks: Bool
    let selectedTaskId: String?

    init(_ shown: PersistedTimerState, completions: [TaskCompletionEdit] = [], plans: [TaskPlan] = []) {
        self.init(
            canonicalTimer: shown.canonicalTimer, history: shown.history, tasks: shown.tasks,
            taskCompletions: completions, taskPlans: plans, durationsMs: shown.canonicalDurations(),
            autoStartBreaks: shown.autoStartBreaks,
            selectedTaskId: shown.canonicalSelectedTaskID?.uuidString.lowercased()
        )
    }

    init(
        canonicalTimer: CanonicalTimer?, history: [HistoryItem], tasks: [FocusTask],
        taskCompletions: [TaskCompletionEdit] = [], taskPlans: [TaskPlan] = [],
        durationsMs: DurationValues, autoStartBreaks: Bool, selectedTaskId: String? = nil
    ) {
        let live = Set(tasks.map(\.id))
        self.canonicalTimer = canonicalTimer
        self.history = history
        self.tasks = tasks
        self.taskCompletions = taskCompletions.filter { live.contains($0.taskId) }
        self.taskPlans = taskPlans.filter { plan in
            // Core refuses a plan that has neither a value nor an edit time.
            UUID(uuidString: plan.taskId).map(live.contains) == true
                && (plan.updatedAtMs > 0 || plan.day != nil || plan.estimate != nil)
        }
        self.durationsMs = durationsMs
        self.autoStartBreaks = autoStartBreaks
        self.selectedTaskId = selectedTaskId
    }

    var isValid: Bool {
        IrohSnapshotValidation.isValid(
            timer: canonicalTimer, history: history, tasks: tasks, durations: durationsMs
        ) && (selectedTaskId.map(IrohProtocolV1.isValidIdentifier) ?? true)
    }
}

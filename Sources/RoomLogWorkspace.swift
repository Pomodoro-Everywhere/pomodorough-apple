import Foundation

/// How a room starts its event log and records the edits of this device in it.
extension IrohRoomWorkspace {
    /// Whether the room has something to show. A room whose join never
    /// finished has neither a log nor a genesis record.
    var hasSharedState: Bool { roomLog != nil || genesis?.isValid == true }

    /// The room state at `now`, from the log or from the old records.
    func projectedState(at now: Date) throws -> PersistedTimerState {
        guard let roomLog else { return try IrohRoomProjection.project(self, at: now) }
        var shown = roomState
        try Self.install(roomLog, into: &shown, core: SharedCore.bundled(), now: now)
        return shown
    }

    /// Moves the room to the event log. The log replaces the old records, so
    /// a conflict between them no longer matters. `completions` are the Done
    /// marks of an open room, which the records do not hold.
    mutating func startLog(completions: [TaskCompletionEdit] = [], core: SharedCore, now: Date) throws {
        guard roomLog == nil else { return }
        let log = try firstLog(completions: completions, core: core, now: now)
        // Tasks this device knows from its own workspace are not the room's.
        if genesis == nil { roomState.knownTasks = [] }
        try Self.install(log, into: &roomState, core: core, now: now)
        records = []
        conflict = nil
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
        guard let migration = roomState.irohLegacyTaskMigration, migration != committed else { return }
        let pending = IrohLegacyTaskMigration(
            roomID: roomID, source: migration.source, state: captured
        ).records
        guard migration.records.allSatisfy(pending.contains),
              try roomLog?.eventIDs().isSuperset(of: migration.records.map(\.id)) == true else {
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

    private func firstLog(
        completions: [TaskCompletionEdit], core: SharedCore, now: Date
    ) throws -> PersistedEventLogState {
        // Without a genesis record the join never finished, and the room state
        // is still a copy of the workspace of this device.
        guard genesis != nil else { return emptyLog }
        // Records that contradict each other project nothing new, so such a
        // room keeps what it showed last.
        let shown = conflict == nil ? try stateBeforeOwnSessionRanOut(at: now) : roomState
        return try seededLog(from: shown, completions: completions, core: core)
    }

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
    private func seededLog(
        from shown: PersistedTimerState, completions: [TaskCompletionEdit], core: SharedCore
    ) throws -> PersistedEventLogState {
        let input = try JSONEncoder.api.encode(
            RoomLogSeed(state: .init(shown, completions: completions, plans: latestTaskPlans()))
        )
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

    /// A session of this device that ran out while the app was closed has to
    /// stay open: only its owner ends it, starts the break and announces it.
    private func stateBeforeOwnSessionRanOut(at now: Date) throws -> PersistedTimerState {
        let shown = try IrohRoomProjection.project(self, at: now)
        let ownEnds = shown.history.filter { roomState.localTimerOwners[$0.timerId] == roomState.deviceId }
        for row in ownEnds {
            guard let end = row.completedAt else { continue }
            let earlier = try IrohRoomProjection.project(self, at: end.addingTimeInterval(-0.001))
            // A recorded end completes the session at any time.
            if let timer = earlier.canonicalTimer, timer.id == row.timerId, timer.status == .running {
                return earlier
            }
        }
        return shown
    }

    private func latestTaskPlans() -> [TaskPlan] {
        let plans = records.compactMap { stored -> TaskPlan? in
            guard case .taskPlan(let operation) = stored.record.payload else { return nil }
            return operation.taskPlan
        }
        return Dictionary(grouping: plans, by: \.taskId).values.compactMap { edits in
            edits.max { ($0.updatedAtMs, $0.editId) < ($1.updatedAtMs, $1.editId) }
        }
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

/// Input of Core's `eventLog.seedSnapshot.v1`.
private struct RoomLogSeed: Encodable {
    struct State: Encodable {
        let canonicalTimer: CanonicalTimer?
        let history: [HistoryItem]
        let tasks: [FocusTask]
        let taskCompletions: [TaskCompletionEdit]
        let taskPlans: [TaskPlan]
        let durationsMs: DurationValues
        let autoStartBreaks: Bool
        let selectedTaskId: String?

        init(_ shown: PersistedTimerState, completions: [TaskCompletionEdit], plans: [TaskPlan]) {
            let live = Set(shown.tasks.map(\.id))
            canonicalTimer = shown.canonicalTimer
            history = shown.history
            tasks = shown.tasks
            taskCompletions = completions.filter { live.contains($0.taskId) }
            taskPlans = plans
            durationsMs = shown.canonicalDurations()
            autoStartBreaks = shown.autoStartBreaks
            selectedTaskId = shown.canonicalSelectedTaskID?.uuidString.lowercased()
        }
    }

    let state: State
}

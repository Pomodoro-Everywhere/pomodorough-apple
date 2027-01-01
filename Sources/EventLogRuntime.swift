import CryptoKit
import Foundation

struct EventLogHeadHint: Equatable, Sendable {
    let logEpoch: Int64
    let headSeq: Int64
}

struct SSEEventLogHeadDecoder: Sendable {
    static let maximumLineBytes = SSERevisionStreamDecoder.maximumLineBytes
    static let maximumEventBytes = SSERevisionStreamDecoder.maximumEventBytes

    private let lineLimit: Int
    private let eventLimit: Int
    private var lineBytes = Data()
    private var hasPendingCarriageReturn = false
    private var eventBytes = 0
    private var eventName: String?
    private var dataLines: [String] = []

    init(
        lineLimit: Int = Self.maximumLineBytes,
        eventLimit: Int = Self.maximumEventBytes
    ) {
        precondition(lineLimit > 0 && eventLimit > 0)
        self.lineLimit = lineLimit
        self.eventLimit = eventLimit
    }

    mutating func consume(byte: UInt8) throws -> EventLogHeadHint? {
        if byte != 0x0A {
            if hasPendingCarriageReturn { try appendLineByte(0x0D) }
            hasPendingCarriageReturn = byte == 0x0D
            if !hasPendingCarriageReturn { try appendLineByte(byte) }
            return nil
        }
        hasPendingCarriageReturn = false
        let isEventBoundary = lineBytes.isEmpty
        if !isEventBoundary { eventBytes += lineBytes.count }
        let line = String(decoding: lineBytes, as: UTF8.self)
        lineBytes.removeAll(keepingCapacity: true)
        let hint = consumeLine(line)
        if isEventBoundary { eventBytes = 0 }
        return hint
    }

    private mutating func appendLineByte(_ byte: UInt8) throws {
        guard lineBytes.count < lineLimit else { throw SSERevisionStreamError.lineLimitExceeded }
        guard lineBytes.count < eventLimit - eventBytes else { throw SSERevisionStreamError.eventLimitExceeded }
        lineBytes.append(byte)
    }

    private mutating func consumeLine(_ line: String) -> EventLogHeadHint? {
        if line.isEmpty {
            defer {
                eventName = nil
                dataLines.removeAll(keepingCapacity: true)
            }
            guard eventName == nil || eventName == "head" else { return nil }
            let raw = dataLines.joined(separator: "\n")
            guard !raw.isEmpty,
                  let obj = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
                  let epoch = Self.strictInt64(obj["logEpoch"]),
                  let seq = Self.strictInt64(obj["headSeq"]),
                  epoch >= 1, seq >= 0 else { return nil }
            return EventLogHeadHint(logEpoch: epoch, headSeq: seq)
        }
        if line.hasPrefix(":") { return nil }
        if line.hasPrefix("event:") {
            eventName = Self.fieldValue(line, prefixLength: 6)
        } else if line.hasPrefix("data:") {
            dataLines.append(Self.fieldValue(line, prefixLength: 5))
        }
        return nil
    }

    private static func fieldValue(_ line: String, prefixLength: Int) -> String {
        var value = String(line.dropFirst(prefixLength))
        if value.first == " " { value.removeFirst() }
        return value
    }

    private static func validateSnapshotField(_ raw: Any?) throws -> Bool {
        guard let raw, !(raw is NSNull) else { return false }
        guard raw is [String: Any] else { throw AppError.invalidResponse }
        return true
    }

    private static func strictInt64(_ raw: Any?) -> Int64? {
        guard let num = raw as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else { return nil }
        return num.int64Value
    }
}

struct EventLogProjectedTaskCompletion: Decodable, Equatable, Sendable {
    let taskId: UUID
    let done: Bool
    let editId: String
    let updatedAtMs: Int64
}

struct EventLogReduceProjection: Decodable, Sendable {
    struct SealedMonth: Decodable, Sendable {
        let segmentId: String
    }

    let canonicalTimer: CanonicalTimer?
    let history: [HistoryItem]
    /// The sealed months whose rows `history` leaves out.
    let historySegments: [SealedMonth]?
    let tasks: [FocusTask]
    let durationsMs: DurationValues
    let autoStartBreaks: Bool
    let selectedTaskId: String?
    let taskCompletions: [EventLogProjectedTaskCompletion]?
    let taskPlans: [TaskPlan]?
}

struct EventLogSyncOutcome: Equatable, Sendable {
    let hasMore: Bool
    let pendingCount: Int
    let activated: Bool
    let logEpoch: Int64
    let lastSeq: Int64
    let serverTimeMs: Int64
    let rejectedIDs: [String]
    let taskCompletions: [EventLogProjectedTaskCompletion]
    let taskPlans: [TaskPlan]
    var restampedCount: Int = 0
    var retrySuggested: Bool = false
    var divergence: EventLogFingerprintMismatch? = nil
    var more: Bool { hasMore || retrySuggested || pendingCount > 0 }
}

enum EventLogRuntime {
    static func beginAdoption(
        state: inout PersistedTimerState,
        cutoverRevision: Int64,
        hasPendingBoardEdits: Bool
    ) throws {
        guard cutoverRevision >= 0 else { throw AppError.invalidResponse }
        if state.eventLogState?.active == true { return }
        guard isLegacyQueueDrained(state: state, hasPendingBoardEdits: hasPendingBoardEdits) else {
            throw AppError.conflict("Drain pending changes before cutover.")
        }
        state.outgoingSyncClaim = nil
        state.eventLogState = PersistedEventLogState.initial(
            ownerID: state.cachedUser?.id,
            deviceID: state.deviceId,
            cutoverRevision: cutoverRevision
        )
    }

    static func isLegacyQueueDrained(
        state: PersistedTimerState,
        hasPendingBoardEdits: Bool
    ) -> Bool {
        if hasPendingBoardEdits { return false }
        if !state.pendingCommands.isEmpty || !state.pendingTaskOperations.isEmpty
            || !state.pendingDurationOperations.isEmpty || !state.pendingAutoStartOperations.isEmpty
            || !state.pendingSelectedTaskOperations.isEmpty {
            return false
        }
        if let claim = state.outgoingSyncClaim {
            let emptyClaim = claim.commands.isEmpty && claim.taskOperations.isEmpty
                && claim.durationOperations.isEmpty && (claim.autoStartOperations ?? []).isEmpty
                && claim.selectedTaskOperations.isEmpty
            if !emptyClaim { return false }
        }
        return true
    }

    private struct HealingStaging: Codable {
        var lastSeq: Int64
        var snapshotJSON: String?
        var syncedEventsJSON: String

        static let initial = Self(lastSeq: 0, snapshotJSON: nil, syncedEventsJSON: "{}")

        func encoded() throws -> String {
            let data = try JSONEncoder().encode(self)
            return String(decoding: data, as: UTF8.self)
        }

        static func decoded(from raw: String?) -> Self? {
            guard let raw, let data = raw.data(using: .utf8) else { return nil }
            return try? JSONDecoder().decode(Self.self, from: data)
        }
    }

    static func buildSyncRequestData(
        state: PersistedTimerState,
        coreCall: @escaping EventLogSyncEngine.CoreCall
    ) throws -> (request: [String: Any], body: Data) {
        guard let persisted = state.eventLogState else {
            throw AppError.invalidResponse
        }
        let source = persistedForSyncRequest(persisted)
        let engine = try EventLogSyncEngine(persisted: source, coreCall: coreCall)
        let wantFingerprint = persisted.active && persisted.pendingEventCount == 0
        var request = engine.buildSyncRequest(includeFingerprint: wantFingerprint)
        if !persisted.active {
            guard let rev = persisted.cutoverRevision else { throw AppError.invalidResponse }
            request["cutoverRevision"] = rev
        }
        let body = try JSONSerialization.data(withJSONObject: request, options: [.sortedKeys])
        return (request, body)
    }

    /// The snapshot that the next page builds on.
    static func snapshotJSONForSyncRequest(_ state: PersistedTimerState) -> String? {
        state.eventLogState.flatMap { persistedForSyncRequest($0).snapshotJSON }
    }

    /// The segments of the shown log and of the log that heals it.
    static func sealedSegmentIDs(_ state: PersistedTimerState) throws -> Set<String> {
        let snapshots = [state.eventLogState?.snapshotJSON, snapshotJSONForSyncRequest(state)]
        return try snapshots.reduce(into: []) { ids, snapshot in
            ids.formUnion(try SealedHistory.refs(inSnapshotJSON: snapshot).keys)
        }
    }

    private static func persistedForSyncRequest(_ persisted: PersistedEventLogState) -> PersistedEventLogState {
        guard let staging = HealingStaging.decoded(from: persisted.healingStagingJSON) else {
            return persisted
        }
        var copy = persisted
        copy.lastSeq = staging.lastSeq
        copy.snapshotJSON = staging.snapshotJSON
        copy.syncedEventsJSON = staging.syncedEventsJSON
        return copy
    }

    static func validatePage(_ page: [String: Any], request: [String: Any]) throws {
        guard let logEpoch = strictInt64(page["logEpoch"]), logEpoch >= 1,
              let baseSeq = strictInt64(page["baseSeq"]), baseSeq >= 0,
              let headSeq = strictInt64(page["headSeq"]), headSeq >= baseSeq,
              let serverTimeMs = strictInt64(page["serverTimeMs"]), serverTimeMs >= 1,
              let hasMore = page["hasMore"] as? Bool,
              let reset = page["reset"] as? Bool,
              let expectedEpoch = strictInt64(request["expectedLogEpoch"]),
              reset == (logEpoch != expectedEpoch) else {
            throw AppError.invalidResponse
        }
        if reset, let originHead = page["originHead"], (strictInt64(originHead) ?? -1) < 0 {
            throw AppError.invalidResponse
        }
        let afterSeq = strictInt64(request["afterSeq"]) ?? 0
        let hasSnap = try validateSnapshotField(page["snapshot"])
        if reset && baseSeq > 0 && !hasSnap {
            throw AppError.invalidResponse
        }
        if !reset && (baseSeq < afterSeq || (baseSeq > afterSeq && !hasSnap)) {
            throw AppError.invalidResponse
        }
        let snapshotProgress = hasSnap && (reset || baseSeq > afterSeq)
        try validateEventsAndAcks(
            page,
            request: request,
            baseSeq: baseSeq,
            headSeq: headSeq,
            hasMore: hasMore,
            hasSnap: hasSnap,
            snapshotProgress: snapshotProgress
        )
    }

    static func applySyncResponse(
        _ responseData: Data,
        request: [String: Any],
        state: inout PersistedTimerState,
        coreCall: @escaping EventLogSyncEngine.CoreCall
    ) throws -> EventLogSyncOutcome {
        guard let persisted = state.eventLogState,
              var page = try JSONSerialization.jsonObject(with: responseData) as? [String: Any] else {
            throw AppError.invalidResponse
        }
        try validatePage(page, request: request)
        // A fold over later events stores a session as completed. This device could then no longer
        // finish its own. A later page folds the same events.
        if let timer = state.canonicalTimer, timer.status == .running, isOwn(timer, in: state) {
            page["compactedSeq"] = nil
        }
        if let staging = HealingStaging.decoded(from: persisted.healingStagingJSON) {
            return try applyHealingSyncResponse(
                page, persisted: persisted, staging: staging, state: &state, coreCall: coreCall
            )
        }
        return try applyNormalSyncResponse(page, persisted: persisted, state: &state, coreCall: coreCall)
    }

    private static func applyNormalSyncResponse(
        _ page: [String: Any],
        persisted: PersistedEventLogState,
        state: inout PersistedTimerState,
        coreCall: @escaping EventLogSyncEngine.CoreCall
    ) throws -> EventLogSyncOutcome {
        let engine = try EventLogSyncEngine(persisted: persisted, coreCall: coreCall)
        let outcome = try engine.applySyncResponseChecked(page)
        let serverTimeMs = strictInt64(page["serverTimeMs"]) ?? 1
        let projection = try projectionKeepingOwnSessionOpen(engine, owners: state, nowMs: serverTimeMs)
        var healing = persisted.divergenceHealing ?? false
        var stagingJSON: String?
        var healed = false
        if outcome.fingerprintMismatch != nil && !healing {
            // Keep live confirmed snapshot/events intact while replacement catch-up stages.
            healing = true
            healed = true
            stagingJSON = try HealingStaging.initial.encoded()
        } else if outcome.fingerprintMismatch == nil && !outcome.hasMore && (page["fingerprint"] as? String) != nil {
            healing = false
        }
        let nowActive = persisted.active || !outcome.hasMore
        state.eventLogState = try engine.persistedState(
            ownerID: persisted.ownerID,
            active: nowActive,
            cutoverRevision: persisted.cutoverRevision,
            divergenceHealing: healing,
            healingStagingJSON: stagingJSON
        )
        installProjection(projection, into: &state)
        return makeOutcome(outcome, engine: engine, persisted: persisted, nowActive: nowActive,
                           serverTimeMs: serverTimeMs, extraHasMore: healed, projection: projection)
    }

    private static func applyHealingSyncResponse(
        _ page: [String: Any],
        persisted: PersistedEventLogState,
        staging: HealingStaging,
        state: inout PersistedTimerState,
        coreCall: @escaping EventLogSyncEngine.CoreCall
    ) throws -> EventLogSyncOutcome {
        let stagingEngine = try EventLogSyncEngine(persisted: persistedForSyncRequest(persisted), coreCall: coreCall)
        let outcome = try stagingEngine.applySyncResponseChecked(page)
        let serverTimeMs = strictInt64(page["serverTimeMs"]) ?? 1
        let nowActive = persisted.active || !outcome.hasMore
        if !outcome.hasMore {
            let projection = try projectionKeepingOwnSessionOpen(stagingEngine, owners: state, nowMs: serverTimeMs)
            let stillHealing = outcome.fingerprintMismatch != nil || (page["fingerprint"] as? String) == nil
            state.eventLogState = try stagingEngine.persistedState(
                ownerID: persisted.ownerID,
                active: nowActive,
                cutoverRevision: persisted.cutoverRevision,
                divergenceHealing: stillHealing,
                healingStagingJSON: nil
            )
            installProjection(projection, into: &state)
            return makeOutcome(outcome, engine: stagingEngine, persisted: persisted, nowActive: nowActive,
                               serverTimeMs: serverTimeMs, extraHasMore: false, projection: projection)
        }
        let nextPersisted = try stagingEngine.persistedState(
            ownerID: persisted.ownerID,
            active: nowActive,
            cutoverRevision: persisted.cutoverRevision,
            divergenceHealing: true,
            healingStagingJSON: nil
        )
        let nextStaging = HealingStaging(
            lastSeq: nextPersisted.lastSeq,
            snapshotJSON: nextPersisted.snapshotJSON,
            syncedEventsJSON: nextPersisted.syncedEventsJSON
        )
        var preserved = nextPersisted
        preserved.lastSeq = persisted.lastSeq
        preserved.snapshotJSON = persisted.snapshotJSON
        preserved.syncedEventsJSON = mergePromotedSyncedEvents(
            baseSyncedJSON: persisted.syncedEventsJSON,
            stagedSyncedJSON: nextPersisted.syncedEventsJSON,
            previousPendingJSON: persisted.pendingEventsJSON
        )
        preserved.healingStagingJSON = try nextStaging.encoded()
        let liveEngine = try EventLogSyncEngine(persisted: preserved, coreCall: coreCall)
        let projection = try projectionKeepingOwnSessionOpen(liveEngine, owners: state, nowMs: serverTimeMs)
        state.eventLogState = preserved
        installProjection(projection, into: &state)
        return makeOutcome(outcome, engine: liveEngine, persisted: persisted, nowActive: nowActive,
                           serverTimeMs: serverTimeMs, extraHasMore: true, projection: projection)
    }

    private static func mergePromotedSyncedEvents(
        baseSyncedJSON: String,
        stagedSyncedJSON: String,
        previousPendingJSON: String
    ) -> String {
        guard let baseData = baseSyncedJSON.data(using: .utf8),
              var merged = (try? JSONSerialization.jsonObject(with: baseData)) as? [String: Any],
              let stagedData = stagedSyncedJSON.data(using: .utf8),
              let staged = (try? JSONSerialization.jsonObject(with: stagedData)) as? [String: Any],
              let pendingData = previousPendingJSON.data(using: .utf8),
              let pending = (try? JSONSerialization.jsonObject(with: pendingData)) as? [String: Any] else {
            return baseSyncedJSON
        }
        var changed = false
        for id in pending.keys {
            if let promoted = staged[id] {
                merged[id] = promoted
                changed = true
            }
        }
        guard changed,
              let encoded = try? JSONSerialization.data(withJSONObject: merged, options: [.sortedKeys]) else {
            return baseSyncedJSON
        }
        return String(decoding: encoded, as: UTF8.self)
    }

    private static func makeOutcome(
        _ outcome: EventLogSyncEngine.ApplyOutcome,
        engine: EventLogSyncEngine,
        persisted: PersistedEventLogState,
        nowActive: Bool,
        serverTimeMs: Int64,
        extraHasMore: Bool,
        projection: EventLogReduceProjection
    ) -> EventLogSyncOutcome {
        EventLogSyncOutcome(
            hasMore: outcome.hasMore || extraHasMore,
            pendingCount: engine.pendingEventCount,
            activated: !persisted.active && nowActive,
            logEpoch: engine.logEpoch,
            lastSeq: engine.lastSeq,
            serverTimeMs: serverTimeMs,
            rejectedIDs: outcome.rejectedIDs,
            taskCompletions: projection.taskCompletions ?? [],
            taskPlans: projection.taskPlans ?? [],
            restampedCount: outcome.restampedCount,
            retrySuggested: outcome.retrySuggested,
            divergence: outcome.fingerprintMismatch
        )
    }

    static func restoreRejectedEdit(
        eventID: String,
        state: inout PersistedTimerState,
        coreCall: @escaping EventLogSyncEngine.CoreCall,
        nowMs: Int64
    ) throws -> EventLogReduceProjection {
        guard let persisted = state.eventLogState else { throw AppError.invalidResponse }
        let engine = try EventLogSyncEngine(persisted: persisted, coreCall: coreCall)
        let restored = try engine.restoreRejectedEdit(eventID: eventID, wallNowMs: nowMs)
        let rawProjection = try engine.reduce(nowMs: strictInt64(restored["atMs"]) ?? max(nowMs, 1))
        let projection = try decodeProjection(rawProjection)
        state.eventLogState = try engine.persistedState(
            ownerID: persisted.ownerID,
            active: persisted.active,
            cutoverRevision: persisted.cutoverRevision,
            divergenceHealing: persisted.divergenceHealing ?? false,
            healingStagingJSON: persisted.healingStagingJSON
        )
        installProjection(projection, into: &state)
        return projection
    }

    static func dismissRejectedEdit(
        eventID: String,
        state: inout PersistedTimerState,
        coreCall: @escaping EventLogSyncEngine.CoreCall
    ) throws -> Bool {
        guard let persisted = state.eventLogState else { return false }
        let engine = try EventLogSyncEngine(persisted: persisted, coreCall: coreCall)
        let dismissed = try engine.dismissRejectedEdit(eventID: eventID)
        state.eventLogState = try engine.persistedState(
            ownerID: persisted.ownerID,
            active: persisted.active,
            cutoverRevision: persisted.cutoverRevision,
            divergenceHealing: persisted.divergenceHealing ?? false,
            healingStagingJSON: persisted.healingStagingJSON
        )
        return dismissed
    }

    static func reduceBoardProjection(
        state: PersistedTimerState,
        coreCall: @escaping EventLogSyncEngine.CoreCall,
        nowMs: Int64
    ) throws -> EventLogReduceProjection? {
        guard let persisted = state.eventLogState, persisted.active else { return nil }
        let engine = try EventLogSyncEngine(persisted: persisted, coreCall: coreCall)
        let raw = try engine.reduce(nowMs: max(nowMs, engine.maxAtMs, 1))
        return try decodeProjection(raw)
    }

    /// This device ends its own session itself, with the end signal and the
    /// automatic break. Until it has, the log alone must not show the session
    /// as over because its time has passed. A session that it already showed as
    /// over was a late automatic break, which nobody has to end.
    static func projectionKeepingOwnSessionOpen(
        _ engine: EventLogSyncEngine,
        owners state: PersistedTimerState,
        nowMs: Int64
    ) throws -> EventLogReduceProjection {
        try keepingOwnSessionOpen(decodeProjection(engine.reduce(nowMs: nowMs)), of: engine, owners: state)
    }

    private static func isOwn(_ timer: CanonicalTimer, in state: PersistedTimerState) -> Bool {
        (state.localTimerOwners[timer.id] ?? timer.startedByDeviceId) == state.deviceId
    }

    private static func keepingOwnSessionOpen(
        _ projection: EventLogReduceProjection,
        of engine: @autoclosure () throws -> EventLogSyncEngine,
        owners state: PersistedTimerState
    ) throws -> EventLogReduceProjection {
        guard let timer = projection.canonicalTimer, timer.status == .completed,
              isOwn(timer, in: state),
              !(state.canonicalTimer?.id == timer.id && state.canonicalTimer?.status == .completed),
              let intent = timer.lastIntent, intent.type == .start || intent.type == .resume,
              let intentMs = WireBounds.physicalMilliseconds(for: intent.occurredAt) else { return projection }
        return try decodeProjection(engine().reduce(nowMs: max(intentMs, 1)))
    }

    static func recordActions(
        _ actions: [(String?, [String: Any])],
        state: inout PersistedTimerState,
        coreCall: @escaping EventLogSyncEngine.CoreCall,
        nowMs: Int64
    ) throws -> EventLogReduceProjection {
        guard let persisted = state.eventLogState else {
            throw AppError.invalidResponse
        }
        let recorded = try recordedLog(actions, in: persisted, coreCall: coreCall, nowMs: nowMs)
        let projection = try keepingOwnSessionOpen(
            recorded.projection,
            of: EventLogSyncEngine(persisted: recorded.log, coreCall: coreCall),
            owners: state
        )
        state.eventLogState = recorded.log
        installProjection(projection, into: &state)
        // A break that is already over needs no finish and no alert. Focus comes next.
        if startedEndedBreak(actions, projection), !state.hasExplicitPhaseSelection {
            state.settings.selectedPhase = .focus
            state.selectedPhaseGeneration = TimerSessionController.nextPhaseGeneration(after: state.selectedPhaseGeneration)
        }
        return projection
    }

    /// Whether the last action started an automatic break that ran out before it was recorded.
    private static func startedEndedBreak(
        _ actions: [(String?, [String: Any])],
        _ projection: EventLogReduceProjection
    ) -> Bool {
        guard let action = actions.last?.1, action["afterTimerId"] != nil,
              let timer = projection.canonicalTimer, timer.status == .completed else { return false }
        return action["timerId"] as? String == timer.id
    }

    /// The log with `actions` added, and what it shows. Throws if Core does
    /// not apply one of them.
    static func recordedLog(
        _ actions: [(String?, [String: Any])],
        in persisted: PersistedEventLogState,
        coreCall: @escaping EventLogSyncEngine.CoreCall,
        nowMs: Int64
    ) throws -> (log: PersistedEventLogState, projection: EventLogReduceProjection) {
        guard persisted.active else {
            throw AppError.conflict("Event log cutover incomplete.")
        }
        let engine = try EventLogSyncEngine(persisted: persisted, coreCall: coreCall)
        var recordedIDs: [String] = []
        var lastAtMs: Int64 = max(nowMs, 1)
        for (eventID, action) in actions {
            let ev = engine.recordLocalAction(
                action,
                wallNowMs: nowMs,
                eventID: eventID ?? UUID().uuidString.lowercased()
            )
            if let id = ev["id"] as? String { recordedIDs.append(id) }
            if let at = strictInt64(ev["atMs"]) { lastAtMs = at }
        }
        let rawProjection = try engine.reduce(nowMs: lastAtMs)
        let outcomes = rawProjection["outcomes"] as? [String: [String: Any]] ?? [:]
        for id in recordedIDs {
            guard let status = outcomes[id]?["status"] as? String, status == "applied" else {
                let reason = outcomes[id]?["reason"] as? String ?? "Event was not applied."
                throw AppError.conflict(reason)
            }
        }
        let projection = try decodeProjection(rawProjection)
        let log = try engine.persistedState(
            ownerID: persisted.ownerID,
            active: true,
            cutoverRevision: nil,
            divergenceHealing: persisted.divergenceHealing ?? false,
            healingStagingJSON: persisted.healingStagingJSON
        )
        return (log, projection)
    }

    static func captureTransitionMutations(
        previous: PersistedTimerState,
        state: inout PersistedTimerState,
        coreCall: @escaping EventLogSyncEngine.CoreCall,
        nowMs: Int64
    ) throws -> EventLogReduceProjection? {
        guard let persisted = previous.eventLogState else { return nil }
        guard persisted.active else {
            throw AppError.conflict("Event log cutover incomplete.")
        }
        let actions = try extractActions(from: state, coreCall: coreCall)
        clearLegacyPending(&state)
        guard !actions.isEmpty else { return nil }
        return try recordActions(actions, state: &state, coreCall: coreCall, nowMs: nowMs)
    }

    static func makeCoreCall(_ core: SharedCore) -> EventLogSyncEngine.CoreCall {
        { operation, input in try core.dispatchRawJSON(operation, inputJSON: input) }
    }

    static func applyTaskCompletions(
        _ completions: [EventLogProjectedTaskCompletion],
        liveTaskIDs: Set<UUID>,
        to plan: inout TaskBoardPlan
    ) {
        plan.pending = [:]
        plan.done = []
        plan.acceptedAtMs = [:]
        for item in completions where liveTaskIDs.contains(item.taskId) {
            plan.acceptedAtMs[item.taskId] = item.updatedAtMs
            if item.done { plan.done.insert(item.taskId) }
        }
    }

    static func applyTaskPlans(_ plans: [TaskPlan], to dayPlan: inout DayPlanState) {
        dayPlan.pendingEdits = [:]
        dayPlan.plans = plans.map(normalizingPlanEditID)
    }

    private static func normalizingPlanEditID(_ plan: TaskPlan) -> TaskPlan {
        if isCanonicalUUIDv4(plan.editId) { return plan }
        let digest = Array(SHA256.hash(data: Data(plan.editId.utf8)))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x40
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        let uuid = uuid_t(
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        )
        return TaskPlan(
            taskId: plan.taskId,
            day: plan.day,
            rank: plan.rank,
            estimate: plan.estimate,
            editId: UUID(uuid: uuid).uuidString.lowercased(),
            updatedAtMs: plan.updatedAtMs
        )
    }

    private static func isCanonicalUUIDv4(_ value: String) -> Bool {
        guard let uuid = UUID(uuidString: value),
              uuid.uuidString.lowercased() == value else { return false }
        let bytes = withUnsafeBytes(of: uuid.uuid) { Array($0) }
        return (bytes[6] & 0xF0) == 0x40 && (bytes[8] & 0xC0) == 0x80
    }

    static func taskCompletionAction(taskID: UUID, done: Bool) -> (String?, [String: Any]) {
        (nil, ["type": "task.complete", "taskId": taskID.uuidString.lowercased(), "done": done])
    }

    static func completedOrReopenedTaskIDs(in actions: [(String?, [String: Any])]) -> [UUID] {
        actions.compactMap { _, action in
            guard action["type"] as? String == "task.complete" else { return nil }
            return (action["taskId"] as? String).flatMap(UUID.init(uuidString:))
        }
    }

    static func taskPlanActions(from edits: [TaskPlan]) -> [(String?, [String: Any])] {
        edits.map { edit in
            var payload: [String: Any] = [
                "type": "task.plan",
                "taskId": edit.taskId.lowercased(),
                "day": edit.day ?? NSNull(),
                "rank": edit.rank,
                "estimate": edit.estimate ?? NSNull(),
            ]
            if edit.day != nil { payload["day"] = edit.day }
            return (edit.editId, payload)
        }
    }

    static func installProjection(_ projection: EventLogReduceProjection, into state: inout PersistedTimerState) {
        state.revision = 0
        state.canonicalTimer = projection.canonicalTimer
        state.history = projection.history
        state.sealedMonthIDs = projection.historySegments.map { $0.map(\.segmentId) }
        state.tasks = projection.tasks
        state.knownTasks = projection.tasks
        state.canonicalDurationsMs = projection.durationsMs
        state.settings.durationsMs = projection.durationsMs
        state.autoStartBreaks = projection.autoStartBreaks
        let selectedUUID = projection.selectedTaskId.flatMap(UUID.init(uuidString:))
        state.selectedTaskID = selectedUUID
        state.canonicalSelectedTask = CanonicalSelectedTask(taskID: selectedUUID)
        state.outgoingSyncClaim = nil
        state.projectionCheckpoint = nil
        if let maxAtMs = state.eventLogState?.maxAtMs, maxAtMs > state.hlcWallMs {
            state.hlcWallMs = maxAtMs
            state.hlcCounter = 0
        }
        clearLegacyPending(&state)
    }

    private static func clearLegacyPending(_ state: inout PersistedTimerState) {
        state.pendingCommands = []
        state.pendingTimerDependencies = []
        state.pendingTaskOperations = []
        state.pendingDurationOperations = []
        state.pendingAutoStartOperations = []
        state.pendingSelectedTaskOperations = []
        state.neverSentCommandIDs = []
        state.neverSentTaskOperationIDs = []
        state.neverSentDurationOperationIDs = []
        state.neverSentAutoStartOperationIDs = []
        state.neverSentSelectedTaskOperationIDs = []
        state.localCommandDates = [:]
        state.provisionalBreaks = []
        state.provisionalPhaseAdvances = []
    }

    static func extractActions(
        from state: PersistedTimerState,
        coreCall: @escaping EventLogSyncEngine.CoreCall
    ) throws -> [(String?, [String: Any])] {
        var actions: [(String?, [String: Any])] = []
        for op in state.pendingTaskOperations {
            actions.append((op.id, try taskOpToAction(op, coreCall: coreCall)))
        }
        for op in state.pendingDurationOperations {
            actions.append((op.id, ["type": "pref.duration", "phase": op.phase.rawValue, "durationMs": op.durationMs]))
        }
        for op in state.pendingAutoStartOperations {
            actions.append((op.id.uuidString.lowercased(), ["type": "pref.autoStart", "enabled": op.enabled]))
        }
        for op in state.pendingSelectedTaskOperations {
            var payload: [String: Any] = ["type": "pref.selectedTask"]
            payload["taskId"] = op.taskId ?? NSNull()
            actions.append((op.id.uuidString.lowercased(), payload))
        }
        let depByChild = Dictionary(uniqueKeysWithValues: state.pendingTimerDependencies.map { ($0.operationId, $0.dependsOnOperationId) })
        let finishTimerByCmd = Dictionary(uniqueKeysWithValues: state.pendingCommands.filter { $0.type == .finish }.map { ($0.id, $0.timerId) })
        let breakAfterByStart = Dictionary(uniqueKeysWithValues: state.provisionalBreaks.map { ($0.startCommandId, $0.focusTimerId) })
        for cmd in state.pendingCommands {
            let afterTimer = breakAfterByStart[cmd.id] ?? depByChild[cmd.id].flatMap { finishTimerByCmd[$0] }
            actions.append((cmd.id, commandToAction(cmd, afterTimerID: afterTimer)))
        }
        return actions
    }

    private static func taskOpToAction(
        _ op: TaskOperation,
        coreCall: @escaping EventLogSyncEngine.CoreCall
    ) throws -> [String: Any] {
        switch op.type {
        case .upsert:
            guard let title = op.title else { throw AppError.invalidResponse }
            return ["type": "task.upsert", "taskId": op.taskId, "title": title]
        case .delete:
            return ["type": "task.delete", "taskId": op.taskId]
        case .rename:
            guard let title = op.title else { throw AppError.invalidResponse }
            let reqData = try JSONSerialization.data(withJSONObject: ["title": title])
            let respJSON = try coreCall("task.identity.v1", String(decoding: reqData, as: UTF8.self))
            guard let obj = try JSONSerialization.jsonObject(with: Data(respJSON.utf8)) as? [String: Any],
                  let newID = obj["id"] as? String else { throw AppError.invalidResponse }
            return ["type": "task.rename", "taskId": op.taskId, "newTaskId": newID, "title": title]
        }
    }

    private static func commandToAction(_ cmd: TimerCommand, afterTimerID: String?) -> [String: Any] {
        switch cmd.type {
        case .start:
            var action: [String: Any] = [
                "type": "timer.start",
                "timerId": cmd.timerId,
                "phase": cmd.phase.rawValue,
                "plannedDurationMs": cmd.plannedDurationMs,
            ]
            if let taskId = cmd.taskId { action["taskId"] = taskId }
            if cmd.openEnded == true { action["openEnded"] = true }
            if let afterTimerID { action["afterTimerId"] = afterTimerID }
            return action
        case .pause, .resume, .cancel:
            return ["type": "timer.\(cmd.type.rawValue)", "timerId": cmd.timerId, "observedElapsedMs": cmd.observedElapsedMs]
        case .finish, .clear:
            return ["type": "timer.\(cmd.type.rawValue)", "timerId": cmd.timerId]
        case .retarget:
            return ["type": "timer.retarget", "timerId": cmd.timerId, "taskId": cmd.taskId ?? NSNull()]
        }
    }

    private static func validateEventsAndAcks(
        _ page: [String: Any],
        request: [String: Any],
        baseSeq: Int64,
        headSeq: Int64,
        hasMore: Bool,
        hasSnap: Bool,
        snapshotProgress: Bool
    ) throws {
        var cursor = baseSeq
        for ev in (page["events"] as? [[String: Any]]) ?? [] {
            guard let id = ev["id"] as? String, !id.isEmpty,
                  let seq = strictInt64(ev["seq"]), seq >= 1, seq <= headSeq,
                  seq > cursor || (hasSnap && seq <= baseSeq) else {
                throw AppError.invalidResponse
            }
            cursor = max(cursor, seq)
        }
        let madeProgress = cursor > baseSeq || snapshotProgress
        guard hasMore == (cursor < headSeq) && !(hasMore && !madeProgress) else {
            throw AppError.invalidResponse
        }
        var pending = Set(((request["push"] as? [[String: Any]]) ?? []).compactMap { $0["id"] as? String })
        for ack in (page["acks"] as? [[String: Any]]) ?? [] {
            guard let id = ack["id"] as? String,
                  let status = ack["status"] as? String,
                  ["accepted", "duplicate", "rejected", "unverified_compacted"].contains(status),
                  pending.remove(id) != nil else {
                throw AppError.invalidResponse
            }
        }
        guard pending.isEmpty else { throw AppError.invalidResponse }
    }

    private static func decodeProjection(_ raw: [String: Any]) throws -> EventLogReduceProjection {
        let data = try JSONSerialization.data(withJSONObject: raw)
        return try JSONDecoder.apiResponse(EventLogReduceProjection.self, from: data)
    }

    private static func validateSnapshotField(_ raw: Any?) throws -> Bool {
        guard let raw, !(raw is NSNull) else { return false }
        guard raw is [String: Any] else { throw AppError.invalidResponse }
        return true
    }

    private static func strictInt64(_ raw: Any?) -> Int64? {
        guard let num = raw as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else { return nil }
        return num.int64Value
    }
}

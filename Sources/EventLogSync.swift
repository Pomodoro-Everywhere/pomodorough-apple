import Foundation

struct PersistedEventLogState: Codable, Equatable, Sendable {
    var ownerID: String?
    var active: Bool
    var cutoverRevision: Int64?
    var deviceID: String
    var logEpoch: Int64
    var lastSeq: Int64
    var nextOriginSeq: Int64
    var maxAtMs: Int64
    var snapshotJSON: String?
    var syncedEventsJSON: String
    var pendingEventsJSON: String
    var peerCursorsJSON: String
    var rejectedEventsJSON: String?
    var restampAttemptsJSON: String?
    var divergenceHealing: Bool?
    var healingStagingJSON: String?

    var pendingEventCount: Int {
        guard let data = pendingEventsJSON.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return 0
        }
        return dict.count
    }

    static func initial(
        ownerID: String?,
        deviceID: String,
        cutoverRevision: Int64
    ) -> Self {
        Self(
            ownerID: ownerID,
            active: false,
            cutoverRevision: cutoverRevision,
            deviceID: deviceID,
            logEpoch: 1,
            lastSeq: 0,
            nextOriginSeq: 1,
            maxAtMs: 0,
            snapshotJSON: nil,
            syncedEventsJSON: "{}",
            pendingEventsJSON: "{}",
            peerCursorsJSON: "{}",
            rejectedEventsJSON: "[]",
            restampAttemptsJSON: "{}",
            divergenceHealing: false,
            healingStagingJSON: nil
        )
    }
}

struct EventLogFingerprintMismatch: Equatable, Sendable {
    let expected: String
    let actual: String
    let logEpoch: Int64
    let headSeq: Int64
}

/// Unified append-only event log sync engine delegating all deterministic state
/// transitions, compaction, CRDT joins, clock-skew restamping, and peer delta
/// planning to `pomodorough-core`.
final class EventLogSyncEngine {
    typealias CoreCall = (_ operation: String, _ inputJSON: String) throws -> String

    struct CompactionPolicy: Equatable, Sendable {
        var triggerRowCount: Int = 1000
        var minTailEvents: Int = 200
        var maxUncompactedRows: Int = 5000
        var activeWindowMs: Int64 = 30 * 24 * 60 * 60 * 1000
    }

    struct PeerCursor: Equatable, Sendable {
        var vectorClock: [String: Int64]
        var lastSeenAtMs: Int64
    }

    struct ApplyOutcome: Equatable {
        let rejectedIDs: [String]
        let hasMore: Bool
        let headSeq: Int64
        var displaced: [String: NSDictionary] = [:]
        var restampedCount: Int = 0
        var retrySuggested: Bool = false
        var fingerprintMismatch: EventLogFingerprintMismatch?
    }

    private(set) var deviceID: String
    private let coreCall: CoreCall

    private(set) var logEpoch: Int64 = 1
    private(set) var lastSeq: Int64 = 0
    private(set) var nextOriginSeq: Int64 = 1
    private(set) var maxAtMs: Int64 = 0
    private(set) var snapshot: [String: Any]?

    private var syncedEvents: [String: [String: Any]] = [:]
    private var pendingEvents: [String: [String: Any]] = [:]
    private var rejectedEvents: [[String: Any]] = []
    private var peerCursors: [String: PeerCursor] = [:]
    private var restampAttempts: [String: Int] = [:]

    init(deviceID: String, coreCall: @escaping CoreCall) {
        self.deviceID = deviceID
        self.coreCall = coreCall
    }

    init(persisted: PersistedEventLogState, coreCall: @escaping CoreCall) throws {
        self.deviceID = persisted.deviceID
        self.coreCall = coreCall
        self.logEpoch = persisted.logEpoch
        self.lastSeq = persisted.lastSeq
        self.nextOriginSeq = persisted.nextOriginSeq
        self.maxAtMs = persisted.maxAtMs
        if let rawSnap = persisted.snapshotJSON {
            self.snapshot = try Self.decodeObject(rawSnap)
        }
        self.syncedEvents = try Self.decodeEventMap(persisted.syncedEventsJSON)
        self.pendingEvents = try Self.decodeEventMap(persisted.pendingEventsJSON)
        self.peerCursors = try Self.decodePeerCursors(persisted.peerCursorsJSON)
        if let rawRejected = persisted.rejectedEventsJSON {
            self.rejectedEvents = try Self.decodeArray(rawRejected)
        }
        if let rawRestamps = persisted.restampAttemptsJSON {
            self.restampAttempts = Self.parseIntMap(try Self.decodeObject(rawRestamps))
        }
    }

    func persistedState(
        ownerID: String?,
        active: Bool,
        cutoverRevision: Int64?,
        divergenceHealing: Bool,
        healingStagingJSON: String?
    ) throws -> PersistedEventLogState {
        let peersDict: [String: Any] = peerCursors.mapValues { cursor in
            ["vectorClock": cursor.vectorClock, "lastSeenAtMs": cursor.lastSeenAtMs]
        }
        return PersistedEventLogState(
            ownerID: ownerID,
            active: active,
            cutoverRevision: active ? nil : cutoverRevision,
            deviceID: deviceID,
            logEpoch: logEpoch,
            lastSeq: lastSeq,
            nextOriginSeq: nextOriginSeq,
            maxAtMs: maxAtMs,
            snapshotJSON: try snapshot.map { try Self.encodeJSON($0) },
            syncedEventsJSON: try Self.encodeJSON(syncedEvents),
            pendingEventsJSON: try Self.encodeJSON(pendingEvents),
            peerCursorsJSON: try Self.encodeJSON(peersDict),
            rejectedEventsJSON: try Self.encodeJSON(rejectedEvents),
            restampAttemptsJSON: try Self.encodeJSON(restampAttempts),
            divergenceHealing: divergenceHealing,
            healingStagingJSON: healingStagingJSON
        )
    }

    var syncedEventCount: Int { syncedEvents.count }
    var pendingEventCount: Int { pendingEvents.count }
    var archivedRejectedEvents: [[String: Any]] { rejectedEvents }

    @discardableResult
    func recordLocalAction(
        _ action: [String: Any],
        wallNowMs: Int64,
        eventID: String = UUID().uuidString.lowercased()
    ) -> [String: Any] {
        // Core only needs identity/counters to mint and validate a local event (O(1) wire payload).
        let identity: [String: Any] = [
            "deviceId": deviceID,
            "logEpoch": logEpoch,
            "lastSeq": lastSeq,
            "nextOriginSeq": nextOriginSeq,
            "maxAtMs": maxAtMs,
        ]
        let input: [String: Any] = [
            // An automatic break starts when its focus ended, which the log tells.
            "state": action["afterTimerId"] == nil ? identity : exportCoreState(),
            "action": action,
            "nowMs": max(wallNowMs, 1),
            "eventId": eventID,
        ]
        if let out = try? callCore("eventLog.engine.recordAction.v1", input: input),
           let nextState = out["state"] as? [String: Any],
           let event = out["event"] as? [String: Any] {
            nextOriginSeq = Self.int64(nextState["nextOriginSeq"], fallback: nextOriginSeq + 1)
            maxAtMs = Self.int64(nextState["maxAtMs"], fallback: max(wallNowMs, maxAtMs + 1, 1))
            pendingEvents[eventID] = event
            return event
        }
        let atMs = max(wallNowMs, maxAtMs + 1, 1)
        let event: [String: Any] = [
            "id": eventID, "deviceId": deviceID, "originSeq": nextOriginSeq, "atMs": atMs, "action": action,
        ]
        nextOriginSeq += 1
        maxAtMs = atMs
        pendingEvents[eventID] = event
        return event
    }

    func buildSyncRequest(limit: Int = 500, includeFingerprint: Bool = false) -> [String: Any] {
        let orderedPending = pendingEvents.values.sorted {
            Self.int64($0["originSeq"]) < Self.int64($1["originSeq"])
        }
        var request: [String: Any] = [
            "deviceId": deviceID,
            "afterSeq": lastSeq,
            "expectedLogEpoch": logEpoch,
            "limit": limit,
            "push": Array(orderedPending.prefix(500)),
        ]
        if includeFingerprint { request["includeFingerprint"] = true }
        return request
    }

    func applySyncResponse(_ response: [String: Any]) -> ApplyOutcome {
        (try? applySyncResponseChecked(response))
            ?? ApplyOutcome(rejectedIDs: [], hasMore: false, headSeq: lastSeq)
    }

    func applySyncResponseChecked(_ response: [String: Any]) throws -> ApplyOutcome {
        let input: [String: Any] = [
            "state": exportCoreState(),
            "response": normalizeResponseForCore(response),
        ]
        let out = try callCore("eventLog.engine.applySyncResponse.v1", input: input)
        guard let nextState = out["state"] as? [String: Any],
              let outcome = out["outcome"] as? [String: Any] else {
            throw AppError.invalidResponse
        }
        importCoreState(nextState)
        let rejectedList = (outcome["rejected"] as? [[String: Any]]) ?? []
        let rejectedIDs = rejectedList.compactMap { $0["id"] as? String }
        var displaced: [String: NSDictionary] = [:]
        for ev in (outcome["displaced"] as? [[String: Any]]) ?? [] {
            if let id = ev["id"] as? String { displaced[id] = ev as NSDictionary }
        }
        var mismatch: EventLogFingerprintMismatch?
        if let raw = outcome["fingerprintMismatch"] as? [String: Any],
           let expected = raw["expected"] as? String,
           let actual = raw["actual"] as? String {
            mismatch = EventLogFingerprintMismatch(
                expected: expected,
                actual: actual,
                logEpoch: Self.int64(raw["logEpoch"], fallback: logEpoch),
                headSeq: Self.int64(raw["headSeq"], fallback: lastSeq)
            )
        }
        return ApplyOutcome(
            rejectedIDs: rejectedIDs,
            hasMore: (outcome["hasMore"] as? Bool) ?? false,
            headSeq: Self.int64(outcome["headSeq"], fallback: lastSeq),
            displaced: displaced,
            restampedCount: Int(Self.int64(outcome["restampedCount"])),
            retrySuggested: (outcome["retrySuggested"] as? Bool) ?? false,
            fingerprintMismatch: mismatch
        )
    }

    func restoreRejectedEdit(
        eventID: String,
        wallNowMs: Int64,
        newEventID: String = UUID().uuidString.lowercased()
    ) throws -> [String: Any] {
        let out = try callCore("eventLog.engine.restoreRejected.v1", input: [
            "state": exportCoreState(),
            "eventId": eventID,
            "newEventId": newEventID,
            "nowMs": max(wallNowMs, 1),
        ])
        guard let nextState = out["state"] as? [String: Any],
              let restored = out["restoredEvent"] as? [String: Any] else {
            throw NSError(domain: "EventLogSyncEngine", code: 3)
        }
        importCoreState(nextState)
        return restored
    }

    @discardableResult
    func dismissRejectedEdit(eventID: String) throws -> Bool {
        let out = try callCore("eventLog.engine.dismissRejected.v1", input: [
            "state": exportCoreState(),
            "eventId": eventID,
        ])
        if let nextState = out["state"] as? [String: Any] { importCoreState(nextState) }
        return (out["dismissed"] as? Bool) ?? false
    }

    @discardableResult
    func rotateDeviceID(_ newDeviceID: String) throws -> Int {
        let out = try callCore("eventLog.engine.rotateDeviceId.v1", input: [
            "state": exportCoreState(),
            "newDeviceId": newDeviceID,
        ])
        if let nextState = out["state"] as? [String: Any] { importCoreState(nextState) }
        return Int(Self.int64(out["rebasedCount"]))
    }

    func resetConfirmedCursorForHeal() {
        lastSeq = 0
        snapshot = nil
        syncedEvents.removeAll()
    }

    func reduce(nowMs: Int64, includeFingerprint: Bool = false) throws -> [String: Any] {
        var req: [String: Any] = ["events": mergedEvents(), "nowMs": nowMs]
        if includeFingerprint { req["includeFingerprint"] = true }
        if let snapshot { req["snapshot"] = snapshot }
        return try callCore("eventLog.reduce.v1", input: req)
    }

    func vectorClock() -> [String: Int64] {
        if let out = try? callCore("eventLog.engine.vectorClock.v1", input: ["state": exportCoreState()]) {
            return Self.parseClock(out["vectorClock"])
        }
        return snapshotVectorClock()
    }

    func buildIrohHello(roomID: String, keyEpoch: UInt64? = nil) -> [String: Any] {
        var input: [String: Any] = ["state": exportCoreState(), "roomId": roomID]
        if let keyEpoch { input["keyEpoch"] = keyEpoch }
        if let out = try? callCore("eventLog.engine.buildIrohHello.v1", input: input),
           let hello = out["hello"] as? [String: Any] {
            return hello
        }
        return [
            "type": "event_log_hello", "roomId": roomID, "deviceId": deviceID,
            "vectorClock": vectorClock(), "compactedClock": snapshotVectorClock(),
        ]
    }

    func buildIrohDelta(
        roomID: String,
        remoteHello: [String: Any],
        keyEpoch: UInt64? = nil
    ) throws -> [String: Any] {
        var input: [String: Any] = [
            "state": exportCoreState(),
            "roomId": roomID,
            "remoteHello": remoteHello,
        ]
        if let keyEpoch { input["keyEpoch"] = keyEpoch }
        let out = try callCore("eventLog.engine.buildIrohDelta.v1", input: input)
        return (out["delta"] as? [String: Any]) ?? [:]
    }

    func applyIrohDelta(_ delta: [String: Any], nowMs: Int64) throws {
        var normalized: [String: Any] = [
            "type": (delta["type"] as? String) ?? "event_log_delta",
            "roomId": (delta["roomId"] as? String) ?? "",
            "deviceId": (delta["deviceId"] as? String) ?? "",
            "events": ((delta["events"] as? [[String: Any]]) ?? []).map(Self.normalizeEvent),
            "vectorClock": Self.parseClock(delta["vectorClock"]),
            "compactedClock": Self.parseClock(delta["compactedClock"]),
        ]
        if let snap = delta["snapshot"] as? [String: Any] {
            normalized["snapshot"] = Self.normalizeSnapshot(snap)
        }
        let out = try callCore("eventLog.engine.applyIrohDelta.v1", input: [
            "state": exportCoreState(),
            "delta": normalized,
            "nowMs": max(nowMs, 1),
        ])
        if let nextState = out["state"] as? [String: Any] { importCoreState(nextState) }
    }

    @discardableResult
    func maybeCompactLocal(nowMs: Int64, policy: CompactionPolicy = CompactionPolicy()) throws -> Bool {
        let out = try callCore("eventLog.engine.maybeCompact.v1", input: [
            "state": exportCoreState(),
            "nowMs": max(nowMs, 1),
            "policy": [
                "triggerRowCount": policy.triggerRowCount,
                "minTailEvents": policy.minTailEvents,
                "maxUncompactedRows": policy.maxUncompactedRows,
                "activeWindowMs": policy.activeWindowMs,
            ],
        ])
        if (out["compacted"] as? Bool) == true, let nextState = out["state"] as? [String: Any] {
            importCoreState(nextState)
            return true
        }
        return false
    }

    private func exportCoreState() -> [String: Any] {
        var state: [String: Any] = [
            "deviceId": deviceID,
            "logEpoch": logEpoch,
            "lastSeq": lastSeq,
            "nextOriginSeq": nextOriginSeq,
            "maxAtMs": maxAtMs,
            "syncedEvents": syncedEvents.mapValues(Self.normalizeEvent),
            "pendingEvents": pendingEvents.mapValues(Self.normalizeEvent),
            "rejectedEvents": rejectedEvents,
            "peerCursors": peerCursors.mapValues { ["vectorClock": $0.vectorClock, "lastSeenAtMs": $0.lastSeenAtMs] },
            "restampAttempts": restampAttempts,
        ]
        if let snapshot { state["snapshot"] = Self.normalizeSnapshot(snapshot) }
        return state
    }

    private func importCoreState(_ raw: [String: Any]) {
        if let dev = raw["deviceId"] as? String { deviceID = dev }
        logEpoch = Self.int64(raw["logEpoch"], fallback: logEpoch)
        lastSeq = Self.int64(raw["lastSeq"], fallback: lastSeq)
        nextOriginSeq = Self.int64(raw["nextOriginSeq"], fallback: nextOriginSeq)
        maxAtMs = Self.int64(raw["maxAtMs"], fallback: maxAtMs)
        snapshot = raw["snapshot"] as? [String: Any]
        syncedEvents = (raw["syncedEvents"] as? [String: [String: Any]]) ?? [:]
        pendingEvents = (raw["pendingEvents"] as? [String: [String: Any]]) ?? [:]
        rejectedEvents = (raw["rejectedEvents"] as? [[String: Any]]) ?? []
        restampAttempts = Self.parseIntMap(raw["restampAttempts"] as? [String: Any])
        var peers: [String: PeerCursor] = [:]
        for (id, value) in (raw["peerCursors"] as? [String: [String: Any]]) ?? [:] {
            peers[id] = PeerCursor(
                vectorClock: Self.parseClock(value["vectorClock"]),
                lastSeenAtMs: Self.int64(value["lastSeenAtMs"])
            )
        }
        peerCursors = peers
    }

    private func normalizeResponseForCore(_ response: [String: Any]) -> [String: Any] {
        var norm: [String: Any] = [
            "serverTimeMs": max(Self.int64(response["serverTimeMs"], fallback: max(maxAtMs, 1)), 1),
            "logEpoch": Self.int64(response["logEpoch"], fallback: logEpoch),
            "reset": (response["reset"] as? Bool) ?? false,
            "headSeq": Self.int64(response["headSeq"], fallback: lastSeq),
            "baseSeq": Self.int64(response["baseSeq"]),
            "hasMore": (response["hasMore"] as? Bool) ?? false,
            "acks": (response["acks"] as? [[String: Any]]) ?? [],
            "events": ((response["events"] as? [[String: Any]]) ?? []).map(Self.normalizeEvent),
        ]
        if let originHead = response["originHead"] { norm["originHead"] = Self.int64(originHead) }
        if let snap = response["snapshot"] as? [String: Any] { norm["snapshot"] = Self.normalizeSnapshot(snap) }
        if let fp = response["fingerprint"] as? String { norm["fingerprint"] = fp }
        // Core folds the confirmed events that the server already folded into its own snapshot.
        if let compactedSeq = response["compactedSeq"] { norm["compactedSeq"] = Self.int64(compactedSeq) }
        return norm
    }

    private static func normalizeSnapshot(_ snap: [String: Any]) -> [String: Any] {
        var out = snap
        if out["version"] == nil { out["version"] = 2 }
        if out["compactedUpToSeq"] == nil { out["compactedUpToSeq"] = 0 }
        if out["compactedAtMs"] == nil { out["compactedAtMs"] = 0 }
        return out
    }

    private static func normalizeEvent(_ ev: [String: Any]) -> [String: Any] {
        var out = ev
        if out["deviceId"] == nil { out["deviceId"] = "remote" }
        if out["originSeq"] == nil { out["originSeq"] = 1 }
        if out["atMs"] == nil { out["atMs"] = 1 }
        if out["action"] == nil { out["action"] = ["type": "unknown"] }
        return out
    }

    private func mergedEvents() -> [[String: Any]] {
        var byID = syncedEvents
        for (id, ev) in pendingEvents { byID[id] = ev }
        return Array(byID.values)
    }

    private func snapshotVectorClock() -> [String: Int64] {
        Self.parseClock(snapshot?["vectorClock"])
    }

    private func callCore(_ operation: String, input: [String: Any]) throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: input, options: [])
        let inputJSON = String(decoding: data, as: UTF8.self)
        let outputJSON = try coreCall(operation, inputJSON)
        let decoded = try JSONSerialization.jsonObject(with: Data(outputJSON.utf8))
        guard let object = decoded as? [String: Any] else {
            throw NSError(domain: "EventLogSyncEngine", code: 1, userInfo: [NSLocalizedDescriptionKey: "Core returned non-object JSON"])
        }
        return object
    }

    private static func parseClock(_ raw: Any?) -> [String: Int64] {
        guard let dict = raw as? [String: Any] else { return [:] }
        var out: [String: Int64] = [:]
        for (k, v) in dict { out[k] = int64(v) }
        return out
    }

    private static func parseIntMap(_ raw: [String: Any]?) -> [String: Int] {
        guard let raw else { return [:] }
        var out: [String: Int] = [:]
        for (k, v) in raw { out[k] = Int(int64(v)) }
        return out
    }

    private static func int64(_ value: Any?, fallback: Int64 = 0) -> Int64 {
        if let n = value as? Int64 { return n }
        if let n = value as? Int { return Int64(n) }
        if let n = value as? NSNumber { return n.int64Value }
        return fallback
    }

    private static func encodeJSON(_ object: Any) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private static func decodeObject(_ json: String) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
            throw NSError(domain: "EventLogSyncEngine", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid event log JSON object"])
        }
        return object
    }

    private static func decodeArray(_ json: String) throws -> [[String: Any]] {
        (try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]]) ?? []
    }

    private static func decodeEventMap(_ json: String) throws -> [String: [String: Any]] {
        let object = try decodeObject(json)
        var result: [String: [String: Any]] = [:]
        for (key, value) in object {
            if let ev = value as? [String: Any] { result[key] = ev }
        }
        return result
    }

    private static func decodePeerCursors(_ json: String) throws -> [String: PeerCursor] {
        let object = try decodeObject(json)
        var result: [String: PeerCursor] = [:]
        for (peerID, value) in object {
            guard let dict = value as? [String: Any] else { continue }
            result[peerID] = PeerCursor(
                vectorClock: parseClock(dict["vectorClock"]),
                lastSeenAtMs: int64(dict["lastSeenAtMs"])
            )
        }
        return result
    }
}

/// The log calls of a live room exchange. Peer input reaches Core as it was
/// received, and a refusal by Core reaches the caller, so a peer can never
/// change the log with a message Core did not accept.
extension EventLogSyncEngine {
    func roomHello(roomID: String, keyEpoch: UInt64) throws -> [String: Any] {
        try roomCall("eventLog.engine.buildIrohHello.v1", output: "hello", input: [
            "state": exportCoreState(), "roomId": roomID, "keyEpoch": keyEpoch,
        ])
    }

    func roomDelta(
        roomID: String,
        remoteHello: [String: Any],
        keyEpoch: UInt64
    ) throws -> [String: Any] {
        try roomCall("eventLog.engine.buildIrohDelta.v1", output: "delta", input: [
            "state": exportCoreState(), "roomId": roomID,
            "remoteHello": remoteHello, "keyEpoch": keyEpoch,
        ])
    }

    func applyRoomDelta(_ delta: [String: Any], nowMs: Int64) throws {
        importCoreState(try roomCall("eventLog.engine.applyIrohDelta.v1", output: "state", input: [
            "state": exportCoreState(), "delta": delta, "nowMs": max(nowMs, 1),
        ]))
    }

    private func roomCall(
        _ operation: String,
        output: String,
        input: [String: Any]
    ) throws -> [String: Any] {
        guard let value = try callCore(operation, input: input)[output] as? [String: Any] else {
            throw AppError.invalidResponse
        }
        return value
    }
}

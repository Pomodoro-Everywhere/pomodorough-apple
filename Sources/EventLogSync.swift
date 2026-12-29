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
            peerCursorsJSON: "{}"
        )
    }
}

/// Unified append-only event log sync engine shared by HTTP Sync v2 and Iroh v3.
/// All deterministic reduction, compaction, CRDT snapshot joins, and peer delta
/// plans delegate directly to `pomodorough-core`.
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
    }

    let deviceID: String
    private let coreCall: CoreCall

    private(set) var logEpoch: Int64 = 1
    private(set) var lastSeq: Int64 = 0
    private(set) var nextOriginSeq: Int64 = 1
    private(set) var maxAtMs: Int64 = 0
    private(set) var snapshot: [String: Any]?

    private var syncedEvents: [String: [String: Any]] = [:]
    private var pendingEvents: [String: [String: Any]] = [:]
    private var peerCursors: [String: PeerCursor] = [:]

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
    }

    func persistedState(
        ownerID: String?,
        active: Bool,
        cutoverRevision: Int64?
    ) throws -> PersistedEventLogState {
        let snapJSON = try snapshot.map { try Self.encodeJSON($0) }
        let syncedJSON = try Self.encodeJSON(syncedEvents)
        let pendingJSON = try Self.encodeJSON(pendingEvents)
        let peersDict: [String: Any] = peerCursors.mapValues { cursor in
            ["vectorClock": cursor.vectorClock, "lastSeenAtMs": cursor.lastSeenAtMs]
        }
        let peersJSON = try Self.encodeJSON(peersDict)
        return PersistedEventLogState(
            ownerID: ownerID,
            active: active,
            cutoverRevision: active ? nil : cutoverRevision,
            deviceID: deviceID,
            logEpoch: logEpoch,
            lastSeq: lastSeq,
            nextOriginSeq: nextOriginSeq,
            maxAtMs: maxAtMs,
            snapshotJSON: snapJSON,
            syncedEventsJSON: syncedJSON,
            pendingEventsJSON: pendingJSON,
            peerCursorsJSON: peersJSON
        )
    }

    var syncedEventCount: Int { syncedEvents.count }
    var pendingEventCount: Int { pendingEvents.count }

    @discardableResult
    func recordLocalAction(
        _ action: [String: Any],
        wallNowMs: Int64,
        eventID: String = UUID().uuidString.lowercased()
    ) -> [String: Any] {
        let atMs = max(wallNowMs, maxAtMs + 1, 1)
        let event: [String: Any] = [
            "id": eventID,
            "deviceId": deviceID,
            "originSeq": nextOriginSeq,
            "atMs": atMs,
            "action": action,
        ]
        nextOriginSeq += 1
        maxAtMs = atMs
        pendingEvents[eventID] = event
        return event
    }

    func buildSyncRequest(limit: Int = 500) -> [String: Any] {
        let orderedPending = pendingEvents.values.sorted {
            Self.int64($0["originSeq"]) < Self.int64($1["originSeq"])
        }
        return [
            "deviceId": deviceID,
            "afterSeq": lastSeq,
            "expectedLogEpoch": logEpoch,
            "limit": limit,
            "push": Array(orderedPending.prefix(500)),
        ]
    }

    private func replaceEpoch(_ acks: [[String: Any]]) -> [String: NSDictionary] {
        let accepted = Set(acks.compactMap { ack in
            ack["status"] as? String == "accepted" ? ack["id"] as? String : nil
        })
        let displaced = pendingEvents.filter { !accepted.contains($0.key) }
        for id in displaced.keys { pendingEvents.removeValue(forKey: id) }
        peerCursors.removeAll()
        return displaced.mapValues { $0 as NSDictionary }
    }

    func applySyncResponse(_ response: [String: Any]) -> ApplyOutcome {
        let reset = (response["reset"] as? Bool) ?? false
        let hasMore = response["hasMore"] as? Bool ?? false
        let acks = (response["acks"] as? [[String: Any]]) ?? []
        let replaced = reset && Self.int64(response["logEpoch"], fallback: logEpoch) != logEpoch
        let displaced = replaced ? replaceEpoch(acks) : [:]
        if reset && (!hasMore || replaced) { nextOriginSeq = Self.int64(response["originHead"]) + 1 }
        let incomingSnapshot = response["snapshot"] as? [String: Any]
        if reset || incomingSnapshot != nil {
            snapshot = incomingSnapshot
            syncedEvents.removeAll()
            pruneCoveredEvents(serverConfirmed: true)
            logEpoch = Self.int64(response["logEpoch"], fallback: logEpoch)
            lastSeq = Self.int64(response["baseSeq"])
            let compactedAt = Self.int64(incomingSnapshot?["compactedAtMs"])
            if compactedAt > maxAtMs { maxAtMs = compactedAt }
        }
        for ev in (response["events"] as? [[String: Any]]) ?? [] {
            guard let id = ev["id"] as? String else { continue }
            syncedEvents[id] = ev
            if let pending = pendingEvents[id],
               ev["deviceId"] as? String == deviceID,
               Self.int64(ev["originSeq"]) == Self.int64(pending["originSeq"]) {
                pendingEvents.removeValue(forKey: id)
            }
            lastSeq = max(lastSeq, Self.int64(ev["seq"]))
            maxAtMs = max(maxAtMs, Self.int64(ev["atMs"]))
        }
        var rejectedIDs: [String] = []
        let emptyReset = reset && !hasMore && Self.int64(response["headSeq"], fallback: -1) == 0
        for ack in acks {
            guard let id = ack["id"] as? String else { continue }
            let status = ack["status"] as? String
            guard status == "rejected" || (emptyReset && status == "accepted") else { continue }
            if status == "rejected" { rejectedIDs.append(id) }
            pendingEvents.removeValue(forKey: id)
        }
        advanceNextOriginSeq()
        return ApplyOutcome(
            rejectedIDs: rejectedIDs + Set(displaced.keys).subtracting(rejectedIDs).sorted(),
            hasMore: hasMore,
            headSeq: Self.int64(response["headSeq"], fallback: lastSeq),
            displaced: displaced
        )
    }

    func reduce(nowMs: Int64) throws -> [String: Any] {
        var req: [String: Any] = ["events": mergedEvents(), "nowMs": nowMs]
        if let snapshot { req["snapshot"] = snapshot }
        return try callCore("eventLog.reduce.v1", input: req)
    }

    func vectorClock() -> [String: Int64] {
        var clock = snapshotVectorClock()
        var byDevice: [String: Set<Int64>] = [:]
        for ev in mergedEvents() {
            guard let dev = ev["deviceId"] as? String else { continue }
            byDevice[dev, default: []].insert(Self.int64(ev["originSeq"]))
        }
        for (dev, seqs) in byDevice {
            var head = clock[dev] ?? 0
            while seqs.contains(head + 1) { head += 1 }
            if head > 0 { clock[dev] = head }
        }
        return clock
    }

    func buildIrohHello(roomID: String) -> [String: Any] {
        [
            "type": "event_log_hello",
            "roomId": roomID,
            "deviceId": deviceID,
            "vectorClock": vectorClock(),
            "compactedClock": snapshotVectorClock(),
        ]
    }

    func buildIrohDelta(roomID: String, remoteHello: [String: Any]) throws -> [String: Any] {
        let localClock = vectorClock()
        let localCompacted = snapshotVectorClock()
        let plan = try callCore("eventLog.planPeerDelta.v1", input: [
            "localClock": localClock,
            "localCompactedClock": localCompacted,
            "remoteClock": Self.parseClock(remoteHello["vectorClock"]),
            "remoteCompactedClock": Self.parseClock(remoteHello["compactedClock"]),
        ])
        let sendSnapshot = (plan["sendSnapshot"] as? Bool) ?? false
        let sendAfter = Self.parseClock(plan["sendAfter"])
        let deltaEvents = mergedEvents().filter { ev in
            guard let dev = ev["deviceId"] as? String, let floor = sendAfter[dev] else { return false }
            return Self.int64(ev["originSeq"]) > floor
        }.sorted { lhs, rhs in
            let ld = (lhs["deviceId"] as? String) ?? "", rd = (rhs["deviceId"] as? String) ?? ""
            if ld != rd { return ld < rd }
            let ls = Self.int64(lhs["originSeq"]), rs = Self.int64(rhs["originSeq"])
            if ls != rs { return ls < rs }
            return ((lhs["id"] as? String) ?? "") < ((rhs["id"] as? String) ?? "")
        }
        var delta: [String: Any] = [
            "type": "event_log_delta",
            "roomId": roomID,
            "deviceId": deviceID,
            "events": deltaEvents,
            "vectorClock": localClock,
            "compactedClock": localCompacted,
        ]
        if sendSnapshot, let snapshot { delta["snapshot"] = snapshot }
        return delta
    }

    func applyIrohDelta(_ delta: [String: Any], nowMs: Int64) throws {
        if let incoming = delta["snapshot"] as? [String: Any] {
            if let existing = snapshot {
                let merged = try callCore("eventLog.mergeSnapshots.v1", input: [
                    "left": existing, "right": incoming,
                ])
                snapshot = merged["snapshot"] as? [String: Any]
            } else {
                snapshot = incoming
            }
            maxAtMs = max(maxAtMs, Self.int64(snapshot?["compactedAtMs"]))
            pruneCoveredEvents()
        }
        let compacted = snapshotVectorClock()
        for ev in (delta["events"] as? [[String: Any]]) ?? [] {
            guard let id = ev["id"] as? String, let dev = ev["deviceId"] as? String else { continue }
            if Self.int64(ev["originSeq"]) <= (compacted[dev] ?? 0) { continue }
            syncedEvents[id] = ev
            maxAtMs = max(maxAtMs, Self.int64(ev["atMs"]))
        }
        if let peerID = delta["deviceId"] as? String {
            peerCursors[peerID] = PeerCursor(
                vectorClock: Self.parseClock(delta["vectorClock"]),
                lastSeenAtMs: nowMs
            )
        }
        advanceNextOriginSeq()
    }

    @discardableResult
    func maybeCompactLocal(nowMs: Int64, policy: CompactionPolicy = CompactionPolicy()) throws -> Bool {
        let sorted = syncedEvents.values.sorted {
            let l = Self.int64($0["atMs"]), r = Self.int64($1["atMs"])
            if l != r { return l < r }
            return (($0["id"] as? String) ?? "") < (($1["id"] as? String) ?? "")
        }
        guard sorted.count >= policy.triggerRowCount, sorted.count > policy.minTailEvents else { return false }
        let force = sorted.count >= policy.maxUncompactedRows
        let safeClock = force ? nil : computePeerSafeClock(nowMs: nowMs, activeWindowMs: policy.activeWindowMs)
        let prefix = sorted.prefix(sorted.count - policy.minTailEvents)
        let candidates = prefix.filter { ev in
            if force { return true }
            guard let dev = ev["deviceId"] as? String else { return false }
            return Self.int64(ev["originSeq"]) <= (safeClock?[dev] ?? 0)
        }
        guard !candidates.isEmpty else { return false }
        var req: [String: Any] = ["events": Array(candidates), "compactedUpToSeq": lastSeq, "nowMs": nowMs]
        if let snapshot { req["snapshot"] = snapshot }
        let out = try callCore("eventLog.compact.v1", input: req)
        snapshot = out["snapshot"] as? [String: Any]
        pruneCoveredEvents()
        return true
    }

    private func mergedEvents() -> [[String: Any]] {
        var byID = syncedEvents
        for (id, ev) in pendingEvents { byID[id] = ev }
        return Array(byID.values)
    }

    private func computePeerSafeClock(nowMs: Int64, activeWindowMs: Int64) -> [String: Int64] {
        let active = peerCursors.values.filter { $0.lastSeenAtMs >= nowMs - activeWindowMs }
        var safe: [String: Int64] = [:]
        for (dev, seq) in vectorClock() {
            safe[dev] = active.reduce(seq) { min($0, $1.vectorClock[dev] ?? 0) }
        }
        return safe
    }

    private func pruneCoveredEvents(serverConfirmed: Bool = false) {
        let compacted = snapshotVectorClock()
        syncedEvents = syncedEvents.filter { _, ev in
            guard let dev = ev["deviceId"] as? String else { return true }
            return Self.int64(ev["originSeq"]) > (compacted[dev] ?? 0)
        }
        guard serverConfirmed else { return }
        pendingEvents = pendingEvents.filter { _, ev in
            guard let dev = ev["deviceId"] as? String else { return true }
            return Self.int64(ev["originSeq"]) > (compacted[dev] ?? 0)
        }
    }

    private func advanceNextOriginSeq() {
        var maxOwn = snapshotVectorClock()[deviceID] ?? 0
        for ev in syncedEvents.values where (ev["deviceId"] as? String) == deviceID {
            maxOwn = max(maxOwn, Self.int64(ev["originSeq"]))
        }
        for ev in pendingEvents.values where (ev["deviceId"] as? String) == deviceID {
            maxOwn = max(maxOwn, Self.int64(ev["originSeq"]))
        }
        if maxOwn + 1 > nextOriginSeq { nextOriginSeq = maxOwn + 1 }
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

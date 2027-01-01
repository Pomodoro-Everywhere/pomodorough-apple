import Foundation
import OSLog

/// Stores verified segments and puts their rows in front of the recent history.
final class SealedHistory {
    private static let reduce = "eventLog.reduce.v1"
    private static let projectSegments = "eventLog.projectSegments.v1"
    private static let logger = Logger(subsystem: "me.egigoka.pomodorough", category: "SealedHistory")

    private let store: HistorySegmentStore
    /// Read from the folder once. Only this instance changes the folder.
    private var storedIDs: Set<String>?
    /// The last projected rows, kept in memory because sealed months rarely change.
    private var cached: (key: NSArray, rows: [Any])?

    init(store: HistorySegmentStore) {
        self.store = store
    }

    /// The segments that a snapshot refers to, by segment ID.
    static func refs(in snapshot: [String: Any]?) throws -> [String: Any] {
        guard let refs = snapshot?["historySegments"] as? [String: Any] else { return [:] }
        guard refs.keys.allSatisfy(HistorySegmentStore.isSegmentID) else { throw AppError.invalidResponse }
        return refs
    }

    /// The segments that the log refers to once `page` is applied on top of
    /// the snapshot the request was made from.
    static func refs(afterPage page: Data, currentSnapshotJSON: String?) throws -> [String: Any] {
        guard let page = try StrictJSON.object(from: page) else {
            throw AppError.invalidResponse
        }
        let snapshot = page["snapshot"] as? [String: Any]
        if snapshot != nil || page["reset"] as? Bool == true { return try refs(in: snapshot) }
        return try refs(inSnapshotJSON: currentSnapshotJSON)
    }

    static func refs(inSnapshotJSON json: String?) throws -> [String: Any] {
        guard let json else { return [:] }
        return try refs(in: JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    /// Calls Core and completes the history of every reduced sealed snapshot.
    func completing(_ coreCall: @escaping EventLogSyncEngine.CoreCall) -> EventLogSyncEngine.CoreCall {
        { operation, input in
            let output = try coreCall(operation, input)
            guard operation == Self.reduce, output.contains("\"historySegments\"") else { return output }
            return try self.complete(input: input, output: output, coreCall: coreCall) ?? output
        }
    }

    func missing(from refs: [String: Any]) throws -> [String] {
        refs.isEmpty ? [] : try Set(refs.keys).subtracting(ids()).sorted()
    }

    /// Refuses segments that are not complete and verified.
    func insert(
        _ bodies: [String: Data],
        refs: [String: Any],
        coreCall: EventLogSyncEngine.CoreCall
    ) throws {
        for id in try missing(from: refs) {
            // The next page asks for the month again.
            guard let data = bodies[id] else { throw AppError.server("Sealed history is incomplete.") }
            guard let body = try StrictJSON.object(from: data), let ref = refs[id] else {
                throw AppError.invalidResponse
            }
            _ = try call(Self.projectSegments, ["segments": [body], "expectedRefs": [ref]], coreCall)
            try store.insert(id, body: data)
            storedIDs?.insert(id)
        }
    }

    func keepOnly(_ ids: Set<String>) throws {
        for id in try self.ids().subtracting(ids) {
            try store.remove(id)
            storedIDs?.remove(id)
        }
    }

    func removeAll() throws {
        cached = nil
        storedIDs = nil
        try store.removeAll()
    }

    private func ids() throws -> Set<String> {
        if let storedIDs { return storedIDs }
        let ids = try store.segmentIDs()
        storedIDs = ids
        return ids
    }

    /// Returns nil, so the recent history stays alone, when a segment is missing.
    private func complete(
        input: String,
        output: String,
        coreCall: EventLogSyncEngine.CoreCall
    ) throws -> String? {
        var request = try object(input)
        var projection = try object(output)
        guard let snapshot = request["snapshot"] as? [String: Any] else { return nil }
        let refs = try Self.refs(in: snapshot)
        if projection["historyRequiredEventIds"] != nil {
            guard let bodies = try bodies(refs) else { return nil }
            request["segments"] = bodies
            return try coreCall(Self.reduce, text(request))
        }
        // Sealing archives only sessions that ended before every retained session started.
        let events = request["events"] as? [[String: Any]] ?? []
        guard let sealed = try project(snapshot, events: events, refs: refs, coreCall: coreCall) else { return nil }
        projection["history"] = sealed + (projection["history"] as? [Any] ?? [])
        return try text(projection)
    }

    private func project(
        _ snapshot: [String: Any],
        events: [[String: Any]],
        refs: [String: Any],
        coreCall: EventLogSyncEngine.CoreCall
    ) throws -> [Any]? {
        // Only a rename changes sealed rows. A pending one depends on the events around it.
        let isRenaming = events.contains { ($0["action"] as? [String: Any])?["type"] as? String == "task.rename" }
        var key: [Any] = [refs, snapshot["renames"] ?? NSNull()]
        if isRenaming { key += [snapshot["vectorClock"] ?? NSNull(), events] }
        if let cached, cached.key.isEqual(to: key) { return cached.rows }
        guard let bodies = try bodies(refs) else { return nil }
        let output = try call(Self.projectSegments, [
            "segments": bodies,
            "expectedRefs": Array(refs.values),
            "snapshot": snapshot,
            "events": events
        ], coreCall)
        guard let rows = output["history"] as? [Any] else { throw AppError.invalidResponse }
        cached = (key as NSArray, rows)
        return rows
    }

    /// A file that is gone or unreadable counts as missing, so the next page downloads it again.
    private func bodies(_ refs: [String: Any]) throws -> [[String: Any]]? {
        var bodies: [[String: Any]] = []
        for id in refs.keys {
            guard let body = body(id) else {
                storedIDs = try ids().subtracting([id])
                return nil
            }
            bodies.append(body)
        }
        return bodies
    }

    private func body(_ id: String) -> [String: Any]? {
        do {
            guard let data = try store.body(id) else { return nil }
            return try JSONSerialization.jsonObject(with: data) as? [String: Any]
        } catch {
            Self.logger.error("read sealed month failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.capture(error, operation: .persistence)
            return nil
        }
    }

    private func call(
        _ operation: String,
        _ input: [String: Any],
        _ coreCall: EventLogSyncEngine.CoreCall
    ) throws -> [String: Any] {
        try object(coreCall(operation, text(input)))
    }

    private func object(_ text: String) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            throw AppError.invalidResponse
        }
        return object
    }

    private func text(_ object: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }
}

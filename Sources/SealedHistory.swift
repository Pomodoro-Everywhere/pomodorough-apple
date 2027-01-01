import Foundation
import OSLog

/// Stores verified segments and projects their rows.
final class SealedHistory {
    private static let reduce = "eventLog.reduce.v1"
    private static let projectSegments = "eventLog.projectSegments.v1"
    private static let requiredSegments = "historyRequiredSegmentIds"
    private static let logger = Logger(subsystem: "me.egigoka.pomodorough", category: "SealedHistory")

    private let store: HistorySegmentStore
    private let maxProjectedBytes: Int
    /// Read from the folder once. Only this instance changes the folder.
    private var storedIDs: Set<String>?
    /// The last projected rows, kept in memory because sealed months rarely change.
    private var cached: (key: NSArray, rows: [HistoryItem])?

    /// The default leaves room for the snapshot and the events in each projection call.
    init(store: HistorySegmentStore, maxProjectedBytes: Int = 4 * 1024 * 1024) {
        self.store = store
        self.maxProjectedBytes = maxProjectedBytes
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

    /// Calls Core, and gives it the segments when a late action needs the events in them.
    func completing(_ coreCall: @escaping EventLogSyncEngine.CoreCall) -> EventLogSyncEngine.CoreCall {
        { operation, input in
            let output = try coreCall(operation, input)
            guard operation == Self.reduce else { return output }
            return try self.restoreRequired(input: input, output: output, coreCall: coreCall)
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

    /// Gives Core the sealed months that a late event reaches, until it asks for no more.
    /// When one is missing, or they do not fit in one request, the last projection
    /// stays valid and the event waits.
    private func restoreRequired(
        input: String,
        output: String,
        coreCall: EventLogSyncEngine.CoreCall
    ) throws -> String {
        var output = output
        var suppliedCount = 0
        while let required = try requiredSegmentIDs(in: output) {
            guard required.count > suppliedCount else { throw AppError.invalidResponse }
            guard let bodies = try bodies(required) else { return output }
            var request = try object(input)
            request["segments"] = bodies
            do {
                output = try coreCall(Self.reduce, text(request))
            } catch SharedCoreError.inputTooLarge {
                // Core reports the event as waiting for archived history.
                return output
            }
            suppliedCount = required.count
        }
        return output
    }

    private func requiredSegmentIDs(in output: String) throws -> [String]? {
        // Parsing every projection only to find nothing would slow down each action.
        guard output.contains(Self.requiredSegments) else { return nil }
        return try object(output)[Self.requiredSegments] as? [String]
    }

    /// The rows that the history of `state` leaves out, newest first. They stay away while
    /// a segment is missing, and the next page downloads it again.
    func rows(leftOutOf state: PersistedTimerState) -> [HistoryItem] {
        guard let ids = state.sealedMonthIDs, !ids.isEmpty, let log = state.eventLogState else { return [] }
        do {
            return try rows(ids, log: log, coreCall: EventLogRuntime.makeCoreCall(SharedCore.bundled())) ?? []
        } catch {
            Self.logger.error("project sealed months failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.capture(error, operation: .persistence)
            return []
        }
    }

    func rows(
        _ ids: [String],
        log: PersistedEventLogState,
        coreCall: EventLogSyncEngine.CoreCall
    ) throws -> [HistoryItem]? {
        let snapshot = try object(log.snapshotJSON ?? "{}")
        let refs = try Self.refs(in: snapshot).filter { ids.contains($0.key) }
        let key: [Any] = [refs, try renamingInputs(snapshot, log) ?? NSNull()]
        if let cached, cached.key.isEqual(to: key) { return cached.rows }
        let sortedIDs = refs.keys.sorted()
        var input: [String: Any] = [
            "historySegments": sortedIDs.compactMap { refs[$0] }, "snapshot": snapshot, "events": try events(of: log)
        ]
        var rows: [HistoryItem] = []
        var remaining = sortedIDs[...]
        while !remaining.isEmpty {
            let first = remaining.startIndex
            guard let batch = try nextBatch(of: &remaining) else { return nil }
            input["segments"] = batch
            input["expectedRefs"] = sortedIDs[first..<remaining.startIndex].compactMap { refs[$0] }
            guard let history = try call(Self.projectSegments, input, coreCall)["history"] as? [Any] else {
                throw AppError.invalidResponse
            }
            rows += try JSONDecoder.apiResponse(
                [HistoryItem].self, from: JSONSerialization.data(withJSONObject: history)
            )
        }
        rows.sort { Self.isNewer($0, $1) }
        cached = (key as NSArray, rows)
        return rows
    }

    /// Only renames change sealed rows. They depend on the tasks and on the task events around them.
    private func renamingInputs(_ snapshot: [String: Any], _ log: PersistedEventLogState) throws -> [Any]? {
        let renames = snapshot["renames"] as? [String: Any] ?? [:]
        let hasPendingRename = [log.syncedEventsJSON, log.pendingEventsJSON].contains { $0.contains("\"task.rename\"") }
        guard hasPendingRename || !renames.isEmpty else { return nil }
        let taskEvents = try events(of: log).filter {
            ($0["action"] as? [String: Any])?["type"].flatMap { $0 as? String }?.hasPrefix("task.") == true
        }
        return [renames, snapshot["tasks"] ?? NSNull(), snapshot["vectorClock"] ?? NSNull(), taskEvents]
    }

    private func events(of log: PersistedEventLogState) throws -> [[String: Any]] {
        try object(log.syncedEventsJSON).merging(object(log.pendingEventsJSON)) { $1 }
            .sorted { $0.key < $1.key }.compactMap { $0.value as? [String: Any] }
    }

    /// Takes the segments that fit in one projection call from the front of `ids`.
    private func nextBatch(of ids: inout ArraySlice<String>) throws -> [[String: Any]]? {
        var batch: [[String: Any]] = []
        var bytes = 0
        while let id = ids.first {
            guard let body = try storedBody(id) else { return nil }
            bytes += body.bytes
            if !batch.isEmpty, bytes > maxProjectedBytes { break }
            batch.append(body.json)
            ids.removeFirst()
        }
        return batch
    }

    /// The order that Core gives the recent rows.
    private static func isNewer(_ left: HistoryItem, _ right: HistoryItem) -> Bool {
        let ends = (left.date ?? .distantPast, right.date ?? .distantPast)
        return ends.0 == ends.1 ? left.timerId < right.timerId : ends.0 > ends.1
    }

    private func bodies(_ ids: [String]) throws -> [[String: Any]]? {
        var bodies: [[String: Any]] = []
        for id in ids {
            guard let body = try storedBody(id) else { return nil }
            bodies.append(body.json)
        }
        return bodies
    }

    /// A file that is gone or unreadable counts as missing, so the next page downloads it again.
    private func storedBody(_ id: String) throws -> (json: [String: Any], bytes: Int)? {
        do {
            if let data = try store.body(id),
               let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] { return (json, data.count) }
        } catch {
            Self.logger.error("read sealed month failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.capture(error, operation: .persistence)
        }
        storedIDs = try ids().subtracting([id])
        return nil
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

import Foundation

struct TaskPlansSnapshot: Decodable, Sendable {
    let plans: [TaskPlan]
}

struct DayPlanState: Codable, Equatable, Sendable {
    static let storageKey = "task-day-plans-v1"
    static let maxBatchSize = 256

    var plans: [TaskPlan] = []
    var pendingEdits: [String: TaskPlan] = [:]
    var incarnation: String?
    var adoptedLegacyBoard = false

    static func localDayString(
        for date: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        let year = components.year ?? 1970
        let month = components.month ?? 1
        let day = components.day ?? 1
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    mutating func bind(to account: String) {
        if let incarnation, incarnation != account {
            plans = []
            pendingEdits = [:]
        }
        incarnation = account
    }

    mutating func applyLocalOutput(_ output: CorePlanDayOutput) {
        plans = output.plans
        for edit in output.edits {
            pendingEdits[edit.taskId.lowercased()] = edit
        }
    }

    mutating func pruneUnreferencedPendingEdits(
        localTaskIDs: Set<String>,
        serverTaskIDs: Set<String>
    ) {
        let known = localTaskIDs.union(serverTaskIDs)
        pendingEdits = pendingEdits.filter { known.contains($0.key.lowercased()) }
    }

    func batch(for serverKnownTaskIDs: Set<String>) -> [TaskPlan] {
        let sortedKeys = pendingEdits.keys
            .filter { serverKnownTaskIDs.contains($0.lowercased()) }
            .sorted()
        return sortedKeys.prefix(Self.maxBatchSize).compactMap { pendingEdits[$0] }
    }

    mutating func restoreAfterBootstrap(liveTaskIDs: Set<String>) {
        let live = Set(liveTaskIDs.map { $0.lowercased() })
        incarnation = nil
        plans = plans.filter { live.contains($0.taskId.lowercased()) }
        pendingEdits = pendingEdits.filter { live.contains($0.key.lowercased()) }
        for plan in plans {
            let key = plan.taskId.lowercased()
            if pendingEdits[key] == nil {
                pendingEdits[key] = plan
            }
        }
    }

    mutating func applyServerSnapshot(
        _ serverPlans: [TaskPlan],
        sent: [TaskPlan],
        liveTaskIDs: Set<String>,
        nowMs: Int64,
        core: SharedCore
    ) throws {
        var nextPending = pendingEdits
        for edit in sent {
            let key = edit.taskId.lowercased()
            if nextPending[key] == edit {
                nextPending.removeValue(forKey: key)
            }
        }
        let live = Set(liveTaskIDs.map { $0.lowercased() })
        let sortedLive = live.sorted()
        let remaining = nextPending
            .filter { live.contains($0.key.lowercased()) }
            .sorted { $0.key < $1.key }
            .map(\.value)
        let merged = try Self.mergeInChunks(
            serverPlans: serverPlans,
            remaining: remaining,
            liveTaskIDs: sortedLive,
            nowMs: nowMs,
            core: core
        )
        pendingEdits = nextPending
        plans = merged
    }

    mutating func markIrohEditsCaptured(_ captured: [TaskPlan]) {
        for edit in captured {
            let key = edit.taskId.lowercased()
            if pendingEdits[key] == edit {
                pendingEdits.removeValue(forKey: key)
            }
        }
    }

    /// Keeps edits that the room log does not hold yet, unless the log has a
    /// newer plan for the task. `plans` is what the log shows.
    mutating func keepUncaptured(_ edits: [String: TaskPlan], liveTaskIDs: Set<UUID>) {
        let live = Set(liveTaskIDs.map { $0.uuidString.lowercased() })
        for (key, edit) in edits where live.contains(key) {
            let index = plans.firstIndex { $0.taskId.lowercased() == key }
            if let index {
                let logged = plans[index]
                guard (logged.updatedAtMs, logged.editId) < (edit.updatedAtMs, edit.editId) else { continue }
                plans[index] = edit
            } else {
                plans.append(edit)
            }
            pendingEdits[key] = edit
        }
    }

    mutating func mergeIrohPlans(
        _ remoteEdits: [TaskPlan],
        liveTaskIDs: Set<String>,
        nowMs: Int64,
        core: SharedCore
    ) throws {
        let live = Set(liveTaskIDs.map { $0.lowercased() })
        let sortedLive = live.sorted()
        let uncaptured = pendingEdits
            .filter { live.contains($0.key.lowercased()) }
            .sorted { $0.key < $1.key }
            .map(\.value)
        var current: [TaskPlan] = []
        for round in Self.distinctTaskRounds(from: remoteEdits + uncaptured) {
            current = try Self.mergeInChunks(
                serverPlans: current,
                remaining: round,
                liveTaskIDs: sortedLive,
                nowMs: nowMs,
                core: core
            )
        }
        plans = current
    }

    private static func distinctTaskRounds(from edits: [TaskPlan]) -> [[TaskPlan]] {
        var grouped: [String: [TaskPlan]] = [:]
        for edit in edits {
            grouped[edit.taskId.lowercased(), default: []].append(edit)
        }
        let keys = grouped.keys.sorted()
        let maxDepth = grouped.values.map(\.count).max() ?? 0
        return (0..<maxDepth).map { depth in
            keys.compactMap { key in
                let list = grouped[key] ?? []
                return depth < list.count ? list[depth] : nil
            }
        }
    }

    private static func mergeInChunks(
        serverPlans: [TaskPlan],
        remaining: [TaskPlan],
        liveTaskIDs: [String],
        nowMs: Int64,
        core: SharedCore
    ) throws -> [TaskPlan] {
        guard !remaining.isEmpty else {
            return try core.mergeTaskPlans(CoreTaskPlansInput(
                taskIds: liveTaskIDs,
                plans: serverPlans,
                changes: [],
                nowMs: nowMs
            ))
        }
        let remainingMaxUpdatedAtMs = remaining.map(\.updatedAtMs).max() ?? nowMs
        let mergeNowMs = max(nowMs, remainingMaxUpdatedAtMs)
        var current = serverPlans
        var offset = 0
        while offset < remaining.count {
            let end = min(offset + maxBatchSize, remaining.count)
            let chunk = Array(remaining[offset..<end])
            current = try core.mergeTaskPlans(CoreTaskPlansInput(
                taskIds: liveTaskIDs,
                plans: current,
                changes: chunk,
                nowMs: mergeNowMs
            ))
            offset = end
        }
        return current
    }

    func estimate(for taskID: UUID) -> Int? {
        let key = taskID.uuidString.lowercased()
        return plans.first(where: { $0.taskId.lowercased() == key })?.estimate
    }

    func isPlannedToday(_ taskID: UUID, today: String) -> Bool {
        let key = taskID.uuidString.lowercased()
        guard let plan = plans.first(where: { $0.taskId.lowercased() == key }),
              let day = plan.day else { return false }
        return day <= today
    }
}

import Foundation

struct TaskPlansSnapshot: Decodable, Sendable {
    let plans: [TaskPlan]
}

struct DayPlanState: Codable, Equatable, Sendable {
    static let storageKey = "task-day-plans-v1"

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
        return sortedKeys.prefix(256).compactMap { pendingEdits[$0] }
    }

    mutating func applyServerSnapshot(
        _ serverPlans: [TaskPlan],
        sent: [TaskPlan],
        liveTaskIDs: Set<String>,
        nowMs: Int64,
        core: SharedCore
    ) throws {
        for edit in sent {
            let key = edit.taskId.lowercased()
            if pendingEdits[key] == edit {
                pendingEdits.removeValue(forKey: key)
            }
        }
        let remaining = Array(pendingEdits.values.filter { liveTaskIDs.contains($0.taskId.lowercased()) })
        let merged = try core.mergeTaskPlans(CoreTaskPlansInput(
            taskIds: liveTaskIDs.sorted(),
            plans: serverPlans,
            changes: remaining,
            nowMs: nowMs
        ))
        plans = merged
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

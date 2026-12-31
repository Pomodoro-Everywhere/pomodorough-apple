import Foundation

struct TaskCompletionEdit: Codable, Equatable, Sendable {
    let taskId: UUID
    let done: Bool
    var editId = UUID()
    let updatedAtMs: Int64

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(taskId.uuidString.lowercased(), forKey: .taskId)
        try values.encode(done, forKey: .done)
        try values.encode(editId.uuidString.lowercased(), forKey: .editId)
        try values.encode(updatedAtMs, forKey: .updatedAtMs)
    }
}

struct TaskCompletionSnapshot: Decodable, Sendable {
    let completions: [TaskCompletionEdit]
}

/// Workspace-local preferences live together so a write cannot separate
/// the visible checkbox from its pending edit, including a reopen.
struct TaskBoardPlan: Codable, Equatable {
    static let storageKey = "task-board-plan-v1"
    var done: Set<UUID> = []
    var pending: [UUID: TaskCompletionEdit] = [:]
    var acceptedAtMs: [UUID: Int64] = [:]
    var incarnation: String?
    var pinned: [UUID: Date] = [:]
    var estimates: [UUID: Int] = [:]

    init(legacyDone: Set<UUID> = []) {
        for id in legacyDone { setDone(true, id: id, at: 0) }
    }

    mutating func setDone(_ value: Bool, id: UUID, at timestamp: Int64) {
        if value { done.insert(id) } else { done.remove(id) }
        // A clock behind the last server winner must still be able to reopen a task.
        let previous = max(pending[id]?.updatedAtMs ?? -1, acceptedAtMs[id] ?? -1)
        let editTime = previous >= timestamp && previous < WireBounds.maxSafeInteger ? previous + 1 : timestamp
        pending[id] = TaskCompletionEdit(taskId: id, done: value, updatedAtMs: editTime)
    }

    func isPinned(_ id: UUID, on date: Date, calendar: Calendar = .autoupdatingCurrent) -> Bool {
        pinned[id].map { calendar.isDate($0, inSameDayAs: date) } ?? false
    }

    mutating func bind(to account: String) {
        if let incarnation, incarnation != account { self = TaskBoardPlan() }
        incarnation = account
    }

    mutating func keepOnly(_ live: Set<UUID>) {
        done.formIntersection(live)
        pending = pending.filter { live.contains($0.key) }
        acceptedAtMs = acceptedAtMs.filter { live.contains($0.key) }
        pinned = pinned.filter { live.contains($0.key) }
        estimates = estimates.filter { live.contains($0.key) }
    }

    func batch(for accountTasks: Set<UUID>) -> [TaskCompletionEdit] {
        Array(pending.values.lazy.filter { accountTasks.contains($0.taskId) }.prefix(256))
    }

    /// The last known edit of every mark, for a workspace that has none yet.
    var completionEdits: [TaskCompletionEdit] {
        pending.values + done.subtracting(pending.keys).map {
            TaskCompletionEdit(taskId: $0, done: true, updatedAtMs: acceptedAtMs[$0] ?? 0)
        }
    }

    /// The server runs the Core reducer. A winning remote edit can supersede
    /// a submitted one, but an edit made during the request must stay queued.
    mutating func apply(_ snapshot: TaskCompletionSnapshot, sent: [TaskCompletionEdit], live: Set<UUID>) throws {
        var winners: [UUID: TaskCompletionEdit] = [:]
        for edit in snapshot.completions {
            guard WireBounds.containsUnsigned(edit.updatedAtMs), edit.updatedAtMs > 0 || edit.done,
                  winners.updateValue(edit, forKey: edit.taskId) == nil else {
                throw AppError.invalidResponse
            }
        }
        for edit in sent {
            guard let winner = winners[edit.taskId],
                  (winner.updatedAtMs, winner.editId.uuidString) >= (edit.updatedAtMs, edit.editId.uuidString),
                  winner.editId != edit.editId || winner == edit else {
                throw AppError.invalidResponse
            }
        }
        for edit in sent where pending[edit.taskId] == edit {
            pending.removeValue(forKey: edit.taskId)
        }
        for id in live {
            acceptedAtMs[id] = winners[id]?.updatedAtMs
            guard pending[id] == nil else { continue }
            if winners[id]?.done == true { done.insert(id) } else { done.remove(id) }
        }
    }
}

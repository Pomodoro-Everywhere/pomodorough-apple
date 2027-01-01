import Foundation

struct CoreBreakLengthInput: Encodable, Equatable, Sendable {
    let breakPhase: TimerPhase
    let durationsMs: DurationValues
    let history: [HistoryItem]
}

struct CoreBreakLengthOutput: Decodable, Equatable, Sendable {
    let schemaVersion: Int
    let durationMs: Int64
}

struct CoreStartParseTask: Codable, Equatable, Sendable {
    let id: String
    let title: String
    let done: Bool
}

struct CoreStartParseInput: Encodable, Equatable, Sendable {
    let text: String
    let tasks: [CoreStartParseTask]
    let selectedTaskId: String?
    let nextBreakPhase: TimerPhase
    let timerStatus: String

    private enum CodingKeys: String, CodingKey {
        case text, tasks, selectedTaskId, nextBreakPhase, timerStatus
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(text, forKey: .text)
        try container.encode(tasks, forKey: .tasks)
        if let selectedTaskId {
            try container.encode(selectedTaskId, forKey: .selectedTaskId)
        } else {
            try container.encodeNil(forKey: .selectedTaskId)
        }
        try container.encode(nextBreakPhase, forKey: .nextBreakPhase)
        try container.encode(timerStatus, forKey: .timerStatus)
    }
}

enum CoreStartParseAction: String, Codable, Equatable, Sendable {
    case startFocus, startBreak, plan, pause, resume, finish, cancel, skip, none
}

enum CoreStartParseReason: String, Codable, Equatable, Sendable {
    case empty, missingTitle, invalidTitle, timerActive, noActiveTimer
}

enum CoreStartParsePosition: String, Codable, Equatable, Sendable {
    case first, last
}

struct CoreStartParseTaskTarget: Codable, Equatable, Sendable {
    let taskId: String
    let title: String
    let isNew: Bool
}

struct CoreStartParseOutput: Decodable, Equatable, Sendable {
    let schemaVersion: Int
    let action: CoreStartParseAction
    let reason: CoreStartParseReason?
    let phase: TimerPhase?
    let plannedDurationMs: Int64?
    let openEnded: Bool
    let task: CoreStartParseTaskTarget?
    let position: CoreStartParsePosition?
    let matches: [String]
}

struct TaskPlan: Codable, Equatable, Sendable {
    let taskId: String
    let day: String?
    let rank: Int64
    let estimate: Int?
    let editId: String
    let updatedAtMs: Int64

    private enum CodingKeys: String, CodingKey {
        case taskId, day, rank, estimate, editId, updatedAtMs
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(taskId, forKey: .taskId)
        if let day {
            try container.encode(day, forKey: .day)
        } else {
            try container.encodeNil(forKey: .day)
        }
        try container.encode(rank, forKey: .rank)
        if let estimate {
            try container.encode(estimate, forKey: .estimate)
        } else {
            try container.encodeNil(forKey: .estimate)
        }
        try container.encode(editId, forKey: .editId)
        try container.encode(updatedAtMs, forKey: .updatedAtMs)
    }

    /// The last edit of each task, in the order of the tasks.
    static func newest(of edits: [Self]) -> [Self] {
        Dictionary(grouping: edits) { $0.taskId.lowercased() }.values
            .compactMap { $0.max { ($0.updatedAtMs, $0.editId) < ($1.updatedAtMs, $1.editId) } }
            .sorted { $0.taskId < $1.taskId }
    }
}

struct CoreTaskPlansInput: Encodable, Equatable, Sendable {
    let taskIds: [String]
    let plans: [TaskPlan]
    let changes: [TaskPlan]
    let nowMs: Int64
}

struct CorePlanDayTask: Codable, Equatable, Sendable {
    let id: String
    let done: Bool
}

enum CorePlanDayPosition: String, Codable, Equatable, Sendable {
    case first, last, before, after
}

struct CoreAdoptedEstimate: Codable, Equatable, Sendable {
    let taskId: String
    let estimate: Int
}

enum CorePlanDayAction: Equatable, Sendable {
    case plan(taskId: String, position: CorePlanDayPosition, anchorTaskId: String?)
    case unplan(taskId: String)
    case estimate(taskId: String, estimate: Int?)
    case rename(taskId: String, newTaskId: String)
    case adopt(planned: [String], estimates: [CoreAdoptedEstimate])
}

extension CorePlanDayAction: Encodable {
    private enum CodingKeys: String, CodingKey {
        case type, taskId, position, anchorTaskId, estimate, newTaskId, planned, estimates
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .plan(let taskId, let position, let anchorTaskId):
            try container.encode("plan", forKey: .type)
            try container.encode(taskId, forKey: .taskId)
            try container.encode(position, forKey: .position)
            if let anchorTaskId {
                try container.encode(anchorTaskId, forKey: .anchorTaskId)
            } else {
                try container.encodeNil(forKey: .anchorTaskId)
            }
        case .unplan(let taskId):
            try container.encode("unplan", forKey: .type)
            try container.encode(taskId, forKey: .taskId)
        case .estimate(let taskId, let estimate):
            try container.encode("estimate", forKey: .type)
            try container.encode(taskId, forKey: .taskId)
            if let estimate {
                try container.encode(estimate, forKey: .estimate)
            } else {
                try container.encodeNil(forKey: .estimate)
            }
        case .rename(let taskId, let newTaskId):
            try container.encode("rename", forKey: .type)
            try container.encode(taskId, forKey: .taskId)
            try container.encode(newTaskId, forKey: .newTaskId)
        case .adopt(let planned, let estimates):
            try container.encode("adopt", forKey: .type)
            try container.encode(planned, forKey: .planned)
            try container.encode(estimates, forKey: .estimates)
        }
    }
}

struct CorePlanDayChange: Encodable, Equatable, Sendable {
    let changeId: String
    let nowMs: Int64
    let action: CorePlanDayAction
}

struct CorePlanDayInput: Encodable, Equatable, Sendable {
    let today: String
    let tasks: [CorePlanDayTask]
    let plans: [TaskPlan]
    let change: CorePlanDayChange?

    private enum CodingKeys: String, CodingKey {
        case today, tasks, plans, change
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(today, forKey: .today)
        try container.encode(tasks, forKey: .tasks)
        try container.encode(plans, forKey: .plans)
        if let change {
            try container.encode(change, forKey: .change)
        } else {
            try container.encodeNil(forKey: .change)
        }
    }
}

struct CorePlanDayTodayRow: Codable, Equatable, Identifiable, Sendable {
    let taskId: String
    let estimate: Int?
    let carried: Bool

    var id: String { taskId }
}

struct CorePlanDayLaterRow: Codable, Equatable, Identifiable, Sendable {
    let taskId: String
    let estimate: Int?
    let day: String?

    var id: String { taskId }
}

struct CorePlanDayOutput: Decodable, Equatable, Sendable {
    let schemaVersion: Int
    let today: [CorePlanDayTodayRow]
    let later: [CorePlanDayLaterRow]
    let plans: [TaskPlan]
    let edits: [TaskPlan]
}

struct CoreLandscapeSpan: Codable, Equatable, Sendable {
    let start: Date
    let end: Date
}

struct CoreLandscapeInput: Encodable, Equatable, Sendable {
    let spans: [CoreLandscapeSpan]
    let history: [HistoryItem]
}

struct CoreLandscapeWindow: Decodable, Equatable, Sendable {
    let start: Date
    let end: Date
}

struct CoreLandscapePoint: Decodable, Equatable, Sendable {
    let x: Int
    let y: Int

    init(x: Int, y: Int) {
        self.x = x
        self.y = y
    }

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        x = try container.decode(Int.self)
        y = try container.decode(Int.self)
    }
}

struct CoreLandscapePeak: Decodable, Equatable, Identifiable, Sendable {
    let x: Int
    let y: Int
    let elapsedMs: Int64
    let historyId: String?
    let startedAt: Date?
    let endedAt: Date?
    let span: Int?
    let sessions: Int?
    let longestHistoryId: String?

    var id: String {
        if let historyId { return "session:\(historyId)" }
        if let span { return "span:\(span)" }
        return "peak:\(x):\(y)"
    }
}

struct CoreLandscapeOutput: Decodable, Equatable, Sendable {
    let schemaVersion: Int
    let window: CoreLandscapeWindow
    let near: [CoreLandscapePoint]
    let far: [CoreLandscapePoint]
    let peaks: [CoreLandscapePeak]
}

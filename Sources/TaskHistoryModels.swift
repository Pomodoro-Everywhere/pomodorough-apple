import CryptoKit
import Foundation

struct HistoryItem: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let timerId: String
    let commandId: String?
    let taskId: String?
    let phase: TimerPhase
    let status: String
    let plannedDurationMs: Int64
    let completedAt: Date?
    let endedAt: Date?
    /// The time the run counted, pauses excluded, as Core recorded it
    /// (0 through `plannedDurationMs`, or 14,400,000 ms for open-ended focus).
    /// Nil means the row was stored before Core 0.55.0.
    var elapsedMs: Int64? = nil
    var openEnded: Bool? = nil
    var startedAt: Date? = nil
    var startEstimated: Bool? = nil

    var date: Date? { completedAt ?? endedAt }
    var isOpenEnded: Bool { openEnded == true && phase == .focus }
    var knownStartedAt: Date? { startEstimated == true ? nil : startedAt }
    var minutes: Int { max(1, Int((plannedDurationMs + 59_999) / 60_000)) }
    /// Minutes Core recorded, by the rule that totals use too
    /// (`TaskTimeText.elapsedMinutes`).
    var elapsedMinutes: Int? { elapsedMs.map(TaskTimeText.elapsedMinutes) }
    var statusText: String {
        guard !isFinishedEarly else { return String(localized: "Finished early") }
        return CanonicalTimer.Status(rawValue: status)?.localizedText ?? status.capitalized
    }

    /// A completed run that Core recorded as shorter than its plan. Core has
    /// no separate status for it.
    var isFinishedEarly: Bool {
        status == CanonicalTimer.Status.completed.rawValue
            && elapsedMs.map { $0 < plannedDurationMs } == true
    }

    /// The time this row adds to totals: the value Core recorded. Core fills
    /// it on every row it projects, old rows included, so the client has no
    /// rule of its own. A row that never passed through Core has no recorded
    /// time and adds nothing.
    var recordedElapsedMs: Int64 { elapsedMs ?? 0 }

    /// A row with `elapsedMs` shows the time it ran. A cancelled or superseded
    /// row stored before then has only its plan, and it did not run that
    /// long, so its minutes are worded as planned.
    var isPlannedDurationOnly: Bool {
        elapsedMs == nil
            && (status == CanonicalTimer.Status.cancelled.rawValue || status == CanonicalTimer.Status.superseded.rawValue)
    }

    var durationText: String {
        if let elapsedMinutes { return TaskTimeText.shortMinutes(elapsedMinutes) }
        guard isPlannedDurationOnly else { return TaskTimeText.shortMinutes(minutes) }
        return String(localized: "\(minutes) min planned")
    }

    var spokenDurationText: String {
        if let elapsedMinutes { return String(localized: "\(elapsedMinutes) minutes") }
        guard isPlannedDurationOnly else { return String(localized: "\(minutes) minutes") }
        return String(localized: "\(minutes) minutes planned")
    }

    /// Core's range for the field: 0 to the plan, or 4 hours for open-ended
    /// focus. A row without it is valid.
    var hasElapsedWithinPlan: Bool {
        guard let elapsedMs else { return true }
        let limit = isOpenEnded ? FlowModePreference.maxOpenEndedDurationMs : plannedDurationMs
        return (0...limit).contains(elapsedMs)
    }

    var isValid: Bool {
        let validTerminalDate: Bool
        switch status {
        case CanonicalTimer.Status.completed.rawValue:
            validTerminalDate = completedAt != nil
        case CanonicalTimer.Status.cancelled.rawValue,
             CanonicalTimer.Status.superseded.rawValue:
            validTerminalDate = completedAt == nil && endedAt != nil
        default:
            validTerminalDate = false
        }
        return !id.isEmpty
            && !timerId.isEmpty
            && (commandId == nil || commandId?.isEmpty == false)
            && (taskId == nil || taskId.flatMap(UUID.init(uuidString:)) != nil)
            && (openEnded == nil || (openEnded == true && phase == .focus))
            && DurationValues.isValidSessionDuration(plannedDurationMs)
            && hasElapsedWithinPlan
            && validTerminalDate
            && date.flatMap(WireBounds.physicalMilliseconds(for:)) != nil
            && (endedAt == nil || endedAt.flatMap(WireBounds.physicalMilliseconds(for:)) != nil)
            && (startedAt == nil || startedAt.flatMap(WireBounds.physicalMilliseconds(for:)) != nil)
    }
}

struct FocusTask: Codable, Identifiable, Equatable, Hashable, Sendable {
    let id: UUID
    let title: String

    private enum CodingKeys: String, CodingKey { case id, title }

    private static let idDomainPrefix = Data("pomodorough.task.v1\0".utf8)

    init?(title rawTitle: String) {
        let title = Self.normalizedTitle(rawTitle)
        guard !title.isEmpty, title.utf8.count <= 512 else { return nil }
        self.id = Self.deterministicID(for: title)
        self.title = title
    }

    var isValid: Bool {
        Self(title: title)?.id == id
    }

    /// The composer's client-only rule (see core-ownership.md): a draft that
    /// is empty or only whitespace is not a task. The check trims nothing
    /// from the title that is sent.
    static func isBlankDraft(_ draft: String) -> Bool {
        draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func acceptsDraft(_ draft: String) -> Bool {
        guard !isBlankDraft(draft) else { return false }
        let normalized = normalizedTitle(draft)
        return !normalized.isEmpty && normalized.utf8.count <= 512
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        title = try values.decode(String.self, forKey: .title)
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id.uuidString.lowercased(), forKey: .id)
        try values.encode(title, forKey: .title)
    }

    static func normalizedTitle(_ title: String) -> String {
        if title.utf8.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }) {
            return title
        }
        let scalars = Array(title.precomposedStringWithCanonicalMapping.unicodeScalars)
        var lowerBound = 0
        var upperBound = scalars.count
        while lowerBound < upperBound, !isPrintable(scalars[lowerBound]) {
            lowerBound += 1
        }
        while upperBound > lowerBound, !isPrintable(scalars[upperBound - 1]) {
            upperBound -= 1
        }
        return scalars[lowerBound..<upperBound].reduce(into: "") { result, scalar in
            result.unicodeScalars.append(scalar)
        }
    }

    private static func deterministicID(for title: String) -> UUID {
        var hasher = SHA256()
        hasher.update(data: idDomainPrefix)
        var copy = title
        copy.withUTF8 { hasher.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        let digest = hasher.finalize()
        var bytes = digest.withUnsafeBytes { Array($0.prefix(16)) }
        bytes[6] = (bytes[6] & 0x0F) | 0x80
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    private static func isPrintable(_ scalar: Unicode.Scalar) -> Bool {
        if scalar == " " { return true }
        switch scalar.properties.generalCategory {
        case .control, .format, .surrogate, .privateUse, .unassigned,
             .lineSeparator, .paragraphSeparator, .spaceSeparator:
            return false
        default:
            return true
        }
    }
}

struct LocalTaskState: Codable, Equatable, Sendable {
    var tasks: [FocusTask]
    var selectedTaskID: UUID?
    var assignments: [String: FocusTask]

    static let empty = Self(tasks: [], selectedTaskID: nil, assignments: [:])
}

struct TaskDailySummary: Identifiable, Equatable, Sendable {
    let task: FocusTask
    let finishedPomodoros: Int
    let timeSpentMs: Int64

    var id: UUID { task.id }
}

struct CompletedFocusSummary: Identifiable, Equatable, Sendable {
    let id: String
    let taskTitle: String
    let completedPomodoros: Int
    let timeSpentMs: Int64
}

enum HistoryAnalytics {
    static func taskContext(
        for item: HistoryItem,
        taskForItem: (HistoryItem) -> FocusTask?
    ) -> String {
        if let task = taskForItem(item) { return task.title }
        let taskID = item.taskId?.trimmingCharacters(in: .whitespacesAndNewlines)
        return taskID?.isEmpty == false ? String(localized: "Deleted task") : String(localized: "Unassigned")
    }

    static func completedFocusSummaries(
        from history: [HistoryItem],
        taskIDForItem: (HistoryItem) -> String? = { $0.taskId },
        taskForItem: (HistoryItem) -> FocusTask?
    ) -> [CompletedFocusSummary] {
        var totals: [String: (title: String, count: Int, timeMs: Int64)] = [:]
        for item in history {
            guard item.phase == .focus, item.status == CanonicalTimer.Status.completed.rawValue else { continue }
            let id: String
            let title: String
            if let task = taskForItem(item) {
                id = task.id.uuidString.lowercased()
                title = task.title
            } else if let unresolved = taskIDForItem(item)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !unresolved.isEmpty {
                id = "task:\(unresolved.lowercased())"
                title = String(localized: "Deleted task")
            } else {
                id = "unassigned"
                title = String(localized: "Unassigned")
            }
            let current = totals[id] ?? (title, 0, 0)
            totals[id] = (current.title, current.count + 1, current.timeMs + item.recordedElapsedMs)
        }
        return totals.map { id, total in
            CompletedFocusSummary(
                id: id,
                taskTitle: total.title,
                completedPomodoros: total.count,
                timeSpentMs: total.timeMs
            )
        }
        .sorted {
            if $0.timeSpentMs != $1.timeSpentMs { return $0.timeSpentMs > $1.timeSpentMs }
            if $0.completedPomodoros != $1.completedPomodoros {
                return $0.completedPomodoros > $1.completedPomodoros
            }
            let titleOrder = $0.taskTitle.localizedCaseInsensitiveCompare($1.taskTitle)
            if titleOrder != .orderedSame { return titleOrder == .orderedAscending }
            return $0.id < $1.id
        }
    }
}

import Foundation

/// One selectable entry in the Watch task list and Digital Crown carousel.
enum WatchTaskOption: Equatable, Identifiable, Sendable {
    case none
    case task(WatchTaskSummary)

    var id: String {
        switch self {
        case .none: "__none__"
        case .task(let summary): summary.id
        }
    }

    var taskId: String? {
        switch self {
        case .none: nil
        case .task(let summary): summary.id
        }
    }

    var title: String {
        switch self {
        case .none: String(localized: "No task")
        case .task(let summary): summary.title
        }
    }
}

/// DESIGN.md §6: Watch is a remote by nature — task first, big pause, crown
/// or list to switch tasks. Pure helpers shared by watchOS and unit tests.
enum WatchTaskSelection {
    static func options(from tasks: [WatchTaskSummary]) -> [WatchTaskOption] {
        [.none] + tasks.map(WatchTaskOption.task)
    }

    static func index(for taskId: String?, in tasks: [WatchTaskSummary]) -> Int {
        guard let taskId else { return 0 }
        let normalized = taskId.lowercased()
        guard let position = tasks.firstIndex(where: { $0.id.lowercased() == normalized }) else {
            return 0
        }
        return position + 1
    }

    static func taskId(atCrownValue value: Double, in tasks: [WatchTaskSummary]) -> String? {
        guard value.isFinite, !tasks.isEmpty else { return nil }
        let clamped = min(max(0, Int(value.rounded())), tasks.count)
        return clamped == 0 ? nil : tasks[clamped - 1].id
    }

    /// Task-first caption for the watch face: shows the current focus task
    /// when available and visible, falling back to the phase name on breaks
    /// or in Always-On Display (reduced luminance hides private task titles).
    static func headerTitle(
        for snapshot: WatchTimerSnapshot,
        phase: TimerPhase,
        isLuminanceReduced: Bool
    ) -> (title: String, isTaskTitle: Bool) {
        guard phase == .focus, !isLuminanceReduced else {
            return (phase.title, false)
        }
        if let active = snapshot.activeTaskTitle, !active.isEmpty {
            return (active, true)
        }
        if let selectedId = snapshot.selectedTaskId?.lowercased(),
           let match = snapshot.tasks.first(where: { $0.id.lowercased() == selectedId }),
           !match.title.isEmpty {
            return (match.title, true)
        }
        return (phase.title, false)
    }

    /// Emits a `selectTask` command only when the target differs from the
    /// snapshot's current task, preventing feedback loops on snapshot sync.
    static func commandForSelection(
        targetTaskId: String?,
        currentTaskId: String?
    ) -> WatchTimerCommand? {
        guard targetTaskId?.lowercased() != currentTaskId?.lowercased() else { return nil }
        return .selectTask(targetTaskId)
    }
}

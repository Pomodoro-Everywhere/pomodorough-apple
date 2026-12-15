import Foundation

enum FocusSessionScope {
    case current, next
}

/// A sheet may outlive the session that opened it.
struct FocusAssignment {
    let id: UUID?
    let timerID: String
    let surface: TimerSelectionSurface
    var newTask: FocusTask?

    func isValid(for timer: CanonicalTimer?, tasks: [FocusTask]) -> Bool {
        guard let timer, timer.phase == .focus, timer.id == timerID,
              timer.status == .running || timer.status == .paused else { return false }
        if let newTask { return newTask.id == id && newTask.isValid }
        return id == nil || tasks.contains { $0.id == id }
    }
}

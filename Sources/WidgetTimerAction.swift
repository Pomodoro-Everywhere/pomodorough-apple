#if os(iOS)
import Foundation

extension AppModel {
    func registerWidgetActions() {
        TimerWidgetIntent.execute = { [weak self] action, id in
            self?.performWidgetAction(action, timerID: id) == true
        }
    }

    func performWidgetAction(_ action: TimerWidgetAction, timerID: String?) -> Bool {
        defer {
            let title = activeTimer.flatMap { displayTask(for: $0)?.title } ?? selectedTaskTitle()
            TimerLiveActivityModifier.publishWidget(model: self, taskTitle: title)
        }
        guard !isWorkspaceMutationBlocked else { return false }
        if let timerID, activeTimer?.id != timerID {
            // An elapsed widget can still show Start when the same timer has
            // already been finalized by the app. Never affect its successor.
            guard activeTimer == nil, canonicalTimer?.id == timerID, action == .start || action == .skip
            else { return false }
        }
        switch action {
        case .start, .skip:
            if let timerID, activeTimer?.id == timerID { completeIfNeeded(timerID: timerID) }
            guard activeTimer == nil else { return false }
            return action == .start ? start() : skipSelectedPhase()
        case .pause:
            return activeTimer?.status == .running && pause()
        case .resume:
            return activeTimer?.status == .paused && resume()
        case .finish:
            return activeTimer != nil && finish()
        case .cancel:
            guard activeTimer != nil else { return false }
            cancel()
            return activeTimer == nil
        }
    }
}
#endif

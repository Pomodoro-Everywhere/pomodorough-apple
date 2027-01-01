import SwiftUI

/// The "Back to it?" question after a finished break. On the Timer tab it
/// takes the place of the controls under the dial; on other tabs
/// `BackToItPrompt` shows it in the page flow above the content.
struct BackToItOffer {
    let historyID: String
    let dismiss: () -> Void
    let chooseTask: () -> Void

    @MainActor
    func accept(task: UUID?, model: AppModel) {
        if model.continueFocus(on: task) { dismiss() }
    }

    static func continueTitle(task: String?) -> String {
        guard let task else { return String(localized: "Continue") }
        return String(localized: "Continue \(task)")
    }

    @MainActor
    static func selectedTaskTitle(in model: AppModel) -> String? {
        model.tasks.first { $0.id == model.selectedTaskID }?.title
    }
}

extension EnvironmentValues {
    @Entry var backToItOffer: BackToItOffer? = nil
}

/// Where a finished session's feedback shows.
enum SessionFeedbackPlacement: Equatable {
    /// "Back to it?" replaces the controls under the dial.
    case timerControls
    /// A summary or "Back to it?" sits above the page content.
    case pageTop
}

/// Which controls the Timer tab shows under the dial.
enum TimerControlSet: Equatable {
    case timer
    /// Title, Continue, then Switch task and Stop for now. No task row,
    /// Start, Skip, Finish or Cancel.
    case backToIt

    static func resolve(offerPresent: Bool, isTimerActive: Bool) -> TimerControlSet {
        offerPresent && !isTimerActive ? .backToIt : .timer
    }
}

import AppIntents
import Foundation

enum TimerWidgetAction: String, AppEnum {
    case start, pause, resume, finish, cancel, skip

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Timer action"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .start: "Start", .pause: "Pause", .resume: "Resume",
        .finish: "Finish and count time", .cancel: "Cancel and discard time", .skip: "Skip"
    ]
}

/// LiveActivityIntent routes the tap to the app process, where the same
/// workspace, projection and durable writer serve all timer surfaces.
struct TimerWidgetIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Control timer"
    static let isDiscoverable = false
    @MainActor static var execute: (@MainActor (TimerWidgetAction, String?) -> Bool)?

    @Parameter(title: "Action") var action: TimerWidgetAction
    @Parameter(title: "Session") var timerID: String?

    init() {}

    init(_ action: TimerWidgetAction, timerID: String? = nil) {
        self.action = action
        self.timerID = timerID
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard Self.execute?(action, timerID) == true else { throw TimerActionFailure() }
        return .result()
    }
}

private struct TimerActionFailure: Error, CustomLocalizedStringResourceConvertible {
    var localizedStringResource: LocalizedStringResource {
        "Timer unavailable or changed. Check the latest timer."
    }
}

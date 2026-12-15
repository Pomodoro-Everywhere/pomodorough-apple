import AppIntents
import SwiftUI
import WidgetKit

struct TimerControlConfiguration: ControlConfigurationIntent {
    static let title: LocalizedStringResource = "Control timer"

    @Parameter(title: "Action", default: .start)
    var action: TimerWidgetAction
}

struct TimerControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        AppIntentControlConfiguration(
            kind: "me.egigoka.pomodorough.timer.control", intent: TimerControlConfiguration.self
        ) { configuration in
            ControlWidgetButton(action: TimerWidgetIntent(configuration.action)) {
                label(configuration.action)
            }
        }
        .displayName("Pomodorough timer")
        .description("Choose a timer action for Control Center.")
    }

    @ViewBuilder
    private func label(_ action: TimerWidgetAction) -> some View {
        switch action {
        case .start: Label("Start", systemImage: "play.fill")
        case .pause: Label("Pause", systemImage: "pause.fill")
        case .resume: Label("Resume", systemImage: "play.fill")
        case .finish: Label("Finish and count time", systemImage: "checkmark")
        case .cancel: Label("Cancel and discard time", systemImage: "xmark")
        case .skip: Label("Skip", systemImage: "forward.fill")
        }
    }
}

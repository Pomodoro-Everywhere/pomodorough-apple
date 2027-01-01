import AppIntents
import Foundation

struct StartFocusAppIntent: AppIntent {
    static let title: LocalizedStringResource = "Start focus"
    static let description = IntentDescription(
        "Start a focus session, break, or plan a task using typed start."
    )

    @MainActor
    static var execute: (@MainActor (String) async -> StartFocusIntentOutcome)?

    @Parameter(
        title: "Text",
        description: "For example: 50 taxes, flow taxes, break 10, or + milk"
    )
    var text: String

    static var parameterSummary: some ParameterSummary {
        Summary("Start \(\.$text)")
    }

    init() {
        self.text = ""
    }

    init(text: String) {
        self.text = text
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let handler = Self.execute else {
            throw StartFocusIntentError.unavailable
        }
        let outcome = await handler(text)
        switch outcome {
        case .executed(let summary):
            return .result(dialog: IntentDialog(stringLiteral: summary))
        case .rejected(let message):
            throw StartFocusIntentError.rejected(message)
        }
    }
}

enum StartFocusIntentOutcome: Equatable, Sendable {
    case executed(String)
    case rejected(String)
}

enum StartFocusIntentError: Error, CustomLocalizedStringResourceConvertible, Equatable {
    case unavailable
    case rejected(String)

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .unavailable:
            "Pomodorough is not ready yet. Open the app and try again."
        case .rejected(let message):
            "\(message)"
        }
    }
}

struct PomodoroughAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartFocusAppIntent(),
            phrases: [
                "Start focus in \(.applicationName)",
                "Start a timer in \(.applicationName)"
            ],
            shortTitle: "Start focus",
            systemImageName: "timer"
        )
    }
}

extension AppModel {
    func registerStartFocusIntent() {
        StartFocusAppIntent.execute = { [weak self] text in
            guard let self else {
                return .rejected(String(localized: "Pomodorough is not ready yet."))
            }
            guard let parsed = self.parseTypedStart(text) else {
                return .rejected(String(localized: "Could not read that command."))
            }
            guard parsed.action != .none else {
                let reason = TypedStartPreview.text(for: parsed, model: self)
                    ?? String(localized: "Nothing to start.")
                return .rejected(reason)
            }
            guard await self.executeTypedStartOutput(parsed) else {
                return .rejected(String(localized: "Could not start right now."))
            }
            let summary = TypedStartPreview.text(for: parsed, model: self)
                ?? String(localized: "Started")
            return .executed(summary)
        }
    }
}

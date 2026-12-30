import Testing
@testable import Pomodorough

/// A pending account switch locks the workspace, so the prompt must be there
/// whenever no answer is running and nothing else needs reading first.
@Suite("Account switch prompt")
@MainActor
struct AccountSwitchPromptTests {
    @Test func asksWhileTheSwitchIsPending() {
        #expect(AccountSwitchPrompt.isShown(pending: true, isAnswering: false, showsError: false))
        #expect(!AccountSwitchPrompt.isShown(pending: false, isAnswering: false, showsError: false))
    }

    @Test func stepsAsideForARunningAnswerAndItsError() {
        #expect(!AccountSwitchPrompt.isShown(pending: true, isAnswering: true, showsError: false))
        #expect(!AccountSwitchPrompt.isShown(pending: true, isAnswering: false, showsError: true))
    }
}

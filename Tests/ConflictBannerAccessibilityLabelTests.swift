import Testing
@testable import Pomodorough

// R55-AU12: the Dismiss button's VoiceOver label closes the conflict message
// with exactly one period, whatever punctuation the message itself ends with.
@Suite("Conflict banner accessibility label")
struct ConflictBannerAccessibilityLabelTests {
    @Test(arguments: [
        // A message that already ends with a period (local failures).
        ("A synchronized change was rejected.", "Sync needs attention. A synchronized change was rejected. Dismiss"),
        // A server rejection reason has no closing punctuation.
        ("lost race", "Sync needs attention. lost race. Dismiss"),
        ("Retry later?", "Sync needs attention. Retry later. Dismiss"),
        ("Saved!", "Sync needs attention. Saved. Dismiss"),
        ("Syncing…", "Sync needs attention. Syncing. Dismiss"),
        // Only the closing period goes; the sentence inside stays whole.
        (
            "Saved sequence or trusted-time state is invalid. No local change was saved.",
            "Sync needs attention. Saved sequence or trusted-time state is invalid. No local change was saved. Dismiss"
        ),
    ])
    @MainActor
    func labelClosesTheMessageWithOnePeriod(message: String, label: String) {
        #expect(ConflictBanner.accessibilityLabel(message: message) == label)
    }

    @Test(arguments: [
        ("Syncing...", "Syncing"),
        ("Really?!", "Really"),
        ("trailing space. \n", "trailing space"),
        ("同期が拒否されました。", "同期が拒否されました"),
        ("هل تريد المتابعة؟", "هل تريد المتابعة"),
        ("تم رفض التغيير۔", "تم رفض التغيير"),
        // Right-to-left text keeps its trailing mark and closes its isolate.
        ("تم رفض التغيير.\u{200F}", "تم رفض التغيير\u{200F}"),
        ("\u{2067}تم رفض التغيير.\u{2069}", "\u{2067}تم رفض التغيير\u{2069}"),
        // Closing brackets and quotes are not closing punctuation.
        ("Task (draft)", "Task (draft)"),
        // Nothing but punctuation is left as it is instead of emptied.
        (".", "."),
    ])
    @MainActor
    func labelClauseDropsOnlyTheClosingPunctuation(message: String, clause: String) {
        #expect(ConflictBanner.labelClause(message) == clause)
    }
}

import Foundation
import Testing
@testable import Pomodorough

// Pins VoiceOver count grammar: every count in a composed accessibility
// string pluralizes on its own ("1 completed focus run", "3 completed focus runs").
@MainActor
@Suite("VoiceOver count plurals")
struct VoiceOverCountPluralTests {
    /// IOS27-17: the Account line status value spoke "1 completed focus runs".
    @Test func accountLineStatusPluralizesCompletedFocusRuns() {
        let one = AccountView.lineStatusAccessibilityValue(syncLabel: "Offline", deviceMark: "AB12", completedFocusCount: 1)
        let three = AccountView.lineStatusAccessibilityValue(syncLabel: "Offline", deviceMark: "AB12", completedFocusCount: 3)
        #expect(one == "Sync Offline, device AB12, 1 completed focus run")
        #expect(three == "Sync Offline, device AB12, 3 completed focus runs")
    }
}

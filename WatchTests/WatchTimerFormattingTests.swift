import Foundation
import Testing
@testable import Pomodorough

/// R56-AP06: Always-On Display refreshes running timers once per minute, so
/// it renders minute precision instead of freezing stale seconds digits.
struct WatchTimerFormattingTests {
    @Test func precisionDropsSecondsOnlyWhenRunningInReducedLuminance() {
        #expect(WatchTimerFormatting.precision(isRunning: true, isLuminanceReduced: true) == .minute)
        #expect(WatchTimerFormatting.precision(isRunning: true, isLuminanceReduced: false) == .second)
        #expect(WatchTimerFormatting.precision(isRunning: false, isLuminanceReduced: true) == .second)
        #expect(WatchTimerFormatting.precision(isRunning: false, isLuminanceReduced: false) == .second)
    }

    @Test(arguments: [
        (0.0, "0m", "0 minutes remaining"),
        (-5.0, "0m", "0 minutes remaining"),
        (0.1, "<1m", "Less than 1 minute remaining"),
        (1.0, "<1m", "Less than 1 minute remaining"),
        (45.0, "<1m", "Less than 1 minute remaining"),
        (59.0, "<1m", "Less than 1 minute remaining"),
        (59.1, "1m", "1 minute remaining"),
        (60.0, "1m", "1 minute remaining"),
        (119.0, "1m", "1 minute remaining"),
        (120.0, "2m", "2 minutes remaining"),
        (1_439.995, "24m", "24 minutes remaining"),
        (1_440.0, "24m", "24 minutes remaining"),
        (1_477.0, "24m", "24 minutes remaining"),
        (1_499.0, "24m", "24 minutes remaining"),
        (1_500.0, "25m", "25 minutes remaining"),
        (6_000.0, "100m", "100 minutes remaining"),
    ])
    func minutePrecisionFormatsDisplayAndVoiceOver(
        remaining: TimeInterval,
        expectedDisplay: String,
        expectedAccessibility: String
    ) {
        let readout = WatchTimerFormatting.readout(
            remaining: remaining,
            isRunning: true,
            isLuminanceReduced: true
        )
        #expect(readout.displayText == expectedDisplay)
        #expect(readout.accessibilityValue == expectedAccessibility)
        #expect(!readout.displayText.contains(":"))
    }

    @Test(arguments: [
        (0.0, "0:00", "0:00 remaining"),
        (0.1, "0:01", "0:01 remaining"),
        (59.0, "0:59", "0:59 remaining"),
        (60.0, "1:00", "1:00 remaining"),
        (1_477.0, "24:37", "24:37 remaining"),
        (6_000.0, "100:00", "100:00 remaining"),
    ])
    func secondPrecisionPreservesExactCountdown(
        remaining: TimeInterval,
        expectedDisplay: String,
        expectedAccessibility: String
    ) {
        let activeRunning = WatchTimerFormatting.readout(
            remaining: remaining,
            isRunning: true,
            isLuminanceReduced: false
        )
        let dimmedStationary = WatchTimerFormatting.readout(
            remaining: remaining,
            isRunning: false,
            isLuminanceReduced: true
        )
        for readout in [activeRunning, dimmedStationary] {
            #expect(readout.displayText == expectedDisplay)
            #expect(readout.accessibilityValue == expectedAccessibility)
        }
    }

    @Test(arguments: [Double.nan, Double.infinity, -Double.infinity])
    func nonFiniteRemainingClampsToZero(remaining: TimeInterval) {
        let second = WatchTimerFormatting.readout(remaining: remaining, precision: .second)
        let minute = WatchTimerFormatting.readout(remaining: remaining, precision: .minute)
        #expect(second == WatchTimerFormatting.Readout(displayText: "0:00", accessibilityValue: "0:00 remaining"))
        #expect(minute == WatchTimerFormatting.Readout(displayText: "0m", accessibilityValue: "0 minutes remaining"))
    }
}

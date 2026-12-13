import Foundation

/// Countdown display and VoiceOver copy for the watch dial (R56-AP06).
/// Running timers on Always-On Display refresh once per minute, so they
/// omit ticking seconds rather than freezing stale digits for up to 59s.
enum WatchTimerFormatting {
    enum Precision: Equatable, Sendable {
        /// Exact `M:SS` / `MM:SS` digits when actively ticking or stationary.
        case second
        /// Minute-only readout (`25m`, `1m`, `<1m`, `0m`) for Always-On Display.
        case minute
    }

    struct Readout: Equatable, Sendable {
        let displayText: String
        let accessibilityValue: String
    }

    static func precision(isRunning: Bool, isLuminanceReduced: Bool) -> Precision {
        (isRunning && isLuminanceReduced) ? .minute : .second
    }

    static func readout(
        remaining: TimeInterval,
        isRunning: Bool,
        isLuminanceReduced: Bool
    ) -> Readout {
        readout(
            remaining: remaining,
            precision: precision(isRunning: isRunning, isLuminanceReduced: isLuminanceReduced)
        )
    }

    static func readout(remaining: TimeInterval, precision: Precision) -> Readout {
        let seconds = roundedUpSeconds(remaining)
        switch precision {
        case .second:
            let text = "\(seconds / 60):\(String(format: "%02d", seconds % 60))"
            return Readout(
                displayText: text,
                accessibilityValue: String(localized: "\(text) remaining")
            )
        case .minute:
            return minuteReadout(seconds: seconds)
        }
    }

    private static func roundedUpSeconds(_ remaining: TimeInterval) -> Int {
        guard remaining.isFinite, remaining > 0 else { return 0 }
        let rounded = remaining.rounded(.up)
        guard rounded < Double(Int.max) else { return Int.max }
        return Int(rounded)
    }

    private static func minuteReadout(seconds: Int) -> Readout {
        guard seconds > 0 else {
            return Readout(
                displayText: String(localized: "\(0)m"),
                accessibilityValue: String(localized: "\(0) minutes remaining")
            )
        }
        guard seconds >= 60 else {
            return Readout(
                displayText: String(localized: "<1m"),
                accessibilityValue: String(localized: "Less than 1 minute remaining")
            )
        }
        let minutes = seconds / 60
        return Readout(
            displayText: String(localized: "\(minutes)m"),
            accessibilityValue: String(localized: "\(minutes) minutes remaining")
        )
    }
}

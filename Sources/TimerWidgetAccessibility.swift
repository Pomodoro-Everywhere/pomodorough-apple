import Foundation

/// Pure VoiceOver description model for Home Screen and StandBy timer widgets
/// (R56-AP03). Kept free of WidgetKit and ActivityKit imports so unit tests
/// verify every state, task title, and action label on both macOS and iOS.
struct TimerWidgetAccessibility: Equatable, Sendable {
    enum Status: Equatable, Sendable {
        case idle
        case running
        case paused
        case completed
    }

    let phaseTitle: String
    let taskTitle: String?
    let remaining: TimeInterval
    let status: Status

    init(
        phase: String?,
        taskTitle: String?,
        remaining: TimeInterval,
        status: Status
    ) {
        self.phaseTitle = Self.resolvePhaseTitle(phase, status: status)
        let trimmed = taskTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.taskTitle = trimmed?.isEmpty == false ? trimmed : nil
        self.remaining = remaining.isFinite ? max(0, remaining) : 0
        self.status = status
    }

    var statusText: String {
        switch status {
        case .idle: String(localized: "Idle")
        case .running: String(localized: "Running")
        case .paused: String(localized: "Paused")
        case .completed: String(localized: "Completed")
        }
    }

    var remainingText: String {
        Self.formattedRemaining(remaining)
    }

    var dialLabel: String {
        if let taskTitle {
            return String(localized: "\(phaseTitle) timer, \(taskTitle)")
        }
        return String(localized: "\(phaseTitle) timer")
    }

    var dialValue: String {
        switch status {
        case .idle, .completed:
            return statusText
        case .running, .paused:
            return String(localized: "\(remainingText) remaining, \(statusText)")
        }
    }

    var actionLabel: String {
        switch status {
        case .idle, .completed: String(localized: "Start")
        case .paused: String(localized: "Resume")
        case .running: String(localized: "Pause")
        }
    }

    var actionHint: String {
        String(localized: "Controls the timer without opening the app")
    }

    /// Safe countdown range for `Text(timerInterval:)` (R56-AP14).
    /// Returns `nil` when paused or complete, and clamps inverted
    /// `endsAt < startedAt` timestamps instead of trapping on `...`.
    static func countdownInterval(
        startedAt: Date,
        endsAt: Date,
        isPaused: Bool,
        isComplete: Bool
    ) -> ClosedRange<Date>? {
        guard !isPaused, !isComplete else { return nil }
        return startedAt...max(startedAt, endsAt)
    }

    static func formattedRemaining(_ remaining: TimeInterval) -> String {
        let clamped = remaining.isFinite ? max(0, remaining) : 0
        let seconds = Int(clamped.rounded(.up))
        return Duration.seconds(seconds).formatted(
            .time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond)
        )
    }

    private static func resolvePhaseTitle(_ phase: String?, status: Status) -> String {
        guard status != .idle else { return String(localized: "Pomodorough") }
        switch phase {
        case "short_break": return String(localized: "Short break")
        case "long_break": return String(localized: "Long break")
        case "focus": return String(localized: "Focus")
        case nil: return String(localized: "Pomodorough")
        default: return String(localized: "Focus")
        }
    }
}

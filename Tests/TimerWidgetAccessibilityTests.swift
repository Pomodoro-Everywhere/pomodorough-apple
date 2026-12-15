import Foundation
import Testing
@testable import Pomodorough

@Suite("R56-AP03 widget VoiceOver accessibility")
struct TimerWidgetAccessibilityTests {
    @Test func idleStateExposesAppTitleIdleStatusAndStartAction() {
        let a11y = TimerWidgetAccessibility(
            phase: nil, taskTitle: nil, remaining: 0, status: .idle
        )
        #expect(a11y.phaseTitle == "Pomodorough")
        #expect(a11y.dialLabel == "Pomodorough timer")
        #expect(a11y.dialValue == "Idle")
        #expect(a11y.actionLabel == "Start")
        #expect(a11y.actionHint == "Controls the timer without opening the app")
    }

    @Test(arguments: [
        ("focus", "Focus timer"),
        ("short_break", "Short break timer"),
        ("long_break", "Long break timer"),
        ("unexpected", "Focus timer"),
        (nil, "Pomodorough timer"),
    ])
    func runningStateWithoutTaskExposesPhaseCountdownAndPauseAction(
        phase: String?,
        expectedLabel: String
    ) {
        let a11y = TimerWidgetAccessibility(
            phase: phase, taskTitle: nil, remaining: 1_500, status: .running
        )
        #expect(a11y.dialLabel == expectedLabel)
        #expect(a11y.dialValue == "25:00 remaining, Running")
        #expect(a11y.actionLabel == "Pause")
    }

    @Test func runningStateWithTaskIncludesTrimmedTaskTitle() {
        let a11y = TimerWidgetAccessibility(
            phase: "focus",
            taskTitle: "  Write the next chapter \n",
            remaining: 1_200,
            status: .running
        )
        #expect(a11y.taskTitle == "Write the next chapter")
        #expect(a11y.dialLabel == "Focus timer, Write the next chapter")
        #expect(a11y.dialValue == "20:00 remaining, Running")
        #expect(a11y.actionLabel == "Pause")
    }

    @Test(arguments: ["", "   ", "\t\n"])
    func blankTaskTitleIsOmittedFromDialLabel(blankTask: String) {
        let a11y = TimerWidgetAccessibility(
            phase: "focus", taskTitle: blankTask, remaining: 300, status: .running
        )
        #expect(a11y.taskTitle == nil)
        #expect(a11y.dialLabel == "Focus timer")
    }

    @Test func pausedStateWithAndWithoutTaskExposesRemainingTimeAndResumeAction() {
        let plain = TimerWidgetAccessibility(
            phase: "short_break", taskTitle: nil, remaining: 180, status: .paused
        )
        #expect(plain.dialLabel == "Short break timer")
        #expect(plain.dialValue == "3:00 remaining, Paused")
        #expect(plain.actionLabel == "Resume")

        let withTask = TimerWidgetAccessibility(
            phase: "focus", taskTitle: "Review PR", remaining: 3_665, status: .paused
        )
        #expect(withTask.dialLabel == "Focus timer, Review PR")
        #expect(withTask.dialValue == "1:01:05 remaining, Paused")
        #expect(withTask.actionLabel == "Resume")
    }

    @Test func completedStateWithAndWithoutTaskExposesCompletedStatusAndStartAction() {
        let plain = TimerWidgetAccessibility(
            phase: "long_break", taskTitle: nil, remaining: 0, status: .completed
        )
        #expect(plain.dialLabel == "Long break timer")
        #expect(plain.dialValue == "Completed")
        #expect(plain.actionLabel == "Start")

        let withTask = TimerWidgetAccessibility(
            phase: "focus", taskTitle: "Ship release", remaining: 0, status: .completed
        )
        #expect(withTask.dialLabel == "Focus timer, Ship release")
        #expect(withTask.dialValue == "Completed")
        #expect(withTask.actionLabel == "Start")
    }

    @Test func remainingFormattingRoundsUpHandlesHoursAndClampsInvalidValues() {
        #expect(TimerWidgetAccessibility.formattedRemaining(0) == "0:00")
        #expect(TimerWidgetAccessibility.formattedRemaining(59.1) == "1:00")
        #expect(TimerWidgetAccessibility.formattedRemaining(3_599.2) == "1:00:00")
        #expect(TimerWidgetAccessibility.formattedRemaining(-10) == "0:00")
        #expect(TimerWidgetAccessibility.formattedRemaining(.nan) == "0:00")
        #expect(TimerWidgetAccessibility.formattedRemaining(.infinity) == "0:00")
    }

    @Test func standbyWidgetSourceExposesDialsAndPreservesLinkActionLabels() throws {
        let root = URL(filePath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let widgetPath = root.appending(path: "LiveActivity/TimerStandByWidget.swift")
        let source = try String(contentsOf: widgetPath, encoding: .utf8)

        #expect(!source.contains(".accessibilityElement(children: .combine)"))
        #expect(!source.contains(".accessibilityLabel(Text(display.title))"))
        #expect(source.components(separatedBy: ".widgetDialAccessibility(display)").count - 1 == 2)
        #expect(source.components(separatedBy: ".accessibilityLabel(display.accessibility.actionLabel)").count - 1 == 3)
        #expect(source.components(separatedBy: ".accessibilityElement(children: .contain)").count - 1 == 4)
    }

    // R56-AP14: inverted snapshot timestamps must clamp to a valid zero-width
    // range rather than trapping on ClosedRange formation in the widget.
    @Test func countdownIntervalGuardsInvertedEqualAndInactiveTimers() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let later = start.addingTimeInterval(1_500)
        let earlier = start.addingTimeInterval(-30)

        #expect(
            TimerWidgetAccessibility.countdownInterval(
                startedAt: start, endsAt: later, isPaused: false, isComplete: false
            ) == start...later
        )
        #expect(
            TimerWidgetAccessibility.countdownInterval(
                startedAt: start, endsAt: start, isPaused: false, isComplete: false
            ) == start...start
        )
        let inverted = TimerWidgetAccessibility.countdownInterval(
            startedAt: start, endsAt: earlier, isPaused: false, isComplete: false
        )
        #expect(inverted == start...start)
        #expect(
            TimerWidgetAccessibility.countdownInterval(
                startedAt: start, endsAt: earlier, isPaused: true, isComplete: false
            ) == nil
        )
        #expect(
            TimerWidgetAccessibility.countdownInterval(
                startedAt: start, endsAt: earlier, isPaused: false, isComplete: true
            ) == nil
        )
    }

    @Test func standbyWidgetUsesSafeCountdownIntervalHelper() throws {
        let root = URL(filePath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let widgetPath = root.appending(path: "LiveActivity/TimerStandByWidget.swift")
        let source = try String(contentsOf: widgetPath, encoding: .utf8)
        let code = CompactSwiftCode(source: source)

        #expect(!source.contains("timer.startedAt...timer.endsAt"))
        #expect(code.calls(to: "TimerWidgetAccessibility.countdownInterval(").count == 1)
    }
}

import Foundation
import SwiftUI

struct TimerDial: View {
    let timer: CanonicalTimer?
    let model: AppModel
    let layout: TimerLayout
    let completedFocusCount: Int
    var taskTitle: String? = nil

    var body: some View {
        // Keep one TimelineView and DialFace identity across idle, running, and
        // paused so AlpineSky animates sun/moon glides instead of tearing down.
        TimelineView(.animation(minimumInterval: 0.25, paused: timer?.status != .running)) { _ in
            dialFace
        }
    }

    private var dialFace: some View {
        if let timer {
            let elapsed = model.elapsedForDisplay(timer)
            let remaining = model.remainingForDisplay(timer)
            let isFlowOvertime = model.isInFlowOvertime(timer)
            let progress = isFlowOvertime
                ? FlowModePreference.secondLapProgress(elapsed: elapsed, planned: timer.plannedDuration)
                : (timer.plannedDuration > 0 ? elapsed / timer.plannedDuration : 0)
            let displayText = isFlowOvertime
                ? FlowModePreference.overtimeText(model.overtimeForDisplay(timer))
                : Self.timeText(remaining)
            return DialFace(
                progress: progress,
                phase: timer.phase,
                status: timer.status,
                timeText: displayText,
                layout: layout,
                minutes: Self.minutes(timer),
                completedFocusCount: completedFocusCount,
                isFlowOvertime: isFlowOvertime,
                taskTitle: taskTitle
            )
        }
        let phase = model.selectedPhase
        let minutes = model.idleDisplayMinutes(for: phase)
        return DialFace(
            progress: 0,
            phase: phase,
            status: nil,
            timeText: String(format: "%02d:00", minutes),
            layout: layout,
            minutes: minutes,
            completedFocusCount: completedFocusCount,
            isIdle: true,
            taskTitle: taskTitle
        )
    }

    /// Whole minutes of the running timer, ceiling-rounded like history
    /// display so the dial shows one tick per minute.
    static func minutes(_ timer: CanonicalTimer) -> Int {
        max(1, Int((timer.plannedDurationMs + 59_999) / 60_000))
    }

    static func timeText(_ duration: TimeInterval) -> String {
        let seconds = max(0, Int64(ceil(duration)))
        return String.localizedStringWithFormat(
            String(localized: "timer.time.minutes_seconds", defaultValue: "%1$02lld:%2$02lld"),
            seconds / 60,
            seconds % 60
        )
    }
}

#if DEBUG
#Preview {
    TimerDial(timer: PreviewFixtures.runningTimer, model: AppModel.preview(.running), layout: .portrait, completedFocusCount: 0)
        .padding()
        .background(PomodoroughTheme.platform)
}
#endif

import Foundation
import SwiftUI

struct TimerDial: View {
    let timer: CanonicalTimer
    let model: AppModel
    let layout: TimerLayout

    var body: some View {
        let minutes = Self.minutes(timer)
        let status = timer.status.localizedText
        let completedFocusCount = model.completedFocusCountToday
        if timer.status == .running {
            TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                dialFace(minutes: minutes, status: status, completedFocusCount: completedFocusCount)
            }
        } else {
            dialFace(minutes: minutes, status: status, completedFocusCount: completedFocusCount)
        }
    }

    private func dialFace(minutes: Int, status: String, completedFocusCount: Int) -> some View {
        let elapsed = model.elapsedForDisplay(timer)
        let remaining = model.remainingForDisplay(timer)
        let progress = timer.plannedDuration > 0 ? elapsed / timer.plannedDuration : 0
        return DialFace(
            progress: progress,
            phase: timer.phase,
            status: status,
            timeText: Self.timeText(remaining),
            layout: layout,
            minutes: minutes,
            completedFocusCount: completedFocusCount
        )
    }

    /// Whole minutes of the running timer, ceiling-rounded like history
    /// display so the dial shows one tick per minute.
    private static func minutes(_ timer: CanonicalTimer) -> Int {
        max(1, Int((timer.plannedDurationMs + 59_999) / 60_000))
    }

    private static func timeText(_ duration: TimeInterval) -> String {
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
    TimerDial(timer: PreviewFixtures.runningTimer, model: AppModel.preview(.running), layout: .portrait)
        .padding()
        .background(PomodoroughTheme.platform)
}
#endif

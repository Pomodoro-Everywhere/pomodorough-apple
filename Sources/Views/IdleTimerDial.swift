import Foundation
import SwiftUI

struct IdleTimerDial: View {
    let phase: TimerPhase
    let minutes: Int
    let layout: TimerLayout
    var completedFocusCount = 0

    var body: some View {
        DialFace(
            progress: 0,
            phase: phase,
            status: String(localized: "Idle"),
            timeText: String(format: "%02d:00", minutes),
            layout: layout,
            minutes: minutes,
            completedFocusCount: completedFocusCount,
            isIdle: true
        )
    }
}

#if DEBUG
#Preview {
    IdleTimerDial(phase: .focus, minutes: 25, layout: .portrait)
        .padding()
        .background(PomodoroughTheme.platform)
}
#endif

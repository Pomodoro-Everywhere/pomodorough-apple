import SwiftUI

extension DialSkyFrame {
    var ringAccent: Color {
        tint(day: PomodoroughTheme.signal, shortBreak: PomodoroughTheme.mint,
             longBreak: PomodoroughTheme.ticket, via: PomodoroughTheme.ticket)
    }

    var track: Color {
        tint(day: PomodoroughTheme.platformDeep, shortBreak: PomodoroughTheme.mint,
             longBreak: PomodoroughTheme.ticket, via: PomodoroughTheme.platform)
    }

    var halo: Color {
        let shade = Color.white.mix(with: PomodoroughTheme.platformDeep, by: night)
        return shade.mix(with: twilightBlue, by: twilight)
    }

    var digitInk: Color { ink(day: PomodoroughTheme.platformDeep, night: PomodoroughTheme.ticket) }
    var labelInk: Color { ink(day: PomodoroughTheme.platformDeep, night: PomodoroughTheme.porcelain) }
}

struct DialDeparture {
    let minutes: Int
    let progress: Double?
}

extension EnvironmentValues {
    @Entry var departingDial: DialDeparture?
}

struct DialFace: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let progress: Double
    let phase: TimerPhase
    let status: String
    let timeText: String
    let layout: TimerLayout
    /// Minutes of the displayed timer; drives the portrait tick count.
    var minutes: Int = 60
    var completedFocusCount = 0
    var isIdle = false

    @ViewBuilder
    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            AccessibleDialFace(progress: progress, phase: phase, status: status, timeText: timeText, completedFocusCount: completedFocusCount)
        } else if layout == .landscape {
            LandscapeDialFace(progress: progress, phase: phase, status: status, timeText: timeText, completedFocusCount: completedFocusCount, isIdle: isIdle)
        } else {
            PortraitDialFace(progress: progress, phase: phase, status: status, timeText: timeText, minutes: minutes, completedFocusCount: completedFocusCount, isIdle: isIdle)
        }
    }
}

#if DEBUG
#Preview {
    DialFace(progress: 0.42, phase: .focus, status: "Running", timeText: "17:00", layout: .portrait)
        .padding()
        .background(PomodoroughTheme.platform)
}
#endif

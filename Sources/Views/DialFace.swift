import SwiftUI

struct DialDeparture {
    let minutes: Int
    let progress: Double?
}

extension EnvironmentValues {
    @Entry var departingDial: DialDeparture?
}

private extension CanonicalTimerStatus {
    static let runningSymbol = "▶︎"
    static let pausedSymbol = "⏸︎"
    static let symbolSeparator = "\u{00A0}"
}

extension Optional where Wrapped == CanonicalTimerStatus {
    var spokenText: String { self?.localizedText ?? String(localized: "Idle") }

    func dialTitle(_ phase: TimerPhase) -> String {
        showsSymbol ? phase.title + CanonicalTimerStatus.symbolSeparator + dialText : phase.title
    }

    var showsSymbol: Bool { self == .running || self == .paused }

    var dialText: String {
        switch self {
        case .running: CanonicalTimerStatus.runningSymbol
        case .paused: CanonicalTimerStatus.pausedSymbol
        default: spokenText
        }
    }
}

struct DialFace: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let progress: Double
    let phase: TimerPhase
    let status: CanonicalTimerStatus?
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
    DialFace(progress: 0.42, phase: .focus, status: .running, timeText: "17:00", layout: .portrait)
        .padding()
        .background(PomodoroughTheme.platform)
}
#endif

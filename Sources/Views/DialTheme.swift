import SwiftUI

extension TimerPhase {
    var dialSymbol: String { isBreak ? "moon.fill" : "sun.max.fill" }
}

enum DialTheme: String, CaseIterable {
    case alpine, dusk

    static let storageKey = "timer.dial.theme"

    // Progress moves the sun or moon, but only a phase change can switch day and night.
    func colors(for phase: TimerPhase) -> [Color] {
        let night = self == .alpine
            ? Color(red: 0.05, green: 0.10, blue: 0.23)
            : Color(red: 0.18, green: 0.09, blue: 0.29)
        switch phase {
        case .focus:
            return self == .alpine
                ? [Color(red: 0.24, green: 0.69, blue: 1), Color(red: 0.64, green: 0.89, blue: 1),
                   Color(red: 1, green: 0.96, blue: 0.80)]
                : [Color(red: 0.66, green: 0.69, blue: 1), Color(red: 0.94, green: 0.85, blue: 1),
                   Color(red: 1, green: 0.90, blue: 0.72)]
        case .shortBreak:
            return [night, Color(red: 0.05, green: 0.20, blue: 0.29), Color(red: 0.06, green: 0.31, blue: 0.36)]
        case .longBreak:
            return [night, Color(red: 0.15, green: 0.13, blue: 0.33), Color(red: 0.31, green: 0.23, blue: 0.52)]
        }
    }

    func sky(for phase: TimerPhase) -> LinearGradient {
        LinearGradient(colors: colors(for: phase), startPoint: .top, endPoint: .bottom)
    }
}

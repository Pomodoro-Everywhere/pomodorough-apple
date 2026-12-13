import SwiftUI

struct LongBreakProgressIndicator: View {
    let progress: Int
    let completedToday: Int
    var color: Color = PomodoroughTheme.ticket
    var font: Font = .caption.monospaced().bold()

    init(progress: Int, completedToday: Int, color: Color = PomodoroughTheme.ticket) {
        self.progress = progress
        self.completedToday = completedToday
        self.color = color
    }

    init(completedToday: Int, color: Color = PomodoroughTheme.ticket, font: Font = .caption.monospaced().bold()) {
        self.init(progress: completedToday == 0 ? 0 : ((completedToday - 1) % 4) + 1, completedToday: completedToday, color: color)
        self.font = font
    }

    var body: some View {
        Text(verbatim: progressDots)
        .font(font)
        .foregroundStyle(color)
        .accessibilityElement(children: .ignore)
        // R55-AU13: the indicator is read-only. Without a trait the
        // element reads as a possible control, and the hit-region audit
        // took it for a too-small touch target. Keep the wrapping element:
        // without it the audit judges the Text itself as clipped text.
        .accessibilityAddTraits(.isStaticText)
        .accessibilityLabel(String(localized: "Pomodoro progress"))
        .accessibilityValue(spokenValue)
    }

    private var progressDots: String {
        let dots = String(repeating: "●", count: progress) + String(repeating: "○", count: 4 - progress)
        return progress > 0 ? "\(dots)  \(progress) / 4" : dots
    }

    /// What VoiceOver reads after the label: the dots' position first,
    /// then the day's count.
    var spokenValue: String {
        String(localized: "\(progress) of 4 toward the next long break, \(completedToday) completed today")
    }
}

#if DEBUG
#Preview {
    LongBreakProgressIndicator(progress: 3, completedToday: 7)
        .padding()
        .background(PomodoroughTheme.platform)
}
#endif

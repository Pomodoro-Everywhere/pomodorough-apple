import SwiftUI

struct HistoryConflictPreview: View {
    static var headingForeground: Color { PomodoroughTheme.panelInk }
    static var detailForeground: Color { PomodoroughTheme.panelDetail }

    let model: AppModel

    var body: some View {
        VStack(alignment: .leading) {
            summary("This device", model.localPreview)
            if let preview = model.accountPreview {
                summary("Account", preview)
            }
        }
        .foregroundStyle(Self.detailForeground)
    }

    private func summary(
        _ label: LocalizedStringKey, _ preview: CentralizedAccountSessionCoordinator.HistoryPreview
    ) -> some View {
        let settings = preview.settings
        return VStack(alignment: .leading) {
            Text(label)
                .font(.headline)
                .foregroundStyle(Self.headingForeground)
            Text("Tasks: \(preview.taskCount) · Sessions: \(preview.sessionCount)")
            if !preview.taskTitles.isEmpty {
                Text(preview.taskTitles.formatted(.list(type: .and)))
                    .lineLimit(3)
            }
            Text("Focus \(settings.focusMinutes) min · Short break \(settings.shortBreakMinutes) min · Long break \(settings.longBreakMinutes) min")
            Text(settings.autoStartBreaks ? String(localized: "Breaks start automatically") : String(localized: "Breaks start manually"))
        }
        .font(.subheadline)
        .accessibilityElement(children: .combine)
    }
}

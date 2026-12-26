import SwiftUI

/// Task switcher sheet on watchOS: lists "No task" followed by open tasks
/// from the phone snapshot, with a checkmark on the current selection.
struct WatchTaskListView: View {
    let tasks: [WatchTaskSummary]
    let selectedTaskId: String?
    let onSelect: (String?) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(WatchTaskSelection.options(from: tasks)) { option in
                Button {
                    onSelect(option.taskId)
                    dismiss()
                } label: {
                    row(for: option)
                }
            }
            .navigationTitle("Tasks")
        }
    }

    private func row(for option: WatchTaskOption) -> some View {
        let isSelected = option.taskId?.lowercased() == selectedTaskId?.lowercased()
        return HStack {
            Text(verbatim: option.title)
                .lineLimit(2)
                .privacySensitive(option.taskId != nil)
            Spacer(minLength: 0)
            if isSelected {
                Image(systemName: "checkmark")
                    .foregroundStyle(PrimaryActionStyle.fill)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

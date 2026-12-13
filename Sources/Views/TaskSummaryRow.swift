import SwiftUI

struct TaskSummaryRow: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
#if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
#endif

    let summary: TaskDailySummary
    var isFocusTask = false
    var selectFocus: () -> Void = {}
    var start: (() -> Void)?
    var inlineRename: ((String) -> Void)?
    @State private var editing = false
    @State private var draft = ""
    @FocusState private var focused: Bool
    let delete: () -> Void

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                accessibilityRow
            } else if usesStackedLayout {
                stackedRow
            } else {
                columnRow
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .monospacedDigit()
        .accessibilityElement(children: .contain)
    }

    private var stackedRow: some View {
        HStack(spacing: TaskBoardColumns.spacing) {
            focusControl
            VStack(alignment: .leading, spacing: 6) {
                taskTitle
                Text("\(summary.finishedPomodoros) pomodoros · \(TaskTimeText.shortMinutes(spentMinutes))")
                    .accessibilityLabel(summaryAccessibilityLabel)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            deleteButton
        }
    }

    /// IOS27-13: at accessibility sizes the title takes the full row width.
    /// The summary and the controls follow it on their own
    /// lines, so the trash button sits at the end of the row, not halfway
    /// down a long title.
    private var accessibilityRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            taskTitle
            Text("\(summary.finishedPomodoros) pomodoros · \(TaskTimeText.shortMinutes(spentMinutes))")
                .accessibilityLabel(summaryAccessibilityLabel)
            focusControl
            deleteControl
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var columnRow: some View {
        HStack(spacing: TaskBoardColumns.spacing) {
            // IOS27-21: no line limit. A two-line cap cut long titles off
            // on the open Duo and iPad, the only places this layout shows,
            // and no other screen there shows the whole title.
            HStack {
                focusControl
                taskTitle
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: TaskBoardColumns.spacing) {
                Text("\(summary.finishedPomodoros)")
                    .containerRelativeFrame(
                        .horizontal,
                        count: TaskBoardColumns.totalSpans,
                        span: TaskBoardColumns.finishedSpan,
                        spacing: TaskBoardColumns.spacing,
                        alignment: .center
                    )
                Text(TaskTimeText.compact(summary.timeSpentMs))
                    .containerRelativeFrame(
                        .horizontal,
                        count: TaskBoardColumns.totalSpans,
                        span: TaskBoardColumns.timeSpan,
                        spacing: TaskBoardColumns.spacing,
                        alignment: .center
                    )
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(summaryAccessibilityLabel)
            deleteButton
        }
    }

    @ViewBuilder
    private var taskTitle: some View {
        if editing {
            HStack {
                TextField("Task title", text: $draft)
                    .focused($focused)
                    .onAppear { focused = true }
                    .onSubmit(save)
                Button(action: save) {
                    Label("Rename", systemImage: "checkmark")
                        .labelStyle(.iconOnly)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(.rect)
                }
                .disabled(!FocusTask.acceptsDraft(draft))
                Button {
                    editing = false
                } label: {
                    Label("Cancel", systemImage: "xmark")
                        .labelStyle(.iconOnly)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(.rect)
                }
            }
        } else {
            Text(summary.task.title)
                .font(.body.weight(.semibold))
                .onTapGesture(count: 2) {
                    guard inlineRename != nil else { return }
                    draft = summary.task.title
                    editing = true
                }
                .draggable(summary.id.uuidString)
        }
    }

    private func save() {
        guard FocusTask.acceptsDraft(draft) else { return }
        editing = false
        if draft != summary.task.title { inlineRename?(draft) }
    }

    @ViewBuilder
    private var focusControl: some View {
        if let start, !editing {
            Button(action: start) {
                Image(systemName: "play.circle.fill")
                    .font(.title2)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(.rect)
            }
            .accessibilityLabel("Start focus, \(summary.task.title)")
        }
        Button(action: selectFocus) {
            VStack(spacing: 0) {
                Image(systemName: isFocusTask ? "checkmark.circle.fill" : "timer")
                Text("Focus")
                    .font(.caption.weight(.semibold))
            }
            .foregroundStyle(isFocusTask ? PomodoroughTheme.signalText : PomodoroughTheme.secondaryText)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(String(localized: "Focus task, \(summary.task.title)"))
        .accessibilityAddTraits(isFocusTask ? .isSelected : [])
        .accessibilityHint("Applies to the current running focus timer and the next timer.")
        .help("Set as focus task")
        .disabled(isFocusTask)
    }

    private var spentMinutes: Int {
        Int(summary.timeSpentMs / 60_000)
    }

    private var summaryAccessibilityLabel: String {
        Self.accessibilityLabel(for: summary)
    }

    /// Composed from single-count strings so the pomodoro count pluralizes
    /// ("1 finished pomodoro, 25 minutes spent").
    static func accessibilityLabel(for summary: TaskDailySummary) -> String {
        let finished = String(localized: "\(summary.finishedPomodoros) finished pomodoros")
        let spoken = TaskTimeText.spoken(summary.timeSpentMs)
        return String(localized: "\(finished), \(spoken) spent")
    }

    private var usesStackedLayout: Bool {
#if os(iOS)
        dynamicTypeSize.isAccessibilitySize || horizontalSizeClass == .compact
#else
        dynamicTypeSize.isAccessibilitySize
#endif
    }

    @ViewBuilder
    private var deleteButton: some View {
        if usesStackedLayout {
            deleteControl
        } else {
            deleteControl
                .containerRelativeFrame(
                    .horizontal,
                    count: TaskBoardColumns.totalSpans,
                    span: TaskBoardColumns.actionSpan,
                    spacing: TaskBoardColumns.spacing,
                    alignment: .center
                )
        }
    }

    private var deleteControl: some View {
        Button(role: .destructive, action: delete) {
            Label("Delete \(summary.task.title)", systemImage: "trash")
                .labelStyle(.iconOnly)
                // The system minimum touch target must belong to the label.
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.rect)
        }
        .foregroundStyle(PomodoroughTheme.danger)
    }
}

#if DEBUG
#Preview {
    TaskSummaryRow(summary: PreviewFixtures.taskSummary, delete: {})
        .padding()
}
#endif

import SwiftUI

struct TaskSummaryRow: View {
    @Environment(\.narrowTaskBoard) private var narrowTaskBoard
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
#if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
#endif

    let summary: TaskDailySummary
    var isFocusTask = false
    var isDone = false
    var isNext = false
    var totals: CompletedFocusSummary?
    var planning: TaskPlanningActions?
    var toggleDone: () -> Void = {}
    var useNext: (() -> Void)?
    var start: () -> Void = {}
    var inlineRename: ((String) -> Void)?
    @State private var editing = false
    @State private var draft = ""
    @FocusState private var focused: Bool
    let delete: () -> Void

    var body: some View {
        VStack(alignment: .leading) {
            if dynamicTypeSize.isAccessibilitySize {
                taskTitle
                dailyTotal
                if !editing { controls }
            } else if usesStackedLayout {
                inlineRow
            } else {
                wideRow
            }
        }
        .padding(.horizontal)
        .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? nil : 0)
        .monospacedDigit()
        .animateChange(of: summary)
        .animateChange(of: isFocusTask)
        .animateChange(of: isNext)
        .animateChange(of: editing)
        .animateChange(of: useNext != nil)
        .accessibilityElement(children: .contain)
        .contextMenu { menuItems }
    }

    private var inlineRow: some View {
        HStack(spacing: 0) {
            if !editing { completion.labelStyle(.iconOnly) }
            VStack(alignment: .leading, spacing: 0) {
                taskTitle
                if usesStackedLayout { dailyTotal }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !editing {
                focusAction.labelStyle(.iconOnly)
                moreMenu
            }
        }
        .buttonStyle(.borderless)
    }

    private var wideRow: some View {
        HStack(spacing: TaskBoardColumns.spacing) {
            inlineRow
            HStack(spacing: TaskBoardColumns.spacing) {
                Text("\(summary.finishedPomodoros)")
                    .containerRelativeFrame(
                        .horizontal, count: TaskBoardColumns.totalSpans,
                        span: TaskBoardColumns.finishedSpan, spacing: TaskBoardColumns.spacing)
                Text(TaskTimeText.compact(summary.timeSpentMs))
                    .containerRelativeFrame(
                        .horizontal, count: TaskBoardColumns.totalSpans,
                        span: TaskBoardColumns.timeSpan, spacing: TaskBoardColumns.spacing)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Self.accessibilityLabel(for: summary))
        }
    }

    private var dailyTotal: some View {
        Text("\(summary.finishedPomodoros) sessions · \(TaskTimeText.compact(summary.timeSpentMs))")
            .font(dynamicTypeSize.isAccessibilitySize ? .subheadline : .caption)
            .foregroundStyle(.secondary)
            .accessibilityLabel(Self.accessibilityLabel(for: summary))
    }

    private var controls: some View {
        ViewThatFits(in: .horizontal) {
            actionRow
            actionRow.labelStyle(.iconOnly)
            VStack(alignment: .leading) {
                focusAction
                HStack {
                    completion
                    Spacer()
                    moreMenu
                }
            }
        }
        .buttonStyle(.borderless)
    }

    private var actionRow: some View {
        HStack {
            completion
            focusAction.labelStyle(.titleAndIcon)
            Spacer()
            moreMenu
        }
    }

    private var completion: some View {
        Button(action: toggleDone) {
            Label {
                Text(isDone ? String(localized: "Reopen") : String(localized: "Complete"))
                    .font(.subheadline)
            } icon: {
                Image(systemName: isDone ? "checkmark.circle.fill" : "circle")
                    .font(.title2)
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(.rect)
        }
        .accessibilityLabel(isDone ? String(localized: "Reopen \(summary.task.title)")
                                  : String(localized: "Complete \(summary.task.title)"))
        .help(isDone ? String(localized: "Reopen") : String(localized: "Mark complete"))
    }

    @ViewBuilder
    private var focusAction: some View {
        if !isDone {
            if let useNext {
                Button(action: useNext) {
                    Label(isNext ? String(localized: "Up next") : String(localized: "Use next"),
                          systemImage: isNext ? "forward.end.fill" : "forward.end")
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(.rect)
                }
                .accessibilityLabel(isNext ? String(localized: "Up next, \(summary.task.title)")
                                           : String(localized: "Use next, \(summary.task.title)"))
                .help(isNext ? String(localized: "Up next") : String(localized: "Use next"))
                .disabled(isNext)
                .accessibilityHint("Keeps elapsed time on the current task.")
            } else {
                Button(action: start) {
                    HStack {
                        Image(systemName: "play.fill").accessibilityHidden(true)
                        if dynamicTypeSize.isAccessibilitySize { Text("Start focus") }
                    }
                    .font(.subheadline.bold())
                    .foregroundStyle(PomodoroughTheme.platform)
                    .padding(.horizontal, dynamicTypeSize.isAccessibilitySize ? nil : 0)
                    .frame(minWidth: 44, minHeight: 44)
                    .background(PomodoroughTheme.ticket, in: .capsule)
                }
                .buttonStyle(.plain)
                .help("Start focus")
                .accessibilityLabel("Start focus, \(summary.task.title)")
                .accessibilityAddTraits(isFocusTask ? .isSelected : [])
            }
        }
    }

    private var moreMenu: some View {
        Menu { menuItems } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title2)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.rect)
        }
#if os(macOS)
        .menuStyle(.borderlessButton)
#endif
        .accessibilityLabel("More actions, \(summary.task.title)")
    }

    @ViewBuilder
    private var menuItems: some View {
        planning
        Button("Delete task", systemImage: "trash", role: .destructive, action: delete)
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
                    Label("Rename", systemImage: "return")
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
            VStack(alignment: .leading, spacing: dynamicTypeSize.isAccessibilitySize ? nil : 0) {
                if isFocusTask {
                    Label("Focus task", systemImage: "timer")
                        .font(.caption.bold())
                        .foregroundStyle(PomodoroughTheme.signalText)
                }
                Text(summary.task.title)
                    .font(.body.weight(.semibold))
                    .strikethrough(isDone)
                    .fixedSize(horizontal: false, vertical: true)
                    .onTapGesture(count: 2) {
                        guard inlineRename != nil else { return }
                        draft = summary.task.title
                        editing = true
                    }
                    .draggable(summary.id.uuidString)
                if let estimate = planning?.estimate {
                    let count = totals?.completedPomodoros ?? 0
                    let time = TaskTimeText.compact(totals?.timeSpentMs ?? 0)
                    Text("\(count) of \(estimate) · \(time)").font(.caption)
                }
            }
        }
    }

    private func save() {
        guard FocusTask.acceptsDraft(draft) else { return }
        editing = false
        if draft != summary.task.title { inlineRename?(draft) }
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
        narrowTaskBoard || dynamicTypeSize.isAccessibilitySize || horizontalSizeClass == .compact
#else
        narrowTaskBoard || dynamicTypeSize.isAccessibilitySize
#endif
    }
}

#if DEBUG
#Preview {
    TaskSummaryRow(summary: PreviewFixtures.taskSummary, delete: {})
        .padding()
}
#endif

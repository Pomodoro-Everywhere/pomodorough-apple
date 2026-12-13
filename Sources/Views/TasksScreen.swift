import SwiftUI

#if os(iOS)
import UIKit
#endif

struct TasksScreen: View {
    @Environment(\.mainTabSelection) private var mainTabSelection
    @Environment(\.portraitTimerFocus) private var focusedTimer
    @AppStorage("taskBoardOrder", store: DefaultStorageLocation.defaults) private var order = ""
    @AppStorage("taskBoardDone", store: DefaultStorageLocation.defaults) private var completed = ""
    @State private var showsCompleted = false

    private var done: Set<UUID> { Set(ids(completed)) }

    private func ids(_ list: String) -> [UUID] {
        list.split(separator: ",").compactMap { UUID(uuidString: String($0)) }
    }

    private func move(_ items: [String], to target: UUID) -> Bool {
        var sorted = summaries.map(\.id)
        guard let item = items.first, let id = UUID(uuidString: item), id != target,
              done.contains(id) == done.contains(target),
              let from = sorted.firstIndex(of: id), let to = sorted.firstIndex(of: target) else { return false }
        sorted.insert(sorted.remove(at: from), at: to)
        order = sorted.map(\.uuidString).joined(separator: ",")
        return true
    }

    private func toggleDone(_ id: UUID) {
        completed = done.symmetricDifference([id]).map(\.uuidString).joined(separator: ",")
        if done.contains(id) { showsCompleted = false }
    }

    private func startFocus(_ id: UUID) {
        guard !model.isTimerActive,
              model.selectedTaskID == id || model.selectFocusTask(id, from: .tasksScreen),
              model.selectedPhase == .focus || model.selectPhase(.focus, from: .tasksScreen),
              model.selectedTaskID == id, model.selectedPhase == .focus, model.start() else { return }
        focusedTimer.wrappedValue = true
        mainTabSelection.wrappedValue = .timer
    }

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @Bindable var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.coreCapabilities) private var coreCapabilities
    @Environment(PendingTaskDeletion.self) private var pendingDeletion
    @State private var today = Date.now
    @State private var renameDraft: TaskRenameDraft?
    private let suppliedNewTaskTitle: Binding<String>?

    init(model: AppModel, newTaskTitle: Binding<String>? = nil) {
        self.model = model
        suppliedNewTaskTitle = newTaskTitle
    }

    var body: some View {
        let totals = dayTotals
        let visibleSummaries = summaries
        GeometryReader { proxy in
            ScrollView {
                LazyVStack(spacing: 18) {
                    TaskBoardHero(
                        finishedPomodoros: totals.finishedPomodoros,
                        timeSpentMs: totals.timeSpentMs,
                        date: today
                    )
                    TaskComposerSection(model: model, suppliedTitle: suppliedNewTaskTitle)
                    taskBoard(visibleSummaries)
#if os(iOS)
                    if coreCapabilities.supportsTaskRename && !visibleSummaries.isEmpty {
                        TaskBoardRenameHint()
                    }
#endif
                }
                .padding()
                .padding(.bottom, TabBarScrollInset.bottom(
                    safeBottom: proxy.safeAreaInsets.bottom,
                    isAccessibilitySize: dynamicTypeSize.isAccessibilitySize
                ))
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
        }
        .avoidsDisplayDivisions()
        .background(TimerBackdrop())
        .navigationTitle("Tasks")
        .inlineNavigationTitleIfSupported()
        .primaryRouteAccountToolbar(model: model)
        .taskDeletionUndoWindow()
        .taskRenameDialog(draft: $renameDraft, rename: commitRename)
        .modifier(TaskBoardDayRefresh(today: $today))
    }

    private func taskBoard(_ visibleSummaries: [TaskDailySummary]) -> some View {
        LazyVStack(spacing: 0) {
            TaskBoardHeader()
            if visibleSummaries.isEmpty {
                TaskBoardEmptyState()
            } else {
                let finished = done
                rows(visibleSummaries.filter { !finished.contains($0.id) })
                let folded = visibleSummaries.filter { finished.contains($0.id) }
                if !folded.isEmpty {
                    DisclosureGroup(isExpanded: $showsCompleted) {
                        rows(folded)
                    } label: {
                        Label("Completed (\(folded.count))", systemImage: "checkmark.circle")
                    }
                    .padding()
                }
            }
        }
        .background(.background, in: .rect(cornerRadius: 20))
        .overlay {
            RoundedRectangle(cornerRadius: 20)
                .stroke(PomodoroughTheme.steel, lineWidth: 2)
        }
        .clipShape(.rect(cornerRadius: 20))
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: visibleSummaries.map(\.id))
    }

    @ViewBuilder
    private func rows(_ summaries: [TaskDailySummary]) -> some View {
        ForEach(summaries) { summary in
            Divider().overlay(PomodoroughTheme.steel.opacity(0.45))
            taskRow(for: summary)
                .contextMenu { taskRowMenu(for: summary) }
                .dropDestination(for: String.self) { items, _ in move(items, to: summary.id) }
        }
    }

    @ViewBuilder
    private func taskRow(for summary: TaskDailySummary) -> some View {
        let row = TaskSummaryRow(
            summary: summary,
            isFocusTask: model.selectedTaskID == summary.id,
            selectFocus: { model.selectFocusTask(summary.id, from: .tasksScreen) },
            start: model.isTimerActive || done.contains(summary.id) ? nil : { startFocus(summary.id) },
            inlineRename: coreCapabilities.supportsTaskRename ? { commitRename(id: summary.id, title: $0) } : nil,
            delete: { requestDelete(summary) }
        )
#if os(iOS)
        SwipeToDeleteRow(delete: { requestDelete(summary) }) { row }
#else
        row
#endif
    }

    @ViewBuilder
    private func taskRowMenu(for summary: TaskDailySummary) -> some View {
        if done.contains(summary.id) {
            Button("Reopen", systemImage: "arrow.uturn.backward") { toggleDone(summary.id) }
        } else {
            Button("Mark complete", systemImage: "checkmark.circle.fill") { toggleDone(summary.id) }
        }
        Button("Set as focus task", systemImage: "checkmark.circle") {
            model.selectFocusTask(summary.id, from: .tasksScreen)
        }
        .disabled(model.selectedTaskID == summary.id)
        if coreCapabilities.supportsTaskRename {
            Button("Rename task…", systemImage: "pencil") {
                beginRename(summary)
            }
        }
        Button("Delete task", systemImage: "trash", role: .destructive) {
            requestDelete(summary)
        }
    }

    /// Pending deletion leaves the board immediately; the mutation runs when
    /// the undo window ends.
    private var summaries: [TaskDailySummary] {
        let hidden = pendingDeletion.entry?.id
        let rank = Dictionary(ids(order).enumerated().map { ($1, $0) }, uniquingKeysWith: min)
        let all = model.taskSummaries(for: today).sorted {
            rank[$0.id, default: .max] < rank[$1.id, default: .max]
        }
        guard let hidden else { return all }
        return all.filter { $0.id != hidden }
    }

    private var dayTotals: (finishedPomodoros: Int, timeSpentMs: Int64) {
        model.dayFocusTotals(for: today)
    }

    private func requestDelete(_ summary: TaskDailySummary) {
        model.requestTaskDeletion(id: summary.id, title: summary.task.title)
    }

    private func beginRename(_ summary: TaskDailySummary) {
        renameDraft = TaskRenameDraft(id: summary.id, title: summary.task.title)
    }

    /// A pending deletion is committed first so a rename cannot land on a
    /// task that is about to disappear or collide with its identity.
    private func commitRename(id: UUID, title: String) {
        pendingDeletion.flush()
        Task {
            await model.renameTask(id: id, title: title)
        }
    }

    static func nextMidnight(after date: Date, calendar: Calendar = .current) -> Date {
        calendar.nextDate(
            after: date,
            matching: DateComponents(hour: 0, minute: 0),
            matchingPolicy: .nextTime
        ) ?? date.addingTimeInterval(24 * 60 * 60)
    }
}

/// Isolates composer draft and focus state so typing never invalidates the
/// surrounding task board or hero totals.
private struct TaskComposerSection: View {
    let model: AppModel
    let suppliedTitle: Binding<String>?
    @Environment(PendingTaskDeletion.self) private var pendingDeletion
    @State private var localTitle = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        let binding = suppliedTitle ?? $localTitle
        TaskComposer(
            title: binding,
            focused: $isFocused,
            canAdd: FocusTask.acceptsDraft(binding.wrappedValue),
            add: { addTask(binding: binding) }
        )
    }

    private func addTask(binding: Binding<String>) {
        // Re-adding a pending-deleted title must not be undone by its flush.
        pendingDeletion.flush()
        Task {
            if await model.addTask(binding.wrappedValue) {
                binding.wrappedValue = ""
                isFocused = false
                // Submit always dismisses the keyboard: the render-pass
                // resign above stays transition-gated for the tap race,
                // but an explicit submit carries its own intent.
                resignComposerKeyboard()
            }
        }
    }

#if os(iOS)
    private func resignComposerKeyboard() {
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
    }
#else
    private func resignComposerKeyboard() {}
#endif
}

#if DEBUG
#Preview {
    NavigationStack {
        TasksScreen(model: AppModel.preview(.populated))
    }
    .environment(PendingTaskDeletion())
}
#endif

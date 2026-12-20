import SwiftUI

#if os(iOS)
import UIKit
#endif

struct TasksScreen: View {
    @Environment(\.mainTabSelection) private var mainTabSelection
    @Environment(\.portraitTimerFocus) private var focusedTimer
    @State private var showsCompleted = false
    @State private var showsBacklog = true
    @State private var search = ""
    @State private var choice: FocusAssignment?
    @State private var estimateTask: FocusTask?

    private var done: Set<UUID> { model.taskBoardDone }

    private func move(_ items: [String], to target: UUID) -> Bool {
        var sorted = summaries.map(\.id)
        guard let item = items.first, let id = UUID(uuidString: item), id != target,
              done.contains(id) == done.contains(target),
              model.taskBoardPlan.isPinned(id, on: today) == model.taskBoardPlan.isPinned(target, on: today),
              let from = sorted.firstIndex(of: id), let to = sorted.firstIndex(of: target) else { return false }
        sorted.insert(sorted.remove(at: from), at: to)
        model.setTaskBoardOrder(sorted)
        return true
    }

    private func toggleDone(_ id: UUID) {
        model.toggleTaskBoardDone(id)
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
    @Environment(\.coreCapabilities) private var coreCapabilities
    @Environment(PendingTaskDeletion.self) private var pendingDeletion
    @State private var today = Date.now
    @State private var renameDraft: TaskRenameDraft?
    private let suppliedNewTaskTitle: Binding<String>?

    private let embedded: Bool

    init(model: AppModel, newTaskTitle: Binding<String>? = nil, embedded: Bool = false) {
        self.embedded = embedded
        self.model = model
        suppliedNewTaskTitle = newTaskTitle
    }

    var body: some View {
        if embedded {
            board
        } else {
            board
                .navigationTitle("Tasks")
                .inlineNavigationTitleIfSupported()
                .primaryRouteAccountToolbar(model: model)
        }
    }

    private var board: some View {
        let totals = dayTotals
        let visibleSummaries = summaries
        return GeometryReader { proxy in
            ScrollView {
                LazyVStack() {
                    TaskBoardHero(
                        finishedPomodoros: totals.finishedPomodoros,
                        timeSpentMs: totals.timeSpentMs,
                        date: today
                    )
                    TaskComposerSection(model: model, suppliedTitle: suppliedNewTaskTitle)
                    taskBoard(visibleSummaries)
                        // Reserve room for three touch targets, the title, insets and both totals.
                        .environment(\.narrowTaskBoard, proxy.size.width < 4 * (3 * 44))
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
                .frame(maxWidth: .infinity)
            }
        }
        .avoidsDisplayDivisions()
        .background(TimerBackdrop())
        .taskDeletionUndoWindow()
        .focusAssignmentDialog(model: model, choice: $choice)
        .sheet(item: $estimateTask) { task in TaskEstimateEditor(model: model, task: task) }
        .taskRenameDialog(draft: $renameDraft, rename: commitRename)
        .modifier(TaskBoardDayRefresh(today: $today))
    }

    private func taskBoard(_ visibleSummaries: [TaskDailySummary]) -> some View {
        let matches = visibleSummaries.filter { search.isEmpty || $0.task.title.localizedStandardContains(search) }
        return LazyVStack(spacing: 0) {
            if visibleSummaries.isEmpty {
                TaskBoardEmptyState()
            } else {
                TextField("Search tasks", text: $search)
                    .textFieldStyle(.roundedBorder)
                    .padding(.horizontal)
                    .frame(minHeight: 44)
                TaskBoardHeader()
                if matches.isEmpty { Text("No matching tasks").padding() }
                openTasks(matches.filter { !done.contains($0.id) })
                let folded = matches.filter { done.contains($0.id) }
                if !folded.isEmpty {
                    DisclosureGroup(isExpanded: search.isEmpty ? $showsCompleted : .constant(true)) {
                        rows(folded)
                    } label: {
                        Label("Completed (\(folded.count))", systemImage: "checkmark.circle")
                            .frame(minHeight: 44)
                    }
                    .padding(.horizontal)
                }
            }
        }
        .background(.background, in: .rect(cornerRadius: 20))
        .overlay {
            RoundedRectangle(cornerRadius: 20)
                .stroke(PomodoroughTheme.steel, lineWidth: 2)
        }
        .clipShape(.rect(cornerRadius: 20))
        .animateChange(of: matches.map(\.id))
        .animateChange(of: model.taskBoardPlan)
        .animateChange(of: showsBacklog)
        .animateChange(of: showsCompleted)
    }

    @ViewBuilder
    private func openTasks(_ open: [TaskDailySummary]) -> some View {
        let todayTasks = open.filter { model.taskBoardPlan.isPinned($0.id, on: today) }
        let backlog = open.filter { !model.taskBoardPlan.isPinned($0.id, on: today) }
        if !todayTasks.isEmpty {
            Label("Today", systemImage: "pin.fill").font(.headline).padding(.horizontal)
            rows(todayTasks)
        }
        if !backlog.isEmpty {
            DisclosureGroup(isExpanded: search.isEmpty ? $showsBacklog : .constant(true)) {
                rows(backlog)
            } label: {
                Label("Backlog (\(backlog.count))", systemImage: "tray")
                    .frame(minHeight: 44)
            }
            .padding(.horizontal)
        }
    }

    private var selectedID: UUID? {
        if let timer = model.activeTimer, timer.phase == .focus {
            return timer.taskId.flatMap(UUID.init(uuidString:))
        }
        return model.selectedTaskID
    }

    private func select(_ id: UUID) {
        if let timer = model.activeTimer, timer.phase == .focus {
            choice = FocusAssignment(id: id, timerID: timer.id, surface: .tasksScreen)
        } else {
            model.selectFocusTask(id, from: .tasksScreen)
        }
    }

    @ViewBuilder
    private func rows(_ summaries: [TaskDailySummary]) -> some View {
        let totals = Dictionary(uniqueKeysWithValues: model.completedFocusSummaries().map { ($0.id, $0) })
        ForEach(summaries) { summary in
            Divider().overlay(PomodoroughTheme.steel.opacity(0.45))
            taskRow(for: summary, totals: totals[summary.id.uuidString.lowercased()])
                .dropDestination(for: String.self) { items, _ in move(items, to: summary.id) }
        }
    }

    private func useNext(_ id: UUID) {
        if let timer = model.activeTimer, timer.phase == .focus {
            let assignment = FocusAssignment(id: id, timerID: timer.id, surface: .tasksScreen)
            model.assignFocus(assignment, scope: .next)
        } else {
            model.selectFocusTask(id, from: .tasksScreen)
        }
    }

    @ViewBuilder
    private func taskRow(for summary: TaskDailySummary, totals: CompletedFocusSummary?) -> some View {
        let planning = TaskPlanningActions(
            model: model, task: summary.task, today: today,
            select: { select(summary.id) }, editEstimate: { estimateTask = summary.task },
            rename: coreCapabilities.supportsTaskRename ? { beginRename(summary) } : nil
        )
        let row = TaskSummaryRow(
            summary: summary,
            isFocusTask: selectedID == summary.id,
            isDone: done.contains(summary.id),
            isNext: model.isTimerActive && model.selectedTaskID == summary.id,
            totals: totals,
            planning: planning,
            toggleDone: { toggleDone(summary.id) },
            useNext: model.isTimerActive ? { useNext(summary.id) } : nil,
            start: { startFocus(summary.id) },
            inlineRename: coreCapabilities.supportsTaskRename ? { commitRename(id: summary.id, title: $0) } : nil,
            delete: { requestDelete(summary) }
        )
        .disabled(model.isWorkspaceMutationBlocked)
#if os(iOS)
        SwipeToDeleteRow(delete: { requestDelete(summary) }) { row }
#else
        row
#endif
    }

    /// Pending deletion leaves the board immediately; the mutation runs when
    /// the undo window ends.
    private var summaries: [TaskDailySummary] {
        let hidden = pendingDeletion.entry?.id
        let rank = Dictionary(model.taskBoardOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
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

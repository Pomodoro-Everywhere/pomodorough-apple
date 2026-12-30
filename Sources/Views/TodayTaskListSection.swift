import SwiftUI

struct TodayTaskListSection: View {
    let model: AppModel
    let today: Date
    var isWideLayout = false
    @Binding var selectedTaskID: UUID?
    let onRename: (FocusTask) -> Void
    let onEstimate: (FocusTask) -> Void

    static func emptyPlanPrompt(wide: Bool) -> String {
        if wide {
            return String(localized: "Type to start or drag a task here to plan your day.")
        }
        return String(localized: "Type above or drag a task here to plan today.")
    }

    @Environment(\.coreCapabilities) private var coreCapabilities
#if os(macOS)
    @Environment(\.macTodayLayout) private var macLayout
    private var promptFont: Font { macLayout.map { .system(size: $0.titleSize) } ?? .subheadline }
#else
    private let promptFont = Font.subheadline
#endif
    @Environment(PendingTaskDeletion.self) private var pendingDeletion
    @State private var showsDone = false

    private var tasksByID: [String: FocusTask] {
        let hidden = pendingDeletion.entry?.id
        let visible = model.tasks.filter { $0.id != hidden }
        return Dictionary(uniqueKeysWithValues: visible.map { ($0.id.uuidString.lowercased(), $0) })
    }

    private var completedCounts: [String: Int] {
        Dictionary(uniqueKeysWithValues: model.completedFocusSummaries().map { ($0.id.lowercased(), $0.completedPomodoros) })
    }

    private var doneTasks: [FocusTask] {
        let hidden = pendingDeletion.entry?.id
        return model.tasks.filter { $0.id != hidden && model.taskBoardDone.contains($0.id) }
    }

    var body: some View {
        let lists = model.dayPlanLists(for: today)
        let byID = tasksByID
        let counts = completedCounts
        let todayRows = lists.today.compactMap { row -> (CorePlanDayTodayRow, FocusTask)? in
            guard let task = byID[row.taskId.lowercased()] else { return nil }
            return (row, task)
        }
        let laterRows = lists.later.compactMap { row -> (CorePlanDayLaterRow, FocusTask)? in
            guard let task = byID[row.taskId.lowercased()] else { return nil }
            return (row, task)
        }
        VStack(alignment: .leading, spacing: 14) {
            todaySection(rows: todayRows, counts: counts)
            laterSection(rows: laterRows, counts: counts)
            doneSection
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func todaySection(
        rows: [(CorePlanDayTodayRow, FocusTask)],
        counts: [String: Int]
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Today")
                .font(.caption.weight(.semibold))
                .foregroundStyle(PomodoroughTheme.secondaryText)
                .textCase(.uppercase)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("today.planned-header")
            if rows.isEmpty {
                Text(Self.emptyPlanPrompt(wide: isWideLayout))
                    .font(promptFont)
                    .foregroundStyle(PomodoroughTheme.secondaryText)
                    .padding(.vertical, 6)
            } else {
                ForEach(Array(rows.enumerated()), id: \.element.1.id) { index, entry in
                    todayRow(entry: entry, index: index, all: rows, counts: counts)
                }
            }
        }
        .dropDestination(for: String.self) { items, _ in
            planDropped(items, position: .last, anchor: nil)
        }
    }

    private func todayRow(
        entry: (CorePlanDayTodayRow, FocusTask),
        index: Int,
        all: [(CorePlanDayTodayRow, FocusTask)],
        counts: [String: Int]
    ) -> some View {
        let (planRow, task) = entry
        let previousID = index > 0 ? all[index - 1].1.id : nil
        let nextID = index + 1 < all.count ? all[index + 1].1.id : nil
        let actions = TodayTaskRowActions(
            start: { startOrQueue(task.id) },
            togglePlan: { _ = model.unplanTask(task.id, on: today) },
            toggleDone: { model.toggleTaskBoardDone(task.id) },
            moveUp: previousID.map { anchor in { _ = model.planTask(task.id, position: .before, anchorTaskId: anchor, on: today) } },
            moveDown: nextID.map { anchor in { _ = model.planTask(task.id, position: .after, anchorTaskId: anchor, on: today) } },
            rename: coreCapabilities.supportsTaskRename ? { onRename(task) } : nil,
            editEstimate: { onEstimate(task) },
            delete: { model.requestTaskDeletion(id: task.id, title: task.title) }
        )
        return TodayTaskRow(
            task: task,
            finishedCount: counts[task.id.uuidString.lowercased()] ?? 0,
            estimate: planRow.estimate,
            isPlannedToday: true,
            futureDayLabel: nil,
            isActiveTask: activeTaskID == task.id,
            isSelected: selectedTaskID == task.id,
            isDisabled: model.isWorkspaceMutationBlocked,
            select: { toggleSelection(task.id) },
            actions: actions
        )
        .accessibilityIdentifier("today.planned-row.\(index)")
        .dropDestination(for: String.self) { items, _ in
            planDropped(items, position: .before, anchor: task.id)
        }
    }

    @ViewBuilder
    private func laterSection(
        rows: [(CorePlanDayLaterRow, FocusTask)],
        counts: [String: Int]
    ) -> some View {
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("Later")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(PomodoroughTheme.secondaryText)
                    .textCase(.uppercase)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("today.later-header")
                ForEach(rows, id: \.1.id) { planRow, task in
                    laterRow(planRow: planRow, task: task, counts: counts)
                }
            }
            .dropDestination(for: String.self) { items, _ in
                unplanDropped(items)
            }
        }
    }

    private func laterRow(
        planRow: CorePlanDayLaterRow,
        task: FocusTask,
        counts: [String: Int]
    ) -> some View {
        let actions = TodayTaskRowActions(
            start: { startOrQueue(task.id) },
            togglePlan: { _ = model.planTask(task.id, position: .last, on: today) },
            toggleDone: { model.toggleTaskBoardDone(task.id) },
            moveUp: nil,
            moveDown: nil,
            rename: coreCapabilities.supportsTaskRename ? { onRename(task) } : nil,
            editEstimate: { onEstimate(task) },
            delete: { model.requestTaskDeletion(id: task.id, title: task.title) }
        )
        return TodayTaskRow(
            task: task,
            finishedCount: counts[task.id.uuidString.lowercased()] ?? 0,
            estimate: planRow.estimate,
            isPlannedToday: false,
            futureDayLabel: Self.quietDayLabel(planRow.day),
            isActiveTask: activeTaskID == task.id,
            isSelected: selectedTaskID == task.id,
            isDisabled: model.isWorkspaceMutationBlocked,
            select: { toggleSelection(task.id) },
            actions: actions
        )
    }

    @ViewBuilder
    private var doneSection: some View {
        let done = doneTasks
        if !done.isEmpty {
            DisclosureGroup(isExpanded: $showsDone) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(done) { task in doneRow(task) }
                }
            } label: {
                Text("\(done.count) done")
                    .font(.subheadline)
                    .foregroundStyle(PomodoroughTheme.secondaryText)
                    .frame(minHeight: 44, alignment: .leading)
            }
            .accessibilityIdentifier("today.done-disclosure")
        }
    }

    private func doneRow(_ task: FocusTask) -> some View {
        HStack {
            Text(task.title)
                .strikethrough()
                .foregroundStyle(PomodoroughTheme.secondaryText)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Reopen") { model.toggleTaskBoardDone(task.id) }
                .buttonStyle(.borderless)
                .frame(minHeight: 44)
        }
        .padding(.horizontal, 10)
    }

    private var activeTaskID: UUID? {
        if let timer = model.activeTimer, timer.phase == .focus {
            return timer.taskId.flatMap(UUID.init(uuidString:))
        }
        return model.selectedTaskID
    }

    private func toggleSelection(_ id: UUID) {
        selectedTaskID = selectedTaskID == id ? nil : id
    }

    private func startOrQueue(_ id: UUID) {
        selectedTaskID = nil
        Self.startOrQueue(id, model: model, today: today)
    }

    @MainActor
    static func startOrQueue(_ id: UUID, model: AppModel, today: Date) {
        if let active = model.activeTimer, model.isTimerActive {
            _ = model.planTask(id, position: .first, on: today)
            if active.phase == .focus {
                _ = model.assignFocus(
                    FocusAssignment(id: id, timerID: active.id, surface: .tasksScreen),
                    scope: .next
                )
            }
            return
        }
        guard model.selectedTaskID == id || model.selectFocusTask(id, from: .tasksScreen),
              model.selectedPhase == .focus || model.selectPhase(.focus, from: .tasksScreen),
              model.selectedTaskID == id, model.selectedPhase == .focus else { return }
        _ = model.start()
    }

    private func planDropped(_ items: [String], position: CorePlanDayPosition, anchor: UUID?) -> Bool {
        guard let raw = items.first, let id = UUID(uuidString: raw), id != anchor else { return false }
        return model.planTask(id, position: position, anchorTaskId: anchor, on: today)
    }

    private func unplanDropped(_ items: [String]) -> Bool {
        guard let raw = items.first, let id = UUID(uuidString: raw) else { return false }
        return model.unplanTask(id, on: today)
    }

    static func quietDayLabel(_ isoDay: String?) -> String? {
        guard let isoDay, isoDay.count == 10 else { return nil }
        let parts = isoDay.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return isoDay }
        var components = DateComponents()
        components.year = parts[0]
        components.month = parts[1]
        components.day = parts[2]
        guard let date = Calendar.autoupdatingCurrent.date(from: components) else { return isoDay }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }
}

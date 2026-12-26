import Foundation

enum TypedStartPreview {
    @MainActor
    static func text(for output: CoreStartParseOutput, model: AppModel) -> String? {
        switch output.action {
        case .none:
            return reasonText(output.reason)
        case .startFocus:
            return focusPreview(output, model: model)
        case .startBreak:
            let phase = output.phase ?? .shortBreak
            let minutes = output.plannedDurationMs.map { Int($0 / 60_000) }
                ?? model.idleDisplayMinutes(for: phase)
            return String(localized: "\(phase.title) \(minutes) min")
        case .plan:
            guard let title = output.task?.title else { return nil }
            if output.position == .first {
                return String(localized: "Next: \(title)")
            }
            return String(localized: "Add to today: \(title)")
        case .pause: return String(localized: "Pause")
        case .resume: return String(localized: "Resume")
        case .finish: return String(localized: "Finish")
        case .cancel: return String(localized: "Cancel")
        case .skip: return String(localized: "Skip")
        }
    }

    @MainActor
    private static func focusPreview(_ output: CoreStartParseOutput, model: AppModel) -> String {
        let minutes = output.plannedDurationMs.map { Int($0 / 60_000) }
            ?? model.durationMinutes(for: .focus)
        let isFlow = output.openEnded || model.isFlowModeEnabled
        let label = isFlow ? FlowModePreference.flowLabel : TimerPhase.focus.title
        if let title = output.task?.title, !title.isEmpty {
            return String(localized: "\(label) \(minutes) min, \(title)")
        }
        return String(localized: "\(label) \(minutes) min")
    }

    private static func reasonText(_ reason: CoreStartParseReason?) -> String? {
        switch reason {
        case .empty, nil: nil
        case .missingTitle: String(localized: "Type a task name")
        case .invalidTitle: String(localized: "Task name is too long")
        case .timerActive: String(localized: "Finish or pause the running timer first")
        case .noActiveTimer: String(localized: "No active timer")
        }
    }
}

extension AppModel {
    func parseTypedStart(_ text: String) -> CoreStartParseOutput? {
        let parseTasks = tasks.map { task in
            CoreStartParseTask(
                id: task.id.uuidString.lowercased(),
                title: task.title,
                done: taskBoardDone.contains(task.id)
            )
        }
        let nextBreak: TimerPhase = selectedPhase.isBreak ? selectedPhase : .shortBreak
        let status = activeTimer?.status.rawValue ?? "idle"
        let input = CoreStartParseInput(
            text: text,
            tasks: parseTasks,
            selectedTaskId: selectedTaskID?.uuidString.lowercased(),
            nextBreakPhase: nextBreak,
            timerStatus: status
        )
        do {
            return try parseStartWithCore(input)
        } catch {
            return nil
        }
    }

    @discardableResult
    func executeTypedStart(_ text: String) async -> CoreStartParseOutput? {
        guard let parsed = parseTypedStart(text) else { return nil }
        guard await executeTypedStartOutput(parsed) else { return nil }
        return parsed
    }

    @discardableResult
    func executeTypedStartOutput(_ output: CoreStartParseOutput) async -> Bool {
        guard !isWorkspaceMutationBlocked else { return false }
        switch output.action {
        case .none:
            return false
        case .startFocus:
            return await executeTypedStartFocus(output)
        case .startBreak:
            return executeTypedStartBreak(output)
        case .plan:
            return await executeTypedStartPlan(output)
        case .pause:
            return pause()
        case .resume:
            return resume()
        case .finish:
            return finish()
        case .cancel:
            cancel()
            return activeTimer == nil
        case .skip:
            return skipSelectedPhase()
        }
    }

    private func executeTypedStartFocus(_ output: CoreStartParseOutput) async -> Bool {
        if let target = output.task {
            guard let taskID = await ensureOpenTask(for: target) else { return false }
            let todayString = DayPlanState.localDayString(for: currentLocalDate)
            if !dayPlanState.isPlannedToday(taskID, today: todayString),
               !planTask(taskID, position: .last) {
                return false
            }
            if selectedTaskID != taskID {
                _ = selectFocusTask(taskID, from: .timerControls)
            }
        }
        if selectedPhase != .focus {
            _ = selectPhase(.focus, from: .timerControls)
        }
        return start(plannedDurationMs: output.plannedDurationMs, openEnded: output.openEnded)
    }

    private func executeTypedStartBreak(_ output: CoreStartParseOutput) -> Bool {
        let phase = output.phase ?? .shortBreak
        if selectedPhase != phase {
            _ = selectPhase(phase, from: .timerControls)
        }
        let durationMs = output.plannedDurationMs ?? nextBreakDurationMs(for: phase)
        return start(plannedDurationMs: durationMs, openEnded: false)
    }

    private func executeTypedStartPlan(_ output: CoreStartParseOutput) async -> Bool {
        guard let target = output.task,
              let taskID = await ensureOpenTask(for: target) else { return false }
        planTaskForTypedStart(taskID, position: output.position ?? .last)
        return true
    }

    private func ensureOpenTask(for target: CoreStartParseTaskTarget) async -> UUID? {
        if target.isNew {
            guard await addTask(target.title, selectForTimer: false) else { return nil }
        }
        guard let taskID = UUID(uuidString: target.taskId) else { return nil }
        if taskBoardDone.contains(taskID) {
            setTaskBoardDone(false, id: taskID)
        }
        return taskID
    }
}

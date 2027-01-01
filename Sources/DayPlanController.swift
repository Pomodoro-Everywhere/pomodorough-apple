import Foundation
import OSLog

extension AppModel {
    private static let dayPlanLogger = Logger(
        subsystem: "me.egigoka.pomodorough",
        category: "DayPlan"
    )

    var hasPendingDayPlanEdits: Bool {
        !dayPlanState.pendingEdits.isEmpty
    }

    func dayPlanLists(
        for date: Date? = nil,
        calendar: Calendar = .autoupdatingCurrent
    ) -> (today: [CorePlanDayTodayRow], later: [CorePlanDayLaterRow]) {
        let reference = date ?? currentLocalDate
        let todayString = DayPlanState.localDayString(for: reference, calendar: calendar)
        let input = CorePlanDayInput(
            today: todayString,
            tasks: corePlanDayTasks(),
            plans: dayPlanState.plans,
            change: nil
        )
        do {
            let output = try SharedCore.bundled().planDay(input)
            return (output.today, output.later)
        } catch {
            Self.dayPlanLogger.error("dayPlanLists failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            let fallbackLater = tasks
                .filter { !taskBoardDone.contains($0.id) }
                .map { CorePlanDayLaterRow(taskId: $0.id.uuidString.lowercased(), estimate: nil, day: nil) }
            return ([], fallbackLater)
        }
    }

    @discardableResult
    func adoptLegacyDayPlanIfNeeded(
        on date: Date? = nil,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Bool {
        guard !dayPlanState.adoptedLegacyBoard else { return false }
        let reference = date ?? currentLocalDate
        let planned = legacyPlannedTaskIDs(on: reference, calendar: calendar)
        let estimates = legacyAdoptedEstimates()
        guard !planned.isEmpty || !estimates.isEmpty else {
            dayPlanState.adoptedLegacyBoard = true
            saveDayPlanState()
            return false
        }
        guard applyDayPlanAction(
            .adopt(planned: planned, estimates: estimates),
            on: reference,
            calendar: calendar,
            markAdopted: true
        ) else { return false }
        return true
    }

    @discardableResult
    func planTask(
        _ id: UUID,
        position: CorePlanDayPosition = .last,
        anchorTaskId: UUID? = nil,
        on date: Date? = nil,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Bool {
        applyDayPlanAction(
            .plan(
                taskId: id.uuidString.lowercased(),
                position: position,
                anchorTaskId: anchorTaskId?.uuidString.lowercased()
            ),
            on: date,
            calendar: calendar
        )
    }

    @discardableResult
    func unplanTask(
        _ id: UUID,
        on date: Date? = nil,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Bool {
        applyDayPlanAction(
            .unplan(taskId: id.uuidString.lowercased()),
            on: date,
            calendar: calendar
        )
    }

    @discardableResult
    func setPlanEstimate(
        _ estimate: Int?,
        for id: UUID,
        on date: Date? = nil,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Bool {
        let clamped: Int? = estimate.flatMap { value in
            value > 0 ? min(12, value) : nil
        }
        return applyDayPlanAction(
            .estimate(taskId: id.uuidString.lowercased(), estimate: clamped),
            on: date,
            calendar: calendar
        )
    }

    @discardableResult
    func applyDayPlanRename(
        oldID: UUID,
        newID: UUID,
        on date: Date? = nil,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Bool {
        applyDayPlanAction(
            .rename(
                taskId: oldID.uuidString.lowercased(),
                newTaskId: newID.uuidString.lowercased()
            ),
            on: date,
            calendar: calendar
        )
    }

    private func applyDayPlanAction(
        _ action: CorePlanDayAction,
        on date: Date?,
        calendar: Calendar,
        markAdopted: Bool = false
    ) -> Bool {
        guard !isWorkspaceMutationBlocked else { return false }
        let reference = date ?? currentLocalDate
        guard let nowMs = WireBounds.physicalMilliseconds(for: reference) else {
            reportDayPlanClockError()
            return false
        }
        let input = CorePlanDayInput(
            today: DayPlanState.localDayString(for: reference, calendar: calendar),
            tasks: corePlanDayTasks(),
            plans: dayPlanState.plans,
            change: CorePlanDayChange(
                changeId: UUID().uuidString.lowercased(),
                nowMs: nowMs,
                action: action
            )
        )
        do {
            let output = try SharedCore.bundled().planDay(input)
            if hasEventLogState {
                if !output.edits.isEmpty {
                    guard recordEventLogBoardActions(
                        EventLogRuntime.taskPlanActions(from: output.edits),
                        nowMs: nowMs
                    ) else { return false }
                }
                if markAdopted {
                    dayPlanState.adoptedLegacyBoard = true
                    saveDayPlanState()
                }
                return true
            }
            dayPlanState.applyLocalOutput(output)
            if markAdopted { dayPlanState.adoptedLegacyBoard = true }
            saveDayPlanState()
            if !output.edits.isEmpty {
                propagateDayPlanEdits(output.edits)
            }
            return true
        } catch {
            Self.dayPlanLogger.error("planDay failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            return false
        }
    }

    private func propagateDayPlanEdits(_ edits: [TaskPlan]) {
        if replicationMode == .centralized, isSignedIn {
            Task { await sync(force: true) }
        } else if replicationMode == .iroh {
            captureIrohDayPlanEdits(edits)
        }
    }

    private func corePlanDayTasks() -> [CorePlanDayTask] {
        tasks.map { task in
            CorePlanDayTask(
                id: task.id.uuidString.lowercased(),
                done: taskBoardDone.contains(task.id)
            )
        }
    }

    private func legacyPlannedTaskIDs(on date: Date, calendar: Calendar) -> [String] {
        let pinnedIDs = Set(tasks.map(\.id).filter { taskBoardPlan.isPinned($0, on: date, calendar: calendar) })
        let ordered = taskBoardOrder.filter { pinnedIDs.contains($0) }
        let remaining = tasks.map(\.id).filter { pinnedIDs.contains($0) && !ordered.contains($0) }
        return (ordered + remaining).map { $0.uuidString.lowercased() }
    }

    private func legacyAdoptedEstimates() -> [CoreAdoptedEstimate] {
        let liveIDs = Set(tasks.map(\.id))
        return taskBoardPlan.estimates
            .filter { liveIDs.contains($0.key) && $0.value > 0 }
            .sorted { $0.key.uuidString < $1.key.uuidString }
            .map { CoreAdoptedEstimate(taskId: $0.key.uuidString.lowercased(), estimate: min(12, $0.value)) }
    }
}

import Foundation

@MainActor
final class SynchronizedWorkspaceMutationController {
    struct Snapshot: Sendable {
        let state: PersistedTimerState
        let canonicalTimer: CanonicalTimer?
        let tasks: [FocusTask]
        let projectedAutoStartBreaks: Bool
        let projectedSelectedTaskID: UUID?
        let replicationMode: ReplicationMode
        let localDate: Date
        let trustedClockUptime: TimeInterval
        let isWorkspaceMutationBlocked: Bool
        var history: [HistoryItem] = []
    }

    struct Requirements: Equatable, Sendable {
        var timerCommandIDs: Set<String> = []
        var taskOperationIDs: Set<String> = []
        var durationOperationIDs: Set<String> = []
        var autoStartOperationIDs: Set<String> = []
        var selectedTaskOperationIDs: Set<String> = []
    }

    enum Effect: Equatable, Sendable {
        case persist
        case persistAtomically(previous: PersistedTimerState, rebuildsOnRollback: Bool)
        case launchSync
        case setExplicitPhaseSelection(Bool)
        case clearCompletionAlert(timerID: String)
        case alarm(TimerSessionController.AlarmPlan)
    }

    struct Transition: Equatable, Sendable {
        let state: PersistedTimerState
        let projection: CoreProjectionOutput?
        let requirements: Requirements
        let effects: [Effect]
        var eventLogTaskCompletions: [EventLogProjectedTaskCompletion]? = nil
        var eventLogTaskPlans: [TaskPlan]? = nil
    }

    struct CommandIntent: Sendable {
        let type: CommandType
        let timerID: String
        let taskID: String?
        let phase: TimerPhase
        let duration: TimeInterval
        let elapsed: TimeInterval
    }

    struct PreparedMutation: Sendable {
        let state: PersistedTimerState
        let requirements: Requirements
    }

    enum Intent: Sendable {
        case selectPhase(TimerPhase)
        /// Skip to the phase its button offers.
        case skipToPhase(TimerPhase)
        case selectTask(UUID?)
        case assignFocus(FocusAssignment, FocusSessionScope)
        case setAutoStartBreaks(Bool)
        case setDurationMinutes(Int, for: TimerPhase)
        case startTimer
        case startTimerWithOptions(plannedDurationMs: Int64?, openEnded: Bool)
        case pauseTimer(at: Date)
        case resumeTimer(at: Date)
        case cancelTimer(at: Date)
        case clearTimer
        case task(TaskOperationType, FocusTask)
        case renameTask(FocusTask, String)
        case command(CommandIntent)
        case commit(PreparedMutation)
    }

    let timerSessionController: TimerSessionController
    let timerIDProvider: @MainActor () -> String
    let sharedCoreProvider: @MainActor () throws -> SharedCore
    private let sealedHistory: SealedHistory
    let admission: WorkspaceIntentAdmission

    init(
        timerSessionController: TimerSessionController,
        timerIDProvider: @escaping @MainActor () -> String = {
            "timer-\(UUID().uuidString.lowercased())"
        },
        sharedCoreProvider: (@MainActor () throws -> SharedCore)? = nil,
        sealedHistory: SealedHistory = SealedHistory(store: HistorySegmentStore(besides: nil))
    ) {
        self.timerSessionController = timerSessionController
        self.sealedHistory = sealedHistory
        self.timerIDProvider = timerIDProvider
        if let sharedCoreProvider {
            self.sharedCoreProvider = sharedCoreProvider
        } else {
            self.sharedCoreProvider = { try SharedCore.bundled() }
        }
        self.admission = WorkspaceIntentAdmission(sharedCoreProvider: self.sharedCoreProvider)
    }

    func plan(_ intent: Intent, from snapshot: Snapshot) throws -> Transition? {
        guard !snapshot.isWorkspaceMutationBlocked else { return nil }
        if snapshot.replicationMode != .iroh,
           let eventLog = snapshot.state.eventLogState,
           !eventLog.active {
            throw AppError.conflict("Event log cutover incomplete.")
        }
        let transition = try planIntent(intent, from: snapshot)
        return try finalizeForEventLog(transition, snapshot: snapshot)
    }

    private func planIntent(_ intent: Intent, from snapshot: Snapshot) throws -> Transition? {
        switch intent {
        case .selectPhase(let phase):
            return try planPhase(phase, snapshot: snapshot)
        case .skipToPhase(let phase):
            return try planSkip(to: phase, snapshot: snapshot)
        case .selectTask(let taskID):
            return try planSelectedTask(taskID, snapshot: snapshot)
        case .assignFocus(let assignment, let scope):
            return try planAssignment(assignment, scope: scope, snapshot: snapshot)
        case .setAutoStartBreaks(let enabled):
            return try planAutoStart(enabled, snapshot: snapshot)
        case .setDurationMinutes(let minutes, for: let phase):
            return try planDuration(minutes, phase: phase, snapshot: snapshot)
        case .startTimer:
            return try planStart(snapshot, plannedDurationMs: nil, openEnded: false)
        case .startTimerWithOptions(let plannedDurationMs, let openEnded):
            return try planStart(snapshot, plannedDurationMs: plannedDurationMs, openEnded: openEnded)
        case .pauseTimer(let date):
            return try planPause(at: date, snapshot: snapshot)
        case .resumeTimer(let date):
            return try planResume(at: date, snapshot: snapshot)
        case .cancelTimer(let date):
            return try planCancel(at: date, snapshot: snapshot)
        case .clearTimer:
            return try planClear(snapshot)
        case .task(let type, let task):
            return try planTask(type, task: task, snapshot: snapshot)
        case .renameTask(let task, let title):
            return try planRename(task, title: title, snapshot: snapshot)
        case .command(let command):
            return try planCommand(command, snapshot: snapshot)
        case .commit(let mutation):
            return try synchronized(mutation.state, mutation.requirements, snapshot: snapshot)
        }
    }

    private func finalizeForEventLog(_ transition: Transition?, snapshot: Snapshot) throws -> Transition? {
        guard let transition,
              snapshot.replicationMode != .iroh,
              snapshot.state.eventLogState != nil else { return transition }
        var state = transition.state
        let core = try sharedCoreProvider()
        let trustedDate = (try? occurrenceDate(snapshot)) ?? snapshot.localDate
        let nowMs = WireBounds.physicalMilliseconds(for: trustedDate)
            ?? Int64(trustedDate.timeIntervalSince1970 * 1000)
        let eventLogProjection = try EventLogRuntime.captureTransitionMutations(
            previous: snapshot.state,
            state: &state,
            coreCall: sealedHistory.completing(EventLogRuntime.makeCoreCall(core)),
            nowMs: nowMs
        )
        guard let eventLogProjection else { return transition }
        let projection = try timerSessionController.project(
            state,
            replicationMode: snapshot.replicationMode,
            physicalNow: trustedDate
        )
        return Transition(
            state: state,
            projection: projection,
            requirements: Requirements(),
            effects: transition.effects,
            eventLogTaskCompletions: eventLogProjection.taskCompletions ?? [],
            eventLogTaskPlans: eventLogProjection.taskPlans ?? []
        )
    }
}

private extension SynchronizedWorkspaceMutationController {
    func planPhase(_ phase: TimerPhase, snapshot: Snapshot) throws -> Transition {
        guard snapshot.state.hasValidPendingWireOperations else {
            throw AppError.invalidLocalClock
        }
        guard let timer = snapshot.canonicalTimer, !isActive(timer) else {
            return choosePhaseOnThisDevice(phase, snapshot: snapshot)
        }
        let occurredAt = try occurrenceDate(snapshot)
        let command = try makeCommand(
            .clear,
            timer: timer,
            elapsed: timer.elapsed(at: snapshot.localDate),
            occurredAt: occurredAt,
            snapshot: snapshot
        )
        var state = command.state
        state.settings.selectedPhase = phase
        state.selectedPhaseGeneration = TimerSessionController.nextPhaseGeneration(
            after: state.selectedPhaseGeneration
        )
        state.hasExplicitPhaseSelection = true
        return try synchronized(
            state,
            Requirements(timerCommandIDs: [command.command.id]),
            snapshot: snapshot,
            afterSync: [cancelAlarm(timer.id)],
            kind: .selectPhase(phase),
            category: .phase
        )
    }

    /// A clear reaches every device in the room. Core keeps a finished focus
    /// that is still followed by its break, so that Skip stays on this device.
    func planSkip(to phase: TimerPhase, snapshot: Snapshot) throws -> Transition {
        guard let timer = snapshot.canonicalTimer, !isActive(timer),
              try !skipClears(timer, snapshot: snapshot) else {
            return try planPhase(phase, snapshot: snapshot)
        }
        guard snapshot.state.hasValidPendingWireOperations else {
            throw AppError.invalidLocalClock
        }
        let selection = choosePhaseOnThisDevice(phase, snapshot: snapshot)
        return Transition(
            state: selection.state,
            projection: nil,
            requirements: Requirements(),
            effects: selection.effects + [cancelAlarm(timer.id)]
        )
    }

    func skipClears(_ timer: CanonicalTimer, snapshot: Snapshot) throws -> Bool {
        guard let day = Calendar.current.dateInterval(of: .day, for: snapshot.localDate) else {
            throw SharedCoreError.invalidInput("skip date has no calendar day")
        }
        let state = snapshot.state
        let plan = try sharedCoreProvider().skipPlan(CoreSkipInput(
            selection: CoreCompletionSelection(
                phase: state.settings.selectedPhase,
                generation: String(state.selectedPhaseGeneration),
                explicit: state.hasExplicitPhaseSelection
            ),
            sourcePhase: state.settings.selectedPhase,
            history: snapshot.history,
            referenceTime: snapshot.localDate,
            calendarIntervals: [CoreCalendarInterval(start: day.start, end: day.end)],
            canonicalTimer: timer
        ))
        return plan.clearTimerId != nil
    }

    func choosePhaseOnThisDevice(_ phase: TimerPhase, snapshot: Snapshot) -> Transition {
        var state = snapshot.state
        state.selectedPhaseGeneration = TimerSessionController.nextPhaseGeneration(
            after: state.selectedPhaseGeneration
        )
        state.settings.selectedPhase = phase
        state.hasExplicitPhaseSelection = true
        return local(
            state,
            effect: .persistAtomically(previous: snapshot.state, rebuildsOnRollback: true)
        )
    }

    func planAssignment(
        _ assignment: FocusAssignment, scope: FocusSessionScope, snapshot: Snapshot
    ) throws -> Transition? {
        guard snapshot.state.hasValidPendingWireOperations, let timer = snapshot.canonicalTimer,
              assignment.isValid(for: timer, tasks: snapshot.tasks) else { return nil }

        // Stage the upsert without publishing its effects. All operations must
        // win Core projection before a single durable write makes them visible.
        var state = snapshot.state
        var requirements = Requirements()
        if let task = assignment.newTask, !snapshot.tasks.contains(where: { $0.id == task.id }) {
            let upsert = try planTask(.upsert, task: task, snapshot: snapshot)
            state = upsert.state
            requirements = upsert.requirements
        }
        let occurredAt = try occurrenceDate(snapshot)
        if assignment.id != snapshot.projectedSelectedTaskID {
            let selection = try appendSelectedTaskOperation(assignment.id, at: occurredAt, to: &state)
            requirements.selectedTaskOperationIDs.insert(selection)
        }
        if scope == .current, timer.taskId.flatMap(UUID.init(uuidString:)) != assignment.id {
            let change = try makeRetargetCommand(
                timer: timer, taskID: assignment.id, occurredAt: occurredAt, snapshot: snapshot, state: state
            )
            state = change.state
            requirements.timerCommandIDs.insert(change.command.id)
        }
        return try synchronized(state, requirements, snapshot: snapshot)
    }

    func planSelectedTask(_ taskID: UUID?, snapshot: Snapshot) throws -> Transition? {
        guard snapshot.state.hasValidPendingWireOperations,
              taskID != snapshot.projectedSelectedTaskID,
              taskID == nil || snapshot.tasks.contains(where: { $0.id == taskID }) else {
            return nil
        }
        var state = snapshot.state
        let occurredAt = try occurrenceDate(snapshot)
        let operationID = try appendSelectedTaskOperation(taskID, at: occurredAt, to: &state)
        if let timer = snapshot.canonicalTimer,
           isActive(timer),
           timer.phase == .focus {
            let retarget = try makeRetargetCommand(
                timer: timer,
                taskID: taskID,
                occurredAt: occurredAt,
                snapshot: snapshot,
                state: state
            )
            state = retarget.state
            return try synchronized(
                state,
                Requirements(
                    timerCommandIDs: [retarget.command.id],
                    selectedTaskOperationIDs: [operationID]
                ),
                snapshot: snapshot,
                kind: .selectTask(taskID?.uuidString.lowercased()),
                category: .selectTask
            )
        }
        return try synchronized(
            state,
            Requirements(selectedTaskOperationIDs: [operationID]),
            snapshot: snapshot,
            kind: .selectTask(taskID?.uuidString.lowercased()),
            category: .selectTask
        )
    }

    func planAutoStart(_ enabled: Bool, snapshot: Snapshot) throws -> Transition? {
        // Compare against the latest queued intent, not the projection:
        // a frozen or stale pending op no longer projects, but the user
        // changing their mind past it is still a real change.
        let latestIntent = snapshot.state.pendingAutoStartOperations.last?.enabled
            ?? snapshot.projectedAutoStartBreaks
        guard enabled != latestIntent else { return nil }
        var state = snapshot.state
        let occurredAt = try occurrenceDate(snapshot)
        try state.advanceClock(at: occurredAt)
        let operationID = try state.reserveUuidV7()[0]
        state.pendingAutoStartOperations.append(AutoStartOperation(
            id: operationID,
            deviceId: state.deviceId,
            enabled: enabled,
            occurredAt: occurredAt,
            hlcWallMs: state.hlcWallMs,
            hlcCounter: state.hlcCounter
        ))
        state.recordNeverSentAutoStartOperation(id: operationID)
        let key = operationID.uuidString.lowercased()
        guard state.safeProjectionAutoStartOperations().contains(where: { $0.id == operationID }) else {
            // Unacked same-domain work shadows the new op out of optimistic
            // projection. The op itself is proven never-sent, so queue it
            // durably for the follow-up sync instead of dropping the toggle.
            return Transition(
                state: state,
                projection: nil,
                requirements: Requirements(),
                effects: [
                    .persistAtomically(previous: snapshot.state, rebuildsOnRollback: true),
                    .launchSync
                ]
            )
        }
        return try synchronized(
            state,
            Requirements(autoStartOperationIDs: [key]),
            snapshot: snapshot
        )
    }

    func planDuration(
        _ requestedMinutes: Int,
        phase: TimerPhase,
        snapshot: Snapshot
    ) throws -> Transition? {
        let minutes = min(180, max(1, requestedMinutes))
        let durationMs = Int64(minutes) * DurationValues.wireUnitMs
        guard snapshot.state.settings.durationMs(for: phase) != durationMs else { return nil }
        let occurredAt = try occurrenceDate(snapshot)
        var state = snapshot.state
        var commandIDs = Set<String>()
        var effects: [Effect] = []
        if let timer = snapshot.canonicalTimer, !isActive(timer) {
            let command = try makeCommand(
                .clear,
                timer: timer,
                elapsed: timer.elapsed(at: snapshot.localDate),
                occurredAt: occurredAt,
                snapshot: snapshot,
                state: state
            )
            state = command.state
            commandIDs.insert(command.command.id)
            effects.append(cancelAlarm(timer.id))
        }
        try state.advanceClock(at: occurredAt)
        let operationID = "duration-operation-\(try state.reserveUuidV7()[0].uuidString.lowercased())"
        discardNeverSentDurations(for: phase, in: &state)
        state.pendingDurationOperations.append(DurationOperation(
            id: operationID,
            phase: phase,
            durationMs: durationMs,
            occurredAt: occurredAt,
            hlcWallMs: state.hlcWallMs,
            hlcCounter: state.hlcCounter
        ))
        state.recordNeverSentDurationOperation(id: operationID)
        state.settings.setMinutes(minutes, for: phase)
        return try synchronized(
            state,
            Requirements(
                timerCommandIDs: commandIDs,
                durationOperationIDs: [operationID]
            ),
            snapshot: snapshot,
            afterSync: effects,
            kind: .setDuration(phase, minutes),
            category: .setDuration
        )
    }

    private func discardNeverSentDurations(for phase: TimerPhase, in state: inout PersistedTimerState) {
        let discarded = state.pendingDurationOperations.filter {
            $0.phase == phase && state.neverSentDurationOperationIDs.contains($0.id)
        }
        guard !discarded.isEmpty else { return }
        state.pendingDurationOperations.removeAll {
            $0.phase == phase && state.neverSentDurationOperationIDs.contains($0.id)
        }
        state.retireNeverSentProof(commands: [], taskOperations: [], durationOperations: discarded.map(\.id), autoStartOperations: [], selectedTaskOperations: [])
    }

    func planStart(
        _ snapshot: Snapshot,
        plannedDurationMs: Int64? = nil,
        openEnded: Bool = false
    ) throws -> Transition? {
        guard snapshot.canonicalTimer.map(isActive) != true else { return nil }
        let phase = snapshot.state.settings.selectedPhase
        let isOpenEnded = phase == .focus && openEnded
        let duration: TimeInterval
        if let plannedDurationMs {
            duration = TimeInterval(plannedDurationMs) / 1_000
        } else {
            duration = startDuration(for: phase, snapshot: snapshot)
        }
        let taskID = selectedTaskID(for: phase, snapshot: snapshot)
        let timerID = timerIDProvider()
        let command = try makeCommand(
            .start,
            timerID: timerID,
            taskID: taskID,
            phase: phase,
            duration: duration,
            elapsed: 0,
            openEnded: isOpenEnded,
            snapshot: snapshot
        )
        let alarm = timerSessionController.alarmPlan(for: .schedule(
            timerID: timerID,
            phase: phase,
            duration: duration
        ))
        return try synchronized(
            command.state,
            Requirements(timerCommandIDs: [command.command.id]),
            snapshot: snapshot,
            afterSync: [
                .setExplicitPhaseSelection(false),
                .persist,
                .alarm(alarm)
            ],
            kind: .start(plannedDurationMs: plannedDurationMs, openEnded: isOpenEnded),
            category: .timerStart
        )
    }

    func planPause(at date: Date, snapshot: Snapshot) throws -> Transition? {
        guard let timer = snapshot.canonicalTimer, timer.status == .running else { return nil }
        let command = try makeCommand(
            .pause,
            timer: timer,
            elapsed: timer.elapsed(at: date),
            occurredAt: try occurrenceDate(snapshot),
            snapshot: snapshot
        )
        return try synchronized(
            command.state,
            Requirements(timerCommandIDs: [command.command.id]),
            snapshot: snapshot,
            afterSync: [.alarm(
                timerSessionController.alarmPlan(for: .pause(timerID: timer.id))
            )],
            kind: .pause,
            category: .timerPause
        )
    }

    func planResume(at date: Date, snapshot: Snapshot) throws -> Transition? {
        guard let timer = snapshot.canonicalTimer, timer.status == .paused else { return nil }
        let command = try makeCommand(
            .resume,
            timer: timer,
            elapsed: timer.elapsed(at: date),
            occurredAt: try occurrenceDate(snapshot),
            snapshot: snapshot
        )
        let remaining = timer.remaining(at: date)
        let alarmAction: TimerSessionController.AlarmAction = timer.isOpenEnded && remaining <= 0
            ? .cancel(timerID: timer.id)
            : .resume(timerID: timer.id, phase: timer.phase, duration: max(1, remaining))
        let alarm = timerSessionController.alarmPlan(for: alarmAction)
        return try synchronized(
            command.state,
            Requirements(timerCommandIDs: [command.command.id]),
            snapshot: snapshot,
            afterSync: [.alarm(alarm)],
            kind: .resume,
            category: .timerResume
        )
    }

    func planCancel(at date: Date, snapshot: Snapshot) throws -> Transition? {
        guard let timer = snapshot.canonicalTimer, isActive(timer) else { return nil }
        let occurredAt = try occurrenceDate(snapshot)
        let elapsed = timer.elapsed(at: date)
        let cancel = try makeCommand(
            .cancel,
            timer: timer,
            elapsed: elapsed,
            occurredAt: occurredAt,
            snapshot: snapshot
        )
        let clear = try makeCommand(
            .clear,
            timer: timer,
            elapsed: elapsed,
            occurredAt: occurredAt,
            snapshot: snapshot,
            state: cancel.state
        )
        return try synchronized(
            clear.state,
            Requirements(timerCommandIDs: [cancel.command.id, clear.command.id]),
            snapshot: snapshot,
            afterSync: [cancelAlarm(timer.id)],
            kind: .cancelAndClear,
            category: .timerCancel
        )
    }

    func planClear(_ snapshot: Snapshot) throws -> Transition? {
        guard let timer = snapshot.canonicalTimer, !isActive(timer) else { return nil }
        let command = try makeCommand(
            .clear,
            timer: timer,
            elapsed: timer.elapsed(at: snapshot.localDate),
            occurredAt: try occurrenceDate(snapshot),
            snapshot: snapshot
        )
        return try synchronized(
            command.state,
            Requirements(timerCommandIDs: [command.command.id]),
            snapshot: snapshot,
            afterSync: [
                .clearCompletionAlert(timerID: timer.id),
                cancelAlarm(timer.id)
            ],
            kind: .clear,
            category: .timerClear
        )
    }
}

private extension SynchronizedWorkspaceMutationController {
    func planTask(
        _ type: TaskOperationType,
        task: FocusTask,
        snapshot: Snapshot
    ) throws -> Transition {
        var state = snapshot.state
        let occurredAt = try occurrenceDate(snapshot)
        try state.advanceClock(at: occurredAt)
        let operationID = "task-operation-\(try state.reserveUuidV7()[0].uuidString.lowercased())"
        state.mergeKnownTasks([task])
        state.pendingTaskOperations.append(TaskOperation(
            id: operationID,
            taskId: task.id.uuidString.lowercased(),
            type: type,
            title: type == .upsert ? task.title : nil,
            occurredAt: occurredAt,
            hlcWallMs: state.hlcWallMs,
            hlcCounter: state.hlcCounter
        ))
        state.recordNeverSentTaskOperation(id: operationID)
        var selectedOperationIDs = Set<String>()
        if type == .delete, snapshot.projectedSelectedTaskID == task.id {
            selectedOperationIDs.insert(try appendSelectedTaskOperation(
                nil,
                at: occurredAt,
                to: &state
            ))
        }
        let kind: WorkspaceIntentKind
        let category: WorkspaceIntentCategory
        if type == .upsert {
            kind = .upsertTask(task.title)
            category = .taskUpsert
        } else {
            kind = .deleteTask(task.id.uuidString.lowercased())
            category = .taskDelete
        }
        return try synchronized(
            state,
            Requirements(
                taskOperationIDs: [operationID],
                selectedTaskOperationIDs: selectedOperationIDs
            ),
            snapshot: snapshot,
            kind: kind,
            category: category
        )
    }

    // Rename has no local plan: Core atomically queues the replacement
    // upsert, the old-identity delete, and any selection or retarget move.
    func planRename(_ task: FocusTask, title: String, snapshot: Snapshot) throws -> Transition {
        try durableCommit(
            kind: .renameTask(taskId: task.id.uuidString.lowercased(), title: title),
            category: .taskRename,
            snapshot: snapshot,
            afterSync: []
        )
    }

    func planCommand(_ intent: CommandIntent, snapshot: Snapshot) throws -> Transition {
        let command = try makeCommand(
            intent.type,
            timerID: intent.timerID,
            taskID: intent.taskID,
            phase: intent.phase,
            duration: intent.duration,
            elapsed: intent.elapsed,
            snapshot: snapshot
        )
        let (kind, category) = commandIntentKind(command: intent)
        return try synchronized(
            command.state,
            Requirements(timerCommandIDs: [command.command.id]),
            snapshot: snapshot,
            kind: kind,
            category: category
        )
    }

    func local(_ state: PersistedTimerState, effect: Effect) -> Transition {
        Transition(
            state: state,
            projection: nil,
            requirements: Requirements(),
            effects: [effect]
        )
    }

    func occurrenceDate(_ snapshot: Snapshot) throws -> Date {
        try snapshot.state.trustedOccurrenceDate(
            for: snapshot.localDate,
            uptime: snapshot.trustedClockUptime
        )
    }

    func selectedTaskID(for phase: TimerPhase, snapshot: Snapshot) -> String? {
        guard phase == .focus, let selected = snapshot.projectedSelectedTaskID else { return nil }
        return snapshot.tasks.first(where: { $0.id == selected })?
            .id.uuidString.lowercased()
    }

    func startDuration(for phase: TimerPhase, snapshot: Snapshot) -> TimeInterval {
        let state = snapshot.state
        if phase.isBreak {
            let breakMs = timerSessionController.breakDurationMs(
                for: phase,
                state: state,
                history: snapshot.history.isEmpty ? state.history : snapshot.history
            )
            return TimeInterval(breakMs) / 1_000
        }
        let durationMs = state.effectiveDurationMs(for: phase)
        if state.isDurationDomainSuppressed() {
            _ = DurationBaseDiagnostics.log(
                category: .timerStart,
                reason: "suppressedDurationUsesCanonical",
                state: state
            )
        }
        return TimeInterval(durationMs) / 1_000
    }

    func isActive(_ timer: CanonicalTimer) -> Bool {
        timer.status == .running || timer.status == .paused
    }

    func cancelAlarm(_ timerID: String) -> Effect {
        .alarm(
            timerSessionController.alarmPlan(for: .cancel(timerID: timerID))
        )
    }
}

private extension SynchronizedWorkspaceMutationController {
    func makeCommand(
        _ type: CommandType,
        timer: CanonicalTimer,
        elapsed: TimeInterval,
        occurredAt: Date,
        snapshot: Snapshot,
        state: PersistedTimerState? = nil
    ) throws -> TimerSessionController.CommandTransition {
        try makeCommand(
            type,
            timerID: timer.id,
            taskID: nil,
            phase: timer.phase,
            duration: timer.plannedDuration,
            elapsed: elapsed,
            occurredAt: occurredAt,
            snapshot: snapshot,
            state: state
        )
    }

    func makeCommand(
        _ type: CommandType,
        timerID: String,
        taskID: String?,
        phase: TimerPhase,
        duration: TimeInterval,
        elapsed: TimeInterval,
        openEnded: Bool = false,
        snapshot: Snapshot,
        state: PersistedTimerState? = nil
    ) throws -> TimerSessionController.CommandTransition {
        try timerSessionController.makeCommand(
            .init(
                type: type,
                timerID: timerID,
                taskID: taskID,
                phase: phase,
                duration: duration,
                elapsed: elapsed,
                occurredAt: try occurrenceDate(snapshot),
                localDate: snapshot.localDate,
                openEnded: openEnded
            ),
            state: state ?? snapshot.state
        )
    }

    func makeCommand(
        _ type: CommandType,
        timerID: String,
        taskID: String?,
        phase: TimerPhase,
        duration: TimeInterval,
        elapsed: TimeInterval,
        occurredAt: Date,
        snapshot: Snapshot,
        state: PersistedTimerState? = nil
    ) throws -> TimerSessionController.CommandTransition {
        try timerSessionController.makeCommand(
            .init(
                type: type,
                timerID: timerID,
                taskID: taskID,
                phase: phase,
                duration: duration,
                elapsed: elapsed,
                occurredAt: occurredAt,
                localDate: snapshot.localDate
            ),
            state: state ?? snapshot.state
        )
    }

    func appendSelectedTaskOperation(
        _ selectedTaskID: UUID?,
        at occurredAt: Date,
        to state: inout PersistedTimerState
    ) throws -> String {
        state.captureCanonicalSelectedTaskIfNeeded()
        try state.advanceClock(at: occurredAt)
        let operationID = try state.reserveUuidV7()[0]
        state.pendingSelectedTaskOperations.append(SelectedTaskOperation(
            id: operationID,
            deviceId: state.deviceId,
            taskId: selectedTaskID?.uuidString.lowercased(),
            occurredAt: occurredAt,
            hlcWallMs: state.hlcWallMs,
            hlcCounter: state.hlcCounter
        ))
        state.recordNeverSentSelectedTaskOperation(id: operationID)
        state.selectedTaskID = selectedTaskID
        return operationID.uuidString.lowercased()
    }

    func makeRetargetCommand(
        timer: CanonicalTimer,
        taskID: UUID?,
        occurredAt: Date,
        snapshot: Snapshot,
        state: PersistedTimerState
    ) throws -> TimerSessionController.CommandTransition {
        try timerSessionController.makeCommand(
            .init(
                type: .retarget,
                timerID: timer.id,
                taskID: taskID?.uuidString.lowercased(),
                phase: .focus,
                duration: timer.plannedDuration,
                elapsed: timer.elapsed(at: snapshot.localDate),
                occurredAt: occurredAt,
                localDate: snapshot.localDate
            ),
            state: state
        )
    }
}

extension SynchronizedWorkspaceMutationController.Intent {
    /// Whether only a person's timer control issues this intent: Start,
    /// Pause, Resume, Cancel or Clear. Settings and task board edits are
    /// not timer controls.
    /// IOS27-24: the Tasks screen and the Pattern screen also issue
    /// `.selectTask` and `.selectPhase`, so the intent alone cannot tell.
    /// Their call sites name a `TimerSelectionSurface` instead.
    /// `.command` and `.commit` also carry automatic completion and
    /// automatic breaks, so Finish reports its use in `AppModel.finish(at:)`.
    var isTimerControl: Bool {
        switch self {
        case .startTimer, .startTimerWithOptions, .pauseTimer, .resumeTimer, .cancelTimer, .clearTimer:
            return true
        case .selectPhase, .skipToPhase, .selectTask, .assignFocus, .setAutoStartBreaks, .setDurationMinutes,
             .task, .renameTask, .command, .commit:
            return false
        }
    }
}

extension SynchronizedWorkspaceMutationController.Requirements {
    func areSatisfied(by output: CoreProjectionOutput) -> Bool {
        timerCommandIDs.allSatisfy {
            output.timerOutcomes[$0]?.outcome == .applied
        } && taskOperationIDs.allSatisfy {
            output.winningOperationIds.tasks.values.contains($0)
        } && durationOperationIDs.allSatisfy {
            output.winningOperationIds.durations.values.contains($0)
        } && autoStartOperationIDs.allSatisfy {
            output.winningOperationIds.autoStart == $0
        } && selectedTaskOperationIDs.allSatisfy {
            output.winningOperationIds.selectedTask == $0
        }
    }
}

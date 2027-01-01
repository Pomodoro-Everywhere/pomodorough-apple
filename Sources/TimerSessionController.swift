import Foundation
import OSLog

@MainActor
final class TimerSessionController {
    struct CommandRequest: Sendable {
        let type: CommandType
        let timerID: String
        let taskID: String?
        let phase: TimerPhase
        let duration: TimeInterval
        let elapsed: TimeInterval
        let occurredAt: Date
        let localDate: Date
        var openEnded: Bool = false
    }

    struct CommandTransition: Sendable {
        var state: PersistedTimerState
        let command: TimerCommand
    }

    struct AutomaticBreak: Sendable {
        let timerID: String
        let phase: TimerPhase
        let duration: TimeInterval
    }

    struct FinishTransition: Sendable {
        var state: PersistedTimerState
        let command: TimerCommand
        let nextPhase: TimerPhase
        let queueAutoBreak: Bool
        let occurredAt: Date
        let localDate: Date
    }

    struct AutomaticBreakTransition: Sendable {
        var state: PersistedTimerState
        let automaticBreak: AutomaticBreak
        let command: TimerCommand
    }

    struct CompletionDecision: Sendable {
        let completedAt: Date
        let selectedPhase: TimerPhase?
        let generatedBreakPhase: TimerPhase?
    }

    enum AlarmAction: Equatable, Sendable {
        case schedule(timerID: String, phase: TimerPhase, duration: TimeInterval)
        case pause(timerID: String)
        case resume(timerID: String, phase: TimerPhase, duration: TimeInterval)
        case cancel(timerID: String)
    }

    struct AlarmPlan: Equatable, Sendable {
        let actions: [AlarmAction]

        static let none = AlarmPlan(actions: [])
    }

    private let sharedCoreProvider: @MainActor () throws -> SharedCore
    private var sharedCore: SharedCore?
    private var suppressedSelectionDiagnosticCount = 0
    private let checkpointFolder = ProjectionCheckpointFolder()

    /// Delay for the single millisecond-boundary recheck in planFinish. Covers the
    /// sub-millisecond trusted/physical mapping disagreement; completion timestamps
    /// routinely land later than this through normal alarm delivery.
    private static let quantizationRetryDelay: TimeInterval = 0.010

    init(sharedCoreProvider: @escaping @MainActor () throws -> SharedCore) {
        self.sharedCoreProvider = sharedCoreProvider
    }

    var hasCachedCore: Bool { sharedCore != nil }

    /// S1 OOM relief (R56-AP01): drops the cached SharedCore reference and
    /// releases its WasmKit Store/Memory runtime after a memory warning.
    /// Next timer or projection operation lazily reloads it.
    func releaseMemoryPressure() {
        sharedCore?.releaseRuntimeForMemoryPressure()
        sharedCore = nil
    }

    func makeCommand(
        _ request: CommandRequest,
        state: PersistedTimerState
    ) throws -> CommandTransition {
        var updated = state
        let core = try loadCore()
        try updated.advanceClock(at: request.occurredAt) { input in
            try core.tickHLC(input)
        }
        if request.type == .retarget {
            try validateRetargetRequest(request, state: updated)
        }
        let sequence = try updated.reserveDeviceSequence()
        let commandID = try updated.reserveUuidV7()[0]
        let command = TimerCommand(
            id: "command-\(commandID.uuidString.lowercased())",
            deviceSequence: sequence,
            timerId: request.timerID,
            taskId: request.type == .start || request.type == .retarget ? request.taskID : nil,
            type: request.type,
            phase: request.phase,
            plannedDurationMs: Int64(request.duration * 1_000),
            occurredAt: request.occurredAt,
            hlcWallMs: updated.hlcWallMs,
            hlcCounter: updated.hlcCounter,
            observedElapsedMs: Int64(max(0, request.elapsed) * 1_000),
            openEnded: request.type == .start && request.phase == .focus && request.openEnded ? true : nil
        )
        guard command.isValid else { throw AppError.invalidLocalClock }
        updated.pendingCommands.append(command)
        updated.recordNeverSentCommand(id: command.id)
        updated.localCommandDates[command.id] = request.localDate
        if request.type == .start {
            updated.localTimerOwners[request.timerID] = updated.deviceId
        }
        return CommandTransition(state: updated, command: command)
    }

    private func validateRetargetRequest(
        _ request: CommandRequest,
        state: PersistedTimerState
    ) throws {
        guard request.phase == .focus,
              request.taskID == nil || UUID(uuidString: request.taskID!) != nil else {
            throw AppError.invalidLocalClock
        }
    }

    func prepareFinish(
        timer: CanonicalTimer,
        completionDate: Date,
        occurredAt: Date,
        localDate: Date,
        state: PersistedTimerState,
        replicationMode: ReplicationMode,
        physicalNow: Date
    ) throws -> FinishTransition {
        guard let transition = try planFinish(
            timer: timer,
            completionDate: completionDate,
            occurredAt: occurredAt,
            localDate: localDate,
            state: state,
            replicationMode: replicationMode,
            physicalNow: physicalNow,
            automatic: false,
            autoStartsBreak: state.autoStartBreaks
        ) else {
            throw SharedCoreError.invalidResponse("manual finish was ineligible")
        }
        return transition
    }

    func planFinish(
        timer: CanonicalTimer,
        completionDate: Date,
        occurredAt: Date,
        localDate: Date,
        state: PersistedTimerState,
        replicationMode: ReplicationMode,
        physicalNow: Date,
        automatic: Bool,
        autoStartsBreak: Bool,
        quantizationCompensated: Bool = false
    ) throws -> FinishTransition? {
        let requestPlan = try finishRequestPlan(
            timer: timer,
            completionDate: completionDate,
            state: state,
            replicationMode: replicationMode,
            physicalNow: physicalNow,
            automatic: automatic,
            autoStartsBreak: autoStartsBreak
        )
        guard requestPlan.commandEligible else {
            return try retryFinishAcrossMillisecondBoundary(
                timer: timer,
                completionDate: completionDate,
                occurredAt: occurredAt,
                localDate: localDate,
                state: state,
                replicationMode: replicationMode,
                physicalNow: physicalNow,
                automatic: automatic,
                autoStartsBreak: autoStartsBreak,
                quantizationCompensated: quantizationCompensated
            )
        }
        return try buildFinishTransition(
            timer: timer,
            completionDate: completionDate,
            occurredAt: occurredAt,
            localDate: localDate,
            state: state,
            replicationMode: replicationMode,
            physicalNow: physicalNow,
            requestPlan: requestPlan,
            autoStartsBreak: autoStartsBreak
        )
    }

    private func buildFinishTransition(
        timer: CanonicalTimer,
        completionDate: Date,
        occurredAt: Date,
        localDate: Date,
        state: PersistedTimerState,
        replicationMode: ReplicationMode,
        physicalNow: Date,
        requestPlan: CoreCompletionPlanOutput,
        autoStartsBreak: Bool
    ) throws -> FinishTransition? {
        let commandTransition = try makeFinishCommand(
            timer: timer,
            completionDate: completionDate,
            occurredAt: occurredAt,
            localDate: localDate,
            state: state
        )
        return try finishTransition(
            commandTransition,
            timer: timer,
            completionDate: completionDate,
            requestPlan: requestPlan,
            autoStartsBreak: autoStartsBreak,
            replicationMode: replicationMode,
            physicalNow: physicalNow
        )
    }

    private func makeFinishCommand(
        timer: CanonicalTimer,
        completionDate: Date,
        occurredAt: Date,
        localDate: Date,
        state: PersistedTimerState
    ) throws -> CommandTransition {
        try makeCommand(
            CommandRequest(
                type: .finish,
                timerID: timer.id,
                taskID: nil,
                phase: timer.phase,
                duration: timer.plannedDuration,
                elapsed: timer.elapsed(at: completionDate),
                occurredAt: occurredAt,
                localDate: localDate
            ),
            state: state
        )
    }

    private func retryFinishAcrossMillisecondBoundary(
        timer: CanonicalTimer,
        completionDate: Date,
        occurredAt: Date,
        localDate: Date,
        state: PersistedTimerState,
        replicationMode: ReplicationMode,
        physicalNow: Date,
        automatic: Bool,
        autoStartsBreak: Bool,
        quantizationCompensated: Bool
    ) throws -> FinishTransition? {
        // The Swift-side session anchor and the pending START command's occurred
        // date pass through different trusted/physical clock mappings whose
        // sub-microsecond disagreement can straddle a millisecond boundary. Core
        // truncates both sides to whole milliseconds, so an exactly-complete
        // session can read one millisecond short in core time. Retry once a few
        // milliseconds later, only when Swift already measures the session as
        // complete; anything else stays fail-closed.
        guard !quantizationCompensated,
              timer.elapsed(at: completionDate) >= timer.elapsedLimit else { return nil }
        return try planFinish(
            timer: timer,
            completionDate: completionDate.addingTimeInterval(Self.quantizationRetryDelay),
            occurredAt: occurredAt,
            localDate: localDate,
            state: state,
            replicationMode: replicationMode,
            physicalNow: physicalNow,
            automatic: automatic,
            autoStartsBreak: autoStartsBreak,
            quantizationCompensated: true
        )
    }

    func breakDurationMs(
        for phase: TimerPhase,
        state: PersistedTimerState,
        history: [HistoryItem]
    ) -> Int64 {
        let fallback = state.effectiveDurationMs(for: phase)
        guard phase.isBreak else { return fallback }
        let durations = DurationValues(
            focus: state.effectiveDurationMs(for: .focus),
            shortBreak: state.effectiveDurationMs(for: .shortBreak),
            longBreak: state.effectiveDurationMs(for: .longBreak)
        )
        do {
            return try loadCore().breakLength(CoreBreakLengthInput(
                breakPhase: phase,
                durationsMs: durations,
                history: history
            )).durationMs
        } catch {
            Logger(subsystem: "me.egigoka.pomodorough", category: "TimerSession")
                .error("breakLength failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            return fallback
        }
    }

    func makeAutomaticBreak(
        phase: TimerPhase,
        state: PersistedTimerState,
        history: [HistoryItem] = []
    ) -> AutomaticBreak {
        let durationMs = breakDurationMs(for: phase, state: state, history: history)
        return AutomaticBreak(
            timerID: "timer-\(UUID().uuidString.lowercased())",
            phase: phase,
            duration: TimeInterval(durationMs) / 1_000
        )
    }

    func prepareCentralizedAutomaticBreak(
        _ automaticBreak: AutomaticBreak,
        after focusTimer: CanonicalTimer,
        finish: FinishTransition
    ) throws -> AutomaticBreakTransition {
        let start = try makeCommand(
            CommandRequest(
                type: .start,
                timerID: automaticBreak.timerID,
                taskID: nil,
                phase: automaticBreak.phase,
                duration: automaticBreak.duration,
                elapsed: 0,
                occurredAt: finish.occurredAt,
                localDate: finish.localDate
            ),
            state: finish.state
        )
        var updated = start.state
        updated.provisionalBreaks.append(ProvisionalBreak(
            focusTimerId: focusTimer.id,
            finishCommandId: finish.command.id,
            breakTimerId: automaticBreak.timerID,
            startCommandId: start.command.id
        ))
        return AutomaticBreakTransition(
            state: updated,
            automaticBreak: automaticBreak,
            command: start.command
        )
    }

    func prepareIrohAutomaticBreak(
        completedAt: Date,
        nextPhase: TimerPhase,
        occurredAt: Date,
        localDate: Date,
        state: PersistedTimerState,
        history: [HistoryItem]? = nil
    ) throws -> AutomaticBreakTransition? {
        guard occurredAt >= completedAt else { return nil }
        let automaticBreak = makeAutomaticBreak(
            phase: nextPhase,
            state: state,
            history: history ?? state.history
        )
        let start = try makeCommand(
            CommandRequest(
                type: .start,
                timerID: automaticBreak.timerID,
                taskID: nil,
                phase: automaticBreak.phase,
                duration: automaticBreak.duration,
                elapsed: 0,
                occurredAt: occurredAt,
                localDate: localDate
            ),
            state: state
        )
        return AutomaticBreakTransition(
            state: start.state,
            automaticBreak: automaticBreak,
            command: start.command
        )
    }

    func completionDecision(
        for timer: CanonicalTimer,
        at date: Date,
        state: PersistedTimerState,
        replicationMode: ReplicationMode,
        physicalNow: Date,
        autoStartsBreak: Bool
    ) throws -> CompletionDecision? {
        let output = try project(
            state,
            now: date,
            replicationMode: replicationMode,
            physicalNow: physicalNow
        )
        let reference = output.canonicalTimer?.anchorAt ?? date
        let bounds = try completionDayBounds(for: reference)
        let plan = try loadCore().completionPlan(.expiry(.init(
            beforeTimer: try state.physicalCanonicalTimer(timer),
            projectedTimer: output.canonicalTimer,
            history: output.history,
            selectedPhase: state.settings.selectedPhase,
            autoStartBreaks: autoStartsBreak,
            localDeviceId: state.deviceId,
            ownership: completionOwnership(for: timer, state: state),
            dayStart: bounds.start,
            dayEnd: bounds.end
        )))
        guard plan.expired, let completed = output.canonicalTimer else { return nil }
        return CompletionDecision(
            completedAt: completed.anchorAt,
            selectedPhase: plan.selectedPhase,
            generatedBreakPhase: plan.generatedBreakPhase
        )
    }
}

extension TimerSessionController {
    func project(
        _ state: PersistedTimerState,
        base override: CoreProjectionBase? = nil,
        now projectionDate: Date? = nil,
        replicationMode: ReplicationMode,
        physicalNow: Date
    ) throws -> CoreProjectionOutput {
        let core = try loadCore()
        let base = try projectionBase(for: state, override: override)
        // safeProjection* mirrors Core reconcile delivery::Policy::projectable
        // (all pending neverSent + clocks after canonical head, else empty).
        // Reconcile output.timer/history already use Core projectionPending;
        // this local path reuses the same rule for display projection.
        let safeCommands = state.safeProjectionCommands()
        let projectedCommands = state.localProjection(of: safeCommands)
        let pending = projectionPending(for: state, commands: projectedCommands)
        reportSuppressedSelection(state: state, pending: pending)
        let replayDate = projectionReplayDate(
            explicitDate: projectionDate,
            base: base,
            pending: pending,
            replicationMode: replicationMode,
            physicalNow: physicalNow
        )
        let result = try applyCoreProjection(
            core: core,
            state: state,
            base: base,
            pending: pending,
            replayDate: replayDate,
            hasOverride: override != nil,
            replicationMode: replicationMode
        )
        return restoreTerminalCanonicalTimer(
            in: result.output,
            from: state,
            projectedCommands: projectedCommands,
            foldedCommandIDs: result.foldedCommandIDs
        )
    }

    @discardableResult
    func foldCheckpointIfNeeded(
        in state: inout PersistedTimerState,
        replicationMode: ReplicationMode,
        physicalNow: Date
    ) -> Bool {
        guard PersistedProjectionCheckpoint.isEligible(
            state: state,
            replicationMode: replicationMode
        ) else {
            if state.projectionCheckpoint != nil {
                state.projectionCheckpoint = nil
                checkpointFolder.resetBackoff()
            }
            return false
        }
        do {
            let core = try loadCore()
            let base = try projectionBase(for: state, override: nil)
            let projectedCommands = state.localProjection(of: state.safeProjectionCommands())
            let pending = projectionPending(for: state, commands: projectedCommands)
            let replayDate = projectionReplayDate(
                explicitDate: nil,
                base: base,
                pending: pending,
                replicationMode: replicationMode,
                physicalNow: physicalNow
            )
            return try checkpointFolder.foldStep(
                base: base,
                pending: pending,
                now: replayDate,
                checkpoint: &state.projectionCheckpoint,
                using: core
            )
        } catch {
            state.projectionCheckpoint = nil
            checkpointFolder.resetBackoff()
            Logger(subsystem: "me.egigoka.pomodorough", category: "TimerSession")
                .notice("Projection checkpoint fold failed; retained full queue")
            SentryCapture.captureOnce(
                key: "projection-checkpoint-fold",
                error: ProjectionCheckpointError.foldFailed
            )
            return false
        }
    }

    func alarmPlan(for action: AlarmAction) -> AlarmPlan {
        AlarmPlan(actions: [action])
    }

    func automaticBreakAlarmPlan(
        _ automaticBreak: AutomaticBreak,
        replacing timerID: String,
        cancelsPreviousAlarm: Bool
    ) -> AlarmPlan {
        var actions: [AlarmAction] = []
        if cancelsPreviousAlarm { actions.append(.cancel(timerID: timerID)) }
        actions.append(.schedule(
            timerID: automaticBreak.timerID,
            phase: automaticBreak.phase,
            duration: automaticBreak.duration
        ))
        return AlarmPlan(actions: actions)
    }

    func alarmPlan(
        from previousTimer: CanonicalTimer?,
        to currentTimer: CanonicalTimer?,
        at date: Date,
        ownsCurrentTimer: Bool
    ) -> AlarmPlan {
        let scheduleAction = Self.scheduleAlarmAction(for: currentTimer, at: date, ownsCurrentTimer: ownsCurrentTimer)
        guard let previousTimer,
              previousTimer.status == .running || previousTimer.status == .paused else {
            return scheduleAction.map { AlarmPlan(actions: [$0]) } ?? .none
        }
        guard let currentTimer,
              currentTimer.id == previousTimer.id,
              currentTimer.status == .running || currentTimer.status == .paused else {
            var actions: [AlarmAction] = [.cancel(timerID: previousTimer.id)]
            if let scheduleAction { actions.append(scheduleAction) }
            return AlarmPlan(actions: actions)
        }
        guard currentTimer.status != previousTimer.status
                || currentTimer.phase != previousTimer.phase
                || currentTimer.plannedDurationMs != previousTimer.plannedDurationMs
                || currentTimer.elapsedAtAnchorMs != previousTimer.elapsedAtAnchorMs
                || currentTimer.anchorAt != previousTimer.anchorAt else { return .none }
        var actions: [AlarmAction] = [.cancel(timerID: previousTimer.id)]
        if let scheduleAction { actions.append(scheduleAction) }
        return AlarmPlan(actions: actions)
    }

    private static func scheduleAlarmAction(
        for timer: CanonicalTimer?,
        at date: Date,
        ownsCurrentTimer: Bool
    ) -> AlarmAction? {
        guard let timer, timer.status == .running, ownsCurrentTimer else { return nil }
        let remaining = timer.remaining(at: date)
        if timer.isOpenEnded && remaining <= 0 { return nil }
        return .schedule(
            timerID: timer.id,
            phase: timer.phase,
            duration: max(1, remaining)
        )
    }
}

extension TimerSessionController {
    nonisolated static func nextPhaseGeneration(after generation: Int64) -> Int64 {
        generation == .max ? 0 : generation + 1
    }

    nonisolated static func derivedNextPhase(
        from history: [HistoryItem],
        on referenceDate: Date,
        calendar: Calendar = .current,
        coreProvider: (@Sendable () throws -> SharedCore)? = nil
    ) -> TimerPhase? {
        guard let latestCompletion = history
            .filter({ $0.status == CanonicalTimer.Status.completed.rawValue })
            .max(by: {
                let lhsDate = $0.completedAt ?? $0.endedAt ?? .distantPast
                let rhsDate = $1.completedAt ?? $1.endedAt ?? .distantPast
                if lhsDate != rhsDate { return lhsDate < rhsDate }
                return $0.timerId < $1.timerId
            }) else { return nil }
        guard let completionDate = latestCompletion.completedAt ?? latestCompletion.endedAt,
              calendar.isDate(completionDate, inSameDayAs: referenceDate) else { return nil }
        do {
            let core = try coreProvider?() ?? SharedCore.bundled()
            return try selectedPhase(
                after: latestCompletion,
                in: history,
                at: completionDate,
                calendar: calendar,
                core: core
            )
        } catch {
            Logger(subsystem: "me.egigoka.pomodorough", category: "TimerSession").error("derivedNextPhase failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.captureOnce(key: "derived-phase-core", error: error)
            return nil
        }
    }

    static func displayCompletedFocusCount(
        in history: [HistoryItem],
        on date: Date,
        calendar: Calendar = .current
    ) -> Int {
        history.count {
            $0.status == CanonicalTimer.Status.completed.rawValue
                && $0.phase == .focus
                && ($0.completedAt ?? $0.endedAt).map {
                    calendar.isDate($0, inSameDayAs: date)
                } == true
        }
    }

    func phaseAfterFocus(
        history: [HistoryItem],
        on referenceDate: Date,
        calendar: Calendar = .current,
        includingUpcomingFocus: Bool = false
    ) throws -> TimerPhase {
        let source = HistoryItem(
            id: "completion-display",
            timerId: "timer-completion-display",
            commandId: "command-completion-display",
            taskId: nil,
            phase: .focus,
            status: CanonicalTimer.Status.completed.rawValue,
            plannedDurationMs: 60_000,
            completedAt: referenceDate,
            endedAt: referenceDate
        )
        return try Self.selectedPhase(
            after: source,
            // finishApplied counts the just-completed focus in its history.
            in: includingUpcomingFocus ? history + [source] : history,
            at: referenceDate,
            calendar: calendar,
            core: loadCore()
        )
    }

    private nonisolated static func selectedPhase(
        after source: HistoryItem,
        in history: [HistoryItem],
        at date: Date,
        calendar: Calendar,
        core: SharedCore
    ) throws -> TimerPhase {
        guard let bounds = calendar.dateInterval(of: .day, for: date) else {
            throw SharedCoreError.invalidInput("completion date has no calendar day")
        }
        let output = try core.completionPlan(.finishApplied(.init(
            source: .init(
                commandId: source.commandId ?? "completion-\(source.timerId)",
                timerId: source.timerId,
                phase: source.phase,
                occurredAt: source.date ?? date
            ),
            history: history,
            autoStartBreaks: false,
            localDeviceId: "completion-policy-facade",
            ownership: nil,
            dayStart: bounds.start,
            dayEnd: bounds.end
        )))
        guard let phase = output.selectedPhase else {
            throw SharedCoreError.invalidResponse("completion phase is missing")
        }
        return phase
    }
}

private extension TimerSessionController {
    private func finishRequestPlan(
        timer: CanonicalTimer,
        completionDate: Date,
        state: PersistedTimerState,
        replicationMode: ReplicationMode,
        physicalNow: Date,
        automatic: Bool,
        autoStartsBreak: Bool
    ) throws -> CoreCompletionPlanOutput {
        let projected = try project(
            state,
            now: completionDate,
            replicationMode: replicationMode,
            physicalNow: physicalNow
        )
        return try loadCore().completionPlan(.commandRequest(.init(
            commandType: .finish,
            requestedTimer: try state.physicalCanonicalTimer(timer),
            projectedTimer: projected.canonicalTimer,
            automatic: automatic,
            generateAutoBreak: true,
            autoStartBreaks: autoStartsBreak,
            localDeviceId: state.deviceId,
            ownership: completionOwnership(for: timer, state: state)
        )))
    }

    private func finishTransition(
        _ commandTransition: CommandTransition,
        timer: CanonicalTimer,
        completionDate: Date,
        requestPlan: CoreCompletionPlanOutput,
        autoStartsBreak: Bool,
        replicationMode: ReplicationMode,
        physicalNow: Date
    ) throws -> FinishTransition {
        var updated = commandTransition.state
        let projected = try project(
            updated,
            now: completionDate,
            replicationMode: replicationMode,
            physicalNow: physicalNow
        )
        let completion = try finishAppliedPlan(
            timer: timer,
            command: commandTransition.command,
            projection: projected,
            state: updated,
            completionDate: completionDate,
            autoStartsBreak: autoStartsBreak
        )
        guard completion.queueAutoBreak == requestPlan.reserveGeneratedBreak,
              let nextPhase = completion.selectedPhase else {
            throw SharedCoreError.invalidResponse("Shared Core completion plans contradict")
        }
        recordPhaseAdvance(
            to: nextPhase,
            afterFinishing: timer,
            commandID: commandTransition.command.id,
            replicationMode: replicationMode,
            in: &updated
        )
        return FinishTransition(
            state: updated,
            command: commandTransition.command,
            nextPhase: nextPhase,
            queueAutoBreak: completion.queueAutoBreak,
            occurredAt: commandTransition.command.occurredAt,
            localDate: updated.localCommandDates[commandTransition.command.id] ?? completionDate
        )
    }

    private func finishAppliedPlan(
        timer: CanonicalTimer,
        command: TimerCommand,
        projection: CoreProjectionOutput,
        state: PersistedTimerState,
        completionDate: Date,
        autoStartsBreak: Bool
    ) throws -> CoreCompletionPlanOutput {
        let sourceDate = projection.history.first {
            $0.timerId == timer.id && $0.commandId == command.id
        }.flatMap(\.date) ?? completionDate
        let bounds = try completionDayBounds(for: sourceDate)
        return try loadCore().completionPlan(.finishApplied(.init(
            source: .init(
                commandId: command.id,
                timerId: timer.id,
                phase: timer.phase,
                occurredAt: sourceDate
            ),
            history: projection.history,
            autoStartBreaks: autoStartsBreak,
            localDeviceId: state.deviceId,
            ownership: completionOwnership(for: timer, state: state),
            dayStart: bounds.start,
            dayEnd: bounds.end
        )))
    }

    private func completionOwnership(
        for timer: CanonicalTimer,
        state: PersistedTimerState
    ) -> CoreCompletionOwnership? {
        guard let owner = state.localTimerOwners[timer.id] ?? timer.startedByDeviceId else {
            return nil
        }
        return CoreCompletionOwnership(timerId: timer.id, ownerDeviceId: owner)
    }

    private func completionDayBounds(for date: Date) throws -> DateInterval {
        guard let bounds = Calendar.current.dateInterval(of: .day, for: date) else {
            throw SharedCoreError.invalidInput("completion date has no calendar day")
        }
        return bounds
    }

    private func recordPhaseAdvance(
        to nextPhase: TimerPhase,
        afterFinishing timer: CanonicalTimer,
        commandID: String,
        replicationMode: ReplicationMode,
        in state: inout PersistedTimerState
    ) {
        let previousPhase = state.settings.selectedPhase
        guard !state.hasExplicitPhaseSelection else { return }
        state.selectedPhaseGeneration = state.selectedPhaseGeneration == .max
            ? 0
            : state.selectedPhaseGeneration + 1
        state.settings.selectedPhase = nextPhase
        guard replicationMode == .centralized else { return }
        state.provisionalPhaseAdvances.append(ProvisionalPhaseAdvance(
            sourceTimerId: timer.id,
            finishCommandId: commandID,
            previousPhase: previousPhase,
            advancedPhase: nextPhase,
            generation: state.selectedPhaseGeneration
        ))
    }

    private func loadCore() throws -> SharedCore {
        if let sharedCore { return sharedCore }
        let core = try sharedCoreProvider()
        sharedCore = core
        return core
    }

    private func projectionBase(
        for state: PersistedTimerState,
        override: CoreProjectionBase?
    ) throws -> CoreProjectionBase {
        if let override { return override }
        // The base timer is in the physical clock, but history rows keep
        // trusted (server) time. Core 0.56 pairs a terminal timer with its row
        // only when anchorAt equals the row's end exactly
        // (`workspace::validate_pair`), so any nonzero trusted-clock offset
        // would fail a valid pair with "canonical timer overlaps timer
        // history". The paired timer is dropped here, as before Core 0.56, and
        // restoreTerminalCanonicalTimer publishes it again after projection.
        // This also covers legacy pairs without lastIntent. Projecting the
        // pair in one clock is a backlog follow-up.
        let physicalTimer = try state.physicalCanonicalTimer(state.canonicalTimer)
        let isPaired = physicalTimer.map { timer in
            state.history.contains { $0.timerId == timer.id }
        } ?? false
        return CoreProjectionBase(
            canonicalTimer: isPaired ? nil : physicalTimer,
            history: state.history,
            tasks: state.tasks,
            durationsMs: state.canonicalDurations(),
            autoStartBreaks: state.autoStartBreaks,
            selectedTaskId: materializedSelectedTaskID(in: state)
        )
    }

    /// Core rejects a base selection absent from base tasks. Pending task
    /// upserts have not materialized into state.tasks yet, so project the
    /// materialized selection only; pending selection operations still
    /// converge through the pending queues.
    private func materializedSelectedTaskID(in state: PersistedTimerState) -> String? {
        guard let selected = state.canonicalSelectedTaskID,
              state.tasks.contains(where: { $0.id == selected }) else { return nil }
        return selected.uuidString.lowercased()
    }

    private func reportSuppressedSelection(state: PersistedTimerState, pending: CoreProjectionPending) {
        guard !state.pendingSelectedTaskOperations.isEmpty,
              pending.selectedTaskOperations.isEmpty,
              suppressedSelectionDiagnosticCount < 3 else { return }
        suppressedSelectionDiagnosticCount += 1
        let diagnostic = SuppressedSelectionDiagnostics(state: state)
        Logger(subsystem: "me.egigoka.pomodorough", category: "SelectedTaskBase")
            .notice("\(diagnostic.publicMessage, privacy: .public)")
    }

    private func projectionPending(
        for state: PersistedTimerState,
        commands: [TimerCommand]
    ) -> CoreProjectionPending {
        CoreProjectionPending(
            commands: commands.map { CoreTimerCommand($0, deviceId: state.deviceId) },
            taskOperations: state.safeProjectionTaskOperations().map {
                CoreTaskOperation($0, deviceId: state.deviceId)
            },
            durationOperations: state.safeProjectionDurationOperations().map {
                CoreDurationOperation($0, deviceId: state.deviceId)
            },
            autoStartOperations: state.safeProjectionAutoStartOperations().map(CoreAutoStartOperation.init),
            selectedTaskOperations: state.safeProjectionSelectedTaskOperations().map(CoreSelectedTaskOperation.init)
        )
    }

    private func projectionReplayDate(
        explicitDate: Date?,
        base: CoreProjectionBase,
        pending: CoreProjectionPending,
        replicationMode: ReplicationMode,
        physicalNow: Date
    ) -> Date {
        if let explicitDate { return explicitDate }
        if replicationMode == .iroh { return physicalNow }
        let lastCommand = pending.commands.max { lhs, rhs in
            if lhs.hlcWallMs != rhs.hlcWallMs { return lhs.hlcWallMs < rhs.hlcWallMs }
            if lhs.hlcCounter != rhs.hlcCounter { return lhs.hlcCounter < rhs.hlcCounter }
            if lhs.deviceId != rhs.deviceId {
                return lhs.deviceId.utf8.lexicographicallyPrecedes(rhs.deviceId.utf8)
            }
            return lhs.id.utf8.lexicographicallyPrecedes(rhs.id.utf8)
        }
        return lastCommand?.occurredAt
            ?? base.canonicalTimer?.anchorAt
            ?? Date(timeIntervalSince1970: 0)
    }

    private func applyCoreProjection(
        core: SharedCore,
        state: PersistedTimerState,
        base: CoreProjectionBase,
        pending: CoreProjectionPending,
        replayDate: Date,
        hasOverride: Bool,
        replicationMode: ReplicationMode
    ) throws -> (output: CoreProjectionOutput, foldedCommandIDs: Set<String>) {
        if !hasOverride,
           PersistedProjectionCheckpoint.isEligible(state: state, replicationMode: replicationMode),
           let checkpoint = state.projectionCheckpoint,
           let reduced = checkpoint.reduce(current: base, pending: pending) {
            do {
                let output = try core.applyProjectionDelta(CoreProjectionInput(
                    base: reduced.base,
                    pending: reduced.pending,
                    now: replayDate
                ))
                return (output, reduced.foldedCommandIDs)
            } catch is SharedCoreError {
                let full = try core.applyProjection(CoreProjectionInput(
                    base: base,
                    pending: pending,
                    now: replayDate
                ))
                Logger(subsystem: "me.egigoka.pomodorough", category: "TimerSession")
                    .notice("Projection checkpoint rejected by Core; replayed full queue")
                SentryCapture.captureOnce(
                    key: "projection-checkpoint-fallback",
                    error: ProjectionCheckpointError.staleCheckpoint
                )
                return (full, [])
            }
        }
        let input = CoreProjectionInput(
            base: base,
            pending: pending,
            now: replayDate
        )
        let full = !hasOverride && !base.history.isEmpty
            ? try core.applyProjectionDelta(input)
            : try core.applyProjection(input)
        return (full, [])
    }

    private func restoreTerminalCanonicalTimer(
        in output: CoreProjectionOutput,
        from state: PersistedTimerState,
        projectedCommands: [TimerCommand],
        foldedCommandIDs: Set<String> = []
    ) -> CoreProjectionOutput {
        guard output.canonicalTimer == nil else { return output }
        guard let terminal = terminalCanonicalTimer(
            in: output,
            from: state,
            projectedCommands: projectedCommands,
            foldedCommandIDs: foldedCommandIDs
        ) else { return output }
        return CoreProjectionOutput(
            canonicalTimer: terminal,
            history: output.history,
            tasks: output.tasks,
            durationsMs: output.durationsMs,
            autoStartBreaks: output.autoStartBreaks,
            selectedTaskId: output.selectedTaskId,
            timerOutcomes: output.timerOutcomes,
            winningOperationIds: output.winningOperationIds
        )
    }

    private func terminalCanonicalTimer(
        in output: CoreProjectionOutput,
        from state: PersistedTimerState,
        projectedCommands: [TimerCommand],
        foldedCommandIDs: Set<String>
    ) -> CanonicalTimer? {
        let historyTimerIDs = Set(output.history.map(\.timerId))
        let prior = (try? state.physicalCanonicalTimer(state.canonicalTimer))
            ?? state.canonicalTimer
        if let prior,
           prior.status != .running,
           prior.status != .paused,
           historyTimerIDs.contains(prior.id),
           projectedCommands.last(where: { $0.timerId == prior.id })?.type != .clear {
            return prior
        }
        var seenTimerIDs: Set<String> = []
        var clearedTimerIDs: Set<String> = []
        var matchedCommand: TimerCommand?
        for candidate in projectedCommands.reversed() {
            if seenTimerIDs.insert(candidate.timerId).inserted, candidate.type == .clear {
                clearedTimerIDs.insert(candidate.timerId)
            }
            guard candidate.type == .finish || candidate.type == .cancel,
                  !clearedTimerIDs.contains(candidate.timerId),
                  historyTimerIDs.contains(candidate.timerId) else { continue }
            let applied = foldedCommandIDs.contains(candidate.id)
                ? output.history.contains { $0.timerId == candidate.timerId && $0.commandId == candidate.id }
                : output.timerOutcomes[candidate.id]?.outcome == .applied
            if applied {
                matchedCommand = candidate
                break
            }
        }
        guard let command = matchedCommand else { return nil }
        return terminalTimer(from: command, history: output.history, prior: prior, deviceID: state.deviceId)
    }

    /// Takes the counted time from the history row Core projected for the
    /// command. Core keeps the time stored at a pause when a paused timer is
    /// finished, so the client never derives it from the command. Without
    /// that row there is no terminal timer to show.
    private func terminalTimer(
        from command: TimerCommand,
        history: [HistoryItem],
        prior: CanonicalTimer?,
        deviceID: String
    ) -> CanonicalTimer? {
        guard let row = history.first(where: {
            $0.timerId == command.timerId && $0.commandId == command.id
        }), let elapsed = row.elapsedMs else { return nil }
        return CanonicalTimer(
            id: command.timerId,
            taskId: command.taskId,
            phase: command.phase,
            status: command.type == .finish ? .completed : .cancelled,
            plannedDurationMs: command.plannedDurationMs,
            elapsedAtAnchorMs: elapsed,
            anchorAt: command.occurredAt,
            startedByDeviceId: prior?.startedByDeviceId,
            lastIntent: TimerIntent(
                type: command.type,
                commandId: command.id,
                occurredAt: command.occurredAt,
                deviceId: deviceID
            ),
            openEnded: row.openEnded,
            startedAt: row.startedAt,
            startEstimated: row.startEstimated
        )
    }
}

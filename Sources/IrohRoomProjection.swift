import Foundation

enum IrohRoomProjection {
    // Internal, not private, so tests can build the input of `roomState`.
    struct ProjectionOperations {
        var knownTasks: [UUID: FocusTask]
        var commands: [CoreTimerCommand] = []
        var taskOperations: [CoreTaskOperation] = []
        var durationOperations: [CoreDurationOperation] = []
        var autoStartOperations: [CoreAutoStartOperation] = []
        var selectedTaskOperations: [CoreSelectedTaskOperation] = []
        var nativeCommands: [String: TimerCommand] = [:]
        var deviceByCommand: [String: String] = [:]
        var timerStarters: [String: String] = [:]

        init(genesis: IrohGenesis) throws {
            knownTasks = try IrohRoomProjection.knownTasksByID(genesis.tasks)
        }

        mutating func ingest(_ record: IrohOperationRecord) throws {
            switch record.payload {
            case .genesis:
                throw IrohProtocolError.invalidMessage("room contains an extra genesis record")
            case .timer(let command):
                commands.append(CoreTimerCommand(command, deviceId: record.deviceId))
                nativeCommands[command.id] = command
                deviceByCommand[command.id] = record.deviceId
                if command.type == .start { timerStarters[command.timerId] = record.deviceId }
            case .task(let operation):
                taskOperations.append(CoreTaskOperation(operation, deviceId: record.deviceId))
                if operation.type == .upsert,
                   let title = operation.title,
                   let task = FocusTask(title: title) {
                    knownTasks[task.id] = task
                }
            case .duration(let operation):
                durationOperations.append(CoreDurationOperation(operation, deviceId: record.deviceId))
            case .autoStart(let operation):
                autoStartOperations.append(CoreAutoStartOperation(operation, deviceId: record.deviceId))
            case .selectedTask(let operation):
                selectedTaskOperations.append(CoreSelectedTaskOperation(operation, deviceId: record.deviceId))
            case .taskPlan:
                break
            }
        }

        var pending: CoreProjectionPending {
            CoreProjectionPending(
                commands: commands,
                taskOperations: taskOperations,
                durationOperations: durationOperations,
                autoStartOperations: autoStartOperations,
                selectedTaskOperations: selectedTaskOperations
            )
        }
    }

    static func project(
        _ workspace: IrohRoomWorkspace,
        at projectionDate: Date = .now,
        sharedCoreProvider: () throws -> SharedCore = { try SharedCore.bundled() }
    ) throws -> PersistedTimerState {
        guard workspace.conflict == nil,
              let genesis = workspace.genesis,
              genesis.isValid else {
            throw IrohProtocolError.invalidMessage("room genesis is missing or invalid")
        }
        let operations = workspace.records.map(\.record).filter { $0.domain != .genesis }.sorted(by: precedes)
        var collected = try ProjectionOperations(genesis: genesis)
        for record in operations { try collected.ingest(record) }
        let output = try applySharedProjection(
            genesis,
            pending: collected.pending,
            at: projectionDate,
            sharedCoreProvider: sharedCoreProvider
        )
        return try roomState(
            workspace,
            genesis: genesis,
            operations: operations,
            collected: collected,
            output: output
        )
    }

    /// Builds the room state from one SharedCore projection output. The task
    /// list keeps SharedCore's task list order; the client does not sort it.
    /// Internal so tests can pass an output in an order no local rule produces.
    static func roomState(
        _ workspace: IrohRoomWorkspace,
        genesis: IrohGenesis,
        operations: [IrohOperationRecord],
        collected: ProjectionOperations,
        output: CoreProjectionOutput
    ) throws -> PersistedTimerState {
        var timer = restoreIntentDevice(output.canonicalTimer, devices: collected.deviceByCommand)
        var history = output.history
        timer = restoreTerminalTimer(
            timer,
            history: history,
            output: output,
            genesis: genesis,
            operations: collected
        )
        history.sort(by: historyPrecedes)
        var projected = projectedState(
            workspace,
            genesis: genesis,
            operations: operations,
            collected: collected,
            output: output,
            timer: timer,
            history: history,
            tasks: output.tasks
        )
        if let migration = projected.irohLegacyTaskMigration {
            try migration.validate(in: workspace)
            try migration.restoreMetadata(to: &projected)
        }
        return projected
    }

    private static func applySharedProjection(
        _ genesis: IrohGenesis,
        pending: CoreProjectionPending,
        at projectionDate: Date,
        sharedCoreProvider: () throws -> SharedCore
    ) throws -> CoreProjectionOutput {
        do {
            let input = CoreProjectionInput(
                base: CoreProjectionBase(
                    canonicalTimer: genesis.canonicalTimer,
                    history: genesis.history,
                    tasks: genesis.tasks,
                    durationsMs: genesis.durationsMs,
                    autoStartBreaks: genesis.autoStartBreaks,
                    selectedTaskId: genesis.selectedTaskId
                ),
                pending: pending,
                now: projectionDate
            )
            let core = try sharedCoreProvider()
            return genesis.history.isEmpty
                ? try core.applyProjection(input)
                : try core.applyProjectionDelta(input)
        } catch let error as SharedCoreError {
            throw error
        } catch {
            throw IrohProtocolError.invalidMessage(
                "shared-core room projection failed: \(error.localizedDescription)"
            )
        }
    }

    private static func restoreIntentDevice(
        _ timer: CanonicalTimer?,
        devices: [String: String]
    ) -> CanonicalTimer? {
        timer.map { timer in
            guard let intent = timer.lastIntent, let deviceID = devices[intent.commandId] else {
                return timer
            }
            return CanonicalTimer(
                id: timer.id,
                taskId: timer.taskId,
                phase: timer.phase,
                status: timer.status,
                plannedDurationMs: timer.plannedDurationMs,
                elapsedAtAnchorMs: timer.elapsedAtAnchorMs,
                anchorAt: timer.anchorAt,
                startedByDeviceId: timer.startedByDeviceId,
                lastIntent: TimerIntent(
                    type: intent.type,
                    commandId: intent.commandId,
                    occurredAt: intent.occurredAt,
                    deviceId: deviceID
                ),
                openEnded: timer.openEnded,
                startedAt: timer.startedAt,
                startEstimated: timer.startEstimated
            )
        }
    }

    private static func restoreTerminalTimer(
        _ timer: CanonicalTimer?,
        history: [HistoryItem],
        output: CoreProjectionOutput,
        genesis: IrohGenesis,
        operations: ProjectionOperations
    ) -> CanonicalTimer? {
        guard let appliedCommand = operations.commands.last(where: {
            output.timerOutcomes[$0.id]?.outcome == .applied
        }) else {
            // Core receives the genesis timer and returns it, with any task
            // rename carried into its `taskId`.
            return timer
        }
        if let timer { return timer }
        guard appliedCommand.type != .clear,
        let terminal = history.first(where: {
            $0.timerId == appliedCommand.timerId && $0.commandId == appliedCommand.id
        }),
        let status = CanonicalTimer.Status(rawValue: terminal.status),
        let endedAt = terminal.completedAt ?? terminal.endedAt,
        // Core writes the counted time on every row it projects; the client
        // never derives it, so a row without it restores no terminal timer.
        let elapsed = terminal.elapsedMs else { return nil }
        let command = operations.nativeCommands[appliedCommand.id]
        return CanonicalTimer(
            id: terminal.timerId,
            taskId: terminal.taskId,
            phase: terminal.phase,
            status: status,
            plannedDurationMs: terminal.plannedDurationMs,
            elapsedAtAnchorMs: elapsed,
            anchorAt: endedAt,
            startedByDeviceId: operations.timerStarters[terminal.timerId]
                ?? genesis.canonicalTimer?.startedByDeviceId,
            lastIntent: command.map {
                TimerIntent(
                    type: $0.type,
                    commandId: $0.id,
                    occurredAt: $0.occurredAt,
                    deviceId: operations.deviceByCommand[$0.id]
                )
            },
            openEnded: terminal.openEnded,
            startedAt: terminal.startedAt,
            startEstimated: terminal.startEstimated
        )
    }

    private static func projectedState(
        _ workspace: IrohRoomWorkspace,
        genesis: IrohGenesis,
        operations: [IrohOperationRecord],
        collected: ProjectionOperations,
        output: CoreProjectionOutput,
        timer: CanonicalTimer?,
        history: [HistoryItem],
        tasks: [FocusTask]
    ) -> PersistedTimerState {
        var state = workspace.roomState
        // A peer clearing the completed focus dismisses its suggested break.
        // Never override a phase the user explicitly selected on this device.
        if timer == nil, !state.hasExplicitPhaseSelection,
           let previous = state.canonicalTimer, previous.status == .completed,
           previous.phase == .focus,
           let last = collected.commands.last(where: { output.timerOutcomes[$0.id]?.outcome == .applied }),
           last.type == .clear, last.timerId == previous.id {
            state.settings.selectedPhase = .focus
        }
        state.canonicalTimer = timer
        state.history = history
        state.tasks = tasks
        state.knownTasks = Array(collected.knownTasks.values)
        state.installCanonicalDurations(output.durationsMs)
        state.settings.durationsMs = output.durationsMs
        state.autoStartBreaks = output.autoStartBreaks
        state.selectedTaskID = output.selectedTaskId.flatMap(UUID.init(uuidString:))
        state.canonicalSelectedTask = CanonicalSelectedTask(taskID: state.selectedTaskID)
        state.projectionCheckpoint = nil
        state.pendingCommands = []
        state.legacyTimerDependencyUpgrade = false
        state.legacyUnresolvedCommandIDs = []
        state.pendingTimerDependencies = []
        state.localCommandDates = [:]
        state.pendingTaskOperations = []
        state.pendingDurationOperations = []
        state.pendingAutoStartOperations = []
        state.pendingSelectedTaskOperations = []
        state.provisionalBreaks = []
        let maximum = ([
            (genesis.hlcWallMs, genesis.hlcCounter),
            (state.hlcWallMs, state.hlcCounter),
        ] + operations.filter { $0.domain != .taskPlan }.map(\.order)).max { $0 < $1 } ?? (0, 0)
        state.hlcWallMs = maximum.0
        state.hlcCounter = maximum.1
        return state
    }

    // AP90: duplicate genesis task IDs would trap in
    // Dictionary(uniqueKeysWithValues:). Reject with invalidMessage instead.
    // Internal so tests drive duplicate vs distinct task lists directly.
    static func knownTasksByID(_ tasks: [FocusTask]) throws -> [UUID: FocusTask] {
        let ids = tasks.map(\.id)
        guard Set(ids).count == ids.count else {
            throw IrohProtocolError.invalidMessage("room genesis contains duplicate task IDs")
        }
        return Dictionary(uniqueKeysWithValues: tasks.map { ($0.id, $0) })
    }

    static func precedes(_ lhs: IrohOperationRecord, _ rhs: IrohOperationRecord) -> Bool {
        if lhs.order.wallMs != rhs.order.wallMs { return lhs.order.wallMs < rhs.order.wallMs }
        if lhs.order.counter != rhs.order.counter { return lhs.order.counter < rhs.order.counter }
        if lhs.deviceId != rhs.deviceId {
            return IrohProtocolV1.utf8Precedes(lhs.deviceId, rhs.deviceId)
        }
        return IrohProtocolV1.utf8Precedes(lhs.id, rhs.id)
    }

    private static func historyPrecedes(_ lhs: HistoryItem, _ rhs: HistoryItem) -> Bool {
        let lhsDate = lhs.completedAt ?? lhs.endedAt ?? .distantPast
        let rhsDate = rhs.completedAt ?? rhs.endedAt ?? .distantPast
        if lhsDate != rhsDate { return lhsDate > rhsDate }
        return IrohProtocolV1.utf8Precedes(lhs.timerId, rhs.timerId)
    }
}

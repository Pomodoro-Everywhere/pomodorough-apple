import Foundation

struct CanonicalSelectedTask: Codable, Equatable, Sendable {
    // The containing object distinguishes canonical unassigned from a legacy
    // snapshot that has not captured a separate canonical selection yet.
    let taskID: UUID?
}

struct PersistedTimerState: Codable, Equatable, Sendable {
    var deviceId: String
    var nextSequence: Int64
    var sequenceExhausted: Bool
    var revision: Int64
    var hlcWallMs: Int64
    var hlcCounter: Int64
    var serverTimeOffsetMs: Int64?
    var serverTimeUncertaintyMs: Int64?
    var serverTimeAnchorMs: Int64?
    var serverTimeAnchorUptime: TimeInterval?
    var serverTimeAnchorUptimeDomain: TrustedClockUptimeDomain? = nil
    var lastTrustedTimeMs: Int64?
    var lastUuidV7: UUID?
    var pendingCommands: [TimerCommand]
    var pendingTimerDependencies: [CoreTimerDependency]
    var legacyTimerDependencyUpgrade: Bool
    var legacyUnresolvedCommandIDs: Set<String>
    var localCommandDates: [String: Date]
    var pendingTaskOperations: [TaskOperation]
    var pendingDurationOperations: [DurationOperation]
    var pendingAutoStartOperations: [AutoStartOperation]
    var pendingSelectedTaskOperations: [SelectedTaskOperation]
    var autoStartBreaks: Bool
    var localTimerOwners: [String: String]
    var provisionalBreaks: [ProvisionalBreak]
    var provisionalPhaseAdvances: [ProvisionalPhaseAdvance]
    var selectedPhaseGeneration: Int64
    var hasExplicitPhaseSelection: Bool
    var canonicalTimer: CanonicalTimer?
    var history: [HistoryItem]
    /// The sealed months whose rows `history` leaves out. Files of older versions hold every row.
    var sealedMonthIDs: [String]? = nil
    var tasks: [FocusTask]
    var knownTasks: [FocusTask]
    var selectedTaskID: UUID?
    var canonicalSelectedTask: CanonicalSelectedTask? = nil
    var projectionCheckpoint: PersistedProjectionCheckpoint? = nil
    // Decode-only: immutable retarget supersedes this map; never write.
    var legacyTaskAssignments: [String: UUID]
    var irohLegacyTaskMigration: IrohLegacyTaskMigration? = nil
    var hasCorruptPendingOperations: Bool
    var neverSentCommandIDs: Set<String>
    var neverSentTaskOperationIDs: Set<String>
    var neverSentDurationOperationIDs: Set<String>
    var neverSentAutoStartOperationIDs: Set<String>
    var neverSentSelectedTaskOperationIDs: Set<String>
    var canonicalHeadWallMs: Int64?
    var canonicalHeadCounter: Int64?
    var canonicalDurationsMs: DurationValues?
    var syncBatchCursor: String
    var outgoingSyncClaim: SyncRequest?
    var eventLogState: PersistedEventLogState? = nil
    var installIdentitySeeded: Bool? = nil
    var deferredTimerControl: AppModel.TimerTap?

    var withoutDeferredTimerControl: Self {
        var copy = self
        copy.deferredTimerControl = nil
        return copy
    }
    var settings: TimerSettings
    var cachedUser: User?
    var pendingAccountSwitchUser: User?
    var bootstrapUser: User?
    var pendingBootstrapResolution: BootstrapResolveRequest?

    var trustedClockState: TrustedClockState {
        get {
            TrustedClockState(
                offsetMs: serverTimeOffsetMs,
                uncertaintyMs: serverTimeUncertaintyMs,
                anchorMs: serverTimeAnchorMs,
                anchorUptime: serverTimeAnchorUptime,
                anchorUptimeDomain: serverTimeAnchorUptimeDomain,
                lastEmittedMs: lastTrustedTimeMs
            )
        }
        set {
            serverTimeOffsetMs = newValue.offsetMs
            serverTimeUncertaintyMs = newValue.uncertaintyMs
            serverTimeAnchorMs = newValue.anchorMs
            serverTimeAnchorUptime = newValue.anchorUptime
            serverTimeAnchorUptimeDomain = newValue.anchorUptimeDomain
            lastTrustedTimeMs = newValue.lastEmittedMs
        }
    }

    private enum CodingKeys: String, CodingKey {
        case deviceId, nextSequence, sequenceExhausted, revision, hlcWallMs, hlcCounter
        case serverTimeOffsetMs, serverTimeUncertaintyMs, serverTimeAnchorMs
        case serverTimeAnchorUptime, serverTimeAnchorUptimeDomain, lastTrustedTimeMs, lastUuidV7, localCommandDates
        case pendingCommands, pendingTimerDependencies, legacyTimerDependencyUpgrade
        case legacyUnresolvedCommandIDs
        case pendingTaskOperations, pendingDurationOperations, pendingAutoStartOperations
        case pendingSelectedTaskOperations
        case autoStartBreaks, localTimerOwners, provisionalBreaks, provisionalPhaseAdvances
        case selectedPhaseGeneration, hasExplicitPhaseSelection, canonicalTimer, history
        case tasks, knownTasks, selectedTaskID, legacyTaskAssignments, hasCorruptPendingOperations
        case canonicalSelectedTask
        case projectionCheckpoint, sealedMonthIDs
        case neverSentCommandIDs, neverSentTaskOperationIDs, neverSentDurationOperationIDs
        case neverSentAutoStartOperationIDs, neverSentSelectedTaskOperationIDs
        case canonicalHeadWallMs, canonicalHeadCounter
        case canonicalDurationsMs
        case syncBatchCursor, outgoingSyncClaim, eventLogState, installIdentitySeeded, deferredTimerControl
        case irohLegacyTaskMigration
        case settings, cachedUser, pendingAccountSwitchUser
        case bootstrapUser, pendingBootstrapResolution
    }

    // size-exception: compatibility initializer is atomic inventory of every durable field.
    init(
        deviceId: String,
        nextSequence: Int64,
        sequenceExhausted: Bool = false,
        revision: Int64,
        hlcWallMs: Int64,
        hlcCounter: Int64,
        serverTimeOffsetMs: Int64? = nil,
        serverTimeUncertaintyMs: Int64? = nil,
        serverTimeAnchorMs: Int64? = nil,
        serverTimeAnchorUptime: TimeInterval? = nil,
        lastTrustedTimeMs: Int64? = nil,
        lastUuidV7: UUID? = nil,
        pendingCommands: [TimerCommand],
        pendingTimerDependencies: [CoreTimerDependency] = [],
        legacyTimerDependencyUpgrade: Bool = false,
        legacyUnresolvedCommandIDs: Set<String> = [],
        localCommandDates: [String: Date] = [:],
        pendingTaskOperations: [TaskOperation],
        pendingDurationOperations: [DurationOperation],
        pendingAutoStartOperations: [AutoStartOperation],
        pendingSelectedTaskOperations: [SelectedTaskOperation] = [],
        autoStartBreaks: Bool,
        localTimerOwners: [String: String],
        provisionalBreaks: [ProvisionalBreak],
        provisionalPhaseAdvances: [ProvisionalPhaseAdvance] = [],
        selectedPhaseGeneration: Int64 = 0,
        hasExplicitPhaseSelection: Bool = false,
        canonicalTimer: CanonicalTimer?,
        history: [HistoryItem],
        tasks: [FocusTask],
        knownTasks: [FocusTask],
        selectedTaskID: UUID?,
        legacyTaskAssignments: [String: UUID],
        hasCorruptPendingOperations: Bool = false,
        neverSentCommandIDs: Set<String> = [],
        neverSentTaskOperationIDs: Set<String> = [],
        neverSentDurationOperationIDs: Set<String> = [],
        neverSentAutoStartOperationIDs: Set<String> = [],
        neverSentSelectedTaskOperationIDs: Set<String> = [],
        canonicalHeadWallMs: Int64? = nil,
        canonicalHeadCounter: Int64? = nil,
        canonicalDurationsMs: DurationValues? = nil,
        syncBatchCursor: String = "commands",
        outgoingSyncClaim: SyncRequest? = nil,
        settings: TimerSettings,
        cachedUser: User?,
        pendingAccountSwitchUser: User? = nil,
        bootstrapUser: User?,
        pendingBootstrapResolution: BootstrapResolveRequest?
    ) {
        self.deviceId = deviceId
        self.nextSequence = nextSequence
        self.sequenceExhausted = sequenceExhausted
        self.revision = revision
        self.hlcWallMs = hlcWallMs
        self.hlcCounter = hlcCounter
        self.serverTimeOffsetMs = serverTimeOffsetMs
        self.serverTimeUncertaintyMs = serverTimeUncertaintyMs
        self.serverTimeAnchorMs = serverTimeAnchorMs
        self.serverTimeAnchorUptime = serverTimeAnchorUptime
        self.lastTrustedTimeMs = lastTrustedTimeMs
        self.lastUuidV7 = lastUuidV7
        self.pendingCommands = pendingCommands
        self.pendingTimerDependencies = pendingTimerDependencies
        self.legacyTimerDependencyUpgrade = legacyTimerDependencyUpgrade
        self.legacyUnresolvedCommandIDs = legacyUnresolvedCommandIDs
        self.localCommandDates = localCommandDates
        self.pendingTaskOperations = pendingTaskOperations
        self.pendingDurationOperations = pendingDurationOperations
        self.pendingAutoStartOperations = pendingAutoStartOperations
        self.pendingSelectedTaskOperations = pendingSelectedTaskOperations
        self.autoStartBreaks = autoStartBreaks
        self.localTimerOwners = localTimerOwners
        self.provisionalBreaks = provisionalBreaks
        self.provisionalPhaseAdvances = provisionalPhaseAdvances
        self.selectedPhaseGeneration = selectedPhaseGeneration
        self.hasExplicitPhaseSelection = hasExplicitPhaseSelection
        self.canonicalTimer = canonicalTimer
        self.history = history
        self.tasks = tasks
        self.knownTasks = knownTasks
        self.selectedTaskID = selectedTaskID
        self.legacyTaskAssignments = legacyTaskAssignments
        self.hasCorruptPendingOperations = hasCorruptPendingOperations
        self.neverSentCommandIDs = neverSentCommandIDs
        self.neverSentTaskOperationIDs = neverSentTaskOperationIDs
        self.neverSentDurationOperationIDs = neverSentDurationOperationIDs
        self.neverSentAutoStartOperationIDs = neverSentAutoStartOperationIDs
        self.neverSentSelectedTaskOperationIDs = neverSentSelectedTaskOperationIDs
        self.canonicalHeadWallMs = canonicalHeadWallMs
        self.canonicalHeadCounter = canonicalHeadCounter
        self.canonicalDurationsMs = canonicalDurationsMs
        self.syncBatchCursor = syncBatchCursor
        self.outgoingSyncClaim = outgoingSyncClaim
        self.settings = settings
        self.cachedUser = cachedUser
        self.pendingAccountSwitchUser = pendingAccountSwitchUser
        self.bootstrapUser = bootstrapUser
        self.pendingBootstrapResolution = pendingBootstrapResolution
    }

    init(from decoder: Decoder) throws {
        self = try PersistedStateSchema.decode(from: decoder)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        irohLegacyTaskMigration = try values.decodeIfPresent(IrohLegacyTaskMigration.self, forKey: .irohLegacyTaskMigration)
        canonicalSelectedTask = try values.decodeIfPresent(CanonicalSelectedTask.self, forKey: .canonicalSelectedTask)
        serverTimeAnchorUptimeDomain = try? values.decodeIfPresent(
            TrustedClockUptimeDomain.self,
            forKey: .serverTimeAnchorUptimeDomain
        )
        // R55-AP14: a corrupt or incompatible checkpoint never breaks state
        // load; drop it lossily so the full queue replays safely.
        projectionCheckpoint = try? values.decodeIfPresent(PersistedProjectionCheckpoint.self, forKey: .projectionCheckpoint)
        eventLogState = try values.decodeIfPresent(PersistedEventLogState.self, forKey: .eventLogState)
        installIdentitySeeded = try values.decodeIfPresent(Bool.self, forKey: .installIdentitySeeded)
        sealedMonthIDs = try values.decodeIfPresent([String].self, forKey: .sealedMonthIDs)
        pruneLegacyUnresolvedCommandsToPending()
    }
}

extension PersistedTimerState {
    static func fresh() -> Self {
        Self(
            deviceId: "device-\(UUID().uuidString.lowercased())",
            nextSequence: 1,
            sequenceExhausted: false,
            revision: 0,
            hlcWallMs: 0,
            hlcCounter: 0,
            serverTimeOffsetMs: nil,
            serverTimeUncertaintyMs: nil,
            serverTimeAnchorMs: nil,
            serverTimeAnchorUptime: nil,
            lastTrustedTimeMs: nil,
            lastUuidV7: nil,
            pendingCommands: [],
            pendingTimerDependencies: [],
            legacyTimerDependencyUpgrade: false,
            legacyUnresolvedCommandIDs: [],
            localCommandDates: [:],
            pendingTaskOperations: [],
            pendingDurationOperations: [],
            pendingAutoStartOperations: [],
            pendingSelectedTaskOperations: [],
            autoStartBreaks: false,
            localTimerOwners: [:],
            provisionalBreaks: [],
            provisionalPhaseAdvances: [],
            selectedPhaseGeneration: 0,
            hasExplicitPhaseSelection: false,
            canonicalTimer: nil,
            history: [],
            tasks: [],
            knownTasks: [],
            selectedTaskID: nil,
            legacyTaskAssignments: [:],
            hasCorruptPendingOperations: false,
            canonicalDurationsMs: DurationValues.defaults,
            syncBatchCursor: "commands",
            outgoingSyncClaim: nil,
            settings: TimerSettings(),
            cachedUser: nil,
            pendingAccountSwitchUser: nil,
            bootstrapUser: nil,
            pendingBootstrapResolution: nil
        )
    }
}

final class PersistedStatePresenceBox: @unchecked Sendable {
    var hasDurationOperations = false
    var hasAutoStartOperations = false
    var hasSelectedTaskOperations = false
    var persistedCorruptPendingOperations = false

    static let userInfoKey = CodingUserInfoKey(rawValue: "me.egigoka.pomodorough.persistedStatePresence")!
}

enum PersistedStateSchema {
    static func decode(from decoder: Decoder) throws -> PersistedTimerState {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        if let presence = decoder.userInfo[PersistedStatePresenceBox.userInfoKey] as? PersistedStatePresenceBox {
            presence.hasDurationOperations = values.contains(.pendingDurationOperations)
            presence.hasAutoStartOperations = values.contains(.pendingAutoStartOperations)
            presence.hasSelectedTaskOperations = values.contains(.pendingSelectedTaskOperations)
            presence.persistedCorruptPendingOperations =
                (try? values.decodeIfPresent(Bool.self, forKey: .hasCorruptPendingOperations)) ?? false
        }
        let generator = try decodeGenerator(from: values)
        let pending = try decodePending(from: values)
        let room = try decodeRoom(from: values)
        let account = try decodeAccount(from: values)
        let delivery = try decodeDelivery(from: values, pending: pending)
        var state = assemble(generator: generator, pending: pending, room: room, account: account, delivery: delivery)
        state.deferredTimerControl = try values.decodeIfPresent(AppModel.TimerTap.self, forKey: .deferredTimerControl)
        return state
    }

    // size-exception: decode assembly is atomic inventory of every durable field.
    private static func assemble(
        generator: DecodedGeneratorState,
        pending: DecodedPendingState,
        room: DecodedRoomState,
        account: DecodedAccountState,
        delivery: DecodedDeliveryState
    ) -> PersistedTimerState {
        PersistedTimerState(
            deviceId: generator.deviceId,
            nextSequence: generator.nextSequence,
            sequenceExhausted: generator.sequenceExhausted,
            revision: generator.revision,
            hlcWallMs: generator.hlcWallMs,
            hlcCounter: generator.hlcCounter,
            serverTimeOffsetMs: generator.serverTimeOffsetMs,
            serverTimeUncertaintyMs: generator.serverTimeUncertaintyMs,
            serverTimeAnchorMs: generator.serverTimeAnchorMs,
            serverTimeAnchorUptime: generator.serverTimeAnchorUptime,
            lastTrustedTimeMs: generator.lastTrustedTimeMs,
            lastUuidV7: generator.lastUuidV7,
            pendingCommands: pending.commands,
            pendingTimerDependencies: pending.timerDependencies,
            legacyTimerDependencyUpgrade: pending.legacyTimerDependencyUpgrade,
            legacyUnresolvedCommandIDs: pending.legacyUnresolvedCommandIDs,
            localCommandDates: pending.localCommandDates,
            pendingTaskOperations: pending.taskOperations,
            pendingDurationOperations: pending.durationOperations,
            pendingAutoStartOperations: pending.autoStartOperations,
            pendingSelectedTaskOperations: pending.selectedTaskOperations,
            autoStartBreaks: room.autoStartBreaks,
            localTimerOwners: room.localTimerOwners,
            provisionalBreaks: room.provisionalBreaks,
            provisionalPhaseAdvances: room.provisionalPhaseAdvances,
            selectedPhaseGeneration: room.selectedPhaseGeneration,
            hasExplicitPhaseSelection: room.hasExplicitPhaseSelection,
            canonicalTimer: room.canonicalTimer,
            history: room.history,
            tasks: room.tasks,
            knownTasks: room.knownTasks,
            selectedTaskID: room.selectedTaskID,
            legacyTaskAssignments: room.legacyTaskAssignments,
            hasCorruptPendingOperations: pending.hasCorruptOperations || room.hasCorruptHistory,
            neverSentCommandIDs: delivery.commands,
            neverSentTaskOperationIDs: delivery.tasks,
            neverSentDurationOperationIDs: delivery.durations,
            neverSentAutoStartOperationIDs: delivery.autoStart,
            neverSentSelectedTaskOperationIDs: delivery.selectedTask,
            canonicalHeadWallMs: delivery.headWallMs,
            canonicalHeadCounter: delivery.headCounter,
            canonicalDurationsMs: room.canonicalDurationsMs,
            syncBatchCursor: delivery.cursor,
            outgoingSyncClaim: delivery.claim,
            settings: room.settings,
            cachedUser: account.cachedUser,
            pendingAccountSwitchUser: account.pendingAccountSwitchUser,
            bootstrapUser: account.bootstrapUser,
            pendingBootstrapResolution: account.pendingBootstrapResolution
        )
    }

    private struct LossyDecodable<Value: Decodable>: Decodable {
        let value: Value?

        init(from decoder: Decoder) {
            value = try? Value(from: decoder)
        }
    }

    // Required queues stay null-strict (explicit null still fails the whole
    // decode); only corrupt elements inside a present array skip lossily.
    private static func decodeRequiredLossyArray<Value: Decodable>(
        from values: KeyedDecodingContainer<CodingKeys>,
        key: CodingKeys
    ) throws -> [LossyDecodable<Value>] {
        guard values.contains(key) else { return [] }
        return try values.decode([LossyDecodable<Value>].self, forKey: key)
    }

    private struct DecodedGeneratorState {
        let deviceId: String
        let nextSequence: Int64
        let sequenceExhausted: Bool
        let revision: Int64
        let hlcWallMs: Int64
        let hlcCounter: Int64
        let serverTimeOffsetMs: Int64?
        let serverTimeUncertaintyMs: Int64?
        let serverTimeAnchorMs: Int64?
        let serverTimeAnchorUptime: TimeInterval?
        let lastTrustedTimeMs: Int64?
        let lastUuidV7: UUID?
    }

    private struct DecodedPendingState {
        let commands: [TimerCommand]
        let timerDependencies: [CoreTimerDependency]
        let legacyTimerDependencyUpgrade: Bool
        let legacyUnresolvedCommandIDs: Set<String>
        let localCommandDates: [String: Date]
        let taskOperations: [TaskOperation]
        let durationOperations: [DurationOperation]
        let autoStartOperations: [AutoStartOperation]
        let selectedTaskOperations: [SelectedTaskOperation]
        let hasCorruptOperations: Bool
    }

    private struct DecodedRoomState {
        let autoStartBreaks: Bool
        let localTimerOwners: [String: String]
        let provisionalBreaks: [ProvisionalBreak]
        let provisionalPhaseAdvances: [ProvisionalPhaseAdvance]
        let selectedPhaseGeneration: Int64
        let hasExplicitPhaseSelection: Bool
        let canonicalTimer: CanonicalTimer?
        let history: [HistoryItem]
        let hasCorruptHistory: Bool
        let tasks: [FocusTask]
        let knownTasks: [FocusTask]
        let selectedTaskID: UUID?
        let legacyTaskAssignments: [String: UUID]
        let canonicalDurationsMs: DurationValues?
        let settings: TimerSettings
    }

    private struct DecodedAccountState {
        let cachedUser: User?
        let pendingAccountSwitchUser: User?
        let bootstrapUser: User?
        let pendingBootstrapResolution: BootstrapResolveRequest?
    }

    private struct DecodedDeliveryState {
        let commands: Set<String>
        let tasks: Set<String>
        let durations: Set<String>
        let autoStart: Set<String>
        let selectedTask: Set<String>
        let headWallMs: Int64?
        let headCounter: Int64?
        let cursor: String
        let claim: SyncRequest?
    }

    private enum CodingKeys: String, CodingKey {
        case deviceId, nextSequence, sequenceExhausted, revision, hlcWallMs, hlcCounter
        case serverTimeOffsetMs, serverTimeUncertaintyMs, serverTimeAnchorMs
        case serverTimeAnchorUptime, lastTrustedTimeMs, lastUuidV7, localCommandDates
        case pendingCommands, pendingTimerDependencies, legacyTimerDependencyUpgrade
        case legacyUnresolvedCommandIDs
        case pendingTaskOperations, pendingDurationOperations, pendingAutoStartOperations
        case pendingSelectedTaskOperations
        case autoStartBreaks, localTimerOwners, provisionalBreaks, provisionalPhaseAdvances
        case selectedPhaseGeneration, hasExplicitPhaseSelection, canonicalTimer, history
        case tasks, knownTasks, selectedTaskID, legacyTaskAssignments, hasCorruptPendingOperations
        case neverSentCommandIDs, neverSentTaskOperationIDs, neverSentDurationOperationIDs
        case neverSentAutoStartOperationIDs, neverSentSelectedTaskOperationIDs
        case canonicalHeadWallMs, canonicalHeadCounter
        case canonicalDurationsMs
        case syncBatchCursor, outgoingSyncClaim, eventLogState, installIdentitySeeded, deferredTimerControl
        case settings, cachedUser, pendingAccountSwitchUser
        case bootstrapUser, pendingBootstrapResolution
    }

    private static func decodeGenerator(
        from values: KeyedDecodingContainer<CodingKeys>
    ) throws -> DecodedGeneratorState {
        try DecodedGeneratorState(
            deviceId: values.decode(String.self, forKey: .deviceId),
            nextSequence: values.decode(Int64.self, forKey: .nextSequence),
            sequenceExhausted: values.decodeIfPresent(Bool.self, forKey: .sequenceExhausted) ?? false,
            revision: values.decode(Int64.self, forKey: .revision),
            hlcWallMs: values.decodeIfPresent(Int64.self, forKey: .hlcWallMs) ?? 0,
            hlcCounter: values.decodeIfPresent(Int64.self, forKey: .hlcCounter) ?? 0,
            serverTimeOffsetMs: values.decodeIfPresent(Int64.self, forKey: .serverTimeOffsetMs),
            serverTimeUncertaintyMs: values.decodeIfPresent(Int64.self, forKey: .serverTimeUncertaintyMs),
            serverTimeAnchorMs: values.decodeIfPresent(Int64.self, forKey: .serverTimeAnchorMs),
            serverTimeAnchorUptime: values.decodeIfPresent(TimeInterval.self, forKey: .serverTimeAnchorUptime),
            lastTrustedTimeMs: values.decodeIfPresent(Int64.self, forKey: .lastTrustedTimeMs),
            lastUuidV7: values.decodeIfPresent(UUID.self, forKey: .lastUuidV7)
        )
    }

    private static func decodePending(
        from values: KeyedDecodingContainer<CodingKeys>
    ) throws -> DecodedPendingState {
        let commands: [LossyDecodable<TimerCommand>] = try decodeRequiredLossyArray(
            from: values,
            key: .pendingCommands
        )
        let tasks = try values.decodeIfPresent(
            [LossyDecodable<TaskOperation>].self,
            forKey: .pendingTaskOperations
        ) ?? []
        let durations = try values.decodeIfPresent(
            [LossyDecodable<DurationOperation>].self,
            forKey: .pendingDurationOperations
        ) ?? []
        let autoStart = try values.decodeIfPresent(
            [LossyDecodable<AutoStartOperation>].self,
            forKey: .pendingAutoStartOperations
        ) ?? []
        let selectedTask = try values.decodeIfPresent(
            [LossyDecodable<SelectedTaskOperation>].self,
            forKey: .pendingSelectedTaskOperations
        ) ?? []
        let persistedCorruption = try values.decodeIfPresent(
            Bool.self,
            forKey: .hasCorruptPendingOperations
        ) ?? false
        let decodedCommands = commands.compactMap(\.value)
        let legacyIDs = try legacyUnresolvedCommandIDs(from: values, commands: decodedCommands)
        return try DecodedPendingState(
            commands: decodedCommands,
            timerDependencies: values.decodeIfPresent([CoreTimerDependency].self, forKey: .pendingTimerDependencies) ?? [],
            legacyTimerDependencyUpgrade: try legacyTimerDependencyUpgrade(from: values) || !legacyIDs.isEmpty,
            legacyUnresolvedCommandIDs: legacyIDs,
            localCommandDates: values.decodeIfPresent([String: Date].self, forKey: .localCommandDates) ?? [:],
            taskOperations: tasks.compactMap(\.value),
            durationOperations: durations.compactMap(\.value).map(normalizedLegacySentinel),
            autoStartOperations: autoStart.compactMap(\.value).map(normalizedLegacySentinel),
            selectedTaskOperations: selectedTask.compactMap(\.value).map(normalizedLegacySentinel),
            hasCorruptOperations: persistedCorruption
                || commands.contains { $0.value == nil }
                || tasks.contains { $0.value == nil }
                || durations.contains { $0.value == nil }
                || autoStart.contains { $0.value == nil }
                || selectedTask.contains { $0.value == nil }
        )
    }

    private static func legacyTimerDependencyUpgrade(
        from values: KeyedDecodingContainer<CodingKeys>
    ) throws -> Bool {
        if values.contains(.pendingTimerDependencies) {
            return try values.decodeIfPresent(Bool.self, forKey: .legacyTimerDependencyUpgrade) ?? false
        }
        return true
    }

    private static func legacyUnresolvedCommandIDs(
        from values: KeyedDecodingContainer<CodingKeys>, commands: [TimerCommand]
    ) throws -> Set<String> {
        if !values.contains(.pendingTimerDependencies) { return Set(commands.map(\.id)) }
        if values.contains(.legacyUnresolvedCommandIDs) {
            let exact = try values.decode(Set<String>.self, forKey: .legacyUnresolvedCommandIDs)
            guard exact.isSubset(of: Set(commands.map(\.id))) else {
                throw DecodingError.dataCorruptedError(forKey: .legacyUnresolvedCommandIDs, in: values,
                    debugDescription: "Legacy timer identities must refer to retained commands.")
            }
            return exact
        }
        // Earlier upgrades retained only a Boolean. Without captured IDs, all
        // commands in that old queue need review, regardless of payload shape.
        guard try legacyTimerDependencyUpgrade(from: values) else { return [] }
        return Set(commands.map(\.id))
    }

    private static func decodeRoom(
        from values: KeyedDecodingContainer<CodingKeys>
    ) throws -> DecodedRoomState {
        let tasks = try values.decodeIfPresent([FocusTask].self, forKey: .tasks) ?? []
        let history: [LossyDecodable<HistoryItem>] = try decodeRequiredLossyArray(
            from: values,
            key: .history
        )
        return try DecodedRoomState(
            autoStartBreaks: values.decodeIfPresent(Bool.self, forKey: .autoStartBreaks) ?? false,
            localTimerOwners: values.decodeIfPresent([String: String].self, forKey: .localTimerOwners) ?? [:],
            provisionalBreaks: values.decodeIfPresent([ProvisionalBreak].self, forKey: .provisionalBreaks) ?? [],
            provisionalPhaseAdvances: values.decodeIfPresent(
                [ProvisionalPhaseAdvance].self,
                forKey: .provisionalPhaseAdvances
            ) ?? [],
            selectedPhaseGeneration: values.decodeIfPresent(Int64.self, forKey: .selectedPhaseGeneration) ?? 0,
            hasExplicitPhaseSelection: values.decodeIfPresent(Bool.self, forKey: .hasExplicitPhaseSelection) ?? false,
            canonicalTimer: values.decodeIfPresent(CanonicalTimer.self, forKey: .canonicalTimer),
            history: history.compactMap(\.value),
            hasCorruptHistory: history.contains { $0.value == nil },
            tasks: tasks,
            knownTasks: values.decodeIfPresent([FocusTask].self, forKey: .knownTasks) ?? tasks,
            selectedTaskID: values.decodeIfPresent(UUID.self, forKey: .selectedTaskID),
            legacyTaskAssignments: values.decodeIfPresent([String: UUID].self, forKey: .legacyTaskAssignments) ?? [:],
            canonicalDurationsMs: values.decodeIfPresent(DurationValues.self, forKey: .canonicalDurationsMs),
            settings: values.decodeIfPresent(TimerSettings.self, forKey: .settings) ?? TimerSettings()
        )
    }

    private static func decodeAccount(
        from values: KeyedDecodingContainer<CodingKeys>
    ) throws -> DecodedAccountState {
        try DecodedAccountState(
            cachedUser: values.decodeIfPresent(User.self, forKey: .cachedUser),
            pendingAccountSwitchUser: values.decodeIfPresent(User.self, forKey: .pendingAccountSwitchUser),
            bootstrapUser: values.decodeIfPresent(User.self, forKey: .bootstrapUser),
            pendingBootstrapResolution: values.decodeIfPresent(
                BootstrapResolveRequest.self,
                forKey: .pendingBootstrapResolution
            ).map(normalizedLegacySentinels)
        )
    }

    private static func decodeDelivery(
        from values: KeyedDecodingContainer<CodingKeys>,
        pending: DecodedPendingState
    ) throws -> DecodedDeliveryState {
        let rawCommands = decodedStringSet(from: values, key: .neverSentCommandIDs)
        let rawTasks = decodedStringSet(from: values, key: .neverSentTaskOperationIDs)
        let rawDurations = decodedStringSet(from: values, key: .neverSentDurationOperationIDs)
        let rawAutoStart = decodedStringSet(from: values, key: .neverSentAutoStartOperationIDs)
        let rawSelected = decodedStringSet(from: values, key: .neverSentSelectedTaskOperationIDs)
        return DecodedDeliveryState(
            commands: rawCommands.isEmpty ? [] : rawCommands.intersection(pending.commands.map(\.id)),
            tasks: rawTasks.isEmpty ? [] : rawTasks.intersection(pending.taskOperations.map(\.id)),
            durations: rawDurations.isEmpty ? [] : rawDurations.intersection(pending.durationOperations.map(\.id)),
            autoStart: rawAutoStart.isEmpty ? [] : rawAutoStart.intersection(
                pending.autoStartOperations.map { $0.id.uuidString.lowercased() }
            ),
            selectedTask: rawSelected.isEmpty ? [] : rawSelected.intersection(
                pending.selectedTaskOperations.map { $0.id.uuidString.lowercased() }
            ),
            headWallMs: decodedInt(from: values, key: .canonicalHeadWallMs),
            headCounter: decodedInt(from: values, key: .canonicalHeadCounter),
            cursor: decodedCursor(from: values),
            claim: try values.decodeIfPresent(SyncRequest.self, forKey: .outgoingSyncClaim)
        )
    }

    private static func decodedCursor(
        from values: KeyedDecodingContainer<CodingKeys>
    ) -> String {
        do {
            let raw = try values.decodeIfPresent(String.self, forKey: .syncBatchCursor) ?? "commands"
            return SyncBatchDomain.isValid(raw) ? raw : "commands"
        } catch {
            return "commands"
        }
    }

    private static func decodedStringSet(
        from values: KeyedDecodingContainer<CodingKeys>,
        key: CodingKeys
    ) -> Set<String> {
        do {
            return try values.decodeIfPresent(Set<String>.self, forKey: key) ?? []
        } catch {
            return []
        }
    }

    private static func decodedInt(
        from values: KeyedDecodingContainer<CodingKeys>,
        key: CodingKeys
    ) -> Int64? {
        do {
            return try values.decodeIfPresent(Int64.self, forKey: key) ?? nil
        } catch {
            return nil
        }
    }

    private static func normalizedLegacySentinel(_ operation: DurationOperation) -> DurationOperation {
        guard operation.hlcWallMs == 0, operation.hlcCounter == 0 else { return operation }
        return DurationOperation(
            id: operation.id,
            phase: operation.phase,
            durationMs: operation.durationMs,
            occurredAt: Date(timeIntervalSince1970: 0),
            hlcWallMs: 0,
            hlcCounter: 0
        )
    }

    private static func normalizedLegacySentinel(_ operation: AutoStartOperation) -> AutoStartOperation {
        guard operation.hlcWallMs == 0, operation.hlcCounter == 0 else { return operation }
        return AutoStartOperation(
            id: operation.id,
            deviceId: operation.deviceId,
            enabled: operation.enabled,
            occurredAt: Date(timeIntervalSince1970: 0),
            hlcWallMs: 0,
            hlcCounter: 0
        )
    }

    private static func normalizedLegacySentinel(_ operation: SelectedTaskOperation) -> SelectedTaskOperation {
        guard operation.hlcWallMs == 0, operation.hlcCounter == 0 else { return operation }
        return SelectedTaskOperation(
            id: operation.id,
            deviceId: operation.deviceId,
            taskId: operation.taskId,
            occurredAt: Date(timeIntervalSince1970: 0),
            hlcWallMs: 0,
            hlcCounter: 0
        )
    }

    private static func normalizedLegacySentinels(
        _ request: BootstrapResolveRequest
    ) -> BootstrapResolveRequest {
        BootstrapResolveRequest(
            requestId: request.requestId,
            deviceId: request.deviceId,
            expectedRevision: request.expectedRevision,
            strategy: request.strategy,
            commands: request.commands,
            taskOperations: request.taskOperations,
            durationOperations: request.durationOperations.map(normalizedLegacySentinel),
            autoStartOperations: request.autoStartOperations?.map(normalizedLegacySentinel),
            selectedTaskOperations: request.selectedTaskOperations?.map(normalizedLegacySentinel)
        )
    }
}

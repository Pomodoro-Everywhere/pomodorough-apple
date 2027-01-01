import Foundation
import OSLog

// R50-AP04: bounded Iroh foreground-sync false outcome. Backend and
// outcome only, no room IDs, invites, secrets, or timer IDs.
struct IrohForegroundSyncDiagnostics: Error, LocalizedError, Sendable, FixedTaxonomyDiagnostic {
    let backend = "iroh"

    var key: String { "iroh-foreground-sync-false" }
    var errorDescription: String? {
        "foreground backend=\(backend) outcome=sync-false"
    }
    var diagnosticIdentity: String { "Iroh.foregroundSync" }
    var diagnosticDescription: String { errorDescription ?? diagnosticIdentity }
}

@MainActor
final class RoomReplicationController {
    private static let logger = Logger(
        subsystem: "me.egigoka.pomodorough",
        category: "RoomReplication"
    )

    private enum RevisionTaskContext {
        @TaskLocal static var id: UUID?
    }

    private struct RevisionTaskHandle {
        let id: UUID?
        let task: Task<Void, Never>?
    }

    private enum RevisionConnectionResult {
        case reconnect(after: Double)
        case stop
    }

    struct ServiceHandlers: Sendable {
        let status: IrohReplicationService.StatusHandler
        let projection: IrohReplicationService.ProjectionHandler
        let ticketUpdated: IrohReplicationService.TicketHandler

        init(
            status: @escaping IrohReplicationService.StatusHandler,
            projection: @escaping IrohReplicationService.ProjectionHandler,
            ticketUpdated: @escaping IrohReplicationService.TicketHandler = { _, _ in }
        ) {
            self.status = status
            self.projection = projection
            self.ticketUpdated = ticketUpdated
        }
    }

    struct Dependencies {
        let roomStore: IrohRoomStore
        let retryDelay: Duration
        let centralizedState: @MainActor @Sendable () -> RoomReplicationCentralizedState
        let workspaceSnapshot: @MainActor @Sendable () -> RoomReplicationWorkspaceSnapshot
        let revisionEvents: @Sendable () async throws -> AsyncThrowingStream<Int64, Error>
        let sleep: @Sendable (Duration) async throws -> Void
        let secureRandomBytes: @Sendable (Int) -> Data
        let encodeInvite: @Sendable (String, String?, String, Data) throws -> String
        let makeService: @MainActor @Sendable (ServiceHandlers) -> any RoomReplicationServing
        var eventLogHeadEvents: (@Sendable () async throws -> AsyncThrowingStream<EventLogHeadHint, Error>)? = nil
        var now: @Sendable () -> ContinuousClock.Instant = { .now }
    }

    private struct StreamCooldown {
        let sessionGeneration: Int
        let end: ContinuousClock.Instant
    }

    private let dependencies: Dependencies
    private let eventHandler: @MainActor @Sendable (RoomReplicationEvent) -> Void
    private let operationHandler: @MainActor @Sendable (RoomReplicationOperation) async -> Void
    private var mode: ReplicationMode
    private(set) var modeGeneration = 0
    // R54-AP01: room transition lease. Sign-out revokes it when it takes
    // workspace ownership; a transition that suspended under an older lease
    // rolls back instead of durably creating, joining, leaving, or switching.
    private var transitionLease = 0
    private var revisionLifecycle = RevisionStreamLifecycle()
    private var revisionHints = RevisionHintCoalescer()
    private var eventLogFollowUpNeeded = false
    private var revisionStreamTask: Task<Void, Never>?
    private var revisionStreamTaskID: UUID?
    // The server named a Retry-After for this session. It outlives the stream
    // task, because a scene change cancels that task and starts a new one.
    private var streamCooldown: StreamCooldown?
    private var isRevisionStreamConnected = false
    private var remotePollingTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var endpointStartupTask: Task<Void, Never>?
    private var accountDeletionQuarantined = false
    private var sceneIsActive = false
    // R55-AP08: the room service keeps one sync observer for its lifetime.
    private var observesRoomSyncs = false
    /// Relay tickets discovered while `createPreparedRoom` is still awaiting
    /// commit, so the initial invite uses the relay-bearing ticket instead of
    /// dropping the callback.
    private var pendingDiscoveredTickets: [String: String] = [:]
    private lazy var service = dependencies.makeService(.init(
        status: { [weak self] status in self?.eventHandler(.statusChanged(status)) },
        projection: { [weak self] roomID, state in
            self?.eventHandler(.projectionReceived(.init(roomID: roomID, state: state)))
        },
        ticketUpdated: { [weak self] roomID, ticket in
            self?.handleDiscoveredTicket(roomID: roomID, ticket: ticket)
        }
    ))

    private func handleDiscoveredTicket(roomID: String, ticket: String) {
        pendingDiscoveredTickets[roomID] = ticket
        guard mode == .iroh,
              let room = dependencies.roomStore.activeSnapshot,
              room.roomID == roomID,
              let secret = dependencies.roomStore.activeRoomSecret,
              let invite = try? dependencies.encodeInvite(room.roomID, room.roomName, ticket, secret) else {
            return
        }
        pendingDiscoveredTickets.removeValue(forKey: roomID)
        eventHandler(.inviteRefreshed(roomID: roomID, invite: invite))
    }

    init(
        mode: ReplicationMode,
        dependencies: Dependencies,
        eventHandler: @escaping @MainActor @Sendable (RoomReplicationEvent) -> Void,
        operationHandler: @escaping @MainActor @Sendable (RoomReplicationOperation) async -> Void
    ) {
        self.mode = mode
        self.dependencies = dependencies
        self.eventHandler = eventHandler
        self.operationHandler = operationHandler
    }

    deinit {
        revisionStreamTask?.cancel()
        remotePollingTask?.cancel()
        retryTask?.cancel()
        endpointStartupTask?.cancel()
    }

    func ownership(sessionGeneration: Int) -> RoomReplicationOwnership {
        RoomReplicationOwnership(
            sessionGeneration: sessionGeneration,
            modeGeneration: modeGeneration
        )
    }

    func owns(_ owner: RoomReplicationOwnership, sessionGeneration: Int) -> Bool {
        owner.sessionGeneration == sessionGeneration
            && owner.modeGeneration == modeGeneration
            && mode == .centralized
    }

    func setSceneActive(_ active: Bool, environment: RoomReplicationEnvironment) {
        sceneIsActive = active
        revisionLifecycle.setActive(active)
        if !active { cancelCentralizedStreams() }
        guard mode == .iroh else { return }
        Task { [weak self] in
#if os(iOS)
            if active {
                await self?.startIrohIfNeeded(environment: environment)
            } else {
                await self?.service.stop()
            }
#else
            await self?.startIrohIfNeeded(environment: environment)
#endif
        }
    }

    func refreshAfterForeground(
        environment: RoomReplicationEnvironment
    ) async -> RoomReplicationForegroundAction {
        if mode == .iroh {
            return await refreshIrohAfterForeground(environment: environment)
        }
        guard mode == .centralized else { return .none }
        let state = dependencies.centralizedState()
        guard state.isSignedIn else { return .none }
        if !state.isWorkspaceMutationBlocked { startCentralizedStreams() }
        return .synchronize
    }

    // R50-AP03: backend-owner room-fenced Iroh success. Releases only
    // on current-room start + sync with unchanged mode/room. Failed or stale refreshes stay fail-closed (.none).
    private func refreshIrohAfterForeground(
        environment: RoomReplicationEnvironment
    ) async -> RoomReplicationForegroundAction {
        await fencedIrohRoomSync {
            await self.irohForegroundSyncOutcome(environment: environment)
        }
    }

    // R55-AP02: one room sync for one Watch Finish that met the gate. On
    // iOS the service is stopped while the scene is inactive, so this sync
    // starts it for the command and stops it again if the scene is still
    // inactive. Same typed outcome and room fences as the foreground attempt.
    func syncForWatchFinish(
        environment: RoomReplicationEnvironment
    ) async -> RoomReplicationForegroundAction {
        guard mode == .iroh else { return .none }
        return await fencedIrohRoomSync {
            await self.watchFinishSyncOutcome(environment: environment)
        }
    }

    private func fencedIrohRoomSync(
        _ syncOutcome: () async -> RoomSyncOutcome
    ) async -> RoomReplicationForegroundAction {
        guard let roomID = dependencies.roomStore.activeSnapshot?.roomID else { return .none }
        let generation = modeGeneration
        let outcome = await syncOutcome()
        guard outcome.releasesForegroundGate else {
            // A failed start is captured at its own frame.
            if outcome != .startFailed { Self.reportForegroundSyncFailure() }
            return .none
        }
        guard mode == .iroh, modeGeneration == generation,
            dependencies.roomStore.activeSnapshot?.roomID == roomID
        else { return .none }
        return .irohRefreshed(roomID: roomID, modeGeneration: generation)
    }

    // R55-AP01: the foreground attempt has a typed outcome. The observer is
    // set before the start, so a gate that this attempt keeps is released by
    // the first later sync that ends in a releasing outcome.
    private func irohForegroundSyncOutcome(
        environment: RoomReplicationEnvironment
    ) async -> RoomSyncOutcome {
        await observeRoomSyncs()
        guard await startIrohIfNeeded(environment: environment) else { return .startFailed }
        return await service.foregroundSync()
    }

    private func watchFinishSyncOutcome(
        environment: RoomReplicationEnvironment
    ) async -> RoomSyncOutcome {
        guard let context = roomContext(environment: environment) else { return .startFailed }
        let started = await startService(context)
        let outcome: RoomSyncOutcome = started ? await service.foregroundSync() : .startFailed
#if os(iOS)
        if !sceneIsActive { await service.stop() }
#endif
        return outcome
    }

    // R55-AP08: a gate can be kept before any Iroh foreground attempt, for
    // example by a failed centralized foreground sync before the person
    // creates, joins or switches to a room. Every service start registers
    // the observer first, so the first room sync after the switch can
    // release that gate. Registered once: the service keeps one observer.
    private func observeRoomSyncs() async {
        guard !observesRoomSyncs else { return }
        observesRoomSyncs = true
        await service.observeSyncOutcomes { [weak self] roomID, outcome in
            self?.roomSyncFinished(roomID: roomID, outcome: outcome)
        }
    }

    private func startObservedService(_ context: IrohServiceContext) async throws -> String {
        await observeRoomSyncs()
        return try await service.start(context)
    }

    // Room-fenced like the foreground attempt: current mode, current room.
    // The gate owner decides whether a gate is still kept.
    private func roomSyncFinished(roomID: String, outcome: RoomSyncOutcome) {
        guard outcome.releasesForegroundGate, mode == .iroh,
            dependencies.roomStore.activeSnapshot?.roomID == roomID
        else { return }
        eventHandler(.roomSynchronized(roomID: roomID, modeGeneration: modeGeneration))
    }

    // R50-AP04: count-only diagnostics for the dark sync-false edge: the
    // sync kept the gate (no answer from the room service).
    // Fail-closed .none behavior unchanged; bounded by captureRecurring.
    private static func reportForegroundSyncFailure() {
        let diagnostic = IrohForegroundSyncDiagnostics()
        Self.logger.error("\(DiagnosticPrivacy.publicSummary(diagnostic), privacy: .public)")
        SentryCapture.captureRecurring(key: diagnostic.key, limit: 3, error: diagnostic)
    }

    func changeMode(
        to target: ReplicationMode,
        environment: RoomReplicationEnvironment
    ) async -> RoomReplicationTransition {
        guard target != mode else {
            if target == .iroh { scheduleIrohStartup(environment: environment) }
            return .unchanged
        }
        cancelEndpointStartup()
        let leavingCentralized = mode == .centralized && target != .centralized
        if leavingCentralized { quiesceCentralized() }
        let prepared = await prepareState(
            for: target,
            environment: environment,
            resumesCentralized: leavingCentralized
        )
        guard case .captured(let preparedState) = prepared else { return prepared }
        applyMode(target)
        return .modeChanged(target, preparedState)
    }

    private func prepareState(
        for target: ReplicationMode,
        environment: RoomReplicationEnvironment,
        resumesCentralized: Bool
    ) async -> RoomReplicationTransition {
        let lease = transitionLease
        var preparedState = dependencies.workspaceSnapshot().state
        if mode == .iroh {
            await service.stop()
            do {
                try requireTransitionLease(lease)
                preparedState = try dependencies.roomStore.captureAndSuspendActiveRoom(
                    from: dependencies.workspaceSnapshot().state
                )
            } catch {
                Self.logger.error("prepareState captureAndSuspend failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
                let failure = Self.failedTransition(error, during: .changeReplicationMode)
                await startIrohIfNeeded(environment: environment)
                if resumesCentralized { resumeCentralized() }
                return failure
            }
        }
        return activateTarget(
            target,
            state: preparedState,
            resumesCentralized: resumesCentralized
        )
    }

    private func activateTarget(
        _ target: ReplicationMode,
        state: PersistedTimerState,
        resumesCentralized: Bool
    ) -> RoomReplicationTransition {
        guard target == .iroh else { return .captured(state) }
        guard let roomID = dependencies.roomStore.preferredRoomID else {
            if resumesCentralized { resumeCentralized() }
            return .failed(String(localized: "Create or join an Iroh room before selecting Iroh mode."))
        }
        do {
            try dependencies.roomStore.replaceActiveReturnState(with: state)
            return .captured(try dependencies.roomStore.activateExistingRoom(
                roomID: roomID,
                returnState: state
            ))
        } catch {
            Self.logger.error("activateExistingRoom failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.capture(error)
            if resumesCentralized { resumeCentralized() }
            return .failed(UserFacingFailure.sentence(for: error, during: .changeReplicationMode))
        }
    }

    private func applyMode(_ target: ReplicationMode) {
        mode = target
        if target != .centralized { cancelCentralizedStreams() }
    }

    func createRoom(
        name rawName: String,
        environment: RoomReplicationEnvironment
    ) async -> RoomReplicationTransition {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.unicodeScalars.count <= 64 else {
            return .failed(String(localized: "Room name must be 64 characters or fewer."))
        }
        let resumesCentralized = mode == .centralized
        if resumesCentralized { quiesceCentralized() }
        do {
            return try await createPreparedRoom(
                name: name,
                environment: environment
            )
        } catch {
            let failure = Self.createFailureTransition(error)
            await service.stop()
            if resumesCentralized { resumeCentralized() }
            return failure
        }
    }

    // R55-AP04: a create whose endpoint start a stop or another start
    // replaced still fails for the user, but it is expected, not a report.
    private static func createFailureTransition(_ error: Error) -> RoomReplicationTransition {
        if logsStartNotOwned(error, during: "createRoom") {
            return .failed(UserFacingFailure.sentence(for: error, during: .createRoom))
        }
        logger.error("createRoom failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
        return failedTransition(error, during: .createRoom)
    }

    private func createPreparedRoom(
        name: String,
        environment: RoomReplicationEnvironment
    ) async throws -> RoomReplicationTransition {
        let lease = transitionLease
        let secret = dependencies.secureRandomBytes(32)
        let roomID = try IrohProtocolV1.roomID(for: secret)
        pendingDiscoveredTickets.removeValue(forKey: roomID)
        defer { pendingDiscoveredTickets.removeValue(forKey: roomID) }
        let initialTicket = try await startObservedService(context(
            roomID: roomID,
            secret: secret,
            environment: environment
        ))
        try requireTransitionLease(lease)
        let ticket = pendingDiscoveredTickets.removeValue(forKey: roomID) ?? initialTicket
        // R54-AP07: the invite is validated before anything is committed. A
        // ticket the codec rejects must leave no stored room and keep the
        // controller centralized, so the caller's catch can resume sync.
        let invite = try dependencies.encodeInvite(roomID, name.isEmpty ? nil : name, ticket, secret)
        let workspace = dependencies.workspaceSnapshot()
        let roomState = try dependencies.roomStore.createRoom(
            roomID: roomID,
            roomSecret: secret,
            name: name.isEmpty ? nil : name,
            returnState: workspaceToReturnTo(from: workspace.state),
            continuing: workspace.state,
            seed: workspace.seed
        )
        mode = .iroh
        cancelCentralizedStreams()
        return .roomCreated(
            roomState,
            invite: invite,
            status: .listening(endpointMark: String(ticket.suffix(6)))
        )
    }

    /// The workspace of an open room is not one to return to: that room holds
    /// the one it was opened from. The stored room can be open while the app is
    /// offline, after a launch that could not read it. Then `current` is this
    /// device's own workspace.
    private func workspaceToReturnTo(from current: PersistedTimerState) -> PersistedTimerState {
        guard mode == .iroh else { return current }
        return dependencies.roomStore.activeReturnState ?? current
    }

    func refreshInvite(environment: RoomReplicationEnvironment) async -> RoomReplicationTransition {
        guard let room = dependencies.roomStore.activeSnapshot,
              let secret = dependencies.roomStore.activeRoomSecret else { return .unchanged }
        do {
            await startIrohIfNeeded(environment: environment)
            let ticket = try await service.currentEndpointTicket()
            let invite = try dependencies.encodeInvite(room.roomID, room.roomName, ticket, secret)
            return .inviteRefreshed(invite)
        } catch {
            Self.logger.error("refreshInvite failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.capture(error)
            return .failed(UserFacingFailure.sentence(for: error, during: .createInvite))
        }
    }

    func joinRoom(
        inviteText: String,
        environment: RoomReplicationEnvironment
    ) async -> RoomReplicationTransition {
        let lease = transitionLease
        let resumesCentralized = mode == .centralized
        if resumesCentralized { quiesceCentralized() }
        var preparation: IrohRoomStore.JoinPreparation?
        do {
            let invite = try IrohRoomInvite.decode(
                inviteText.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            let returnState = dependencies.workspaceSnapshot().state
            let prepared = try prepareJoinedRoom(invite, state: returnState)
            if prepared.alreadyActive {
                if resumesCentralized { resumeCentralized() }
                return .failed(String(localized: "You're already in this room."))
            }
            preparation = prepared
            let context = context(roomID: invite.roomID, secret: invite.roomSecret, environment: environment)
            _ = try await startObservedService(context)
            try requireTransitionLease(lease)
            try await service.join(invite: invite)
            try requireTransitionLease(lease)
            let joined = try dependencies.roomStore.activateJoinedRoom(
                roomID: invite.roomID,
                returnState: dependencies.workspaceSnapshot().state
            )
            mode = .iroh
            cancelCentralizedStreams()
            return .roomJoined(joined)
        } catch {
            return await recoverFailedJoin(
                error,
                preparation: preparation,
                resumesCentralized: resumesCentralized,
                environment: environment
            )
        }
    }

    private func prepareJoinedRoom(
        _ invite: IrohRoomInvite, state: PersistedTimerState
    ) throws -> IrohRoomStore.JoinPreparation {
        try dependencies.roomStore.prepareJoinedRoom(
            roomID: invite.roomID,
            roomSecret: invite.roomSecret,
            name: invite.roomName,
            returnState: state,
            initialPeer: IrohPeer(
                endpointID: invite.endpointID,
                endpointTicket: invite.endpointTicket,
                deviceID: nil,
                displayName: nil,
                lastSeenAt: nil
            )
        )
    }

    private func recoverFailedJoin(
        _ error: Error,
        preparation: IrohRoomStore.JoinPreparation?,
        resumesCentralized: Bool,
        environment: RoomReplicationEnvironment
    ) async -> RoomReplicationTransition {
        Self.reportJoinFailure(error)
        if preparation != nil || mode != .iroh { await service.stop() }
        let rollbackDetail = preparation.flatMap { rollbackJoinPreparation($0) }
        if resumesCentralized { resumeCentralized() }
        if mode == .iroh { await startIrohIfNeeded(environment: environment) }
        let message = UserFacingFailure.sentence(for: error, during: .joinRoom)
        guard let rollbackDetail else {
            return error is RoomTransitionRevokedError ? .ownershipRevoked : .failed(message)
        }
        let joinSentence = message.hasSuffix(".") ? message : message + "."
        return .failed("\(joinSentence) \(rollbackDetail)")
    }

    // Returns the user-facing rollback failure detail, or nil when the
    // prepared join was rolled back.
    private func rollbackJoinPreparation(_ preparation: IrohRoomStore.JoinPreparation) -> String? {
        do {
            try dependencies.roomStore.rollbackJoinedRoom(preparation)
            return nil
        } catch {
            Self.logger.error("recoverFailedJoin rollback failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.capture(error)
            return String(
                localized: "room-join.rollback-failed",
                defaultValue: "Data from the unfinished join is still saved on this device. Restart Pomodorough, then try again."
            )
        }
    }

    // Join failures after invite decode are system failures (transport,
    // projection including duplicate genesis task IDs, retained-room
    // validation) and must log + capture like createRoom. User-dark:
    // cancelled tasks, joins revoked because sign-out owns the workspace,
    // malformed invites (bad paste), and joining a second room while one
    // is active ("Leave the current room"), and a start that a stop or
    // another start replaced (R55-AP04).
    private static func reportJoinFailure(_ error: Error) {
        if logsStartNotOwned(error, during: "joinRoom") { return }
        switch error {
        case is CancellationError, is RoomTransitionRevokedError, IrohProtocolError.invalidInvite:
            return
        case IrohProtocolError.outdatedInvite, IrohProtocolError.roomAlreadyActive:
            return
        default:
            Self.logger.error("joinRoom failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.capture(error)
        }
    }

    func leaveRoom(
        environment: RoomReplicationEnvironment
    ) async -> RoomReplicationTransition {
        guard mode == .iroh else { return .unchanged }
        let lease = transitionLease
        await service.stop()
        do {
            try requireTransitionLease(lease)
            let returned = try dependencies.roomStore.captureAndSuspendActiveRoom(
                from: dependencies.workspaceSnapshot().state
            )
            mode = .offline
            return .roomLeft(returned)
        } catch {
            Self.logger.error("leaveRoom captureAndSuspend failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            let failure = Self.failedTransition(error, during: .leaveRoom)
            await startIrohIfNeeded(environment: environment)
            return failure
        }
    }

    func revokeTransitions() {
        transitionLease += 1
    }

    private func requireTransitionLease(_ lease: Int) throws {
        guard lease == transitionLease else { throw RoomTransitionRevokedError() }
    }

    // A revoked lease means sign-out superseded the transition: an expected
    // outcome kept out of Sentry. Every other failure is captured.
    private static func failedTransition(
        _ error: Error,
        during operation: UserFacingFailure.Operation
    ) -> RoomReplicationTransition {
        guard !(error is RoomTransitionRevokedError) else { return .ownershipRevoked }
        SentryCapture.capture(error)
        return .failed(UserFacingFailure.sentence(for: error, during: operation))
    }

    func syncIroh(environment: RoomReplicationEnvironment) async {
        guard mode == .iroh else { return }
        await startIrohIfNeeded(environment: environment)
        await service.syncNow()
    }

    func captureLocalState(_ state: PersistedTimerState) -> RoomReplicationTransition {
        let durableState = dependencies.roomStore.activeRoomState
        do {
            let captured = try dependencies.roomStore.captureLocalOperations(from: state)
            Task { [service] in await service.syncNow() }
            return .captured(captured)
        } catch {
            Self.logger.error("captureLocalState captureLocalOperations failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.capture(error)
            return .captureFailed(
                durableState,
                message: UserFacingFailure.sentence(for: error, during: .changeWorkspace)
            )
        }
    }

    nonisolated static func secureRandomBytes(count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map {
            _ in UInt8.random(in: .min ... .max, using: &generator)
        })
    }

    func projectionTransition(for projection: RoomReplicationProjection) -> RoomReplicationTransition {
        guard mode == .iroh,
              dependencies.roomStore.activeRoomID == projection.roomID,
              let storedState = dependencies.roomStore.activeRoomState else { return .unchanged }
        var updated = storedState
        var errorMessage: String?
        if Self.advanceDefaultPhaseAfterCompletion(in: &updated) {
            do {
                updated = try dependencies.roomStore.captureLocalOperations(from: updated)
            } catch {
                Self.logger.error("projectionTransition captureLocalOperations failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
                SentryCapture.capture(error)
                errorMessage = UserFacingFailure.sentence(for: error, during: .changeTimer)
            }
        }
        return .projectionApplied(updated, errorMessage: errorMessage)
    }

    /// Launch-time counterpart of `projectionTransition`: advances the default
    /// phase after a completion, then captures the derived selection as local
    /// operations. A capture failure is logged + captured and carried to the
    /// caller as `errorMessage`; the advanced phase is still returned so the
    /// launch does not resurrect the completed phase.
    static func bootstrapRoomState(
        mode: ReplicationMode,
        localState: PersistedTimerState,
        roomStore: IrohRoomStore
    ) -> (mode: ReplicationMode, state: PersistedTimerState, errorMessage: String?) {
        guard mode == .iroh else { return (mode, localState, nil) }
        guard var roomState = roomStore.activeRoomState else { return (.offline, localState, nil) }
        // A capture starts the log of an older room, and the marks of the board are not read yet.
        if advanceDefaultPhaseAfterCompletion(in: &roomState), roomState.eventLogState != nil {
            do {
                _ = try roomStore.captureLocalOperations(from: roomState)
            } catch {
                Self.logger.error("bootstrapRoomState captureLocalOperations failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
                SentryCapture.capture(error)
                return (.iroh, roomState, UserFacingFailure.sentence(for: error, during: .changeTimer))
            }
        }
        return (.iroh, roomState, nil)
    }

    private static func advanceDefaultPhaseAfterCompletion(
        in state: inout PersistedTimerState
    ) -> Bool {
        guard !state.hasExplicitPhaseSelection,
              let timer = state.canonicalTimer,
              timer.status == .completed else { return false }
        let nextPhase: TimerPhase? = if timer.phase.isBreak {
            .focus
        } else {
            TimerSessionController.derivedNextPhase(
                from: state.history,
                on: timer.anchorAt
            )
        }
        guard let nextPhase, state.settings.selectedPhase != nextPhase else { return false }
        state.settings.selectedPhase = nextPhase
        return true
    }

    @discardableResult
    func startIrohIfNeeded(environment: RoomReplicationEnvironment) async -> Bool {
        guard let context = activeContext(environment: environment) else { return false }
        return await startService(context)
    }

    private func startService(_ context: IrohServiceContext) async -> Bool {
        do {
            _ = try await startObservedService(context)
            return true
        } catch {
            reportStartFailure(error, during: "startIrohIfNeeded")
            return false
        }
    }

    // R55-AP04: a start that a stop or a newer start replaced, or that shared
    // a failed start, is expected: the owner of that start reports its
    // outcome. Only the owner's failure marks the room unavailable.
    private func reportStartFailure(_ error: any Error, during site: String) {
        if Self.logsStartNotOwned(error, during: site) { return }
        Self.logger.error("\(site, privacy: .public) failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
        SentryCapture.capture(error)
        eventHandler(.statusChanged(.unavailable(error.localizedDescription)))
    }

    /// Logs a start that the service did not own as expected. Returns false,
    /// and logs nothing, for every other error.
    private static func logsStartNotOwned(_ error: any Error, during site: String) -> Bool {
        guard let notOwned = error as? IrohEndpointStartNotOwned else { return false }
        logger.notice("\(site, privacy: .public) not owned: \(notOwned.diagnosticReason, privacy: .public)")
        return true
    }

    func scheduleIrohStartup(environment: RoomReplicationEnvironment) {
        cancelEndpointStartup()
        guard let context = activeContext(environment: environment) else { return }
        endpointStartupTask = Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.startObservedService(context)
            } catch {
                guard !Task.isCancelled,
                      self.mode == .iroh,
                      self.dependencies.roomStore.activeRoomID == context.roomID else { return }
                self.reportStartFailure(error, during: "scheduleIrohStartup")
            }
        }
    }

    private func activeContext(environment: RoomReplicationEnvironment) -> IrohServiceContext? {
#if os(iOS)
        guard sceneIsActive else { return nil }
#endif
        return roomContext(environment: environment)
    }

    private func roomContext(environment: RoomReplicationEnvironment) -> IrohServiceContext? {
        guard !accountDeletionQuarantined,
              mode == .iroh,
              let room = dependencies.roomStore.activeSnapshot,
              let secret = dependencies.roomStore.activeRoomSecret else { return nil }
        return context(roomID: room.roomID, secret: secret, environment: environment)
    }

    private func context(
        roomID: String,
        secret: Data,
        environment: RoomReplicationEnvironment
    ) -> IrohServiceContext {
        IrohServiceContext(
            roomID: roomID,
            roomSecret: secret,
            displayName: environment.displayName
        )
    }

    private func cancelEndpointStartup() {
        endpointStartupTask?.cancel()
        endpointStartupTask = nil
    }

    func quiesceCentralized() {
        modeGeneration += 1
        retryTask?.cancel()
        retryTask = nil
        cancelCentralizedStreams()
        eventHandler(.centralizedQuiesced)
    }

    func resumeCentralized() {
        guard mode == .centralized else { return }
        let state = dependencies.centralizedState()
        guard state.isSignedIn else { return }
        startCentralizedStreams()
        Task { [weak self] in
            await self?.operationHandler(.synchronize(force: true, showsActivity: true))
        }
    }

    func cancelCentralizedStreams() {
        _ = cancelCentralizedStreamsRetainingRevisionTask()
    }

    private func cancelCentralizedStreamsRetainingRevisionTask() -> RevisionTaskHandle {
        revisionLifecycle.cancelCurrent()
        let revisionTask = RevisionTaskHandle(
            id: revisionStreamTaskID,
            task: revisionStreamTask
        )
        revisionTask.task?.cancel()
        revisionStreamTask = nil
        revisionStreamTaskID = nil
        isRevisionStreamConnected = false
        remotePollingTask?.cancel()
        remotePollingTask = nil
        return revisionTask
    }

    func resetCentralizedLifecycle() {
        revisionHints = RevisionHintCoalescer()
        eventLogFollowUpNeeded = false
        retryTask?.cancel()
        retryTask = nil
        cancelCentralizedStreams()
    }

    func quiesceForAccountDeletion() async {
        accountDeletionQuarantined = true
        revisionHints = RevisionHintCoalescer()
        eventLogFollowUpNeeded = false
        retryTask?.cancel()
        retryTask = nil
        let revisionTask = cancelCentralizedStreamsRetainingRevisionTask()
        let startup = endpointStartupTask
        startup?.cancel()
        endpointStartupTask = nil
        if revisionTask.id != RevisionTaskContext.id {
            await revisionTask.task?.value
        }
        await startup?.value
        await service.stop()
    }

    func completeAccountDeletion() {
        modeGeneration += 1
        applyMode(.offline)
        accountDeletionQuarantined = false
    }

    func rollbackAccountDeletion(
        environment: RoomReplicationEnvironment
    ) async -> RoomReplicationForegroundAction {
        guard accountDeletionQuarantined else { return .none }
        accountDeletionQuarantined = false
        if mode == .iroh {
            await startIrohIfNeeded(environment: environment)
            await service.syncNow()
            return .none
        }
        return resumeCentralizedStreamsIfEligible()
    }

    // Restarts centralized stream work after a quiesce that was rolled back,
    // only while this device still owns an active signed-in workspace.
    @discardableResult
    func resumeCentralizedStreamsIfEligible() -> RoomReplicationForegroundAction {
        guard mode == .centralized, sceneIsActive else { return .none }
        let state = dependencies.centralizedState()
        guard state.isSignedIn, !state.isWorkspaceMutationBlocked else { return .none }
        startCentralizedStreams()
        return .synchronize
    }

    func startCentralizedStreams() {
        startRevisionStream()
        startRemotePolling()
    }

    func startRemotePolling() {
        let state = dependencies.centralizedState()
        guard canStartCentralized(state), remotePollingTask == nil else { return }
        let owner = ownership(sessionGeneration: state.sessionGeneration)
        remotePollingTask = Task { [weak self] in await self?.pollingLoop(owner: owner) }
    }

    private func pollingLoop(owner: RoomReplicationOwnership) async {
        while !Task.isCancelled, ownsCurrent(owner) {
            let interval = RemotePolling.interval(
                isTimerActive: dependencies.centralizedState().isTimerActive,
                isStreamConnected: isRevisionStreamConnected
            )
            do {
                try await dependencies.sleep(.seconds(interval))
            } catch {
                return
            }
            guard !Task.isCancelled, ownsCurrent(owner) else { return }
            let state = dependencies.centralizedState()
            guard CentralizedPolling.shouldSync(
                isSceneActive: sceneIsActive,
                isSyncing: state.isSyncing
            ) else {
                // Backgrounded pollers stop (foreground restarts them);
                // a busy sync just skips this tick and retries next interval.
                guard sceneIsActive else { return }
                continue
            }
            await operationHandler(.synchronize(force: true, showsActivity: false))
        }
    }

    func startRevisionStream() {
        let state = dependencies.centralizedState()
        guard canStartCentralized(state),
              let streamID = revisionLifecycle.begin() else { return }
        let owner = ownership(sessionGeneration: state.sessionGeneration)
        let taskID = UUID()
        revisionStreamTaskID = taskID
        revisionStreamTask = Task { [weak self] in
            await RevisionTaskContext.$id.withValue(taskID) {
                await self?.revisionLoop(owner: owner, streamID: streamID)
            }
        }
    }

    private func revisionLoop(owner: RoomReplicationOwnership, streamID: UUID) async {
        var delay = 1.0
        // A replaced stream can still report a rate limit while this one waits to reconnect.
        while await waitForStreamCooldown(owner), !Task.isCancelled, ownsCurrent(owner, streamID: streamID) {
            let result = await consumeRevisionEvents(owner: owner, streamID: streamID, delay: delay)
            guard case .reconnect(let nextDelay) = result,
                  await waitForRevisionReconnect(.seconds(nextDelay)) else { return }
            delay = min(nextDelay * 2, 30)
        }
    }

    private func consumeRevisionEvents(
        owner: RoomReplicationOwnership,
        streamID: UUID,
        delay: Double
    ) async -> RevisionConnectionResult {
        // A cancelled stream may end after its replacement connected.
        defer { if revisionLifecycle.owns(streamID) { isRevisionStreamConnected = false } }
        if dependencies.centralizedState().eventLogActive,
           let eventLogHeadEvents = dependencies.eventLogHeadEvents {
            return await consumeEventLogHeadEvents(
                owner: owner,
                streamID: streamID,
                delay: delay,
                openStream: eventLogHeadEvents
            )
        }
        var nextDelay = delay
        do {
            let events = try await dependencies.revisionEvents()
            for try await revision in events {
                guard !Task.isCancelled, ownsCurrent(owner, streamID: streamID) else { return .stop }
                isRevisionStreamConnected = true
                nextDelay = 1
                await receiveRevisionHint(revision)
            }
            return .reconnect(after: nextDelay)
        } catch is CancellationError {
            return .stop
        } catch AppError.unauthorized {
            return await handleUnauthorizedRevisionStream(owner: owner, streamID: streamID)
        } catch let rateLimited as RevisionStreamRateLimitError {
            return backOffAfterRateLimit(rateLimited, owner: owner, streamID: streamID, delay: nextDelay)
        } catch {
            guard ownsCurrent(owner, streamID: streamID), !Task.isCancelled else { return .stop }
            Self.logger.error("revision stream failed, reconnecting: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            // AP123: this loop recurs, so capped counting keeps distinct
            // recurrences visible instead of collapsing to the first.
            SentryCapture.captureRecurring(key: "revision-stream", error: error)
            return .reconnect(after: nextDelay)
        }
    }

    private func consumeEventLogHeadEvents(
        owner: RoomReplicationOwnership,
        streamID: UUID,
        delay: Double,
        openStream: @Sendable () async throws -> AsyncThrowingStream<EventLogHeadHint, Error>
    ) async -> RevisionConnectionResult {
        var nextDelay = delay
        do {
            let events = try await openStream()
            for try await hint in events {
                guard !Task.isCancelled, ownsCurrent(owner, streamID: streamID) else { return .stop }
                isRevisionStreamConnected = true
                nextDelay = 1
                await receiveEventLogHeadHint(hint)
            }
            return .reconnect(after: nextDelay)
        } catch is CancellationError {
            return .stop
        } catch AppError.unauthorized {
            return await handleUnauthorizedRevisionStream(owner: owner, streamID: streamID)
        } catch let rateLimited as RevisionStreamRateLimitError {
            return backOffAfterRateLimit(rateLimited, owner: owner, streamID: streamID, delay: nextDelay)
        } catch {
            guard ownsCurrent(owner, streamID: streamID), !Task.isCancelled else { return .stop }
            Self.logger.error("event log stream failed, reconnecting: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.captureRecurring(key: "event-log-stream", error: error)
            return .reconnect(after: nextDelay)
        }
    }

    func receiveEventLogHeadHint(_ hint: EventLogHeadHint) async {
        let state = dependencies.centralizedState()
        guard hint.logEpoch != state.eventLogEpoch || hint.headSeq > state.eventLogLastSeq else { return }
        if state.isSyncing {
            eventLogFollowUpNeeded = true
            return
        }
        eventLogFollowUpNeeded = false
        await operationHandler(.synchronize(force: true, showsActivity: true))
    }

    private func backOffAfterRateLimit(
        _ error: RevisionStreamRateLimitError,
        owner: RoomReplicationOwnership,
        streamID: UUID,
        delay: Double
    ) -> RevisionConnectionResult {
        // A late answer to a signed-out session must not replace the current session's cooldown.
        guard owner.sessionGeneration == dependencies.centralizedState().sessionGeneration else { return .stop }
        let backoff = max(delay, error.retryAfterSeconds ?? 30)
        extendStreamCooldown(
            sessionGeneration: owner.sessionGeneration,
            to: dependencies.now().advanced(by: .seconds(backoff))
        )
        guard ownsCurrent(owner, streamID: streamID), !Task.isCancelled else { return .stop }
        Self.logger.warning("revision stream rate limited, backing off \(backoff, privacy: .public)s")
        return .reconnect(after: backoff)
    }

    private func handleUnauthorizedRevisionStream(
        owner: RoomReplicationOwnership,
        streamID: UUID
    ) async -> RevisionConnectionResult {
        guard ownsCurrent(owner, streamID: streamID) else { return .stop }
        await operationHandler(.unauthorized(sessionGeneration: owner.sessionGeneration))
        return .stop
    }

    /// The server has several limits. A late answer with a shorter wait must not shorten the active one.
    private func extendStreamCooldown(sessionGeneration: Int, to end: ContinuousClock.Instant) {
        if let active = streamCooldown, active.sessionGeneration == sessionGeneration, active.end >= end { return }
        streamCooldown = StreamCooldown(sessionGeneration: sessionGeneration, end: end)
    }

    private func waitForStreamCooldown(_ owner: RoomReplicationOwnership) async -> Bool {
        // A late answer can extend the cooldown during the wait, so read it again after each one.
        while let cooldown = streamCooldown, cooldown.sessionGeneration == owner.sessionGeneration {
            let remaining = dependencies.now().duration(to: cooldown.end)
            guard remaining > .zero else { return true }
            guard await waitForRevisionReconnect(remaining) else { return false }
        }
        return true
    }

    private func waitForRevisionReconnect(_ delay: Duration) async -> Bool {
        do {
            try await dependencies.sleep(delay)
            return true
        } catch {
            return false
        }
    }

    func receiveRevisionHint(_ revision: Int64) async {
        let state = dependencies.centralizedState()
        if revisionHints.receive(
            revision,
            localRevision: state.localRevision,
            isSyncing: state.isSyncing
        ) {
            await operationHandler(.synchronize(force: true, showsActivity: true))
        }
    }

    func consumeRevisionFollowUp() -> Bool {
        let v1FollowUp = revisionHints.consumeFollowUp(
            localRevision: dependencies.centralizedState().localRevision
        )
        let v2FollowUp = eventLogFollowUpNeeded
        eventLogFollowUpNeeded = false
        return v1FollowUp || v2FollowUp
    }

    func scheduleRetry() {
        guard retryTask == nil || retryTask?.isCancelled == true else { return }
        let owner = dependencies.centralizedState().sessionGeneration
        retryTask = Task { [weak self] in await self?.retryAfterDelay(sessionGeneration: owner) }
    }

    private func retryAfterDelay(sessionGeneration: Int) async {
        do {
            try await dependencies.sleep(dependencies.retryDelay)
        } catch {
            return
        }
        guard !Task.isCancelled else { return }
        retryTask = nil
        let state = dependencies.centralizedState()
        guard state.sessionGeneration == sessionGeneration else { return }
        await operationHandler(.retry(
            sessionGeneration: sessionGeneration,
            resolvesHistory: state.isHistoryResolutionBlocking
        ))
    }

    func cancelRetry() {
        retryTask?.cancel()
        retryTask = nil
    }

    private func canStartCentralized(_ state: RoomReplicationCentralizedState) -> Bool {
        mode == .centralized
            && state.isSignedIn
            && !state.isWorkspaceMutationBlocked
            && state.isSessionVerified
            && revisionLifecycle.isActive
    }

    private func ownsCurrent(_ owner: RoomReplicationOwnership, streamID: UUID? = nil) -> Bool {
        let state = dependencies.centralizedState()
        guard owns(owner, sessionGeneration: state.sessionGeneration), state.isSignedIn else { return false }
        return streamID.map(revisionLifecycle.owns) ?? revisionLifecycle.isActive
    }
}

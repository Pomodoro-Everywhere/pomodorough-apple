import Foundation
import Observation
import OSLog
#if os(macOS)
import AppKit
#endif

private enum AccountDeletionPurgeState: String {
    case prepared
    case remoteCommitted = "remote_committed"
}

/// Durable-write step that failed without a thrown error (UserDefaults
/// read-back mismatch during account-deletion cleanup). Closed step taxonomy:
/// Sentry groups one issue per failed write without carrying raw text.
struct AccountDeletionDurableWriteError: Error, Sendable, FixedTaxonomyDiagnostic {
    enum Step: String, Sendable, CaseIterable {
        case replicationMode = "replication-mode"
        case roomIDs = "room-ids"
        case deletionState = "deletion-state"
    }

    let step: Step

    var diagnosticIdentity: String { "AccountDeletion.durableWrite" }
    var diagnosticDescription: String { step.rawValue }
}

extension AccountDeletionDurableWriteError: LocalizedError {
    var errorDescription: String? { step.rawValue }
}

private struct InitialAppState {
    let transition: AppStatePersistenceCoordinator.LoadTransition
    let replicationMode: ReplicationMode
    let physicalAnchor: (wall: Date, uptime: TimeInterval)?
    let needsPermissionIntroduction: Bool
}

private struct AccountDeletionRecovery {
    let record: AccountDeletionJournal.Record?
    let purgeState: AccountDeletionPurgeState?
}

private struct AppModelStartup {
    let accountDeletionJournal: AccountDeletionJournal?
    let timerSessionController: TimerSessionController
    let persistence: AppStatePersistenceCoordinator
    let sealedHistory: SealedHistory
    let initialState: InitialAppState
    let accountDeletionRecovery: AccountDeletionRecovery
}

private struct AppModelCoordinators {
    let workspaceMutationController: SynchronizedWorkspaceMutationController
    let accountSessionCoordinator: CentralizedAccountSessionCoordinator
    let alarmEffectCoordinator: AlarmEffectCoordinator
}

struct SyncFailureDiagnostics: Error, LocalizedError, Sendable, FixedTaxonomyDiagnostic {
    enum Stage: String, Sendable { case preSend, possibleDelivery, reconciliation, commit }
    enum Rollback: String, Sendable { case restored, snapshotChanged, deliveryPossible, notEligible, persistenceFailed }
    enum Reason: String, Sendable { case cancelled, transport, core, invalidResponse, invalidLocalClock, batch, other }
    let stage: Stage
    let rollback: Rollback
    let reason: Reason
    let pending: [Int]
    let hasClaim: Bool

    init(error: Error, stage: Stage, rollback: Rollback, state: PersistedTimerState) {
        self.stage = stage
        self.rollback = rollback
        reason = Self.reason(for: error)
        pending = [state.pendingCommands.count, state.pendingTaskOperations.count,
                   state.pendingDurationOperations.count, state.pendingAutoStartOperations.count,
                   state.pendingSelectedTaskOperations.count]
        hasClaim = state.outgoingSyncClaim != nil
    }

    private static func reason(for error: Error) -> Reason {
        switch error {
        case is CancellationError: .cancelled
        case let transport as URLError: transport.code == .cancelled ? .cancelled : .transport
        case is SharedCoreError: .core
        case AppError.invalidResponse: .invalidResponse
        case AppError.invalidLocalClock: .invalidLocalClock
        case is SyncBatchPlanError: .batch
        default: .other
        }
    }

    var key: String { "sync-boundary-\(stage.rawValue)-\(rollback.rawValue)-\(reason.rawValue)" }
    var warrantsCapture: Bool { reason == .core || reason == .invalidResponse || reason == .batch }
    var errorDescription: String? {
        "sync stage=\(stage.rawValue) rollback=\(rollback.rawValue) reason=\(reason.rawValue) "
            + "pending=\(pending.map(String.init).joined(separator: "/")) claim=\(hasClaim) "
            + "core=\(WorkspaceIntentProvenance.current().prefix(160))"
    }
    var diagnosticIdentity: String { "Sync.boundary" }
    var diagnosticDescription: String { errorDescription ?? diagnosticIdentity }

    struct Budget {
        private var counts: [String: Int] = [:]
        mutating func record(_ diagnostic: SyncFailureDiagnostics) -> Bool {
            let count = counts[diagnostic.key, default: 0]
            guard count < 3 else { return false }
            counts[diagnostic.key] = count + 1
            return true
        }
    }
}

// R50-AP01: bounded account-switch confirm outcome. Counts only, no
// account IDs, titles, credentials, or payloads.
struct AccountSwitchConfirmDiagnostics: Error, LocalizedError, Sendable, FixedTaxonomyDiagnostic {
    enum Outcome: String, Sendable { case failed, uncertain }
    let outcome: Outcome
    let quarantined: Bool
    let pendingOperations: Int

    var key: String { "account-switch-confirm-\(outcome.rawValue)" }
    var errorDescription: String? {
        "account-switch stage=confirm outcome=\(outcome.rawValue) "
            + "quarantined=\(quarantined) pending=\(pendingOperations)"
    }
    var diagnosticIdentity: String { "AccountSwitch.confirm" }
    var diagnosticDescription: String { errorDescription ?? diagnosticIdentity }
}

// R51-AP02: bounded account-switch cancel stage/outcome. Fixed stage
// and outcome with quarantine and pending counts only. No titles,
// account IDs, credentials, file payloads, or transport text.
struct AccountSwitchCancelDiagnostics: Error, LocalizedError, Sendable, FixedTaxonomyDiagnostic {
    enum Stage: String, Sendable { case credentials, persist }
    enum Outcome: String, Sendable { case failed, uncertain }
    let stage: Stage
    let outcome: Outcome
    let quarantined: Bool
    let pendingOperations: Int

    var key: String { "account-switch-cancel-\(stage.rawValue)-\(outcome.rawValue)" }
    var errorDescription: String? {
        "account-switch stage=cancel phase=\(stage.rawValue) outcome=\(outcome.rawValue) "
            + "quarantined=\(quarantined) pending=\(pendingOperations)"
    }
    var diagnosticIdentity: String { "AccountSwitch.cancel" }
    var diagnosticDescription: String { errorDescription ?? diagnosticIdentity }
}

// R51-AP01: bounded sign-out stage/outcome. Fixed stage and outcome
// with quarantine and pending counts only. No titles, account IDs,
// credentials, file payloads, or transport text.
struct SignOutDiagnostics: Error, LocalizedError, Sendable, FixedTaxonomyDiagnostic {
    enum Stage: String, Sendable { case snapshot, localSnapshot, roomSnapshot, credentials, publish }
    enum Outcome: String, Sendable { case failed, uncertain }
    let stage: Stage
    let outcome: Outcome
    let quarantined: Bool
    let pendingOperations: Int

    var key: String { "sign-out-\(stage.rawValue)-\(outcome.rawValue)" }
    var errorDescription: String? {
        "sign-out stage=\(stage.rawValue) outcome=\(outcome.rawValue) "
            + "quarantined=\(quarantined) pending=\(pendingOperations)"
    }
    var diagnosticIdentity: String { "SignOut.stage" }
    var diagnosticDescription: String { errorDescription ?? diagnosticIdentity }
}

// R52-AP02: bounded sign-out mutation-refusal outcome. Pending count
// only; no titles, account IDs, credentials, or transport text.
struct SignOutMutationRefusedDiagnostics: Error, LocalizedError, Sendable, FixedTaxonomyDiagnostic {
    let pendingOperations: Int

    var key: String { "sign-out-mutation-refused" }
    var errorDescription: String? {
        "sign-out stage=mutation outcome=refused pending=\(pendingOperations)"
    }
    var diagnosticIdentity: String { "SignOut.mutationRefused" }
    var diagnosticDescription: String { errorDescription ?? diagnosticIdentity }
}

// R50-AP02: bounded bootstrap install outcome. Counts only, no timer
// IDs, titles, account IDs, or response bodies.
struct BootstrapInstallDiagnostics: Error, LocalizedError, Sendable, FixedTaxonomyDiagnostic {
    enum Outcome: String, Sendable { case failed, uncertain }
    let outcome: Outcome
    let quarantined: Bool
    let pendingOperations: Int

    var key: String { "bootstrap-install-\(outcome.rawValue)" }
    var errorDescription: String? {
        "bootstrap stage=install outcome=\(outcome.rawValue) "
            + "quarantined=\(quarantined) pending=\(pendingOperations)"
    }
    var diagnosticIdentity: String { "Bootstrap.install" }
    var diagnosticDescription: String { errorDescription ?? diagnosticIdentity }
}

// R50-AP03: bounded Iroh foreground refresh outcome. Backend and gate
// transition only, no room IDs, invites, secrets, or timer IDs.
struct IrohForegroundRefreshDiagnostics: Error, LocalizedError, Sendable, FixedTaxonomyDiagnostic {
    enum Outcome: String, Sendable { case released, retained }
    let outcome: Outcome
    let backend = "iroh"

    var key: String { "iroh-foreground-refresh-\(outcome.rawValue)" }
    var errorDescription: String? {
        "foreground backend=\(backend) outcome=\(outcome.rawValue)"
    }
    var diagnosticIdentity: String { "Iroh.foregroundRefresh" }
    var diagnosticDescription: String { errorDescription ?? diagnosticIdentity }
}

@MainActor
private final class SyncDeliveryAttempt {
    var stage = SyncFailureDiagnostics.Stage.preSend
}

@MainActor
@Observable
final class AppModel {
    typealias SessionState = AccountSessionState
    typealias HistoryResolutionState = AccountHistoryResolutionState

    private static let logger = Logger(
        subsystem: "me.egigoka.pomodorough",
        category: "AppModel"
    )
    private let api: APIClient
    private let defaults: UserDefaults
    private let persistence: AppStatePersistenceCoordinator
    private let sealedHistory: SealedHistory
    private let googleIdentityProvider: any GoogleIdentityProviding
    private let accountDeletionJournal: AccountDeletionJournal?
    private let roomStore: IrohRoomStore
    private let endpointKeyStore: any IrohEndpointKeyStoring
    private let roomServiceFactory: (@MainActor @Sendable (RoomReplicationController.ServiceHandlers) -> any RoomReplicationServing)?
    private let alarmScheduler: any TimerAlarmScheduling
    private let completionScheduler: TimerCompletionScheduler
    private let retryDelay: Duration
    private let now: () -> Date
    private let uptime: () -> TimeInterval
    private let timerSessionController: TimerSessionController
    private let workspaceMutationController: SynchronizedWorkspaceMutationController
    private var accountSessionCoordinator: CentralizedAccountSessionCoordinator
    private let statePublisher = AppStatePublisher()
    private let alarmEffectCoordinator: AlarmEffectCoordinator
    private let taskIdentityCoreProvider: @MainActor () throws -> SharedCore
    private var timerState: PersistedTimerState {
        didSet {
            if oldValue.knownTasks != timerState.knownTasks {
                taskLookupVersion &+= 1
                knownTasksRevision &+= 1
            }
        }
    }
    private var accountDeletionPurgeState: AccountDeletionPurgeState?
    private var accountDeletionRecord: AccountDeletionJournal.Record?
    @ObservationIgnored private var derivedCache = AppStateDerivedCache()
    @ObservationIgnored private var historyVersion = 0
    @ObservationIgnored private var tasksVersion = 0
    @ObservationIgnored private var taskLookupVersion = 0
    @ObservationIgnored private var cachedWatchWorkspaceGeneration: UUID?
    private var knownTasksRevision = 0
    @ObservationIgnored private var alarmOperationTask: Task<Void, Never>?
    @ObservationIgnored private var timerCompletionTask: Task<Void, Never>?
    @ObservationIgnored private var flowZeroAlertTask: Task<Void, Never>?
    @ObservationIgnored private var flowZeroAlertedTimerIDs: Set<String> = []
    @ObservationIgnored private var scheduledCompletionTimer: CanonicalTimer?
    @ObservationIgnored private var timerCompletionSuspensions = 0
    nonisolated enum DeferredTimerControl: Codable, Equatable, Sendable {
        case start(TimerPhase, UUID?, Int64, Int64?, Bool)
        case pause(timerID: String, at: Date)
        case resume(timerID: String, at: Date)
        case cancel(timerID: String, at: Date)
        case finish(timerID: String, at: Date)

        func repeats(_ next: Self) -> Bool {
            switch (self, next) {
            case (.pause(let oldID, _), .pause(let newID, _)) where oldID == newID,
                 (.resume(let oldID, _), .resume(let newID, _)) where oldID == newID,
                 (.cancel(let oldID, _), .cancel(let newID, _)) where oldID == newID,
                 (.finish(let oldID, _), .finish(let newID, _)) where oldID == newID:
                return true
            default:
                return self == next
            }
        }
    }

    nonisolated struct TimerTap: Codable, Equatable, Sendable {
        let control: DeferredTimerControl
        let localDate: Date
        let uptime: TimeInterval
        private static let processID = UUID()
        private var capturedIn: UUID? = TimerTap.processID
        private(set) var id: UUID? = UUID()
        var requiresPermit: Bool?
        var lastCompletedTimerID: String?
        var knownTimerIDs: Set<String>?

        // Across launches use the trusted clock's bounded wall-time recovery.
        var replayUptime: TimeInterval { capturedIn == Self.processID ? uptime : -1 }

        init(control: DeferredTimerControl, localDate: Date, uptime: TimeInterval) {
            self.control = control
            self.localDate = localDate
            self.uptime = uptime
        }
    }

    private var startControl: DeferredTimerControl {
        startControl(plannedDurationMs: nil, openEnded: resolvedOpenEndedForStart(nil))
    }

    private func startControl(plannedDurationMs: Int64?, openEnded: Bool) -> DeferredTimerControl {
        .start(selectedPhase, selectedTaskID, timerState.effectiveDurationMs(for: selectedPhase), plannedDurationMs, openEnded)
    }

    private func resolvedOpenEndedForStart(_ explicit: Bool?) -> Bool {
        guard selectedPhase == .focus else { return false }
        return (explicit ?? false) || FlowModePreference.isEnabled(in: defaults)
    }

    @ObservationIgnored private var centralizedSyncTask: Task<Bool, Never>?
    @ObservationIgnored private var centralizedSyncTaskID: UUID?
    private var deferredTimerControl: TimerTap? {
        get { timerState.deferredTimerControl }
        set { timerState.deferredTimerControl = newValue }
    }
#if DEBUG
    @ObservationIgnored private var centralizedReplicationStoppedForTesting = false
#endif
    @ObservationIgnored private var syncFailureDiagnosticBudget = SyncFailureDiagnostics.Budget()
    @ObservationIgnored private var completionQueuedFor: String?
    @ObservationIgnored private var physicalAnchor: (wall: Date, uptime: TimeInterval)?
    @ObservationIgnored private var taskIdentityCore: SharedCore?
    private var projectedAutoStartBreaks = false
    private var projectedSelectedTaskID: UUID?
    @ObservationIgnored private var sceneIsActive = false
    @ObservationIgnored private var foregroundSyncPending = false
    @ObservationIgnored private var hasLeftForeground = false
    /// Counts departures from and returns to the foreground. A sync releases the
    /// gate only if it started after the latest of them.
    @ObservationIgnored private var sceneChangeCount = 0
    @ObservationIgnored private var syncStartSceneChangeCount = 0
    /// True from a background wake until the scene is active again. Later remote
    /// changes may not wake the app, so no sync releases the gate in that time.
    @ObservationIgnored private var wakeHoldsForegroundGate = false
    @ObservationIgnored private var activeRestore: SharedRestore?
    @ObservationIgnored private var installIdentityResolved = false
    @ObservationIgnored private lazy var backgroundSyncCoordinator = BackgroundSyncCoordinator { [weak self] in
        guard let self else { return false }
        return await self.performBackgroundSync()
    }
    @ObservationIgnored private var watchFinishAttempt: WatchFinishAttempt?
    @ObservationIgnored private var watchCommandRefusal: WatchCommandRefusalRecord?
    @ObservationIgnored private lazy var roomReplicationController = makeRoomReplicationController()
    @ObservationIgnored let watchSync = WatchSyncService()

    private(set) var sessionState: SessionState = .restoring
    private(set) var canonicalTimer: CanonicalTimer? {
        didSet {
            guard let timer = canonicalTimer, let start = timer.lastIntent, start.type == .start,
                  historyStarts[timer.id] != start.occurredAt else { return }
            historyStarts[timer.id] = start.occurredAt
            defaults.set(historyStarts, forKey: Self.historyStartsKey)
        }
    }
    private static let historyStartsKey = "observed-session-starts-v1"
    private(set) var historyStarts: [String: Date] = [:]
    private(set) var taskBoardOrder: [UUID] = []
    private(set) var taskBoardPlan = TaskBoardPlan()
    var dayPlanState = DayPlanState()
    var taskBoardDone: Set<UUID> { taskBoardPlan.done }
    private(set) var lastAccountSync: Date?
    private(set) var completionSyncFailed = false
    private(set) var planSyncFailed = false
    /// A 401 ended the session. Cleared by the next sign-in or a sign-out.
    private(set) var signInExpired = false
    private var supportsTaskCompletionSync: Bool?
    private var supportsTaskPlanSync: Bool?
    private var supportsOpenEndedSync: Bool?
    /// IOS27-23: the person used a timer control in this process, from the
    /// Timer screen, the menu bar, a widget link or the Watch. A timer change
    /// that sync or automatic completion delivers leaves it false. It never
    /// resets and is not persisted: a new launch starts with no interaction.
    /// IOS27-24: a focus task chosen on the Tasks screen, a task board edit
    /// and every Pattern setting (phase, durations, auto-start) are not timer
    /// controls. A phase or focus task choice counts only when its call site
    /// names `TimerSelectionSurface.timerControls`.
    private(set) var timerControlUsedInProcess = false
    private(set) var history: [HistoryItem] = [] {
        didSet { historyVersion &+= 1 }
    }
    private(set) var tasks: [FocusTask] = [] {
        didSet {
            tasksVersion &+= 1
            taskLookupVersion &+= 1
        }
    }
    private(set) var isWorking = false
    // R52-AP02: sign-out transition fence. Set synchronously in signOut()
    // before the async transition starts; cleared when persistLogoutThenReset
    // returns on every path, so it covers precommit, credential detachment,
    // failure recovery, and final publication.
    private var isSignOutTransitionActive = false
    private(set) var isSyncing = false
    private(set) var isOffline = false
    private(set) var conflictMessage: String?
    private(set) var historyResolutionState: HistoryResolutionState = .none
    private(set) var isHistoryResolutionOfflineEscapeActive = false
    private(set) var localHistoryResolutionCount = 0
    private(set) var remoteHistoryResolutionCount = 0
    private(set) var accountPreview: CentralizedAccountSessionCoordinator.HistoryPreview?
    var localPreview: CentralizedAccountSessionCoordinator.HistoryPreview {
        .init(tasks: tasks, sessionCount: history.count, settings: timerState.settings)
    }
    var uncoveredLocalContent: UncoveredLocalContent? { timerState.uncoveredLocalContent }
    private(set) var needsPermissionIntroduction = false
    private(set) var replicationMode: ReplicationMode
    private(set) var irohStatus: IrohConnectionStatus = .stopped
    private(set) var roomInvite: String?
    private(set) var completionAlertTimerID: String?
    private(set) var flowZeroAlertTimerID: String?
    private(set) var isIrohRoomLeaveConfirmationPresented = false
    /// A requested room leave that the person has neither confirmed nor
    /// cancelled. It outlives the dialog's dismissal, so the Leave button
    /// works whichever of dismissal and button action SwiftUI runs first.
    private var isIrohRoomLeaveAwaitingDecision = false
    private(set) var isLeavingIrohRoom = false
    private(set) var snapshotLoadFailure: AppStatePersistenceCoordinator.SnapshotLoadFailure?
    private(set) var hasOversizedSavedSyncClaim = false
    var errorMessage: String?
    /// The Account sheet shows `errorMessage` itself while it is open.
    var errorAlertHost = ErrorAlertHost.root
    /// Task deletion waiting out its undo window on the Tasks board. The
    /// model owns it so that a start or a focus-task selection from any
    /// surface (menu bar, Watch, widget link) cannot act on the hidden task.
    /// Its marker lives in the same key-value store as the workspace.
    @ObservationIgnored private(set) lazy var pendingTaskDeletion = PendingTaskDeletion(
        markers: TaskDeletionMarkerStore(defaults: defaults)
    )
#if os(macOS)
    @ObservationIgnored private var applicationTerminationObserver: (any NSObjectProtocol)?
#endif

    init(
        api: APIClient = APIClient(),
        defaults: UserDefaults = DefaultStorageLocation.defaults,
        accountDeletionJournal: AccountDeletionJournal? = nil,
        durableLocalStore: AtomicDurableFileStore? = nil,
        roomStore: IrohRoomStore = IrohRoomStore(),
        endpointKeyStore: any IrohEndpointKeyStoring = IrohEndpointKeychainStore(),
        roomServiceFactory: (@MainActor @Sendable (RoomReplicationController.ServiceHandlers) -> any RoomReplicationServing)? = nil,
        alarmScheduler: (any TimerAlarmScheduling)? = nil,
        completionScheduler: TimerCompletionScheduler = TimerCompletionScheduler(),
        googleIdentityProvider: any GoogleIdentityProviding = GoogleIdentityProviderDefault.resolve(),
        retryDelay: Duration = .seconds(5),
        now: @escaping () -> Date = { .now },
        uptime: @escaping () -> TimeInterval = { MonotonicClock.continuousUptime() },
        sharedCoreProvider: @escaping @MainActor () throws -> SharedCore = { try SharedCore.bundled() }
    ) {
        let startup = Self.makeStartup(
            defaults: defaults, accountDeletionJournal: accountDeletionJournal, durableLocalStore: durableLocalStore,
            roomStore: roomStore, now: now, uptime: uptime, sharedCoreProvider: sharedCoreProvider)
        self.api = api
        self.defaults = defaults
        persistence = startup.persistence
        sealedHistory = startup.sealedHistory
        self.googleIdentityProvider = googleIdentityProvider
        self.accountDeletionJournal = startup.accountDeletionJournal
        self.roomStore = roomStore
        self.endpointKeyStore = endpointKeyStore
        self.roomServiceFactory = roomServiceFactory
        self.alarmScheduler = alarmScheduler ?? TimerAlarmScheduler()
        self.completionScheduler = completionScheduler
        self.retryDelay = retryDelay
        self.now = now
        self.uptime = uptime
        timerSessionController = startup.timerSessionController
        let coordinators = Self.makeCoordinators(
            api: api, googleIdentityProvider: googleIdentityProvider, retryDelay: retryDelay,
            sharedCoreProvider: sharedCoreProvider, startup: startup, roomStore: roomStore)
        workspaceMutationController = coordinators.workspaceMutationController
        accountSessionCoordinator = coordinators.accountSessionCoordinator
        alarmEffectCoordinator = coordinators.alarmEffectCoordinator
        taskIdentityCoreProvider = sharedCoreProvider
        replicationMode = startup.initialState.replicationMode
        timerState = startup.initialState.transition.state
        accountDeletionRecord = startup.accountDeletionRecovery.record
        accountDeletionPurgeState = startup.accountDeletionRecovery.purgeState
        physicalAnchor = startup.initialState.physicalAnchor
        needsPermissionIntroduction = startup.initialState.needsPermissionIntroduction
        restoreInitialState(startup.initialState.transition)
        watchSync.attach(self, defaults: defaults)
    }

    private static func makeStartup(
        defaults: UserDefaults,
        accountDeletionJournal: AccountDeletionJournal?,
        durableLocalStore: AtomicDurableFileStore?,
        roomStore: IrohRoomStore,
        now: () -> Date,
        uptime: () -> TimeInterval,
        sharedCoreProvider: @escaping @MainActor () throws -> SharedCore
    ) -> AppModelStartup {
        let usesProductionStorage = defaults === DefaultStorageLocation.defaults
        let journal = accountDeletionJournal ?? (usesProductionStorage
            ? AccountDeletionJournal(fileURL: productionStorageURL("account-deletion-v1.json"))
            : nil)
        let localStore = durableLocalStore ?? (usesProductionStorage
            ? AtomicDurableFileStore(fileURL: productionStorageURL("timer-state-v2.json"))
            : nil)
        let timerController = TimerSessionController(sharedCoreProvider: sharedCoreProvider)
        let persistence = AppStatePersistenceCoordinator(
            defaults: defaults,
            durableLocalStore: localStore
        )
        return AppModelStartup(
            accountDeletionJournal: journal,
            timerSessionController: timerController,
            persistence: persistence,
            sealedHistory: SealedHistory(store: HistorySegmentStore(besides: localStore?.fileURL)),
            initialState: loadInitialState(
                defaults: defaults, roomStore: roomStore, persistence: persistence,
                now: now, uptime: uptime
            ),
            accountDeletionRecovery: loadAccountDeletionRecovery(
                journal: journal, defaults: defaults, roomStore: roomStore
            )
        )
    }

    private static func makeCoordinators(
        api: APIClient,
        googleIdentityProvider: any GoogleIdentityProviding,
        retryDelay: Duration,
        sharedCoreProvider: @escaping @MainActor () throws -> SharedCore,
        startup: AppModelStartup,
        roomStore: IrohRoomStore
    ) -> AppModelCoordinators {
        AppModelCoordinators(
            workspaceMutationController: SynchronizedWorkspaceMutationController(
                timerSessionController: startup.timerSessionController,
                sharedCoreProvider: sharedCoreProvider,
                sealedHistory: startup.sealedHistory
            ),
            accountSessionCoordinator: makeAccountSessionCoordinator(
                api: api, googleIdentityProvider: googleIdentityProvider, retryDelay: retryDelay,
                sharedCoreProvider: sharedCoreProvider, persistence: startup.persistence,
                roomStore: roomStore, initialState: startup.initialState.transition.state
            ),
            alarmEffectCoordinator: AlarmEffectCoordinator(
                timerSessionController: startup.timerSessionController
            )
        )
    }

    private static func loadAccountDeletionRecovery(
        journal: AccountDeletionJournal?,
        defaults: UserDefaults,
        roomStore: IrohRoomStore
    ) -> AccountDeletionRecovery {
        let journalLoad: AccountDeletionJournal.LoadResult?
        if let journal {
            do {
                journalLoad = try journal.load()
            } catch {
                logger.error("loadAccountDeletionRecovery journal load failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
                SentryCapture.capture(error, operation: .persistence)
                journalLoad = .corrupt
            }
        } else {
            journalLoad = nil
        }
        switch journalLoad {
        case .record(let record):
            let purgeState: AccountDeletionPurgeState = record.phase == .prepared
                ? .prepared : .remoteCommitted
            return AccountDeletionRecovery(record: record, purgeState: purgeState)
        case .corrupt:
            let topology: AccountDeletionRoomTopology?
            do {
                topology = try roomStore.accountDeletionTopology()
            } catch {
                logger.error("loadAccountDeletionRecovery topology failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
                SentryCapture.capture(error, operation: .persistence)
                topology = nil
            }
            let record = AccountDeletionJournal.Record(
                phase: .prepared,
                roomIDs: topology?.roomIDs ?? [],
                roomSecretAccounts: topology?.roomSecretAccounts ?? []
            )
            return AccountDeletionRecovery(record: record, purgeState: .prepared)
        default:
            guard defaults.object(forKey: accountDeletionStateKey) != nil else {
                return AccountDeletionRecovery(record: nil, purgeState: nil)
            }
            let purgeState = defaults.string(forKey: accountDeletionStateKey)
                .flatMap(AccountDeletionPurgeState.init(rawValue:)) ?? .prepared
            return AccountDeletionRecovery(record: nil, purgeState: purgeState)
        }
    }

    private static func productionStorageURL(_ name: String) -> URL {
        DefaultStorageLocation.fileURL(name)
    }

    static func resetDefaultDurableStorage() {
        for name in ["account-deletion-v1.json", "timer-state-v2.json"] {
            do {
                try AtomicDurableFileStore(fileURL: productionStorageURL(name)).remove()
            } catch {
                // DEBUG UI-test reset only: outcome kept (reset continues),
                // Error-only capture (file error, never workspace content).
                logger.error("resetDefaultDurableStorage \(name, privacy: .public) failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
                SentryCapture.capture(error, operation: .persistence)
            }
        }
        removeSealedHistory(SealedHistory(store: HistorySegmentStore(besides: productionStorageURL("timer-state-v2.json"))))
    }

    /// The months belong to the account that leaves. Only an account deletion has to retry a failure:
    /// after a sign-out the next sync removes unused months.
    @discardableResult
    private static func removeSealedHistory(_ sealedHistory: SealedHistory) -> Bool {
        do {
            try sealedHistory.removeAll()
            return true
        } catch {
            logger.error("removeSealedHistory failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.capture(error, operation: .persistence)
            return false
        }
    }

#if DEBUG && targetEnvironment(simulator)
    static func seedDefaultDurableStorage(_ state: PersistedTimerState) throws {
        let data = try JSONEncoder.api.encode(state)
        try AtomicDurableFileStore(fileURL: productionStorageURL("timer-state-v2.json")).write(data)
    }
#endif

    private static func loadInitialState(
        defaults: UserDefaults,
        roomStore: IrohRoomStore,
        persistence: AppStatePersistenceCoordinator,
        now: () -> Date,
        uptime: () -> TimeInterval
    ) -> InitialAppState {
        var mode = defaults.string(forKey: replicationModeKey)
            .flatMap(ReplicationMode.init(rawValue:)) ?? .centralized
        let wall = now()
        let elapsed = uptime()
        let anchor = WireBounds.physicalMilliseconds(for: wall) != nil
            && elapsed.isFinite && elapsed >= 0 ? (wall, elapsed) : nil
        let transition = persistence.load(
            replicationMode: mode, roomStore: roomStore,
            wallDate: wall, uptime: elapsed
        )
        if transition.replicationMode != mode {
            mode = transition.replicationMode
            defaults.set(ReplicationMode.offline.rawValue, forKey: replicationModeKey)
        }
#if os(iOS) || os(macOS)
        let introducesPermissions = !defaults.bool(forKey: permissionIntroductionKey)
#else
        let introducesPermissions = false
#endif
        return InitialAppState(
            transition: transition, replicationMode: mode,
            physicalAnchor: anchor, needsPermissionIntroduction: introducesPermissions
        )
    }

    private static func makeAccountSessionCoordinator(
        api: APIClient,
        googleIdentityProvider: any GoogleIdentityProviding,
        retryDelay: Duration,
        sharedCoreProvider: @escaping @MainActor () throws -> SharedCore,
        persistence: AppStatePersistenceCoordinator,
        roomStore: IrohRoomStore,
        initialState: PersistedTimerState
    ) -> CentralizedAccountSessionCoordinator {
        let historyResolution: AccountHistoryResolutionState
        if let request = initialState.pendingBootstrapResolution {
            historyResolution = .retryable(request.strategy)
        } else if initialState.bootstrapUser != nil {
            historyResolution = .retryable(nil)
        } else {
            historyResolution = .none
        }
        return CentralizedAccountSessionCoordinator(
            lifecycle: .init(
                api: api,
                googleIdentityProvider: googleIdentityProvider,
                retryDelay: retryDelay
            ),
            synchronization: .init(api: api, sharedCoreProvider: sharedCoreProvider),
            initialPublication: .init(
                sessionState: .restoring,
                historyResolutionState: historyResolution
            ),
            persistence: persistence,
            roomStore: roomStore
        )
    }

    private func restoreInitialState(
        _ transition: AppStatePersistenceCoordinator.LoadTransition
    ) {
        snapshotLoadFailure = transition.snapshotLoadFailure
        guard snapshotLoadFailure == nil else { return }
        // Launch-time room bootstrap capture failure (AP53): the advanced
        // phase is kept, the capture error stays visible like a projection
        // error instead of dropping silently.
        if let message = transition.bootstrapCaptureError { errorMessage = message }
        guard accountDeletionPurgeState == nil else {
            clearTaskBoardPreferences()
            quarantineAccountDeletion()
            return
        }
        loadTaskBoardPreferences()
        let transition = startOpenRoomLog(after: transition)
        guard snapshotLoadFailure == nil else { return }
        roomStore.legacyDoneTasks = doneTasksMissingInRoom(for: transition)
        applyCoordinatorPublication(accountSessionCoordinator.publication)
        let projectionSucceeded = rebuildOptimisticState()
        applyCoordinatorEffects(accountSessionCoordinator.loadCompletionEffects(
            for: transition,
            projectionSucceeded: projectionSucceeded
        ))
        if replicationMode == .iroh {
            mergeIrohRoomTaskPlans()
        } else if hasEventLogState {
            restoreEventLogBoardProjection()
        }
    }

    /// Moves a room that an older app version left open to the event log.
    /// A legacy task migration and the phase after a completed timer were applied
    /// to the state without a log, so they are applied again on the log.
    private func startOpenRoomLog(
        after transition: AppStatePersistenceCoordinator.LoadTransition
    ) -> AppStatePersistenceCoordinator.LoadTransition {
        guard replicationMode == .iroh, !isRoomOnEventLog else { return transition }
        do {
            guard let shown = try roomStore.startOpenRoomLog(
                completions: taskBoardPlan.completionEdits, plans: dayPlanState.plans,
                core: SharedCore.bundled(), now: now()
            ) else { return transition }
            timerState = shown
            let shownPhase = transition.state.settings.selectedPhase
            guard transition.legacyTaskSource != nil || shown.settings.selectedPhase != shownPhase else {
                return transition
            }
            let restaged = persistence.load(
                replicationMode: .iroh, roomStore: roomStore, wallDate: now(), uptime: uptime()
            )
            snapshotLoadFailure = restaged.snapshotLoadFailure
            guard snapshotLoadFailure == nil, restaged.replicationMode == .iroh else { return transition }
            timerState = restaged.state
            return restaged
        } catch {
            // The saved state stays, and the next launch tries again.
            Self.logger.error("startOpenRoomLog failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.capture(error)
            errorMessage = UserFacingFailure.sentence(for: error, during: .recoverSavedWorkspace)
            return transition
        }
    }

    /// Tries again to start the log of a room of an older version, which the
    /// launch could not start. The board edit that needs the log comes next.
    private func startMissingRoomLog() {
        guard replicationMode == .iroh, !isRoomOnEventLog, let roomID = roomStore.activeRoomID else { return }
        do {
            guard try roomStore.openRoom(roomID).hasSharedState else { return }
            roomStore.keepOlderRoomBoard(completions: taskBoardPlan.completionEdits, plans: dayPlanState.plans)
            showRoomLog(try roomStore.captureLocalOperations(from: timerState))
        } catch {
            Self.logger.error("startMissingRoomLog failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
        }
    }

    /// The Done marks of legacy tasks that this launch adds to the open room.
    private func doneTasksMissingInRoom(
        for transition: AppStatePersistenceCoordinator.LoadTransition
    ) -> Set<UUID> {
        guard replicationMode == .iroh, transition.legacyTaskSource != nil,
              let room = roomStore.activeRoomState else { return [] }
        let known = Set(room.tasks.map(\.id))
        return taskBoardDone.intersection(transition.state.tasks.map(\.id)).subtracting(known)
    }

    func retrySnapshotLoad() async {
        guard snapshotLoadFailure != nil else { return }
        let initialState = Self.loadInitialState(
            defaults: defaults, roomStore: roomStore, persistence: persistence,
            now: now, uptime: uptime
        )
        snapshotLoadFailure = initialState.transition.snapshotLoadFailure
        guard snapshotLoadFailure == nil else { return }
        timerState = initialState.transition.state
        // An interrupted replacement can expose an unconfirmed acknowledgement.
        timerState.deferredTimerControl = nil
        replicationMode = initialState.replicationMode
        physicalAnchor = initialState.physicalAnchor
        accountSessionCoordinator = Self.makeAccountSessionCoordinator(
            api: api, googleIdentityProvider: googleIdentityProvider, retryDelay: retryDelay,
            sharedCoreProvider: taskIdentityCoreProvider, persistence: persistence, roomStore: roomStore,
            initialState: timerState
        )
        restoreInitialState(initialState.transition)
        setSceneActive(sceneIsActive)
        await restore()
    }

    deinit {
        alarmOperationTask?.cancel()
        timerCompletionTask?.cancel()
    }

    private func makeRoomReplicationController() -> RoomReplicationController {
        RoomReplicationController(
            mode: replicationMode,
            dependencies: makeRoomReplicationDependencies(),
            eventHandler: { [weak self] event in self?.applyRoomReplicationEvent(event) },
            operationHandler: { [weak self] operation in
                await self?.performRoomReplicationOperation(operation)
            }
        )
    }

    private func makeRoomReplicationDependencies() -> RoomReplicationController.Dependencies {
        RoomReplicationController.Dependencies(
            roomStore: roomStore,
            retryDelay: retryDelay,
            centralizedState: { [weak self] in
                self?.roomReplicationCentralizedState ?? RoomReplicationCentralizedState(
                    sessionGeneration: -1,
                    isSignedIn: false,
                    isWorkspaceMutationBlocked: true,
                    isSessionVerified: false,
                    localRevision: 0,
                    isSyncing: false,
                    isTimerActive: false,
                    isHistoryResolutionBlocking: false
                )
            },
            workspaceSnapshot: { [weak self] in
                guard let self else {
                    let state = PersistedTimerState.fresh()
                    return RoomReplicationWorkspaceSnapshot(
                        state: state,
                        seed: RoomLogSeed(state)
                    )
                }
                return RoomReplicationWorkspaceSnapshot(
                    state: self.timerState,
                    seed: self.roomSeed()
                )
            },
            revisionEvents: { [api] in try await api.revisionEvents() },
            sleep: { try await Task.sleep(for: $0) },
            secureRandomBytes: { RoomReplicationController.secureRandomBytes(count: $0) },
            encodeInvite: { roomID, roomName, endpointTicket, roomSecret in
                try IrohRoomInvite(
                    roomID: roomID,
                    roomName: roomName,
                    endpointTicket: endpointTicket,
                    roomSecret: roomSecret
                ).encoded()
            },
            makeService: { [roomStore, endpointKeyStore, roomServiceFactory] handlers in
                Self.makeRoomService(
                    handlers: handlers, roomStore: roomStore,
                    endpointKeyStore: endpointKeyStore, factory: roomServiceFactory
                )
            },
            eventLogHeadEvents: { [api] in try await api.eventLogHeadEvents() }
        )
    }

    private static func makeRoomService(
        handlers: RoomReplicationController.ServiceHandlers,
        roomStore: IrohRoomStore,
        endpointKeyStore: any IrohEndpointKeyStoring,
        factory: (@MainActor @Sendable (RoomReplicationController.ServiceHandlers) -> any RoomReplicationServing)?
    ) -> any RoomReplicationServing {
        if let factory { return factory(handlers) }
        return IrohReplicationService(
            store: roomStore,
            keyStore: endpointKeyStore,
            statusHandler: { handlers.status($0) },
            projectionHandler: { handlers.projection($0, $1) },
            ticketHandler: { handlers.ticketUpdated($0, $1) }
        )
    }

    private var roomReplicationCentralizedState: RoomReplicationCentralizedState {
        RoomReplicationCentralizedState(
            sessionGeneration: sessionGeneration,
            isSignedIn: isSignedIn,
            isWorkspaceMutationBlocked: isWorkspaceMutationBlocked,
            isSessionVerified: accountSessionCoordinator.isVerified(
                accountSessionCoordinator.currentOperation
            ),
            localRevision: timerState.revision,
            isSyncing: isSyncing,
            isTimerActive: isTimerActive,
            isHistoryResolutionBlocking: isHistoryResolutionBlocking,
            eventLogActive: timerState.eventLogState?.active == true,
            eventLogEpoch: timerState.eventLogState?.logEpoch ?? 1,
            eventLogLastSeq: timerState.eventLogState?.lastSeq ?? 0
        )
    }

    private var roomReplicationEnvironment: RoomReplicationEnvironment {
        RoomReplicationEnvironment(
            displayName: nil
        )
    }

    private var sessionGeneration: Int { accountSessionCoordinator.generation }

    private func applyRoomReplicationEvent(_ event: RoomReplicationEvent) {
        guard snapshotLoadFailure == nil else { return }
        guard accountDeletionPurgeState == nil else { return }
        switch event {
        case .centralizedQuiesced:
            applyCoordinatorPublication(accountSessionCoordinator.quiesce())
        case .statusChanged(let status):
            irohStatus = status
        case .projectionReceived(let projection):
            applyRoomProjection(projection)
        case .inviteRefreshed(let roomID, let invite):
            if replicationMode == .iroh, roomStore.activeRoomID == roomID, roomInvite != nil {
                roomInvite = invite
            }
        case .roomSynchronized(let roomID, let modeGeneration):
            releaseRetainedIrohForegroundGate(roomID: roomID, modeGeneration: modeGeneration)
        }
    }

    private func performRoomReplicationOperation(_ operation: RoomReplicationOperation) async {
        guard accountDeletionPurgeState == nil else { return }
        switch operation {
        case .synchronize(let force, let showsActivity):
            await sync(force: force, showsActivity: showsActivity)
        case .unauthorized(let generation):
            await invalidateUnauthorizedSession(generation: generation)
        case .retry(let generation, let resolvesHistory):
            guard generation == sessionGeneration else { return }
            if resolvesHistory { await retryHistoryResolution() }
            else { await sync(force: true) }
        }
    }

    var isSignedIn: Bool {
        if case .signedIn = sessionState { true } else { false }
    }

    var user: User? {
        if case .signedIn(let user) = sessionState { user } else { nil }
    }

    /// Changed through `selectPhase(_:from:)`, which names the surface.
    var selectedPhase: TimerPhase { timerState.settings.selectedPhase }

    /// Changed through `selectFocusTask(_:from:)`, which names the surface.
    var selectedTaskID: UUID? { projectedSelectedTaskID }

    var autoStartBreaks: Bool {
        get { projectedAutoStartBreaks }
        set {
            _ = performWorkspaceMutation(.setAutoStartBreaks(newValue))
        }
    }

    var isTimerActive: Bool {
        canonicalTimer?.status == .running || canonicalTimer?.status == .paused
    }

    /// Background stale-alarm fix: backgrounded iOS runs no sync (streams
    /// cancelled on scene inactive), so a wake must sync before finishing.
    private var needsForegroundSync: Bool {
        guard !isWorkspaceMutationBlocked else { return false }
        if replicationMode == .offline { return false }
        if replicationMode == .iroh { return roomStore.activeSnapshot != nil }
        guard !signInExpired else { return false }
        switch sessionState {
        case .signedIn:
            return true
        case .restoring:
            return timerState.cachedUser != nil || timerState.bootstrapUser != nil
        case .localOnly:
            return false
        }
    }

    // Test seam for background stale-alarm regressions. DEBUG-only so the
    // production API does not widen for tests (AP121).
#if DEBUG
    var testForegroundSyncPending: Bool { foregroundSyncPending }
    var testNeedsForegroundSync: Bool { needsForegroundSync }

    // Test fixtures invalidate the URLSession behind this model's APIClient
    // when a test ends. Centralized work the model still owns (a running
    // sync, its follow-up round, a scheduled retry or the revision stream)
    // would create its next task on the invalidated session, which raises an
    // Objective-C exception and crashes the test host (R55-AP12).
    // The flag makes the stop a fence as well as a drain: a sync, a
    // restored-session verification, or a bootstrap preflight or submission
    // that starts after it returns before it can create a task, and a
    // verification that resumes after it is dropped. A preflight or
    // submission in flight at the stop is dropped by quiesceCentralized(),
    // which moves the mode generation its ownership check compares, and
    // every follow-up it can start re-enters one of the fenced functions.
    func stopCentralizedReplicationForTesting() async {
        centralizedReplicationStoppedForTesting = true
        roomReplicationController.quiesceCentralized()
        await quiesceCentralizedSyncForSignOut()
    }
#endif

    var hasActiveCompletionAlert: Bool { completionAlertTimerID != nil }
    var hasActiveFlowZeroAlert: Bool {
        guard let alertID = flowZeroAlertTimerID, let timer = activeTimer else { return false }
        return timer.id == alertID && timer.isOpenEnded && (timer.status == .running || timer.status == .paused)
    }

    func dismissFlowZeroAlert() {
        flowZeroAlertTimerID = nil
    }

    var activeTimer: CanonicalTimer? {
        if isTimerActive { return canonicalTimer }
        return durableIrohTimerNeedingCompletion
    }

    func elapsedForDisplay(_ timer: CanonicalTimer) -> TimeInterval {
        timer.elapsed(at: effectivePhysicalNow() ?? now())
    }

    func remainingForDisplay(_ timer: CanonicalTimer) -> TimeInterval {
        timer.remaining(at: effectivePhysicalNow() ?? now())
    }

    func overtimeForDisplay(_ timer: CanonicalTimer) -> TimeInterval {
        timer.overtime(at: effectivePhysicalNow() ?? now())
    }

    func isInFlowOvertime(_ timer: CanonicalTimer) -> Bool {
        timer.isInFlowOvertime(at: effectivePhysicalNow() ?? now())
    }

    func nextBreakDurationMs(for phase: TimerPhase) -> Int64 {
        guard phase.isBreak else { return timerState.effectiveDurationMs(for: phase) }
        return timerSessionController.breakDurationMs(for: phase, state: timerState, history: history)
    }

    func idleDisplayMinutes(for phase: TimerPhase) -> Int {
        let durationMs = phase.isBreak ? nextBreakDurationMs(for: phase) : timerState.effectiveDurationMs(for: phase)
        return max(1, Int((durationMs + 59_999) / 60_000))
    }

    @ObservationIgnored private var breakPreview: (version: Int, day: Date, phase: TimerPhase?)?

    func runningTimerHint() -> String? {
        guard let timer = activeTimer, timer.status == .running else { return nil }
        let reference = effectivePhysicalNow() ?? now()
        let end = timer.anchorAt.addingTimeInterval(timer.remaining(at: timer.anchorAt))
        guard end > reference else { return nil }
        let time = end.formatted(date: .omitted, time: .shortened)
        guard timer.phase == .focus, selectedPhase == .focus, !timerState.hasExplicitPhaseSelection,
              Calendar.current.isDate(reference, inSameDayAs: end),
              let phase = projectedBreak(at: end), phase.isBreak else {
            return String(localized: "Ends at \(time)")
        }
        return String(localized: "Ends at \(time) · \(phase.title) next")
    }

    private func projectedBreak(at end: Date) -> TimerPhase? {
        let day = Calendar.current.startOfDay(for: end)
        let rows = history
        if let breakPreview, breakPreview.version == historyVersion, breakPreview.day == day {
            return breakPreview.phase
        }
        let phase: TimerPhase?
        do {
            phase = try timerSessionController.phaseAfterFocus(
                history: rows, on: end, includingUpcomingFocus: true
            )
        } catch {
            Self.logger.error("Break preview unavailable: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            phase = nil
        }
        breakPreview = (historyVersion, day, phase)
        return phase
    }

    var pendingCommandCount: Int { timerState.pendingCommands.count }
    var pendingDurationOperationCount: Int { timerState.pendingDurationOperations.count }
    var pendingAutoStartOperationCount: Int { timerState.pendingAutoStartOperations.count }
    var pendingSelectedTaskOperationCount: Int { timerState.pendingSelectedTaskOperations.count }
    /// A current timer that a different device started.
    var activeTimerStartedElsewhere: Bool {
        guard let timer = activeTimer else { return false }
        return timerState.startedElsewhere(timer)
    }

    private var pendingTaskCompletionCount: Int {
        supportsTaskCompletionSync == false ? 0 : taskBoardPlan.pending.count
    }

    private var pendingDayPlanCount: Int {
        supportsTaskPlanSync == false ? 0 : dayPlanState.pendingEdits.count
    }

    var pendingChangeCount: Int {
        if replicationMode != .iroh, let eventLog = timerState.eventLogState {
            return eventLog.pendingEventCount
        }
        return pendingCommandCount
            + timerState.pendingTaskOperations.count
            + pendingDurationOperationCount
            + pendingAutoStartOperationCount
            + pendingSelectedTaskOperationCount
            + pendingTaskCompletionCount
            + pendingDayPlanCount
    }

    /// The one sync state that needs the person now, or nil when sync is
    /// quiet.
    var syncAttention: SyncAttention? {
        let tracksQueueAge = (replicationMode == .centralized && isSignedIn)
            || (replicationMode == .iroh && hasIrohRoom)
        return SyncAttention.current(SyncAttention.Signals(
            signInExpired: replicationMode == .centralized && signInExpired,
            needsAccountChoice: isHistoryResolutionBlocking,
            refusedChange: conflictMessage,
            storageFailed: snapshotLoadFailure != nil,
            oldestPendingChange: tracksQueueAge ? timerState.oldestPendingChange : nil,
            now: now()
        ))
    }

    private func hasPendingSyncWork(_ state: PersistedTimerState) -> Bool {
        if let eventLog = state.eventLogState {
            return !eventLog.active || eventLog.pendingEventCount > 0
        }
        return !state.pendingCommands.isEmpty
            || !state.pendingTaskOperations.isEmpty
            || !state.pendingDurationOperations.isEmpty
            || !state.pendingAutoStartOperations.isEmpty
            || !state.pendingSelectedTaskOperations.isEmpty
    }

    var activeRoom: IrohRoomSnapshot? {
        guard accountDeletionPurgeState == nil else { return nil }
        return roomStore.activeSnapshot
    }
    var preferredRoom: IrohRoomSnapshot? {
        guard accountDeletionPurgeState == nil else { return nil }
        return roomStore.preferredRoomID.flatMap(roomStore.roomSnapshot(roomID:))
    }
    var hasIrohRoom: Bool { preferredRoom != nil }
    var irohStatusLabel: String { irohStatus.label }
    var pendingAccountSwitchUser: User? { timerState.pendingAccountSwitchUser }
    var isWorkspaceMutationBlocked: Bool {
        snapshotLoadFailure != nil
            || accountDeletionPurgeState != nil
            || isHistoryResolutionBlocking
            || pendingAccountSwitchUser != nil
            || isSignOutTransitionActive
    }
    var hasPendingAccountDeletionRecovery: Bool { accountDeletionPurgeState != nil }
    /// Offline escape from failed history preflight (R43-AP05). Allowed only
    /// before any reconciliation is submitted: retryable without a strategy,
    /// offline, account recovery pending, no submitted request. Submitted
    /// reconciliation stays Retry-only so queued work cannot duplicate.
    var isHistoryResolutionOfflineEscapeAllowed: Bool {
        replicationMode == .centralized
            && historyResolutionState == .retryable(nil)
            && isOffline
            && timerState.bootstrapUser != nil
            && timerState.pendingBootstrapResolution == nil
    }
    var isHistoryResolutionBlocking: Bool {
        replicationMode == .centralized
            && !isHistoryResolutionOfflineEscapeActive
            && (historyResolutionState != .none
                || timerState.bootstrapUser != nil
                || timerState.pendingBootstrapResolution != nil)
    }
    var completedFocusCount: Int {
        derivedCache.completedFocusCount(historyVersion: historyVersion, history: history)
    }
    var completedFocusCountToday: Int {
        completedFocusCount(on: effectivePhysicalNow() ?? now())
    }
    private func completedFocusCount(on date: Date) -> Int {
        derivedCache.completedFocusCount(
            on: date,
            calendar: .current,
            historyVersion: historyVersion,
            history: history
        )
    }
    var longBreakProgress: Int {
        longBreakProgress(on: effectivePhysicalNow() ?? now())
    }
    private func longBreakProgress(on date: Date) -> Int {
        let count = completedFocusCount(on: date)
        return count == 0 ? 0 : ((count - 1) % 4) + 1
    }
    // Hex device suffix; localizedUppercase keeps hex casing locale-aware.
    var deviceMark: String { String(timerState.deviceId.suffix(4)).localizedUppercase }

    var syncLabel: String {
        if replicationMode == .iroh {
            return irohStatus.label
        }
        if replicationMode == .offline { return String(localized: "Saved on this device") }
        // IOS27-12: Cloud is the selected line but has no account, so the
        // label names the missing sign-in instead of the on-device label.
        if !isSignedIn { return String(localized: "Signed out") }
        if isHistoryResolutionBlocking {
            switch historyResolutionState {
            case .preflighting: return String(localized: "Checking history")
            case .choosing, .confirming: return String(localized: "Choose history")
            case .submitting: return String(localized: "Resolving history")
            case .retryable: return String(localized: "History retry needed")
            case .none: break
            }
        }
        if conflictMessage != nil { return String(localized: "Review conflict") }
        if completionSyncFailed { return String(localized: "Checkmarks waiting. Retry sync.") }
        if planSyncFailed { return String(localized: "Day plan waiting. Retry sync.") }
        let localOnlyCompletions = supportsTaskCompletionSync == false && !taskBoardPlan.pending.isEmpty
        let localOnlyPlans = supportsTaskPlanSync == false && !dayPlanState.pendingEdits.isEmpty
        let waiting = pendingChangeCount
        if waiting == 1 { return String(localized: "1 change waiting") }
        if waiting > 1 { return String(localized: "\(waiting) changes waiting") }
        if isOffline { return String(localized: "Offline") }
        if isSyncing { return String(localized: "Syncing") }
        if localOnlyCompletions { return String(localized: "Checkmarks saved on this device") }
        if localOnlyPlans { return String(localized: "Day plan saved on this device") }
        if let lastAccountSync, now().timeIntervalSince(lastAccountSync) < 60 {
            return String(localized: "Synced just now")
        }
        return String(localized: "In sync")
    }

    var currentDurations: DurationValues { timerState.settings.durationsMs }

    func applyDurationPreset(_ preset: DurationValues) -> Bool {
        guard preset.isValid, !isWorkspaceMutationBlocked else { return false }
        for phase in TimerPhase.allCases {
            let value = Int(preset.durationMs(for: phase) / DurationValues.wireUnitMs)
            if durationMinutes(for: phase) != value, !setDurationMinutes(value, for: phase) { return false }
        }
        return true
    }

    func durationMinutes(for phase: TimerPhase) -> Int { timerState.settings.minutes(for: phase) }

    // R52-AP03: current workspace epoch for deferred Watch settings. Created
    // once and persisted, so a restart keeps the epoch and same-workspace
    // retries stay accepted; rotated at ownership changes, so deferred
    // settings from a previous workspace are rejected as stale.
    private var watchWorkspaceGeneration: UUID {
        if let cached = cachedWatchWorkspaceGeneration { return cached }
        if let raw = defaults.string(forKey: Self.watchWorkspaceGenerationKey),
           let existing = UUID(uuidString: raw) {
            cachedWatchWorkspaceGeneration = existing
            return existing
        }
        let created = UUID()
        defaults.set(created.uuidString, forKey: Self.watchWorkspaceGenerationKey)
        cachedWatchWorkspaceGeneration = created
        return created
    }

    private func rotateWatchWorkspaceGeneration() {
        let created = UUID()
        defaults.set(created.uuidString, forKey: Self.watchWorkspaceGenerationKey)
        cachedWatchWorkspaceGeneration = created
        historyStarts = [:]
        defaults.removeObject(forKey: Self.historyStartsKey)
        clearTaskBoardPreferences()
    }

    func setTaskBoardOrder(_ ids: [UUID]) {
        let liveIDs = Set(tasks.map(\.id))
        let filtered = ids.filter { liveIDs.contains($0) }
        guard filtered != taskBoardOrder else { return }
        taskBoardOrder = filtered
        saveTaskBoardPreferences()
    }

    var isFlowModeEnabled: Bool {
        FlowModePreference.isEnabled(in: defaults)
    }

    func parseStartWithCore(_ input: CoreStartParseInput) throws -> CoreStartParseOutput {
        try SharedCore.bundled().parseStart(input)
    }

    var currentLocalDate: Date {
        effectivePhysicalNow() ?? now()
    }

    func reportDayPlanClockError() {
        reportInvalidLocalClock()
    }

    func toggleTaskBoardDone(_ id: UUID) {
        setTaskBoardDone(!taskBoardDone.contains(id), id: id)
    }

    func setTaskBoardDone(_ done: Bool, id: UUID) {
        guard !isWorkspaceMutationBlocked, tasks.contains(where: { $0.id == id }) else { return }
        guard taskBoardDone.contains(id) != done else { return }
        let date = effectivePhysicalNow() ?? now()
        guard let timestamp = WireBounds.physicalMilliseconds(for: date) else {
            reportInvalidLocalClock()
            return
        }
        startMissingRoomLog()
        if hasEventLogState {
            _ = recordEventLogBoardActions(
                [EventLogRuntime.taskCompletionAction(taskID: id, done: done)],
                nowMs: timestamp
            )
            return
        }
        taskBoardPlan.setDone(done, id: id, at: timestamp)
        saveTaskBoardPreferences()
        if replicationMode == .iroh {
            roomStore.keepOlderRoomBoard(completions: taskBoardPlan.completionEdits, plans: dayPlanState.plans)
        }
        if replicationMode == .centralized, isSignedIn {
            Task { await sync(force: true) }
        }
    }

    func planTaskForTypedStart(_ id: UUID, position: CoreStartParsePosition) {
        _ = planTask(id, position: position == .first ? .first : .last)
    }

    func togglePin(_ id: UUID, on date: Date) {
        guard !isWorkspaceMutationBlocked, tasks.contains(where: { $0.id == id }) else { return }
        let pinned = taskBoardPlan.isPinned(id, on: date)
        taskBoardPlan.pinned[id] = pinned ? nil : date
        saveTaskBoardPreferences()
    }

    func setEstimate(_ count: Int, for id: UUID) {
        guard !isWorkspaceMutationBlocked, tasks.contains(where: { $0.id == id }), (0...99).contains(count) else { return }
        taskBoardPlan.estimates[id] = count == 0 ? nil : count
        saveTaskBoardPreferences()
    }

    func clearTaskBoardPreferences() {
        taskBoardOrder = []
        taskBoardPlan = TaskBoardPlan()
        roomStore.legacyDoneTasks = []
        dayPlanState = DayPlanState()
        lastAccountSync = nil
        supportsTaskCompletionSync = nil
        supportsTaskPlanSync = nil
        supportsOpenEndedSync = nil
        completionSyncFailed = false
        planSyncFailed = false
        defaults.removeObject(forKey: TaskBoardPlan.storageKey)
        defaults.removeObject(forKey: DayPlanState.storageKey)
        defaults.removeObject(forKey: Self.taskBoardOrderKey)
        defaults.removeObject(forKey: Self.taskBoardDoneKey)
    }

    func saveDayPlanState() {
        do {
            defaults.set(try JSONEncoder().encode(dayPlanState), forKey: DayPlanState.storageKey)
        } catch {
            Self.logger.error("Day plan save failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            errorMessage = String(localized: "Couldn’t save day plan.")
        }
    }

    private func loadDayPlanState() {
        guard let stored = defaults.data(forKey: DayPlanState.storageKey) else {
            dayPlanState = DayPlanState()
            return
        }
        do {
            dayPlanState = try JSONDecoder().decode(DayPlanState.self, from: stored)
        } catch {
            Self.logger.error("Day plan load failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            dayPlanState = DayPlanState()
        }
    }

    private func loadTaskBoardPreferences() {
        historyStarts = defaults.dictionary(forKey: Self.historyStartsKey) as? [String: Date] ?? [:]
        loadDayPlanState()
        let rawOrder = defaults.string(forKey: Self.taskBoardOrderKey) ?? ""
        let rawDone = defaults.string(forKey: Self.taskBoardDoneKey) ?? ""
        taskBoardOrder = Self.parseTaskBoardUUIDs(rawOrder)
        if let stored = defaults.data(forKey: TaskBoardPlan.storageKey) {
            do {
                taskBoardPlan = try JSONDecoder().decode(TaskBoardPlan.self, from: stored)
                return
            } catch {
                Self.logger.error("Task plan unavailable: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
                errorMessage = String(localized: "Couldn’t load task preferences. Restored saved checkmarks.")
            }
        }
        taskBoardPlan = TaskBoardPlan(legacyDone: Set(Self.parseTaskBoardUUIDs(rawDone)))
        if !taskBoardDone.isEmpty { saveTaskBoardPreferences() }
    }

    private func pruneTaskBoardPreferences() {
        let liveIDs = Set(tasks.map(\.id))
        let prunedOrder = taskBoardOrder.filter { liveIDs.contains($0) }
        let previous = taskBoardPlan
        taskBoardPlan.keepOnly(liveIDs.union(roomStore.legacyDoneTasks))
        guard prunedOrder != taskBoardOrder || taskBoardPlan != previous else { return }
        taskBoardOrder = prunedOrder
        saveTaskBoardPreferences()
    }

    private func saveTaskBoardPreferences() {
        do {
            defaults.set(try JSONEncoder().encode(taskBoardPlan), forKey: TaskBoardPlan.storageKey)
        } catch {
            Self.logger.error("Task plan save failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            errorMessage = String(localized: "Couldn’t save task preferences.")
            return
        }
        let orderValue = taskBoardOrder.map(\.uuidString).joined(separator: ",")
        let doneValue = taskBoardDone.map(\.uuidString).sorted().joined(separator: ",")
        defaults.set(orderValue, forKey: Self.taskBoardOrderKey)
        defaults.set(doneValue, forKey: Self.taskBoardDoneKey)
    }

    private static func parseTaskBoardUUIDs(_ raw: String) -> [UUID] {
        raw.split(separator: ",").compactMap { UUID(uuidString: String($0)) }
    }

    func makeWatchSnapshot() -> WatchTimerSnapshot {
        var snapshot = makeWatchTimerSnapshot()
        let reference = effectivePhysicalNow() ?? now()
        snapshot.longBreakProgress = longBreakProgress(on: reference)
        snapshot.longBreakProgressDay = Calendar.current.dateInterval(of: .day, for: reference)
        let displayedTaskID: UUID?
        if let timer = activeTimer, timer.phase == .focus {
            snapshot.activeTaskTitle = displayTask(for: timer)?.title
            displayedTaskID = timer.taskId.flatMap(UUID.init(uuidString:))
        } else {
            displayedTaskID = selectedTaskID
        }
        snapshot.selectedTaskId = displayedTaskID?.uuidString.lowercased()
        snapshot.tasks = watchTaskSummaries(including: displayedTaskID)
        snapshot.commandRefusal = watchCommandRefusal?.refusal(for: snapshot)
        if let timer = activeTimer, timer.phase == .focus, selectedPhase == .focus,
           !timerState.hasExplicitPhaseSelection {
            let end = reference.addingTimeInterval(timer.remaining(at: reference))
            if end > reference, Calendar.current.isDate(reference, inSameDayAs: end),
               let phase = projectedBreak(at: end), phase.isBreak {
                snapshot.upcomingBreak = phase.rawValue
            }
        }
        return snapshot
    }

    private func makeWatchTimerSnapshot() -> WatchTimerSnapshot {
        let settings = timerState.settings
        let nowDate = now()
        if let timer = activeTimer {
            let status: String
            switch timer.status {
            case .running: status = "running"
            case .paused: status = "paused"
            default: status = "idle"
            }
            return WatchTimerSnapshot(
                phase: timer.phase.rawValue,
                status: status,
                timerId: timer.id,
                workspaceGeneration: watchWorkspaceGeneration,
                timerRevision: WatchTimerRevision(timer: timer),
                plannedDurationMs: timer.plannedDurationMs,
                elapsedAtAnchorMs: timer.elapsedAtAnchorMs,
                anchorAt: timer.anchorAt,
                selectedPhase: settings.selectedPhase.rawValue,
                focusDurationMs: settings.durationsMs.focus,
                shortBreakDurationMs: settings.durationsMs.shortBreak,
                longBreakDurationMs: settings.durationsMs.longBreak,
                updatedAt: nowDate,
                openEnded: timer.isOpenEnded
            )
        }
        let selected = settings.selectedPhase
        let planned = settings.durationsMs.durationMs(for: selected)
        return WatchTimerSnapshot(
            phase: selected.rawValue,
            status: "idle",
            workspaceGeneration: watchWorkspaceGeneration,
            plannedDurationMs: planned,
            elapsedAtAnchorMs: 0,
            anchorAt: nowDate,
            selectedPhase: selected.rawValue,
            focusDurationMs: settings.durationsMs.focus,
            shortBreakDurationMs: settings.durationsMs.shortBreak,
            longBreakDurationMs: settings.durationsMs.longBreak,
            updatedAt: nowDate
        )
    }

    /// Rejects stale timer controls so the caller can push a fresh snapshot.
    @discardableResult
    func applyWatchCommand(_ command: WatchTimerCommand, isDeferred: Bool = false) -> Bool {
        guard !isDeferred || command.allowsDeferredDelivery else { return false }
        switch command.name {
        case "start":
            return applyWatchStartCommand()
        case "pause":
            guard isWatchCommandTargetCurrent(command), activeTimer?.status == .running else { return false }
            guard pause() else {
                reportWatchPauseRefusal()
                return false
            }
            return true
        case "resume":
            return applyWatchResumeCommand(command)
        case "finish":
            return applyWatchFinishCommand(command)
        case "selectPhase":
            guard isWatchSettingsWorkspaceCurrent(command, isDeferred: isDeferred) else { return false }
            guard let raw = command.phase, let phase = TimerPhase(rawValue: raw) else { return false }
            return selectPhase(phase, from: .timerControls)
        case "setDuration":
            guard isWatchSettingsWorkspaceCurrent(command, isDeferred: isDeferred) else { return false }
            guard let raw = command.phase, let phase = TimerPhase(rawValue: raw),
                  let minutes = command.minutes else { return false }
            return setDurationMinutes(minutes, for: phase)
        case "selectTask":
            return applyWatchSelectTaskCommand(command, isDeferred: isDeferred)
        default:
            reportWatchUnknownCommand(nameCount: command.name.count)
            return false
        }
    }

    private func watchTaskSummaries(including displayedTaskID: UUID?) -> [WatchTaskSummary] {
        tasks.compactMap { task in
            let open = !taskBoardDone.contains(task.id) && task.id != pendingTaskDeletion.entry?.id
            guard open || task.id == displayedTaskID else { return nil }
            return WatchTaskSummary(id: task.id.uuidString.lowercased(), title: task.title)
        }
    }

    private func applyWatchSelectTaskCommand(_ command: WatchTimerCommand, isDeferred: Bool) -> Bool {
        guard isWatchSettingsWorkspaceCurrent(command, isDeferred: isDeferred) else { return false }
        let targetID: UUID?
        if let raw = command.taskId {
            guard let parsed = UUID(uuidString: raw) else { return false }
            targetID = parsed
        } else {
            targetID = nil
        }
        return selectFocusTask(targetID, from: .timerControls)
    }

    private func reportWatchUnknownCommand(nameCount: Int) {
        let diagnostic = WatchUnknownCommandError(nameLength: nameCount)
        if WatchSyncLogDedupe.shouldLog(key: "watch-command-unknown") {
            Self.logger.error("\(DiagnosticPrivacy.publicSummary(diagnostic), privacy: .public)")
        }
        SentryCapture.captureOnce(key: "watch-command-unknown", error: diagnostic, operation: .watch)
    }

    /// Revision comparison also rejects replays after a successful mutation,
    /// including after relaunch, without relying on the Watch's clock.
    private func isWatchCommandTargetCurrent(_ command: WatchTimerCommand) -> Bool {
        guard let target = command.timerId,
              let expected = command.expectedTimerRevision,
              activeTimer?.id == target else { return false }
        return makeWatchSnapshot().timerRevision == expected
    }

    // R52-AP03: deferred settings must prove their workspace epoch. A queued
    // setting from a previous workspace (or a legacy command with no epoch)
    // is rejected with a corrective push instead of mutating the new
    // workspace. Live legacy commands stay accepted so older watch apps keep
    // working while connected; a live command carrying a mismatched epoch is
    // still stale and rejected. Never uses sentAt, the Watch clock, or the
    // timer revision to identify an idle workspace.
    private func isWatchSettingsWorkspaceCurrent(
        _ command: WatchTimerCommand,
        isDeferred: Bool
    ) -> Bool {
        if let offered = command.workspaceGeneration {
            guard offered == watchWorkspaceGeneration else {
                reportWatchStaleWorkspace()
                return false
            }
            return true
        }
        guard !isDeferred else {
            reportWatchStaleWorkspace()
            return false
        }
        return true
    }

    private func reportWatchStaleWorkspace() {
        let diagnostic = WatchStaleWorkspaceError()
        if WatchSyncLogDedupe.shouldLog(key: "watch-command-stale-workspace") {
            Self.logger.error("\(DiagnosticPrivacy.publicSummary(diagnostic), privacy: .public)")
        }
        SentryCapture.captureOnce(key: "watch-command-stale-workspace", error: diagnostic, operation: .watch)
    }

    private func reportWatchPauseRefusal() {
        Self.logger.error("watch pause refused")
        SentryCapture.captureOnce(
            key: "watch-command-pause-refused", error: WatchPauseRefusedError(), operation: .watch
        )
        if errorMessage == nil {
            errorMessage = String(localized: "Watch Pause not applied.")
        }
    }

    private func applyWatchStartCommand() -> Bool {
        guard start() else {
            reportWatchStartRefusal()
            return false
        }
        return true
    }

    private func applyWatchResumeCommand(_ command: WatchTimerCommand) -> Bool {
        guard isWatchCommandTargetCurrent(command), activeTimer?.status == .paused else { return false }
        guard resume() else {
            reportWatchResumeRefusal()
            return false
        }
        return true
    }

    private func applyWatchFinishCommand(_ command: WatchTimerCommand) -> Bool {
        guard isWatchCommandTargetCurrent(command) else { return false }
        guard finish() else {
            reportWatchFinishRefusal()
            return false
        }
        return true
    }

    /// One running sync-then-finish for a Watch Finish, keyed by the timer
    /// revision the command named.
    private struct WatchFinishAttempt {
        let id = UUID()
        let target: WatchTimerRevision?
        let task: Task<Bool, Never>
    }

    /// R55-AP02: a Watch Finish for the current timer that meets the
    /// foreground gate runs one sync for this command. It applies only when
    /// the sync released the gate and the Watch still names the current
    /// timer; a failed sync records a refusal for the next Watch snapshot.
    /// A second Finish for the same timer while the sync runs joins it, so
    /// it starts no second sync and finishes nothing twice.
    func applyWatchFinish(_ command: WatchTimerCommand, isDeferred: Bool = false) async -> Bool {
        guard let named = command.expectedTimerRevision, isWatchCommandTargetCurrent(command),
              foregroundSyncPending, needsForegroundSync else {
            return applyWatchCommand(command, isDeferred: isDeferred)
        }
        if let attempt = watchFinishAttempt, attempt.target == named {
            return await attempt.task.value
        }
        let target = WatchFinishTarget(named: named, storedBeforeSync: storedTimerRevision)
        let attempt = WatchFinishAttempt(
            target: named,
            task: Task { await self.finishWatchTimerAfterSync(command, target: target) }
        )
        watchFinishAttempt = attempt
        let applied = await attempt.task.value
        if watchFinishAttempt?.id == attempt.id { watchFinishAttempt = nil }
        return applied
    }

    private func finishWatchTimerAfterSync(
        _ command: WatchTimerCommand,
        target: WatchFinishTarget
    ) async -> Bool {
        let synchronized = await syncForWatchFinish()
        // The sync answers this one command. While the scene stays
        // inactive the gate stays set: later remote changes are not
        // observed in the background, so nothing else may finish from it.
        defer { if !sceneIsActive { foregroundSyncPending = true } }
        let shown = activeTimer.map(WatchTimerRevision.init(timer:))
        guard target.isCurrent(shown: shown, stored: storedTimerRevision) else { return false }
        guard synchronized else {
            recordWatchFinishRefusal(commandID: command.id, shown: shown)
            return false
        }
        foregroundSyncPending = false
        guard finish() else {
            reportWatchFinishRefusal()
            return false
        }
        return true
    }

    private func syncForWatchFinish() async -> Bool {
        switch replicationMode {
        case .centralized:
            if let running = centralizedSyncTask { return await running.value }
            return await sync(force: true, showsActivity: false)
        case .iroh:
            let action = await roomReplicationController.syncForWatchFinish(
                environment: roomReplicationEnvironment
            )
            guard case .irohRefreshed(let roomID, let modeGeneration) = action else { return false }
            return ownsIrohForegroundGate(roomID: roomID, modeGeneration: modeGeneration)
        case .offline:
            return false
        }
    }

    /// The stored timer in trusted (server) time, as a revision. A sync
    /// changes it only when the timer really changed.
    private var storedTimerRevision: WatchTimerRevision? {
        timerState.canonicalTimer.map(WatchTimerRevision.init(timer:))
    }

    /// The refusal belongs to the revision the phone shows now, so the next
    /// snapshot for the unchanged timer carries it.
    private func recordWatchFinishRefusal(commandID: UUID, shown: WatchTimerRevision?) {
        watchCommandRefusal = WatchCommandRefusalRecord(
            refusal: WatchCommandRefusal(commandId: commandID, reason: .finishNeedsPhoneSync),
            timerRevision: shown
        )
        reportWatchFinishRefusal()
    }

    private func reportWatchStartRefusal() {
        Self.logger.error("watch start refused")
        SentryCapture.captureOnce(
            key: "watch-command-start-refused", error: WatchStartRefusedError(), operation: .watch
        )
        if errorMessage == nil {
            errorMessage = String(localized: "Watch Start not applied.")
        }
    }

    private func reportWatchResumeRefusal() {
        Self.logger.error("watch resume refused")
        SentryCapture.captureOnce(
            key: "watch-command-resume-refused", error: WatchResumeRefusedError(), operation: .watch
        )
        if errorMessage == nil {
            errorMessage = String(localized: "Watch Resume not applied.")
        }
    }

    private func reportWatchFinishRefusal() {
        Self.logger.error("watch finish refused")
        SentryCapture.captureOnce(
            key: "watch-command-finish-refused", error: WatchFinishRefusedError(), operation: .watch
        )
        if errorMessage == nil {
            errorMessage = String(localized: "Watch Finish not applied.")
        }
    }

    @discardableResult
    func selectPhase(_ phase: TimerPhase, from surface: TimerSelectionSurface) -> Bool {
        reportTimerControlUse(on: surface)
        return performWorkspaceMutation(.selectPhase(phase))
    }

    /// Selects the phase the Skip control offers. Skip is a timer control
    /// on every surface that shows it: Timer screen, Timer menu, widget link.
    @discardableResult
    func skipSelectedPhase() -> Bool {
        reportTimerControlUse(on: .timerControls)
        return performWorkspaceMutation(.skipToPhase(skipDestination))
    }

    @discardableResult
    func selectFocusTask(_ taskID: UUID?, from surface: TimerSelectionSurface) -> Bool {
        reportTimerControlUse(on: surface)
        return performWorkspaceMutation(.selectTask(taskID))
    }

    @discardableResult
    func assignFocus(_ assignment: FocusAssignment, scope: FocusSessionScope) -> Bool {
        guard assignment.isValid(for: activeTimer, tasks: tasks) else { return false }
        reportTimerControlUse(on: assignment.surface)
        return performWorkspaceMutation(.assignFocus(assignment, scope))
    }

    private(set) var didDismissContinue = false
    func dismissContinue() { didDismissContinue = true }

    var continueTask: FocusTask? {
        guard !didDismissContinue, selectedTaskID == nil, activeTimer == nil, !timerControlUsedInProcess else { return nil }
        return history.lazy.compactMap { item -> FocusTask? in
            guard item.phase == .focus, let id = item.taskId.flatMap(UUID.init(uuidString:)),
                  !self.taskBoardDone.contains(id), self.pendingTaskDeletion.entry?.id != id else { return nil }
            return self.tasks.first { $0.id == id }
        }.first
    }

    /// IOS27-24: a phase or focus task choice is timer control use only
    /// when the timer's own controls made it.
    private func reportTimerControlUse(on surface: TimerSelectionSurface) {
        if surface.isTimerControl { timerControlUsedInProcess = true }
    }

    @discardableResult
    func setDurationMinutes(_ minutes: Int, for phase: TimerPhase) -> Bool {
        performWorkspaceMutation(.setDurationMinutes(minutes, for: phase))
    }

    func prepareTask(_ title: String) -> FocusTask? {
        guard !isWorkspaceMutationBlocked else {
            refuseWorkspaceMutationDuringSignOut()
            return nil
        }
        guard !FocusTask.isBlankDraft(title) else {
            Self.logger.info("addTask refused a blank draft")
            return nil
        }
        let task: FocusTask
        do {
            let core = try taskIdentityCore ?? taskIdentityCoreProvider()
            taskIdentityCore = core
            task = try core.dispatch(
                "task.identity.v1",
                inputJSON: JSONEncoder.api.encode(["title": title]),
                as: FocusTask.self
            )
            guard task.isValid else {
                throw SharedCoreError.invalidResponse("task identity is inconsistent")
            }
        } catch {
            Self.logger.error("addTask failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.capture(error, operation: .mutation)
            errorMessage = UserFacingFailure.sentence(for: error, during: .addTask)
            return nil
        }
        return task
    }

    @discardableResult
    func addTask(_ title: String, selectForTimer: Bool = false) async -> Bool {
        guard let task = prepareTask(title) else { return false }
        if !tasks.contains(where: { $0.id == task.id }), !enqueueTaskOperation(.upsert, task: task) {
            return false
        }
        return !selectForTimer || selectFocusTask(task.id, from: .timerControls)
    }

    /// Returns whether the deletion is complete: the delete was written, or
    /// the task is already gone. A blocked workspace or a refused delete
    /// returns false.
    @discardableResult
    func deleteTask(id: UUID) -> Bool {
        guard !isWorkspaceMutationBlocked else {
            refuseWorkspaceMutationDuringSignOut()
            return false
        }
        guard let task = tasks.first(where: { $0.id == id }) else { return true }
        return enqueueTaskOperation(.delete, task: task)
    }

    /// Hides the task behind the undo window and writes its durable marker.
    /// A workspace that refuses changes opens no window: the row stays and
    /// the person is told the task was not deleted.
    @discardableResult
    func requestTaskDeletion(id: UUID, title: String) -> Bool {
        guard !isWorkspaceMutationBlocked else {
            Self.logger.info("task deletion refused: the workspace does not accept changes now")
            refuseWorkspaceMutationDuringSignOut()
            if errorMessage == nil {
                errorMessage = String(localized: "The task was not deleted. Changes are paused right now.")
            }
            return false
        }
        pendingTaskDeletion.request(id: id, title: title, workspace: taskDeletionWorkspace) { [weak self] id in
            self?.commitTaskDeletion(id: id, title: title) ?? false
        }
        return true
    }

    /// Writes the delete when the undo window ends. A refused delete shows
    /// the task again with the reason; the window's caller decides whether
    /// the marker stays for a replay.
    private func commitTaskDeletion(id: UUID, title: String) -> Bool {
        guard deleteTask(id: id) else {
            Self.logger.error("task deletion not written when the undo window ended")
            errorMessage = String(localized: "Could not delete “\(title)”. The task is back in your list.")
            return false
        }
        return true
    }

    /// The workspace a task deletion belongs to: the active room in iroh
    /// mode, otherwise the signed-in account, otherwise the signed-out
    /// local workspace, at the current workspace generation.
    private var taskDeletionWorkspace: TaskDeletionWorkspace {
        let owner = if replicationMode == .iroh, let roomID = activeRoom?.roomID {
            "room:\(roomID)"
        } else {
            TaskDeletionWorkspace.owner(accountID: timerState.cachedUser?.id)
        }
        return TaskDeletionWorkspace(owner: owner, generation: watchWorkspaceGeneration)
    }

    /// Finishes a deletion whose undo window ended without a written
    /// delete: the process stopped inside the window, or the delete failed
    /// while the scene left the foreground. Fails closed: a marker for
    /// another workspace or generation, or for a task that no longer exists,
    /// deletes nothing and is dropped. A blocked workspace keeps the marker.
    private func replayTaskDeletionMarker() {
        guard pendingTaskDeletion.entry == nil,
              let marker = pendingTaskDeletion.marker,
              !isWorkspaceMutationBlocked else { return }
        guard marker.workspace == taskDeletionWorkspace,
              tasks.contains(where: { $0.id == marker.taskID }) else {
            Self.logger.info("task deletion marker dropped: its workspace or task is gone")
            pendingTaskDeletion.clearMarker()
            return
        }
        guard deleteTask(id: marker.taskID) else {
            errorMessage = String(localized: "A task you deleted could not be removed yet. Pomodorough will try again the next time it opens.")
            return
        }
        pendingTaskDeletion.clearMarker()
    }

    /// Ends the undo window when the scene moves to the background or the
    /// app quits. A delete that fails here opens no alert: the marker stays,
    /// and the next foreground or start replays it and tells the person if
    /// it fails again.
    func completeTaskDeletionLeavingForeground() {
        let shownMessage = errorMessage
        guard !pendingTaskDeletion.flushLeavingForeground() else { return }
        errorMessage = shownMessage
        Self.logger.error("task deletion not written while leaving the foreground; marker kept for replay")
    }

#if os(macOS)
    /// Quitting does not reliably change the scene phase first, and a Mac
    /// app can quit with no window open, so no view may own this. The app
    /// registers the model once at launch; leaving the foreground otherwise
    /// goes through `setSceneActive(_:)`. AppKit posts the notification on
    /// the main thread, and a nil queue runs the block there synchronously,
    /// before the process exits.
    func observeApplicationTermination(on center: NotificationCenter = .default) {
        if let applicationTerminationObserver {
            center.removeObserver(applicationTerminationObserver)
        }
        applicationTerminationObserver = center.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.completeTaskDeletionLeavingForeground() }
        }
    }
#endif

    /// Renames a projected task through Core's atomic rename plan. Blank
    /// titles and titles whose normalized identity equals the current task
    /// return without queuing a mutation.
    @discardableResult
    func renameTask(id: UUID, title: String) async -> Bool {
        guard !isWorkspaceMutationBlocked else {
            refuseWorkspaceMutationDuringSignOut()
            return false
        }
        guard let task = tasks.first(where: { $0.id == id }) else { return false }
        guard !FocusTask.isBlankDraft(title) else { return false }
        let renamed: FocusTask
        do {
            let core = try taskIdentityCore ?? taskIdentityCoreProvider()
            taskIdentityCore = core
            renamed = try core.dispatch(
                "task.identity.v1",
                inputJSON: JSONEncoder.api.encode(["title": title]),
                as: FocusTask.self
            )
            guard renamed.isValid else {
                throw SharedCoreError.invalidResponse("task identity is inconsistent")
            }
        } catch {
            Self.logger.error("renameTask failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.capture(error, operation: .mutation)
            errorMessage = UserFacingFailure.sentence(for: error, during: .renameTask)
            return false
        }
        guard renamed.id != task.id else { return true }
        guard storePendingPlan(beforeRenaming: task) else { return false }
        guard performWorkspaceMutation(.renameTask(task, renamed.title)) else { return false }
        if !hasEventLogState {
            applyDayPlanRename(oldID: task.id, newID: renamed.id)
        } else if isRoomOnEventLog {
            // Core returns the board without the rename when there is no server head.
            showRoomLog(timerState)
        }
        return true
    }

    /// The room log renames only the plans that it holds. A plan that it
    /// cannot store now would be lost with the old task ID.
    private func storePendingPlan(beforeRenaming task: FocusTask) -> Bool {
        guard isRoomOnEventLog else { return true }
        do {
            try capturePendingIrohDayPlans()
        } catch {
            Self.logger.error("day plan capture before a rename failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            guard dayPlanState.pendingEdits[task.id.uuidString.lowercased()] == nil else {
                errorMessage = UserFacingFailure.sentence(for: error, during: .renameTask)
                return false
            }
        }
        return true
    }

    func task(forTimerID timerID: String) -> FocusTask? {
        statePublisher.task(forTimerID: timerID, snapshot: publicationSnapshot)
    }

    func displayTask(for timer: CanonicalTimer) -> FocusTask? {
        statePublisher.displayTask(for: timer, snapshot: publicationSnapshot)
    }

    /// Title of the selected focus task, whatever phase is running.
    /// `displayTask` is nil for breaks by design; the widget needs the
    /// selection itself. Falls back to known tasks when the projection has
    /// not converged the selection yet.
    func selectedTaskTitle() -> String? {
        guard let id = selectedTaskID else { return nil }
        let snapshot = publicationSnapshot
        return snapshot.tasks.first(where: { $0.id == id })?.title
            ?? snapshot.state.knownTasks.first(where: { $0.id == id })?.title
    }

    func taskSummaries(for date: Date = .now, calendar: Calendar = .current) -> [TaskDailySummary] {
        derivedCache.taskSummaries(
            for: date,
            calendar: calendar,
            historyVersion: historyVersion,
            tasksVersion: tasksVersion,
            history: history,
            tasks: tasks,
            publisher: statePublisher
        )
    }

    func dayFocusTotals(for date: Date = .now, calendar: Calendar = .current) -> (finishedPomodoros: Int, timeSpentMs: Int64) {
        derivedCache.dayFocusTotals(
            for: date,
            calendar: calendar,
            historyVersion: historyVersion,
            history: history,
            publisher: statePublisher
        )
    }

    func completedFocusSummaries() -> [CompletedFocusSummary] {
        _ = knownTasksRevision
        return derivedCache.completedFocusSummaries(
            historyVersion: historyVersion,
            lookupVersion: taskLookupVersion,
            history: history,
            knownTasks: timerState.knownTasks,
            tasks: tasks,
            publisher: statePublisher
        )
    }

    func canRepeatTask(of item: HistoryItem) -> Bool {
        guard item.phase == .focus else { return false }
        guard let raw = item.taskId else { return true }
        guard let id = UUID(uuidString: raw), !taskBoardDone.contains(id),
              pendingTaskDeletion.entry?.id != id else { return false }
        return tasks.contains(where: { $0.id == id })
    }

    func repeatFocus(_ item: HistoryItem) -> Bool {
        let task = item.taskId.flatMap(UUID.init(uuidString:))
        guard activeTimer == nil, !isWorkspaceMutationBlocked,
              history.contains(item), canRepeatTask(of: item),
              selectedTaskID == task || selectFocusTask(task, from: .timerControls),
              selectedPhase == .focus || selectPhase(.focus, from: .timerControls),
              selectedPhase == .focus, selectedTaskID == task else { return false }
        return start()
    }

    private var historyTaskLookup: [UUID: FocusTask] {
        _ = knownTasksRevision
        return derivedCache.taskLookup(
            version: taskLookupVersion,
            knownTasks: timerState.knownTasks,
            tasks: tasks,
            publisher: statePublisher
        )
    }

    func taskContext(for item: HistoryItem) -> String {
        guard item.taskId != nil else { return String(localized: "Unassigned") }
        return statePublisher.taskContext(for: item, taskByID: historyTaskLookup)
    }

    private var publicationSnapshot: AppStatePublisher.Snapshot {
        AppStatePublisher.Snapshot(
            canonicalTimer: canonicalTimer,
            history: history,
            tasks: tasks,
            state: timerState
        )
    }

    func registerBackgroundSync() {
        _ = backgroundSyncCoordinator.registerBackgroundTasks()
        backgroundSyncCoordinator.scheduleNextBackgroundSync()
    }

    func scheduleBackgroundSync() {
        backgroundSyncCoordinator.scheduleNextBackgroundSync()
    }

    @discardableResult
    func handleRemoteNotificationToken(_ tokenData: Data) async -> Bool {
        guard backgroundSyncCoordinator.storeAPNsToken(tokenData) != nil else { return false }
        return await registerStoredPushTokenIfSignedIn()
    }

    @discardableResult
    private func registerStoredPushTokenIfSignedIn() async -> Bool {
        guard let currentUser = user else { return false }
        return await api.registerPushToken(
            with: backgroundSyncCoordinator,
            accountID: currentUser.id,
            deviceID: timerState.deviceId,
            sandbox: BackgroundSyncCoordinator.isAPNsSandbox()
        )
    }

    func handleSilentWakeNotification(userInfo: [AnyHashable: Any]) async -> Bool {
        await backgroundSyncCoordinator.handleSilentWakeNotification(userInfo: userInfo)
    }

    func performBackgroundSync() async -> Bool {
        holdForegroundGateUntilActive()
        if activeRestore != nil || sessionState == .restoring {
            await restore()
            guard !Task.isCancelled else { return false }
        }
        // A sync that already runs may have read the server before this wake was
        // sent. Only a sync that starts after it covers the wake.
        return await syncStartingAfterRunningSync()
    }

    /// A process launched by a wake has never left the foreground, so this also
    /// makes the first activation count as a return.
    private func holdForegroundGateUntilActive() {
        guard !sceneIsActive else { return }
        wakeHoldsForegroundGate = true
        hasLeftForeground = true
        foregroundSyncPending = true
    }

    private func syncStartingAfterRunningSync() async -> Bool {
        if let earlierSync = centralizedSyncTask {
            _ = await earlierSync.value
            if centralizedSyncTask == earlierSync {
                centralizedSyncTask = nil
                centralizedSyncTaskID = nil
            }
            guard !Task.isCancelled else { return false }
        }
        if let laterSync = centralizedSyncTask {
            return await laterSync.value
        }
        let started = await sync(force: true)
        if !started, let ongoingSync = centralizedSyncTask {
            return await ongoingSync.value
        }
        return started
    }

    @discardableResult
    func reconcileInstallIdentityIfNeeded(installDeviceID: String? = nil) -> Bool {
        guard installDeviceID != nil
            || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else {
            installIdentityResolved = true
            return false
        }
        let resolvedID = installDeviceID ?? DeviceInstallIdentity.currentInstallDeviceID(
            seedDeviceID: timerState.installIdentitySeeded == true ? nil : timerState.deviceId
        )
        guard let targetID = resolvedID else { return false }
        do {
            let core = try SharedCore.bundled()
            let changed = try DeviceInstallIdentity.reconcileBackupRestore(
                state: &timerState,
                coreCall: EventLogRuntime.makeCoreCall(core),
                installDeviceID: targetID
            )
            if changed { _ = persist() }
            installIdentityResolved = true
            return changed
        } catch {
            Self.logger.error("reconcileInstallIdentity failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            return false
        }
    }

    func restore() async {
        while let running = activeRestore {
            guard running.isAbandoned else { return await running.join() }
            await running.waitUntilEnded()
            guard !Task.isCancelled else { return }
        }
        let started = SharedRestore { [weak self] in
            await self?.runRestore()
            self?.activeRestore = nil
        }
        activeRestore = started
        await started.join()
    }

    private func runRestore() async {
        guard snapshotLoadFailure == nil else { return }
        reconcileInstallIdentityIfNeeded()
        // The saved workspace is ready here; finish a deletion the last
        // process left open before the account session can replace it.
        replayTaskDeletionMarker()
        if accountDeletionPurgeState != nil {
            await resumeAccountDeletion()
            return
        }
        guard sessionState == .restoring else { return }
        let transition = await accountSessionCoordinator.restore(
            cachedUser: timerState.cachedUser ?? timerState.bootstrapUser
        )
        switch applyCoordinatorTransition(transition) {
        case .ignored:
            return
        case .localOnly:
            if !needsForegroundSync {
                clearForegroundSyncGate()
                reconcileTimerCompletion()
            }
            return
        case .verify(let operation):
            await verifyRestoredSession(operation: operation)
        case .unauthorized(let operation):
            await invalidateUnauthorizedSession(operation: operation)
        }
    }

    func allowTimerAlerts() async {
        do {
            try await alarmScheduler.requestAuthorization()
        } catch {
            Self.logger.error("allowTimerAlerts failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.capture(error, operation: .timer)
        }
        completePermissionIntroduction()
    }

    func skipTimerAlertPermissions() {
        completePermissionIntroduction()
    }

    func signIn() {
        guard snapshotLoadFailure == nil else { return }
        guard accountDeletionPurgeState == nil else {
            errorMessage = String(localized: "Finish account deletion cleanup before signing in.")
            return
        }
        // A sign-in can switch accounts; the deletion belongs to the
        // workspace the person deleted it from. A refused delete stops the
        // sign-in so its sentence stays visible.
        guard pendingTaskDeletion.flush() else { return }
        let transition = accountSessionCoordinator.beginSignIn(
            isWorking: isWorking
        )
        guard case .started(let operation) = applyCoordinatorTransition(transition) else {
            return
        }
        isWorking = true
        errorMessage = nil
        Task {
            defer {
                if accountSessionCoordinator.owns(operation) { isWorking = false }
            }
            let authentication = await accountSessionCoordinator.authenticate(
                operation,
                deviceID: timerState.deviceId,
                platform: Self.platform
            )
            switch applyCoordinatorTransition(authentication) {
            case .stale, .cancelled:
                return
            case .authenticated(let user, let operation):
                await completeAuthenticatedSession(
                    user: user,
                    operation: operation
                )
            case .failed(let message):
                errorMessage = message
            }
        }
    }

    func confirmAccountSwitch() async {
        guard pendingTaskDeletion.flush() else { return }
        guard let proposed = accountSessionCoordinator.confirmAccountSwitch(
            state: timerState,
            authenticatedUser: user
        ) else { return }
        // R50-AP01: commit previous/proposed atomically. Install the
        // switched projection and alarm only after durable success.
        let previous = timerState
        let previousTimer = canonicalTimer
        let saved = accountSessionCoordinator.persistAtomically(
            previous: previous,
            proposed: proposed,
            to: .local,
            rebuildsOnRollback: false
        )
        guard applyPersistenceTransition(saved) else {
            reportAccountSwitchPersistFailure()
            errorMessage = String(localized: "Account switch paused because local data could not be saved.")
            return
        }
        applyCoordinatorPublication(accountSessionCoordinator.finishConfirmedAccountSwitch())
        rebuildOptimisticState()
        // R52-AP03: confirmed switch starts a new workspace epoch so deferred
        // Watch settings from the previous account are rejected as stale.
        rotateWatchWorkspaceGeneration()
        reconcileAlarm(
            from: previousTimer,
            to: activeTimer,
            at: effectivePhysicalNow() ?? now()
        )
        await sync(force: true)
    }

    private func reportAccountSwitchPersistFailure() {
        let quarantined = snapshotLoadFailure != nil
        let outcome: AccountSwitchConfirmDiagnostics.Outcome =
            quarantined ? .uncertain : .failed
        let diagnostic = AccountSwitchConfirmDiagnostics(
            outcome: outcome,
            quarantined: quarantined,
            pendingOperations: pendingChangeCount
        )
        Self.logger.error("\(DiagnosticPrivacy.publicSummary(diagnostic), privacy: .public)")
        SentryCapture.captureRecurring(key: diagnostic.key, limit: 3, error: diagnostic, operation: .account)
    }

    func cancelAccountSwitch() async {
        guard timerState.pendingAccountSwitchUser != nil, !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        errorMessage = nil
        if let failure = await accountSessionCoordinator.logout() {
            errorMessage = failure
            reportAccountSwitchCancelFailure(stage: .credentials)
            return
        }
        backgroundSyncCoordinator.clearRegistrationState()
        var proposed = timerState
        proposed.pendingAccountSwitchUser = nil
        let previous = timerState
        let saved = accountSessionCoordinator.persistAtomically(
            previous: previous,
            proposed: proposed,
            to: persistenceDestination(for: proposed),
            rebuildsOnRollback: true
        )
        guard applyPersistenceTransition(saved) else {
            reportAccountSwitchCancelFailure(stage: .persist)
            errorMessage = String(localized: "Account switch cancellation paused because local data could not be saved.")
            return
        }
        guard let transition = accountSessionCoordinator.beginAccountSwitchCancellation(
            hasPendingAccountSwitch: true, isWorking: false
        ) else { return }
        applyAccountReset(transition)
        errorMessage = nil
    }

    private func reportAccountSwitchCancelFailure(stage: AccountSwitchCancelDiagnostics.Stage) {
        let quarantined = snapshotLoadFailure != nil
        let outcome: AccountSwitchCancelDiagnostics.Outcome = quarantined ? .uncertain : .failed
        let diagnostic = AccountSwitchCancelDiagnostics(
            stage: stage,
            outcome: outcome,
            quarantined: quarantined,
            pendingOperations: pendingChangeCount
        )
        Self.logger.error("\(DiagnosticPrivacy.publicSummary(diagnostic), privacy: .public)")
        SentryCapture.captureRecurring(key: diagnostic.key, limit: 3, error: diagnostic, operation: .account)
    }

    func signOut() {
        guard snapshotLoadFailure == nil, !isWorking else { return }
        // Before the sign-out fence: the fence refuses every workspace
        // mutation, the delete included. A refused delete stops the
        // sign-out, so the person sees why the task is back.
        guard pendingTaskDeletion.flush() else { return }
        let preservesBootstrapResolution = timerState.cachedUser == nil && timerState.bootstrapUser != nil
        signInExpired = false
        isWorking = true
        isSignOutTransitionActive = true
        roomReplicationController.revokeTransitions()
        Task {
            await persistLogoutThenReset(
                preservesBootstrapResolution: preservesBootstrapResolution
            )
        }
    }

    private func persistLogoutThenReset(
        preservesBootstrapResolution: Bool
    ) async {
        let detached = await detachAccountThenReset(
            preservesBootstrapResolution: preservesBootstrapResolution
        )
        isSignOutTransitionActive = false
        isWorking = false
        resumeWorkspaceAfterSignOut(detached: detached)
    }

    // Returns true once credentials are detached. Every false return keeps
    // the account workspace.
    private func detachAccountThenReset(
        preservesBootstrapResolution: Bool
    ) async -> Bool {
        errorMessage = nil
        guard prepareSignedOutReturnState(preservesBootstrapResolution: preservesBootstrapResolution) else {
            return false
        }
        await quiesceCentralizedSyncForSignOut()
        let previous = timerState
        let proposal = signedOutProposal(preservesBootstrapResolution: preservesBootstrapResolution)
        guard precommitSignedOutSnapshot(previous: previous, proposed: proposal.state) else {
            return false
        }
        if let failure = await accountSessionCoordinator.logout() {
            restoreAccountSnapshotAfterDetachFailure()
            reportSignOutFailure(stage: .credentials)
            errorMessage = failure
            return false
        }
        backgroundSyncCoordinator.clearRegistrationState()
        Self.removeSealedHistory(sealedHistory)
        finishSignedOutPublication(
            preservesBootstrapResolution: preservesBootstrapResolution,
            proposal: proposal,
            previousTimerID: canonicalTimer?.id
        )
        return true
    }

    // R54-AP03/AP05: sign-out quiescence cancelled the completion deadline
    // and centralized streams under the fence. Once the fence is released,
    // rearm the deadline of whatever workspace this device now holds: the
    // account workspace after a failed sign-out, or after a successful one
    // the retained Iroh room or preserved bootstrap workspace, whose running
    // timer survives sign-out. A fresh signed-out workspace has no timer, so
    // nothing is armed for it. Streams restart only while credentials remain.
    // A quarantined snapshot stays fail-closed because both paths refuse
    // while mutations are blocked.
    private func resumeWorkspaceAfterSignOut(detached: Bool) {
        reconcileTimerCompletion()
        guard !detached else { return }
        roomReplicationController.resumeCentralizedStreamsIfEligible()
    }

    private func signedOutProposal(
        preservesBootstrapResolution: Bool
    ) -> AccountLifecycleController.SignedOutStorageTransition {
        accountSessionCoordinator.signedOutStorageTransition(
            state: timerState,
            replicationMode: replicationMode,
            preservesBootstrapResolution: preservesBootstrapResolution,
            activeReturnState: roomStore.activeReturnState
        )
    }

    private func precommitSignedOutSnapshot(
        previous: PersistedTimerState,
        proposed: PersistedTimerState
    ) -> Bool {
        let precommit = accountSessionCoordinator.persistAtomically(
            previous: previous,
            proposed: proposed,
            to: persistenceDestination(for: proposed),
            rebuildsOnRollback: true
        )
        guard precommit.action.succeeded else {
            _ = applyPersistenceTransition(precommit)
            reportSignOutFailure(stage: replicationMode == .iroh ? .roomSnapshot : .snapshot)
            errorMessage = String(localized: "Sign-out paused because local data could not be saved.")
            return false
        }
        return true
    }

    private func restoreAccountSnapshotAfterDetachFailure() {
        guard persist() else {
            reportSignOutFailure(stage: .snapshot)
            return
        }
    }

    private func reportSignOutFailure(stage: SignOutDiagnostics.Stage) {
        let quarantined = snapshotLoadFailure != nil
        let outcome: SignOutDiagnostics.Outcome = quarantined ? .uncertain : .failed
        let diagnostic = SignOutDiagnostics(
            stage: stage,
            outcome: outcome,
            quarantined: quarantined,
            pendingOperations: pendingChangeCount
        )
        Self.logger.error("\(DiagnosticPrivacy.publicSummary(diagnostic), privacy: .public)")
        SentryCapture.captureRecurring(key: diagnostic.key, limit: 3, error: diagnostic, operation: .account)
    }

    // R52-AP02: reports a domain mutation refused while the sign-out
    // transition owns the workspace. Bounded pending count only.
    private func refuseWorkspaceMutationDuringSignOut() {
        guard isSignOutTransitionActive else { return }
        let diagnostic = SignOutMutationRefusedDiagnostics(pendingOperations: pendingChangeCount)
        Self.logger.error("\(DiagnosticPrivacy.publicSummary(diagnostic), privacy: .public)")
        SentryCapture.captureRecurring(key: diagnostic.key, limit: 3, error: diagnostic, operation: .account)
        if errorMessage == nil {
            errorMessage = String(localized: "Sign-out is in progress. Changes are paused until it finishes.")
        }
    }

    private func quiesceCentralizedSyncForSignOut() async {
        deferredTimerControl = nil
        roomReplicationController.cancelCentralizedStreams()
        applyCoordinatorPublication(accountSessionCoordinator.quiesce())
        let task = centralizedSyncTask
        task?.cancel()
        _ = await task?.value
    }

    private func finishSignedOutPublication(
        preservesBootstrapResolution: Bool,
        proposal: AccountLifecycleController.SignedOutStorageTransition,
        previousTimerID: String?
    ) {
        guard let transition = accountSessionCoordinator.beginSignOut(
            isWorking: false,
            preservesBootstrapResolution: preservesBootstrapResolution,
            pendingStrategy: timerState.pendingBootstrapResolution?.strategy
        ) else {
            reportSignOutFailure(stage: .publish)
            errorMessage = String(localized: "Sign-out paused because local data could not be saved.")
            watchSync.push()
            return
        }
        applyAccountReset(transition)
        timerState = proposal.state
        if proposal.rebuildsProjection { rebuildOptimisticState() }
        // R54-AP05: only a timer that left with the account workspace loses
        // its alarm. An Iroh sign-out keeps the room and its running timer.
        if !preservesBootstrapResolution, let timerID = previousTimerID, canonicalTimer?.id != timerID {
            cancelAlarm(timerID: timerID)
        }
        guard persist() else {
            reportSignOutFailure(stage: .publish)
            errorMessage = String(localized: "Sign-out paused because local data could not be saved.")
            watchSync.push()
            return
        }
        // R52-AP03: signed-out workspace starts a new epoch so deferred Watch
        // settings queued before sign-out are rejected instead of mutating it.
        rotateWatchWorkspaceGeneration()
        errorMessage = nil
        watchSync.push()
    }

    private func applyAccountReset(
        _ transition: CentralizedAccountSessionCoordinator.Transition<
            CentralizedAccountSessionCoordinator.ResetAction
        >
    ) {
        applyCoordinatorPublication(transition.publication)
        if let working = transition.action.isWorking { isWorking = working }
        applyCoordinatorEffects(transition.effects)
    }

    private func prepareSignedOutReturnState(preservesBootstrapResolution: Bool) -> Bool {
        let transition = accountSessionCoordinator.signedOutStorageTransition(
            state: timerState,
            replicationMode: replicationMode,
            preservesBootstrapResolution: preservesBootstrapResolution,
            activeReturnState: roomStore.activeReturnState
        )
        if let returnState = transition.irohReturnState {
            guard precommitSignedOutLocalFallback(returnState) else { return false }
            do {
                try roomStore.replaceActiveReturnState(returnState)
            } catch {
                reportSignOutFailure(stage: .roomSnapshot)
                Self.logger.error("prepareSignedOutReturnState return-state failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
                SentryCapture.captureOnce(key: "sign-out-return-state", error: error, operation: .persistence)
                errorMessage = String(localized: "Sign-out paused because its recovery state could not be saved.")
                return false
            }
        }
        return true
    }

    private func precommitSignedOutLocalFallback(_ state: PersistedTimerState) -> Bool {
        // The local snapshot remains reachable when room secrets are unavailable.
        // Commit the safe return workspace without installing it over the shared room.
        let saved = persistence.persist(state, to: .local)
        guard saved.succeeded else {
            snapshotLoadFailure = persistence.snapshotLoadFailure
            if snapshotLoadFailure != nil {
                roomReplicationController.cancelRetry()
                roomReplicationController.cancelCentralizedStreams()
            }
            reportSignOutFailure(stage: .localSnapshot)
            errorMessage = String(localized: "Sign-out paused because local data could not be saved.")
            return false
        }
        return true
    }

    func deleteAccount(confirmation: String) async {
        guard confirmation == "DELETE", isSignedIn, !isWorking else { return }
        guard pendingTaskDeletion.flush() else { return }
        isWorking = true
        errorMessage = nil
        defer { isWorking = false }
        let topology: AccountDeletionRoomTopology?
        do {
            topology = try roomStore.accountDeletionTopology()
        } catch {
            Self.logger.error("deleteAccount topology failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.capture(error, operation: .persistence)
            topology = nil
        }
        guard let topology,
              persistPreparedAccountDeletion(topology: topology) else {
            errorMessage = String(localized: "Account deletion paused because its recovery state could not be saved.")
            return
        }
        await roomReplicationController.quiesceForAccountDeletion()
        await quiesceCentralizedSyncForAccountDeletion()
        switch await accountSessionCoordinator.deleteAccount(confirmation: confirmation) {
        case .rejected(let message):
            guard clearAccountDeletionState() else {
                quarantineAccountDeletion()
                errorMessage = String(localized: "Account deletion was rejected, but its recovery state could not be cleared.")
                return
            }
            let rollback = await roomReplicationController.rollbackAccountDeletion(
                environment: roomReplicationEnvironment
            )
            if rollback == .synchronize { await sync(force: true) }
            errorMessage = message
            return
        case .unknown:
            quarantineAccountDeletion()
            errorMessage = String(localized: "Account deletion is waiting to confirm the remote result.")
            return
        case .committed:
            quarantineAccountDeletion()
        }
        guard persistAccountDeletionState(.remoteCommitted) else {
            errorMessage = String(localized: "Account deletion was confirmed, but local cleanup is waiting for durable recovery state.")
            return
        }
        await finishConfirmedAccountDeletion()
    }

    private func resumeAccountDeletion() async {
        quarantineAccountDeletion()
        await roomReplicationController.quiesceForAccountDeletion()
        await quiesceCentralizedSyncForAccountDeletion()
        if accountDeletionPurgeState == .prepared {
            let discovered: AccountDeletionRoomTopology
            do {
                discovered = try roomStore.accountDeletionTopology()
            } catch {
                Self.logger.error("resumeAccountDeletion topology failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
                SentryCapture.capture(error, operation: .persistence)
                errorMessage = String(localized: "Account deletion paused because its recovery state could not be saved.")
                return
            }
            let retained = AccountDeletionRoomTopology(
                roomIDs: (accountDeletionRecord?.roomIDs ?? []) + discovered.roomIDs,
                roomSecretAccounts: (accountDeletionRecord?.roomSecretAccounts ?? [])
                    + discovered.roomSecretAccounts
            )
            guard persistPreparedAccountDeletion(topology: retained) else {
                errorMessage = String(localized: "Account deletion paused because its recovery state could not be saved.")
                return
            }
            guard await accountSessionCoordinator.restoreAccountDeletionCredentials() else {
                errorMessage = String(localized: "Account deletion is waiting for retained credentials.")
                return
            }
            guard case .committed = await accountSessionCoordinator.deleteAccount(
                confirmation: "DELETE"
            ) else {
                errorMessage = String(localized: "Account deletion is waiting to confirm the remote result.")
                return
            }
            guard persistAccountDeletionState(.remoteCommitted) else { return }
        }
        await finishConfirmedAccountDeletion()
    }

    func retryAccountDeletionRecovery() async {
        guard accountDeletionPurgeState != nil, !isWorking else { return }
        isWorking = true
        errorMessage = nil
        defer { isWorking = false }
        await resumeAccountDeletion()
    }

    // Internal (not private) so SentryCaptureTests drives the real
    // purge path instead of calling SentryCapture directly.
    func finishConfirmedAccountDeletion() async {
        guard let retainedRoomIDs = accountDeletionRoomIDs(),
              let retainedAccounts = accountDeletionRoomSecretAccounts() else {
            quarantineAccountDeletion()
            errorMessage = String(localized: "Account data was removed; use Retry account deletion to continue room cleanup.")
            return
        }
        let credentialsCleared = await accountSessionCoordinator.clearTokens()
        timerState = .fresh()
        rebuildOptimisticState()
        guard persistLocalAccountPurge(), Self.removeSealedHistory(sealedHistory) else {
            quarantineAccountDeletion()
            errorMessage = String(localized: "Account deletion was confirmed; use Retry account deletion to continue local cleanup.")
            return
        }
        do {
            try roomStore.purgeAccountData(
                retainedRoomIDs: retainedRoomIDs,
                roomSecretAccounts: retainedAccounts
            )
        } catch {
            Self.logger.error("purgeAccountData failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.capture(error, operation: .persistence)
            quarantineAccountDeletion()
            errorMessage = String(localized: "Account deletion was confirmed; use Retry account deletion to continue room cleanup.")
            return
        }
        guard credentialsCleared else {
            errorMessage = String(localized: "Account data was removed; use Retry account deletion to continue credential cleanup.")
            return
        }
        guard completeAccountDeletionOfflineReset() else { return }
    }

    // Tail of finishConfirmedAccountDeletion (AP58): durably select Offline
    // and release deletion state. Each durable-write failure is logged +
    // captured once (AP59) and leaves a localized retry message.
    private func completeAccountDeletionOfflineReset() -> Bool {
        defaults.set(ReplicationMode.offline.rawValue, forKey: Self.replicationModeKey)
        guard defaults.string(forKey: Self.replicationModeKey) == ReplicationMode.offline.rawValue else {
            Self.logger.error("completeAccountDeletionOfflineReset replication-mode write failed")
            SentryCapture.captureOnce(
                key: "account-deletion-offline-mode",
                error: AccountDeletionDurableWriteError(step: .replicationMode), operation: .persistence
            )
            errorMessage = String(localized: "Local cleanup completed; use Retry account deletion to continue recovery-state cleanup.")
            return false
        }
        guard clearAccountDeletionRoomIDs() else {
            Self.logger.error("completeAccountDeletionOfflineReset room-ids clear failed")
            SentryCapture.captureOnce(
                key: "account-deletion-room-ids",
                error: AccountDeletionDurableWriteError(step: .roomIDs), operation: .persistence
            )
            errorMessage = String(localized: "Account data was removed; use Retry account deletion to continue room cleanup.")
            return false
        }
        replicationMode = .offline
        roomInvite = nil
        isIrohRoomLeaveConfirmationPresented = false
        isIrohRoomLeaveAwaitingDecision = false
        irohStatus = .stopped
        rebuildOptimisticState()
        guard clearAccountDeletionState() else {
            Self.logger.error("completeAccountDeletionOfflineReset deletion-state clear failed")
            SentryCapture.captureOnce(
                key: "account-deletion-state",
                error: AccountDeletionDurableWriteError(step: .deletionState), operation: .persistence
            )
            errorMessage = String(localized: "Local cleanup completed; use Retry account deletion to continue recovery-state cleanup.")
            return false
        }
        roomReplicationController.completeAccountDeletion()
        return true
    }

    private func quarantineAccountDeletion() {
        if let timer = canonicalTimer {
            cancelAlarm(timerID: timer.id)
        }
        applyAccountReset(accountSessionCoordinator.completeDeletion())
        timerState = .fresh()
        canonicalTimer = nil
        history = []
        tasks = []
        completionAlertTimerID = nil
        // R52-AP03: deleted account's workspace epoch ends here.
        rotateWatchWorkspaceGeneration()
        watchSync.push()
    }

    private func persistPreparedAccountDeletion(
        topology: AccountDeletionRoomTopology
    ) -> Bool {
        if let accountDeletionJournal {
            let record = AccountDeletionJournal.Record(
                phase: .prepared,
                roomIDs: topology.roomIDs,
                roomSecretAccounts: topology.roomSecretAccounts
            )
            let result = reconcileJournalSave(record, journal: accountDeletionJournal)
            switch result.outcome {
            case .applied(let observed):
                accountDeletionRecord = observed
                accountDeletionPurgeState = observed.phase == .remoteCommitted
                    ? .remoteCommitted : .prepared
                if !result.completedWithoutError { quarantineAccountDeletion() }
                return result.completedWithoutError && observed.phase == .prepared
            case .unknown:
                accountDeletionRecord = record
                accountDeletionPurgeState = .prepared
                quarantineAccountDeletion()
                return false
            case .notApplied:
                return false
            }
        }
        guard persistAccountDeletionRoomIDs(topology.roomIDs),
              persistAccountDeletionState(.prepared) else {
            _ = clearAccountDeletionRoomIDs()
            return false
        }
        return true
    }

    private enum JournalSaveOutcome {
        case applied(AccountDeletionJournal.Record)
        case notApplied
        case unknown
    }

    private func reconcileJournalSave(
        _ record: AccountDeletionJournal.Record,
        journal: AccountDeletionJournal
    ) -> (outcome: JournalSaveOutcome, completedWithoutError: Bool) {
        let prior: AccountDeletionJournal.LoadResult
        do {
            prior = try journal.load()
        } catch {
            Self.logger.error("reconcileJournalSave load failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.capture(error, operation: .persistence)
            return (.unknown, false)
        }
        if case .record(let priorRecord) = prior,
           priorRecord.phase == .remoteCommitted,
           record.phase == .prepared {
            return (.applied(priorRecord), true)
        }
        let completedWithoutError: Bool
        do {
            try journal.save(record)
            completedWithoutError = true
        } catch {
            Self.logger.error("reconcileJournalSave failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.capture(error, operation: .persistence)
            completedWithoutError = false
        }
        let current: AccountDeletionJournal.LoadResult
        do {
            current = try journal.load()
        } catch {
            Self.logger.error("reconcileJournalSave verify-load failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.capture(error, operation: .persistence)
            return (.unknown, completedWithoutError)
        }
        if case .record(let observed) = current,
           observed.phase == .remoteCommitted {
            return (.applied(observed), completedWithoutError)
        }
        if current == .record(record) { return (.applied(record), completedWithoutError) }
        if current == prior { return (.notApplied, completedWithoutError) }
        return (.unknown, completedWithoutError)
    }

    private func persistAccountDeletionState(_ state: AccountDeletionPurgeState) -> Bool {
        if let accountDeletionJournal {
            guard let current = accountDeletionRecord else { return false }
            let phase: AccountDeletionJournal.Phase = state == .prepared
                ? .prepared : .remoteCommitted
            let record = AccountDeletionJournal.Record(
                phase: phase,
                roomIDs: current.roomIDs,
                roomSecretAccounts: current.roomSecretAccounts
            )
            let result = reconcileJournalSave(record, journal: accountDeletionJournal)
            guard case .applied(let observed) = result.outcome,
                  observed.phase == .remoteCommitted else { return false }
            accountDeletionRecord = observed
            accountDeletionPurgeState = .remoteCommitted
            return true
        }
        defaults.set(state.rawValue, forKey: Self.accountDeletionStateKey)
        guard defaults.string(forKey: Self.accountDeletionStateKey) == state.rawValue else {
            return false
        }
        accountDeletionPurgeState = state
        return true
    }

    // Internal (not private) so SentryCaptureTests drives the real
    // clear path instead of calling SentryCapture directly.
    func clearAccountDeletionState() -> Bool {
        if let accountDeletionJournal {
            do {
                try accountDeletionJournal.clear()
                guard try accountDeletionJournal.load() == .absent else { return false }
                accountDeletionRecord = nil
                accountDeletionPurgeState = nil
                return true
            } catch {
                Self.logger.error("clearAccountDeletionState failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
                SentryCapture.capture(error, operation: .persistence)
                return false
            }
        }
        defaults.removeObject(forKey: Self.accountDeletionStateKey)
        guard defaults.object(forKey: Self.accountDeletionStateKey) == nil else { return false }
        accountDeletionPurgeState = nil
        return true
    }

    private func persistAccountDeletionRoomIDs(_ roomIDs: [String]) -> Bool {
        let data: Data
        do {
            data = try JSONEncoder().encode(roomIDs.sorted())
        } catch {
            Self.logger.error("persistAccountDeletionRoomIDs encode failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.capture(error, operation: .persistence)
            return false
        }
        defaults.set(data, forKey: Self.accountDeletionRoomIDsKey)
        return defaults.data(forKey: Self.accountDeletionRoomIDsKey) == data
    }

    private func accountDeletionRoomIDs() -> [String]? {
        if accountDeletionJournal != nil { return accountDeletionRecord?.roomIDs }
        guard let data = defaults.data(forKey: Self.accountDeletionRoomIDsKey) else { return nil }
        do {
            return try JSONDecoder().decode([String].self, from: data)
        } catch {
            Self.logger.error("accountDeletionRoomIDs decode failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.capture(error, operation: .persistence)
            return nil
        }
    }

    private func accountDeletionRoomSecretAccounts() -> [String]? {
        if accountDeletionJournal != nil { return accountDeletionRecord?.roomSecretAccounts }
        return accountDeletionRoomIDs()?.map { "room-secret-v1.\($0)" }
    }

    private func clearAccountDeletionRoomIDs() -> Bool {
        if accountDeletionJournal != nil { return true }
        defaults.removeObject(forKey: Self.accountDeletionRoomIDsKey)
        return defaults.object(forKey: Self.accountDeletionRoomIDsKey) == nil
    }

    private func persistLocalAccountPurge() -> Bool {
        applyPersistenceTransition(accountSessionCoordinator.persist(
            timerState,
            to: .local
        ))
    }

    @discardableResult
    func handleGoogleSignInURL(_ url: URL) -> Bool {
        accountSessionCoordinator.handleGoogleSignInURL(url)
    }

    @discardableResult
    func start() -> Bool {
        start(plannedDurationMs: nil, openEnded: nil)
    }

    @discardableResult
    func start(plannedDurationMs: Int64?, openEnded: Bool? = nil) -> Bool {
        let shouldOpenEnd = resolvedOpenEndedForStart(openEnded)
        let control = startControl(plannedDurationMs: plannedDurationMs, openEnded: shouldOpenEnd)
        if !isWorkspaceMutationBlocked,
           canonicalTimer?.status != .running,
           canonicalTimer?.status != .paused,
           let saved = deferTimerControlIfSyncInFlight(control) {
            return saved
        }
        if plannedDurationMs != nil || shouldOpenEnd {
            return performWorkspaceMutation(.startTimerWithOptions(
                plannedDurationMs: plannedDurationMs,
                openEnded: shouldOpenEnd
            ))
        }
        return performWorkspaceMutation(.startTimer)
    }

    @discardableResult
    func pause(at explicitDate: Date? = nil) -> Bool {
        let date = explicitDate ?? effectivePhysicalNow() ?? now()
        if !isWorkspaceMutationBlocked,
           let timer = canonicalTimer,
           timer.status == .running,
           let saved = deferTimerControlIfSyncInFlight(.pause(timerID: timer.id, at: date)) {
            return saved
        }
        return performWorkspaceMutation(.pauseTimer(at: date))
    }

    @discardableResult
    func resume(at explicitDate: Date? = nil) -> Bool {
        let date = explicitDate ?? effectivePhysicalNow() ?? now()
        if !isWorkspaceMutationBlocked,
           let timer = canonicalTimer,
           timer.status == .paused,
           let saved = deferTimerControlIfSyncInFlight(.resume(timerID: timer.id, at: date)) {
            return saved
        }
        return performWorkspaceMutation(.resumeTimer(at: date))
    }

    /// Widget deep-link entry point: mirrors the main Start/Pause/Resume button.
    func toggleTimer() {
        switch canonicalTimer?.status {
        case .running:
            pause()
        case .paused:
            resume()
        default:
            start()
        }
    }

    @discardableResult
    func finish(at explicitDate: Date? = nil) -> Bool {
        // Finish commits through `.command` and `.commit`, which automatic
        // completion shares, so the person's Finish reports its use here.
        timerControlUsedInProcess = true
        guard !isWorkspaceMutationBlocked else { return false }
        if foregroundSyncPending, needsForegroundSync {
            // AP120: no sync result exists yet, so the copy must not claim
            // another device changed the timer — only that a sync gates finish.
            errorMessage = String(localized: "Syncing latest state before finish.")
            return false
        }
        let date = explicitDate ?? effectivePhysicalNow() ?? now()
        if let timer = canonicalTimer,
           timer.status == .running || timer.status == .paused,
           let saved = deferTimerControlIfSyncInFlight(.finish(timerID: timer.id, at: date)) {
            return saved
        }
        return finish(at: date, cancelsAlarm: true)
    }

    @discardableResult
    private func finish(
        at date: Date,
        cancelsAlarm: Bool,
        timer explicitTimer: CanonicalTimer? = nil,
        automatic: Bool = false,
        tap: TimerTap? = nil
    ) -> Bool {
        guard !isWorkspaceMutationBlocked else { return false }
        if foregroundSyncPending, needsForegroundSync { return false }
        guard let timer = explicitTimer ?? canonicalTimer,
              timer.status == .running || timer.status == .paused else { return false }
        let localDate = tap?.localDate ?? effectivePhysicalNow() ?? now()
        do {
            let occurredAt = try timerState.trustedOccurrenceDate(for: localDate, uptime: replayUptime(tap))
            let plan = try alarmEffectCoordinator.finishPlan(.init(
                timer: timer,
                completionDate: date,
                occurredAt: occurredAt,
                localDate: localDate,
                state: timerState.withoutDeferredTimerControl,
                replicationMode: replicationMode,
                physicalNow: localDate,
                autoStartsBreak: autoStartBreaks,
                automatic: automatic
            ))
            return commitFinishPlan(
                plan,
                timer: timer,
                cancelsAlarm: cancelsAlarm
            )
        } catch {
            reportFinishPlanFailure(error)
            return false
        }
    }

    private func commitFinishPlan(
        _ plan: AlarmEffectCoordinator.FinishPlan,
        timer: CanonicalTimer,
        cancelsAlarm: Bool
    ) -> Bool {
        switch plan {
        case .ignored:
            return false
        case .finish(let preparation):
            return commitFinishedTimer(
                preparation.state,
                timer: timer,
                commandID: preparation.command.id,
                cancelsAlarm: cancelsAlarm
            )
        case .irohBreak(let automaticBreak, let preparation):
            return startIrohBreak(
                automaticBreak,
                after: timer,
                preparation: preparation,
                cancelsAlarm: cancelsAlarm
            )
        case .centralizedBreak(let automaticBreak, let preparation):
            return startCentralizedBreak(
                automaticBreak,
                after: timer,
                preparation: preparation,
                cancelsAlarm: cancelsAlarm
            )
        }
    }

    private func commitFinishedTimer(
        _ state: PersistedTimerState,
        timer: CanonicalTimer,
        commandID: String,
        cancelsAlarm: Bool
    ) -> Bool {
        guard commitSynchronizedState(
            state,
            requiringTimerCommandIDs: [commandID]
        ) else { return false }
        if cancelsAlarm {
            cancelAlarm(timerID: timer.id)
        }
        return true
    }

    private func startIrohBreak(
        _ automaticBreak: TimerSessionController.AutomaticBreak,
        after timer: CanonicalTimer,
        preparation: TimerSessionController.FinishTransition,
        cancelsAlarm: Bool
    ) -> Bool {
        let finishID = preparation.command.id
        guard commitSynchronizedState(
                  preparation.state,
                  requiringTimerCommandIDs: [finishID]
              ),
              history.contains(where: { $0.commandId == finishID && $0.status == "completed" }),
              enqueue(
                  .start,
                  timerID: automaticBreak.timerID,
                  taskID: nil,
                  phase: automaticBreak.phase,
                  duration: automaticBreak.duration,
                  elapsed: 0
              ) else { return false }
        scheduleAutomaticBreak(automaticBreak, after: timer, cancelsAlarm: cancelsAlarm)
        return true
    }

    private func startCentralizedBreak(
        _ automaticBreak: TimerSessionController.AutomaticBreak,
        after timer: CanonicalTimer,
        preparation: TimerSessionController.FinishTransition,
        cancelsAlarm: Bool
    ) -> Bool {
        let transition: TimerSessionController.AutomaticBreakTransition
        do {
            transition = try timerSessionController.prepareCentralizedAutomaticBreak(
                automaticBreak,
                after: timer,
                finish: preparation
            )
        } catch {
            reportCentralizedBreakFailure(error)
            return false
        }
        guard commitSynchronizedState(
            transition.state,
            requiringTimerCommandIDs: [preparation.command.id, transition.command.id]
        ) else { return false }
        scheduleAutomaticBreak(automaticBreak, after: timer, cancelsAlarm: cancelsAlarm)
        return true
    }

    private func scheduleAutomaticBreak(
        _ automaticBreak: TimerSessionController.AutomaticBreak,
        after timer: CanonicalTimer,
        cancelsAlarm: Bool
    ) {
        executeAlarmPlan(timerSessionController.automaticBreakAlarmPlan(
            automaticBreak,
            replacing: timer.id,
            cancelsPreviousAlarm: cancelsAlarm
        ))
    }

    func cancel(at explicitDate: Date? = nil) {
        let date = explicitDate ?? effectivePhysicalNow() ?? now()
        if !isWorkspaceMutationBlocked,
           let timer = canonicalTimer,
           timer.status == .running || timer.status == .paused,
           deferTimerControlIfSyncInFlight(.cancel(timerID: timer.id, at: date)) != nil {
            return
        }
        _ = performWorkspaceMutation(.cancelTimer(at: date))
    }

    // While a centralized sync holds a timer claim through delivery or retry, Core
    // cannot safely project a dependent timer control against the unacked
    // command (appleWorkspace checks the safe base). Defer the tap with its
    // exact timestamp until the sync round commits so rapid toggles never
    // fail with an ineligible-mutation alert.
    private func deferTimerControlIfSyncInFlight(_ control: DeferredTimerControl) -> Bool? {
        guard replicationMode == .centralized,
              centralizedSyncTask != nil || isOffline,
              timerState.outgoingSyncClaim?.commands.isEmpty == false else { return nil }
        timerControlUsedInProcess = true
        let date = effectivePhysicalNow() ?? now()
        if let saved = deferredTimerControl, saved.control.repeats(control),
           let wallMs = WireBounds.physicalMilliseconds(for: date),
           WireBounds.isWithinClockSkew(wallMs: wallMs, occurredAt: saved.localDate) { return true }
        let previous = timerState
        var tap = TimerTap(control: control, localDate: date, uptime: uptime())
        guard let id = tap.id, persistence.permitReplay(id, replacing: deferredTimerControl?.id) else { return false }
        tap.requiresPermit = true
        if case .start = control {
            tap.lastCompletedTimerID = lastCompletedTimerID
            let claimed = timerState.outgoingSyncClaim?.commands.map(\.timerId) ?? []
            tap.knownTimerIDs = Set(history.map(\.timerId)).union(claimed)
        }
        deferredTimerControl = tap
        return persistAtomically(previous: previous, rebuildsOnRollback: false)
    }

    private var lastCompletedTimerID: String? {
        history.lazy.filter { $0.status == "completed" }.max {
            ($0.date ?? .distantPast, $0.timerId) < ($1.date ?? .distantPast, $1.timerId)
        }?.timerId
    }

    private func replayUptime(_ tap: TimerTap?) -> TimeInterval {
        let current = uptime()
        guard let tap else { return current }
        return tap.uptime > current ? -1 : tap.replayUptime
    }

    private func discardDeferredTimerControl() {
        guard let tap = deferredTimerControl else { return }
        // A failed workspace replacement can leave the old tap on disk.
        if let id = tap.id { persistence.recordDiscardedTap(id) }
        let previous = timerState
        deferredTimerControl = nil
        if !persistAtomically(previous: previous, rebuildsOnRollback: false) {
            deferredTimerControl = nil
        }
    }

    private func retainedTap(after acknowledgements: [Acknowledgement]) -> TimerTap? {
        guard acknowledgements.contains(where: { $0.outcome == .rejected }) else { return deferredTimerControl }
        // A failed directory sync can restore the previous workspace after a crash.
        if let id = deferredTimerControl?.id { persistence.recordDiscardedTap(id) }
        return nil
    }

    private func drainDeferredTimerControl(after acknowledgements: [Acknowledgement]) {
        guard let tap = deferredTimerControl, timerState.outgoingSyncClaim == nil else { return }
        // Intermediate writes during admission must still include the tap.
        if !isWorkspaceMutationBlocked, snapshotLoadFailure == nil,
           !acknowledgements.contains(where: { $0.outcome == .rejected }),
           applyDeferredTimerControl(tap) != nil { return }
        // Stale controls have no mutation to persist their removal.
        discardDeferredTimerControl()
    }

    // nil means the target changed; false means admission failed and the tap still belongs to this timer.
    private func applyDeferredTimerControl(_ tap: TimerTap) -> Bool? {
        switch tap.control {
        case .start(_, _, _, let plannedDurationMs, let openEnded):
            if let known = tap.knownTimerIDs, history.contains(where: { !known.contains($0.timerId) }) { return nil }
            guard tap.lastCompletedTimerID == lastCompletedTimerID else { return nil }
            guard canonicalTimer?.status != .running, canonicalTimer?.status != .paused else { return nil }
            guard tap.control == startControl(plannedDurationMs: plannedDurationMs, openEnded: openEnded) else { return nil }
            let intent: SynchronizedWorkspaceMutationController.Intent = (plannedDurationMs != nil || openEnded)
                ? .startTimerWithOptions(plannedDurationMs: plannedDurationMs, openEnded: openEnded)
                : .startTimer
            return performWorkspaceMutation(intent, tap: tap)
        case .pause(let timerID, let date):
            guard canonicalTimer?.id == timerID, canonicalTimer?.status == .running else { return nil }
            return performWorkspaceMutation(.pauseTimer(at: date), tap: tap)
        case .resume(let timerID, let date):
            guard canonicalTimer?.id == timerID, canonicalTimer?.status == .paused else { return nil }
            return performWorkspaceMutation(.resumeTimer(at: date), tap: tap)
        case .cancel(let timerID, let date):
            guard canonicalTimer?.id == timerID,
                  canonicalTimer?.status == .running || canonicalTimer?.status == .paused else { return nil }
            return performWorkspaceMutation(.cancelTimer(at: date), tap: tap)
        case .finish(let timerID, let date):
            guard canonicalTimer?.id == timerID,
                  canonicalTimer?.status == .running || canonicalTimer?.status == .paused else { return nil }
            return finish(at: date, cancelsAlarm: true, tap: tap)
        }
    }

    // AP92: retained although TimerControls no longer offers Dismiss.
    // Finished timers land on Skip and the next Start replaces them
    // (see startReplacesTerminalTimer), so this stays only as the
    // tested planClear API for clearing a terminal timer directly.
    func clear() {
        _ = performWorkspaceMutation(.clearTimer)
    }

    static let freshCompletionAlertWindow: TimeInterval = 60

    static func isFreshCompletionAlert(for timer: CanonicalTimer, at date: Date) -> Bool {
        let anchored = TimeInterval(timer.elapsedAtAnchorMs) / 1_000
        let deadline = timer.anchorAt.addingTimeInterval(max(0, timer.elapsedLimit - anchored))
        let overdue = date.timeIntervalSince(deadline)
        return overdue >= 0 && overdue <= freshCompletionAlertWindow
    }

    func clearCompletionAlert(for timerID: String, cancelsAlarm: Bool = false) {
        guard completionAlertTimerID == timerID else { return }
        if cancelsAlarm {
            cancelAlarm(timerID: timerID)
        }
        completionAlertTimerID = nil
    }

    func stopSound() {
        CompletionChimePlayer.shared.stop()
        guard let alertTimerID = completionAlertTimerID else { return }
        completionAlertTimerID = nil
        cancelAlarm(timerID: alertTimerID)
    }

    func completeIfNeeded(timerID: String, at date: Date) {
        guard !isWorkspaceMutationBlocked else { return }
        // Background stale-alarm fix: a fired-but-unacked OS alarm must not
        // finish from a stale snapshot when sync is pending after background.
        guard !foregroundSyncPending || !needsForegroundSync else { return }
        guard let timer = durableIrohTimerNeedingCompletion ?? canonicalTimer,
              timer.id == timerID,
              timer.status == .running,
              completionQueuedFor != timer.id else { return }
        // Fire-time canonical revalidation: drop stale finish when paused or
        // when canonical auto-completion remaining is still positive post-sync.
        // Open-ended focus only auto-finishes at its 4-hour limit, never at 0.
        guard timer.autoCompletionRemaining(at: date) <= 0 else { return }
        if replicationMode == .iroh {
            completeIrohTimerIfNeeded(timer, at: date)
            return
        }
        if finish(at: date, cancelsAlarm: false, timer: timer, automatic: true) {
            noteCompletionAlert(
                timerID: timer.id,
                isFresh: Self.isFreshCompletionAlert(for: timer, at: date)
            )
            stopCompletionAlertIfTimerStarted()
            completionQueuedFor = canonicalTimer?.status == .running ? timer.id : nil
        } else {
            retryAutomaticCompletion(timer: timer, at: date)
        }
    }

    private func retryAutomaticCompletion(timer: CanonicalTimer, at date: Date) {
        guard timerForCompletionDeadline()?.id == timer.id,
              timer.autoCompletionRemaining(at: date) <= 0,
              conflictMessage != nil || errorMessage != nil else { return }
        cancelTimerCompletion()
        scheduleTimerCompletion(minimumDelay: 5)
    }

    // Internal (not private) so SentryCaptureTests drives the real
    // iroh-completion path instead of calling SentryCapture directly.
    func completeIrohTimerIfNeeded(_ timer: CanonicalTimer, at date: Date) {
        let physicalNow = effectivePhysicalNow() ?? now()
        do {
            guard let plan = try alarmEffectCoordinator.irohCompletionPlan(
                timer: timer,
                at: date,
                state: timerState,
                replicationMode: replicationMode,
                physicalNow: physicalNow,
                autoStartsBreak: autoStartBreaks
            ) else { return }
            let isFresh = Self.isFreshCompletionAlert(for: timer, at: date)
            switch plan {
            case .persist(let state, let timerID):
                persistCompletedIrohTimer(state, timerID: timerID, isFreshCompletion: isFresh)
            case .automaticBreak(let state, let timer, let completedAt, let nextPhase):
                startAutomaticIrohBreak(
                    after: timer,
                    completedAt: completedAt,
                    nextPhase: nextPhase,
                    state: state,
                    isFreshCompletion: isFresh
                )
            }
        } catch {
            Self.logger.error("completeIrohTimerIfNeeded failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.capture(error, operation: .timer)
            errorMessage = UserFacingFailure.sentence(for: error, during: .changeTimer)
            retryAutomaticCompletion(timer: timer, at: date)
        }
    }

    private func persistCompletedIrohTimer(
        _ state: PersistedTimerState,
        timerID: String,
        isFreshCompletion: Bool
    ) {
        timerState = state
        rebuildOptimisticState()
        guard persist() else {
            guard timerForCompletionDeadline()?.id == timerID else { return }
            cancelTimerCompletion()
            scheduleTimerCompletion(minimumDelay: 5)
            return
        }
        noteCompletionAlert(timerID: timerID, isFresh: isFreshCompletion)
        stopCompletionAlertIfTimerStarted()
        watchSync.push()
    }

    private func startAutomaticIrohBreak(
        after timer: CanonicalTimer,
        completedAt: Date?,
        nextPhase: TimerPhase,
        state: PersistedTimerState,
        isFreshCompletion: Bool
    ) {
        guard let completedAt else { return }
        let preparation: TimerSessionController.AutomaticBreakTransition?
        do {
            let localDate = effectivePhysicalNow() ?? now()
            let occurredAt = try trustedOccurrenceDate(localDate: localDate)
            preparation = try timerSessionController.prepareIrohAutomaticBreak(
                completedAt: completedAt,
                nextPhase: nextPhase,
                occurredAt: occurredAt,
                localDate: localDate,
                state: state,
                history: history
            )
        } catch {
            reportIrohBreakFailure(error)
            return
        }
        guard let preparation else { return }
        guard commitSynchronizedState(
            preparation.state,
            requiringTimerCommandIDs: [preparation.command.id]
        ) else {
            guard timerForCompletionDeadline()?.id == timer.id else { return }
            cancelTimerCompletion()
            scheduleTimerCompletion(minimumDelay: 5)
            return
        }
        noteCompletionAlert(timerID: timer.id, isFresh: isFreshCompletion)
        stopCompletionAlertIfTimerStarted()
        scheduleAlarm(for: preparation.automaticBreak)
    }

    private func scheduleAlarm(for automaticBreak: TimerSessionController.AutomaticBreak) {
        executeAlarmPlan(timerSessionController.alarmPlan(for: .schedule(
            timerID: automaticBreak.timerID,
            phase: automaticBreak.phase,
            duration: automaticBreak.duration
        )))
    }

    func completeIfNeeded(timerID: String) {
        guard let date = effectivePhysicalNow() else { return }
        completeIfNeeded(timerID: timerID, at: date)
    }

    private func cancelTimerCompletion() {
        timerCompletionTask?.cancel()
        timerCompletionTask = nil
        flowZeroAlertTask?.cancel()
        flowZeroAlertTask = nil
        scheduledCompletionTimer = nil
    }

    private func timerForCompletionDeadline() -> CanonicalTimer? {
        guard let timer = durableIrohTimerNeedingCompletion else { return canonicalTimer }
        do {
            return try timerState.physicalCanonicalTimer(timer)
        } catch {
            reportCompletionDeadlineFailure(error)
            return nil
        }
    }

    private func scheduleTimerCompletion(minimumDelay: TimeInterval = 0) {
        guard timerCompletionSuspensions == 0, !isWorkspaceMutationBlocked,
              let timer = timerForCompletionDeadline(),
              timer.status == .running,
              completionQueuedFor != timer.id,
              let date = effectivePhysicalNow() else {
            cancelTimerCompletion()
            return
        }
        guard scheduledCompletionTimer != timer else { return }
        cancelTimerCompletion()
        scheduledCompletionTimer = timer
        let delay = max(minimumDelay, timer.autoCompletionRemaining(at: date))
        timerCompletionTask = completionScheduler.schedule(after: delay) { [weak self] in
            self?.timerCompletionDeadlineFired(timerID: timer.id)
        }
        scheduleFlowZeroAlertIfNeeded(for: timer, at: date)
    }

    private func scheduleFlowZeroAlertIfNeeded(for timer: CanonicalTimer, at date: Date) {
        guard timer.isOpenEnded, !flowZeroAlertedTimerIDs.contains(timer.id) else { return }
        let untilPlannedEnd = timer.remaining(at: date)
        guard untilPlannedEnd > 0 else { return }
        flowZeroAlertTask = completionScheduler.schedule(after: untilPlannedEnd) { [weak self] in
            self?.flowZeroAlertFired(timerID: timer.id)
        }
    }

    private func flowZeroAlertFired(timerID: String) {
        guard let timer = activeTimer,
              timer.id == timerID,
              timer.status == .running,
              timer.isOpenEnded,
              let date = effectivePhysicalNow(),
              timer.remaining(at: date) <= 0,
              flowZeroAlertedTimerIDs.insert(timerID).inserted else { return }
        flowZeroAlertTimerID = timerID
        if CompletionChimePlayer.isForeground {
            CompletionChimePlayer.shared.play()
        }
    }

    private func timerCompletionDeadlineFired(timerID: String) {
        completeIfNeeded(timerID: timerID)
        guard let timer = timerForCompletionDeadline(),
              timer.id == timerID, timer.status == .running,
              let date = effectivePhysicalNow(), timer.autoCompletionRemaining(at: date) > 0 else { return }
        cancelTimerCompletion()
        scheduleTimerCompletion()
    }

    private func reconcileTimerCompletion() {
        cancelTimerCompletion()
        scheduleTimerCompletion()
        guard let timer = scheduledCompletionTimer,
              let date = effectivePhysicalNow(), timer.autoCompletionRemaining(at: date) <= 0 else { return }
        timerCompletionTask?.cancel()
        timerCompletionDeadlineFired(timerID: timer.id)
    }

    private func suspendTimerCompletion() {
        timerCompletionSuspensions += 1
        cancelTimerCompletion()
    }

    private func resumeTimerCompletion() {
        timerCompletionSuspensions -= 1
        scheduleTimerCompletion()
    }

    func waitForAlarmOperations() async {
        await alarmOperationTask?.value
    }

    func dismissConflict() { conflictMessage = nil }

    func requestHistoryResolution(_ strategy: BootstrapResolutionStrategy) {
        applyCoordinatorPublication(
            accountSessionCoordinator.requestHistoryResolution(strategy)
        )
    }

    func cancelHistoryResolutionConfirmation() {
        applyCoordinatorPublication(
            accountSessionCoordinator.cancelHistoryResolutionConfirmation()
        )
    }

    /// Dismisses the blocking sheet to reach the local timer while offline.
    /// Persisted recovery (bootstrapUser, queues, submitted request) is
    /// untouched; relaunch re-blocks until the next retry succeeds.
    func continueHistoryResolutionOffline() {
        guard isHistoryResolutionOfflineEscapeAllowed else { return }
        isHistoryResolutionOfflineEscapeActive = true
    }

    func returnToHistoryResolution() {
        isHistoryResolutionOfflineEscapeActive = false
    }

    func confirmHistoryResolution() async {
        guard let (strategy, snapshot) = accountSessionCoordinator.confirmedHistoryResolution()
        else { return }
        await submitBootstrapResolution(
            strategy: strategy, snapshot: snapshot, stagesUncoveredContent: true
        )
    }

    func retryHistoryResolution() async {
        guard case .retryable = historyResolutionState else { return }
        switch accountSessionCoordinator.bootstrapRetryAction(
            pendingRequest: timerState.pendingBootstrapResolution
        ) {
        case .signIn:
            signIn()
        case .verify(let operation):
            await verifyRestoredSession(operation: operation)
        case .submit(let request, let operation):
            await submitPersistedBootstrapResolution(
                request,
                generation: operation.generation
            )
        case .preflight(let operation):
            await preflightBootstrapResolution(generation: operation.generation)
        }
    }

    @discardableResult
    func sync(force: Bool = false, showsActivity: Bool = true) async -> Bool {
        guard snapshotLoadFailure == nil else { return false }
#if DEBUG
        guard !centralizedReplicationStoppedForTesting else { return false }
#endif
        let start = accountSessionCoordinator.beginSync(
            workspace: centralizedWorkspace,
            force: force,
            showsActivity: showsActivity
        )
        switch applyCoordinatorTransition(start) {
        case .ignored, .coalesced:
            return false
        case .verify(let operation):
            await verifyRestoredSession(operation: operation)
            return false
        case .invalidPendingOperations:
            return false
        case .started(let lease):
            let taskID = UUID()
            let task = Task { [weak self] in
                guard let self else { return false }
                return await self.runSync(lease)
            }
            centralizedSyncTaskID = taskID
            centralizedSyncTask = task
            syncStartSceneChangeCount = sceneChangeCount
            let gateWasPending = foregroundSyncPending
            return await withTaskCancellationHandler {
                let installed = await task.value
                if centralizedSyncTaskID == taskID {
                    centralizedSyncTask = nil
                    centralizedSyncTaskID = nil
                }
                // The deadline may have fired while the gate was set, and
                // an unchanged timer is not scheduled again.
                if gateWasPending, !foregroundSyncPending, sceneIsActive {
                    reconcileTimerCompletion()
                }
                return installed
            } onCancel: {
                task.cancel()
            }
        }
    }

    private func quiesceCentralizedSyncForAccountDeletion() async {
        deferredTimerControl = nil
        roomReplicationController.cancelCentralizedStreams()
        applyCoordinatorPublication(accountSessionCoordinator.quiesce())
        let task = centralizedSyncTask
        task?.cancel()
        _ = await task?.value
    }

    private func runSync(
        _ lease: CentralizedAccountSessionCoordinator.SyncLease
    ) async -> Bool {
        var allowsFollowUpSync = true
        var installed = false
        defer {
            finishSync(lease, allowsFollowUp: allowsFollowUpSync)
        }
        do {
            installed = try await performSync(lease)
        } catch {
            allowsFollowUpSync = await handleSyncFailure(error, lease: lease)
            installed = false
        }
        return installed
    }

    private func finishSync(
        _ lease: CentralizedAccountSessionCoordinator.SyncLease,
        allowsFollowUp: Bool
    ) {
        let hintedFollowUp = accountSessionCoordinator.ownsSyncLease(lease)
            && roomReplicationController.consumeRevisionFollowUp()
        let finish = accountSessionCoordinator.finishSync(
            lease,
            workspace: centralizedWorkspace,
            hintedFollowUp: hintedFollowUp,
            allowsFollowUp: allowsFollowUp
        )
        if applyCoordinatorTransition(finish) == .synchronize {
            Task { [weak self] in await self?.sync(force: true) }
        }
    }

    private func performSync(
        _ lease: CentralizedAccountSessionCoordinator.SyncLease
    ) async throws -> Bool {
        var installed = false
        repeat {
            guard try await performSyncRound(lease) else { return installed }
            installed = true
        } while centralizedWorkspace.hasPendingOperations
        _ = applyCoordinatorTransition(accountSessionCoordinator.finishSyncRounds(
            lease,
            workspace: centralizedWorkspace
        ))
        return installed
    }

    private func performSyncRound(
        _ lease: CentralizedAccountSessionCoordinator.SyncLease
    ) async throws -> Bool {
        if timerState.eventLogState != nil {
            return try await performEventLogSyncRound(lease)
        }
        // R50-L03: preparation failures never reach the delivery-stage
        // report below. Record malformed plans at pre-send with counts
        // and Core provenance; expected limit/dependency outcomes stay
        // quiet and keep the coordinator presentation-only shape.
        let prepared: (plan: AccountSynchronization.SyncPlan, retired: PersistedTimerState)
        do {
            prepared = try accountSessionCoordinator.prepareSyncPlan(state: timerState)
        } catch {
            if let batch = error as? SyncBatchPlanError, batch.isInvalidResponse {
                reportSyncBoundaryFailure(error, stage: .preSend, rollback: .notEligible)
            }
            throw error
        }
        let plan = prepared.plan
        if plan.legacyDependencyReviewRequired { throw LegacyTimerDependencyReview.required }
        if plan.coreStatus == "blocked_dependency" { throw SyncBatchPlanError.blockedSync }
        if plan.batch.isEmpty, hasPendingSyncWork(timerState) {
            throw AppError.invalidResponse
        }
        let preSendPrevious = timerState
        if prepared.retired != preSendPrevious || persistence.snapshotLoadFailure != nil {
            timerState = prepared.retired
            guard persistAtomically(previous: preSendPrevious, rebuildsOnRollback: true) else {
                throw AppError.invalidResponse
            }
        }
        let attempt = SyncDeliveryAttempt()
        do {
            return try await sendReconcileAndCommit(plan, lease: lease, attempt: attempt)
        } catch AppError.conflict(let message) where message == "sync v2 required" {
            return try await adoptEventLogSync(preparedRetired: prepared.retired, lease: lease)
        } catch {
            let rollback = restorePreSendClaim(
                error, previous: preSendPrevious, retired: prepared.retired, stage: attempt.stage
            )
            reportSyncBoundaryFailure(error, stage: attempt.stage, rollback: rollback)
            throw error
        }
    }

    private func adoptEventLogSync(
        preparedRetired: PersistedTimerState,
        lease: CentralizedAccountSessionCoordinator.SyncLease
    ) async throws -> Bool {
        guard accountSessionCoordinator.ownsCentralizedReplication(
            lease.operation,
            modeGeneration: lease.modeGeneration,
            workspace: centralizedWorkspace
        ) else { return false }
        guard timerState == preparedRetired else {
            throw AppError.conflict("Drain pending changes before cutover.")
        }
        var adopted = timerState
        let hasPendingBoardEdits = !taskBoardPlan.pending.isEmpty || !dayPlanState.pendingEdits.isEmpty
        try EventLogRuntime.beginAdoption(
            state: &adopted,
            cutoverRevision: timerState.revision,
            hasPendingBoardEdits: hasPendingBoardEdits
        )
        let previous = timerState
        timerState = adopted
        guard persistAtomically(previous: previous, rebuildsOnRollback: true) else {
            throw AppError.invalidResponse
        }
        return try await performEventLogSyncRound(lease)
    }

    private func performEventLogSyncRound(
        _ lease: CentralizedAccountSessionCoordinator.SyncLease
    ) async throws -> Bool {
        var installed = false
        while true {
            guard let outcome = try await executeEventLogSyncPage(lease) else {
                return installed
            }
            installed = true
            if outcome.activated {
                roomReplicationController.cancelCentralizedStreams()
                roomReplicationController.startCentralizedStreams()
            }
            guard outcome.more,
                  accountSessionCoordinator.ownsCentralizedReplication(
                      lease.operation,
                      modeGeneration: lease.modeGeneration,
                      workspace: centralizedWorkspace
                  ) else { return true }
        }
    }

    private func executeEventLogSyncPage(
        _ lease: CentralizedAccountSessionCoordinator.SyncLease
    ) async throws -> EventLogSyncOutcome? {
        if !installIdentityResolved {
            _ = reconcileInstallIdentityIfNeeded()
            guard installIdentityResolved else { return nil }
        }
        let core = try SharedCore.bundled()
        let coreCall = sealedHistory.completing(EventLogRuntime.makeCoreCall(core))
        let built = try EventLogRuntime.buildSyncRequestData(state: timerState, coreCall: coreCall)
        let currentSnapshotJSON = EventLogRuntime.snapshotJSONForSyncRequest(timerState)
        let sampledResponse = try await api.syncV2(body: built.body)
        let segmentRefs = try SealedHistory.refs(
            afterPage: sampledResponse.value, currentSnapshotJSON: currentSnapshotJSON
        )
        let segments = try await downloadHistorySegments(sealedHistory.missing(from: segmentRefs))
        guard accountSessionCoordinator.ownsCentralizedReplication(
            lease.operation,
            modeGeneration: lease.modeGeneration,
            workspace: centralizedWorkspace
        ) else { return nil }
        try sealedHistory.insert(segments, refs: segmentRefs, coreCall: coreCall)
        var nextState = timerState
        let outcome = try EventLogRuntime.applySyncResponse(
            sampledResponse.value,
            request: built.request,
            state: &nextState,
            coreCall: coreCall
        )
        guard let serverTime = WireBounds.date(milliseconds: outcome.serverTimeMs) else { throw AppError.invalidResponse }
        try nextState.mergeClock(
            serverWallMs: outcome.serverTimeMs,
            serverCounter: 0,
            serverTime: serverTime,
            requestWall: sampledResponse.requestWall,
            requestUptime: sampledResponse.requestUptime,
            responseUptime: sampledResponse.responseUptime
        )
        try commitEventLogSyncState(nextState, outcome: outcome, clockSample: sampledResponse)
        if let mismatch = outcome.divergence {
            let deviceID = timerState.deviceId
            Task { [api] in await api.reportSyncV2Divergence(deviceID: deviceID, mismatch: mismatch) }
        }
        return outcome
    }

    private func downloadHistorySegments(_ ids: [String]) async throws -> [String: Data] {
        var segments: [String: Data] = [:]
        for id in ids { segments[id] = try await api.historySegment(id) }
        return segments
    }

    /// Runs after the log that no longer refers to a month is stored.
    private func removeUnusedHistorySegments() {
        do {
            try sealedHistory.keepOnly(EventLogRuntime.sealedSegmentIDs(timerState))
        } catch {
            Self.logger.error("removeUnusedHistorySegments failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.capture(error, operation: .persistence)
        }
    }

    private func commitEventLogSyncState(
        _ state: PersistedTimerState,
        outcome: EventLogSyncOutcome,
        clockSample: TimedHTTPResponse<Data>
    ) throws {
        let previousTimer = activeTimer
        let previousState = timerState
        let projection = try project(state)
        let publication = prepareWorkspacePublication(state: state, output: projection)
        timerState = publication?.state ?? state
        pruneLocalTimerOwners()
        guard persistAtomically(previous: previousState, rebuildsOnRollback: false) else {
            throw AppError.invalidResponse
        }
        removeUnusedHistorySegments()
        reanchorPhysicalClock(from: clockSample)
        installPreparedPublication(publication)
        installEventLogBoardProjection(completions: outcome.taskCompletions, plans: outcome.taskPlans)
        watchSync.push()
        reconcileAlarm(from: previousTimer, to: activeTimer, at: effectivePhysicalNow() ?? now())
        applyCoordinatorPublication(accountSessionCoordinator.markSyncSucceeded())
        if !outcome.rejectedIDs.isEmpty {
            conflictMessage = String(localized: "Server rejected \(outcome.rejectedIDs.count) queued changes.")
        }
        errorMessage = nil
        if !outcome.more {
            // An earlier page may stop short of a remote pause.
            releaseForegroundGateAfterSync()
            lastAccountSync = now()
        }
    }

    private func restoreEventLogBoardProjection() {
        do {
            let core = try SharedCore.bundled()
            let nowMs = WireBounds.physicalMilliseconds(for: effectivePhysicalNow() ?? now()) ?? 1
            guard let projection = try EventLogRuntime.reduceBoardProjection(
                state: timerState,
                coreCall: EventLogRuntime.makeCoreCall(core),
                nowMs: nowMs
            ) else { return }
            installEventLogBoardProjection(
                completions: projection.taskCompletions ?? [],
                plans: projection.taskPlans ?? []
            )
            // The Watch leaves out done tasks.
            watchSync.push()
        } catch {
            Self.logger.error("restoreEventLogBoardProjection failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
        }
    }

    var hasEventLogState: Bool {
        replicationMode == .iroh ? isRoomOnEventLog : timerState.eventLogState != nil
    }

    private var isRoomOnEventLog: Bool {
        replicationMode == .iroh && timerState.eventLogState?.belongsToRoom == true
    }

    @discardableResult
    func recordEventLogBoardActions(
        _ actions: [(String?, [String: Any])],
        nowMs: Int64
    ) -> Bool {
        if isRoomOnEventLog { return recordRoomBoardActions(actions) }
        guard replicationMode != .iroh, timerState.eventLogState?.active == true else {
            return false
        }
        do {
            let core = try SharedCore.bundled()
            var proposed = timerState
            let projection = try EventLogRuntime.recordActions(
                actions,
                state: &proposed,
                coreCall: sealedHistory.completing(EventLogRuntime.makeCoreCall(core)),
                nowMs: nowMs
            )
            let previous = timerState
            timerState = proposed
            guard persistAtomically(previous: previous, rebuildsOnRollback: true) else { return false }
            installEventLogBoardProjection(
                completions: projection.taskCompletions ?? [],
                plans: projection.taskPlans ?? []
            )
            if replicationMode == .centralized, isSignedIn {
                Task { await sync(force: true) }
            }
            return true
        } catch {
            Self.logger.error("event log board action failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            return false
        }
    }

    /// The store records into the log that it holds, because a peer can have
    /// changed that log since the shown state was read.
    private func recordRoomBoardActions(_ actions: [(String?, [String: Any])]) -> Bool {
        do {
            showRoomLog(try roomStore.recordInOpenRoom(actions))
            Task { [roomReplicationController, roomReplicationEnvironment] in
                await roomReplicationController.syncIroh(environment: roomReplicationEnvironment)
            }
            return true
        } catch {
            Self.logger.error("room board action failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.capture(error, operation: .room)
            errorMessage = UserFacingFailure.sentence(for: error, during: .changeWorkspace)
            return false
        }
    }

    private func showRoomLog(_ state: PersistedTimerState) {
        let previous = activeTimer
        timerState = state
        rebuildOptimisticState()
        restoreEventLogBoardProjection()
        reconcileAlarm(from: previous, to: activeTimer, at: effectivePhysicalNow() ?? now())
    }

    private func installEventLogBoardProjection(
        completions: [EventLogProjectedTaskCompletion],
        plans: [TaskPlan]
    ) {
        let liveIDs = Set(tasks.map(\.id))
        EventLogRuntime.applyTaskCompletions(completions, liveTaskIDs: liveIDs, to: &taskBoardPlan)
        // The saved marks are the only copy until the room has the tasks.
        if isRoomOnEventLog { taskBoardPlan.done.formUnion(roomStore.legacyDoneTasks) }
        saveTaskBoardPreferences()
        let edits = isRoomOnEventLog ? dayPlanState.pendingEdits : [:]
        EventLogRuntime.applyTaskPlans(plans, to: &dayPlanState)
        dayPlanState.keepUncaptured(edits, liveTaskIDs: liveIDs)
        saveDayPlanState()
    }

    private func selectedTaskProjectionAfterRetirement() throws -> CoreProjectionOutput? {
        guard !timerState.pendingSelectedTaskOperations.isEmpty else { return nil }
        return try project(timerState)
    }

    private func sendReconcileAndCommit(
        _ plan: AccountSynchronization.SyncPlan,
        lease: CentralizedAccountSessionCoordinator.SyncLease,
        attempt: SyncDeliveryAttempt
    ) async throws -> Bool {
        let previousTimer = activeTimer
        let retiredProjection = try selectedTaskProjectionAfterRetirement()
        let sampledResponse = try await accountSessionCoordinator.sendSync(
            plan,
            state: timerState,
            omitOpenEnded: supportsOpenEndedSync == false
        ) {
            attempt.stage = .possibleDelivery
            if let retiredProjection {
                projectedSelectedTaskID = retiredProjection.selectedTaskId.flatMap(UUID.init(uuidString:))
            }
        }
        supportsOpenEndedSync = sampledResponse.supportsOpenEnded
        let receivedAt = effectivePhysicalNow() ?? now()
        guard accountSessionCoordinator.ownsCentralizedReplication(
            lease.operation,
            modeGeneration: lease.modeGeneration,
            workspace: centralizedWorkspace
        ) else { return false }
        attempt.stage = .reconciliation
        let transition = try accountSessionCoordinator.reconcileSync(
            sampledResponse,
            plan: plan,
            state: timerState
        )
        if let message = transition.conflictMessage { conflictMessage = message }
        attempt.stage = .commit
        var reconciled = transition.state
        reconciled.deferredTimerControl = retainedTap(after: sampledResponse.value.acknowledgements)
        try commitSyncedState(
            reconciled,
            previousTimer: previousTimer,
            receivedAt: receivedAt,
            clockSample: sampledResponse
        )
        drainDeferredTimerControl(after: sampledResponse.value.acknowledgements)
        if !centralizedWorkspace.hasPendingOperations {
            lastAccountSync = now()
            await syncTaskCompletions(sampledResponse, lease: lease)
            await syncTaskPlans(sampledResponse, lease: lease)
        }
        return true
    }

    private func syncTaskPlans(
        _ response: TimedHTTPResponse<SyncResponse>, lease: CentralizedAccountSessionCoordinator.SyncLease
    ) async {
        guard let account = response.value.accountIncarnation,
              account.utf8.count == 64, account.allSatisfy(\.isHexDigit) else {
            supportsTaskPlanSync = false
            planSyncFailed = false
            return
        }
        let serverTaskIDs = Set(response.value.tasks.map { $0.id.uuidString.lowercased() })
        let localTaskIDs = Set(tasks.map { $0.id.uuidString.lowercased() })
        if dayPlanState.incarnation != account {
            dayPlanState.bind(to: account)
            saveDayPlanState()
        }
        dayPlanState.pruneUnreferencedPendingEdits(localTaskIDs: localTaskIDs, serverTaskIDs: serverTaskIDs)
        supportsTaskPlanSync = response.supportsTaskPlans
        guard response.supportsTaskPlans else {
            planSyncFailed = false
            return
        }
        await uploadTaskPlanBatches(serverTaskIDs: serverTaskIDs, account: account, response: response, lease: lease)
    }

    private func uploadTaskPlanBatches(
        serverTaskIDs: Set<String>,
        account: String,
        response: TimedHTTPResponse<SyncResponse>,
        lease: CentralizedAccountSessionCoordinator.SyncLease
    ) async {
        do {
            let core = try SharedCore.bundled()
            let nowMs = WireBounds.physicalMilliseconds(for: response.value.serverTime) ?? 0
            repeat {
                let sent = dayPlanState.batch(for: serverTaskIDs)
                let snapshot = try await api.syncTaskPlans(sent, incarnation: account)
                guard ownsPlanSync(lease, account: account) else { return }
                guard let snapshot else {
                    supportsTaskPlanSync = false
                    planSyncFailed = false
                    return
                }
                let localTaskIDs = Set(tasks.map { $0.id.uuidString.lowercased() })
                let live = serverTaskIDs.union(localTaskIDs)
                try dayPlanState.applyServerSnapshot(snapshot.plans, sent: sent, liveTaskIDs: live, nowMs: nowMs, core: core)
                saveDayPlanState()
                planSyncFailed = false
            } while !dayPlanState.batch(for: serverTaskIDs).isEmpty && !centralizedWorkspace.hasPendingOperations
        } catch {
            guard ownsPlanSync(lease, account: account) else { return }
            planSyncFailed = true
            Self.logger.error("Task plan sync failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
        }
    }

    private func ownsPlanSync(_ lease: CentralizedAccountSessionCoordinator.SyncLease, account: String) -> Bool {
        dayPlanState.incarnation == account && accountSessionCoordinator.ownsSyncLease(lease)
            && accountSessionCoordinator.ownsCentralizedReplication(
                lease.operation, modeGeneration: lease.modeGeneration, workspace: centralizedWorkspace
            )
    }

    private func syncTaskCompletions(
        _ response: TimedHTTPResponse<SyncResponse>, lease: CentralizedAccountSessionCoordinator.SyncLease
    ) async {
        guard let account = response.value.accountIncarnation,
              account.utf8.count == 64, account.allSatisfy(\.isHexDigit) else {
            supportsTaskCompletionSync = false
            completionSyncFailed = false
            return
        }
        let live = Set(response.value.tasks.map(\.id))
        if taskBoardPlan.incarnation != account {
            taskBoardPlan.bind(to: account)
            saveTaskBoardPreferences()
        }
        supportsTaskCompletionSync = response.supportsTaskCompletions
        guard response.supportsTaskCompletions else {
            completionSyncFailed = false
            return
        }
        do {
            repeat {
                let sent = taskBoardPlan.batch(for: live)
                let snapshot = try await api.syncTaskCompletions(sent, incarnation: account)
                guard ownsCompletionSync(lease, account: account) else { return }
                guard let snapshot else {
                    supportsTaskCompletionSync = false
                    completionSyncFailed = false
                    return
                }
                try taskBoardPlan.apply(snapshot, sent: sent, live: live.intersection(tasks.map(\.id)))
                saveTaskBoardPreferences()
                completionSyncFailed = false
            } while !taskBoardPlan.batch(for: live).isEmpty && !centralizedWorkspace.hasPendingOperations
        } catch {
            guard ownsCompletionSync(lease, account: account) else { return }
            completionSyncFailed = true
            Self.logger.error("Task completion sync failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
        }
    }

    private func ownsCompletionSync(_ lease: CentralizedAccountSessionCoordinator.SyncLease, account: String) -> Bool {
        taskBoardPlan.incarnation == account && accountSessionCoordinator.ownsSyncLease(lease)
            && accountSessionCoordinator.ownsCentralizedReplication(
                lease.operation, modeGeneration: lease.modeGeneration, workspace: centralizedWorkspace
            )
    }

    private func restorePreSendClaim(
        _ error: Error,
        previous: PersistedTimerState,
        retired: PersistedTimerState,
        stage: SyncFailureDiagnostics.Stage
    ) -> SyncFailureDiagnostics.Rollback {
        guard stage == .preSend else { return .deliveryPossible }
        guard shouldRestorePreSendClaim(for: error) else { return .notEligible }
        // Restore only the exact snapshot whose metadata this unsent attempt retired.
        guard timerState == retired else { return .snapshotChanged }
        timerState = previous
        return persistAtomically(previous: retired, rebuildsOnRollback: false)
            ? .restored : .persistenceFailed
    }

    private func reportSyncBoundaryFailure(
        _ error: Error, stage: SyncFailureDiagnostics.Stage, rollback: SyncFailureDiagnostics.Rollback
    ) {
        let diagnostic = SyncFailureDiagnostics(error: error, stage: stage, rollback: rollback, state: timerState)
        guard syncFailureDiagnosticBudget.record(diagnostic) else { return }
        Self.logger.error("\(DiagnosticPrivacy.publicSummary(diagnostic), privacy: .public)")
        guard diagnostic.warrantsCapture else { return }
        SentryCapture.captureRecurring(key: diagnostic.key, limit: 3, error: diagnostic, operation: .sync)
    }

    private func shouldRestorePreSendClaim(for error: Error) -> Bool {
        if error as? AppError == .invalidResponse { return true }
        if error as? AppError == .invalidLocalClock { return true }
        if error is SharedCoreError { return true }
        if let batch = error as? SyncBatchPlanError {
            if case .invalidResponse = batch { return true }
        }
        return false
    }

    @discardableResult
    func recoverOversizedSavedSyncClaim(confirmed: Bool) -> Bool {
        guard snapshotLoadFailure == nil, !isWorking else { return false }
        let previous = timerState
        do {
            timerState = try accountSessionCoordinator.discardSavedSyncClaim(
                confirmed: confirmed, state: timerState
            )
            guard persistAtomically(previous: previous, rebuildsOnRollback: false) else { return false }
            hasOversizedSavedSyncClaim = false
            errorMessage = nil
            return true
        } catch {
            Self.logger.error("recoverOversizedSavedSyncClaim failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.capture(error, operation: .sync)
            errorMessage = UserFacingFailure.sentence(for: error, during: .recoverSavedSyncRequest)
            return false
        }
    }

    private func commitSyncedState(
        _ state: PersistedTimerState,
        previousTimer: CanonicalTimer?,
        receivedAt: Date,
        clockSample: TimedHTTPResponse<SyncResponse>
    ) throws {
        let projection = try project(state)
        let previousState = timerState
        let publication = prepareWorkspacePublication(state: state, output: projection)
        timerState = publication?.state ?? state
        pruneLocalTimerOwners()
        // Atomic rollback restores the persist layer's authoritative
        // state; presentation below runs only after commit.
        guard persistAtomically(previous: previousState, rebuildsOnRollback: false) else {
            throw AppError.invalidResponse
        }
        reanchorPhysicalClock(from: clockSample)
        installPreparedPublication(publication)
        reconcileAlarm(from: previousTimer, to: activeTimer, at: effectivePhysicalNow() ?? receivedAt)
        applyCoordinatorPublication(accountSessionCoordinator.markSyncSucceeded())
        errorMessage = nil
        releaseForegroundGateAfterSync()
    }

    private func handleSyncFailure(
        _ error: Error,
        lease: CentralizedAccountSessionCoordinator.SyncLease
    ) async -> Bool {
        if error as? SyncBatchPlanError == .oversizedSaved { hasOversizedSavedSyncClaim = true }
        let failure = accountSessionCoordinator.syncFailure(
            error,
            lease: lease,
            workspace: centralizedWorkspace,
            pendingChangeCount: pendingChangeCount
        )
        switch applyCoordinatorTransition(failure) {
        case .stale, .schedulesRetry:
            return true
        case .unauthorized(let operation):
            await invalidateUnauthorizedSession(operation: operation)
            return true
        case .blocksFollowUp:
            discardDeferredTimerControl()
            return false
        }
    }

    private var isExplicitForegroundGateReleaseAllowed: Bool {
        replicationMode == .offline
    }

    /// A sync that started before the scene left or returned may have read the
    /// server before a remote change, so its commit must not release the gate.
    private func releaseForegroundGateAfterSync() {
        guard syncStartSceneChangeCount == sceneChangeCount, !wakeHoldsForegroundGate else { return }
        foregroundSyncPending = false
    }

    private func syncForForegroundGate() async -> Bool {
        guard centralizedSyncTask != nil, syncStartSceneChangeCount != sceneChangeCount else {
            return await sync(force: true)
        }
        return await syncStartingAfterRunningSync()
    }

    private func clearForegroundSyncGate() {
        foregroundSyncPending = false
        completionQueuedFor = nil
    }

    func refreshAfterForeground() async {
        guard snapshotLoadFailure == nil else { return }
        guard accountDeletionPurgeState == nil else { return }
        Task { [weak self] in
            _ = await self?.registerStoredPushTokenIfSignedIn()
        }
        guard needsForegroundSync else {
            clearForegroundSyncGate()
            reconcileTimerCompletion()
            let action = await roomReplicationController.refreshAfterForeground(
                environment: roomReplicationEnvironment
            )
            if action == .synchronize { _ = await sync(force: true) }
            return
        }
        let changeCount = sceneChangeCount
        let action = await roomReplicationController.refreshAfterForeground(
            environment: roomReplicationEnvironment
        )
        switch action {
        case .synchronize:
            let installed = await syncForForegroundGate()
            guard installed || isExplicitForegroundGateReleaseAllowed else { return }
            // The scene left meanwhile, or a wake holds the gate: the next
            // return syncs again.
            guard changeCount == sceneChangeCount, !wakeHoldsForegroundGate else { return }
            clearForegroundSyncGate()
            reconcileTimerCompletion()
        case .irohRefreshed(let roomID, let modeGeneration):
            guard releaseIrohForegroundGate(roomID: roomID, modeGeneration: modeGeneration) else {
                reportIrohForegroundRefresh(outcome: .retained)
                return
            }
            reportIrohForegroundRefresh(outcome: .released)
        case .none:
            if isExplicitForegroundGateReleaseAllowed {
                clearForegroundSyncGate()
                reconcileTimerCompletion()
            }
        }
    }

    // R50-AP03: room-fenced Iroh release. Backend-owner check only;
    // never clears the centralized stale-completion gate.
    private func releaseIrohForegroundGate(roomID: String, modeGeneration: Int) -> Bool {
        guard !wakeHoldsForegroundGate,
              ownsIrohForegroundGate(roomID: roomID, modeGeneration: modeGeneration) else { return false }
        clearForegroundSyncGate()
        reconcileTimerCompletion()
        return true
    }

    private func ownsIrohForegroundGate(roomID: String, modeGeneration: Int) -> Bool {
        replicationMode == .iroh
            && roomReplicationController.modeGeneration == modeGeneration
            && roomStore.activeSnapshot?.roomID == roomID
    }

    // R55-AP01: a foreground attempt that kept the gate (failed or
    // superseded start, sync without an answer) must not keep it forever.
    // The first later room sync with a releasing outcome releases it under
    // the same fences, and completion runs if the timer's end has passed.
    private func releaseRetainedIrohForegroundGate(roomID: String, modeGeneration: Int) {
        guard foregroundSyncPending, sceneIsActive else { return }
        _ = releaseIrohForegroundGate(roomID: roomID, modeGeneration: modeGeneration)
    }

    private func reportIrohForegroundRefresh(outcome: IrohForegroundRefreshDiagnostics.Outcome) {
        let diagnostic = IrohForegroundRefreshDiagnostics(outcome: outcome)
        Self.logger.info("\(DiagnosticPrivacy.publicSummary(diagnostic), privacy: .public)")
        guard outcome == .retained else { return }
        SentryCapture.captureRecurring(key: diagnostic.key, limit: 3, error: diagnostic, operation: .room)
    }

    var hasCachedTaskIdentityCore: Bool { taskIdentityCore != nil }
    var hasCachedTimerSessionCore: Bool { timerSessionController.hasCachedCore }
    var hasCachedAccountSyncCore: Bool { accountSessionCoordinator.hasCachedCore }

    /// S1 OOM relief (POMODOROUGH-37, R56-AP01): drops cached WasmKit runtimes
    /// after a memory warning, including TimerSessionController and the
    /// process-wide SharedCore.bundledCache. Next timer/sync/identity operation
    /// lazily reloads them; in-flight operations hold their own references and
    /// are unaffected.
    func releaseMemoryPressure() {
        taskIdentityCore?.releaseRuntimeForMemoryPressure()
        taskIdentityCore = nil
        timerSessionController.releaseMemoryPressure()
        accountSessionCoordinator.releaseMemoryPressure()
        SharedCore.releaseBundledCacheForMemoryPressure()
    }

    func setSceneActive(_ active: Bool) {
        sceneIsActive = active
        if active { wakeHoldsForegroundGate = false }
        // The undo window outlasts `.inactive` (Control Center, a system
        // sheet, the app switcher); it ends at `.background` or quit. A
        // process killed from the switcher replays the marker here.
        if active {
            replayTaskDeletionMarker()
        }
        guard snapshotLoadFailure == nil else { return }
        guard accountDeletionPurgeState == nil else { return }
        // A sync that succeeds while the scene is inactive clears the gate,
        // but the remote timer may change after it. A returning scene sets
        // the gate again, so `refreshAfterForeground()` syncs before an
        // expired timer finishes.
        let isReturning = active && hasLeftForeground
        if active == hasLeftForeground { sceneChangeCount += 1 }
        hasLeftForeground = !active
        if !active || isReturning {
            foregroundSyncPending = true
        }
        if active, foregroundSyncPending, needsForegroundSync {
            cancelTimerCompletion()
            scheduleTimerCompletion()
        } else if active {
            reconcileTimerCompletion()
        }
        roomReplicationController.setSceneActive(active, environment: roomReplicationEnvironment)
    }

    func setReplicationMode(_ mode: ReplicationMode) async {
        guard snapshotLoadFailure == nil else { return }
        guard accountDeletionPurgeState == nil else { return }
        guard mode != replicationMode else {
            if mode == .iroh {
                roomReplicationController.scheduleIrohStartup(environment: roomReplicationEnvironment)
            }
            return
        }
        guard admitsWorkspaceOwnershipChange() else { return }
        deferredTimerControl = nil
        errorMessage = nil
        roomInvite = nil
        suspendTimerCompletion()
        let transition = await roomReplicationController.changeMode(
            to: mode,
            environment: roomReplicationEnvironment
        )
        resumeTimerCompletion()
        guard case .modeChanged(let target, let state) = transition else {
            presentFailedRoomTransition(transition)
            return
        }
        replicationMode = target
        defaults.set(target.rawValue, forKey: Self.replicationModeKey)
        adoptRoomWorkspace(state)
        guard persist() else {
            errorMessage = conflictMessage
            return
        }
        if target == .centralized, let user {
            await completeAuthenticatedSession(
                user: user,
                operation: accountSessionCoordinator.currentOperation
            )
        } else if target == .iroh {
            roomReplicationController.scheduleIrohStartup(environment: roomReplicationEnvironment)
        }
    }

    func createIrohRoom(name rawName: String) async -> Bool {
        guard snapshotLoadFailure == nil else { return false }
        guard accountDeletionPurgeState == nil else { return false }
        guard admitsWorkspaceOwnershipChange() else { return false }
        suspendTimerCompletion()
        let transition = await roomReplicationController.createRoom(
            name: rawName,
            environment: roomReplicationEnvironment
        )
        resumeTimerCompletion()
        guard case .roomCreated(let state, let invite, let status) = transition else {
            presentFailedRoomTransition(transition)
            return false
        }
        let preRoomPlans = liveDayPlansForRoomSeed()
        replicationMode = .iroh
        defaults.set(ReplicationMode.iroh.rawValue, forKey: Self.replicationModeKey)
        var uncapturedPreRoomPlans: [TaskPlan] = []
        if !preRoomPlans.isEmpty {
            do {
                try roomStore.captureTaskPlanEdits(preRoomPlans)
            } catch {
                uncapturedPreRoomPlans = preRoomPlans
            }
        }
        adoptRoomWorkspace(roomStore.activeRoomState ?? state)
        if !uncapturedPreRoomPlans.isEmpty {
            for edit in uncapturedPreRoomPlans {
                dayPlanState.pendingEdits[edit.taskId.lowercased()] = edit
            }
            mergeIrohRoomTaskPlans()
        }
        roomInvite = invite
        irohStatus = status
        errorMessage = nil
        return true
    }

    private func liveDayPlansForRoomSeed() -> [TaskPlan] {
        let liveIDs = Set(tasks.map { $0.id.uuidString.lowercased() })
        return dayPlanState.plans.filter { liveIDs.contains($0.taskId.lowercased()) }
    }

    func captureIrohDayPlanEdits(_ edits: [TaskPlan]) {
        guard replicationMode == .iroh, !edits.isEmpty else { return }
        // First, because the log drops the pending edits that a newer plan
        // has replaced. They must not be recorded over it.
        startMissingRoomLog()
        let toCapture = pendingIrohEditsToCapture(including: edits)
        do {
            try roomStore.captureTaskPlanEdits(toCapture)
            dayPlanState.markIrohEditsCaptured(toCapture)
            saveDayPlanState()
            if let state = roomStore.activeRoomState { showRoomLog(state) }
            Task { [roomReplicationController, roomReplicationEnvironment] in
                await roomReplicationController.syncIroh(environment: roomReplicationEnvironment)
            }
        } catch {
            Self.logger.error("captureIrohDayPlanEdits failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.capture(error, operation: .room)
            errorMessage = UserFacingFailure.sentence(for: error, during: .changeWorkspace)
        }
    }

    private func pendingIrohEditsToCapture(including edits: [TaskPlan]) -> [TaskPlan] {
        var byKey: [String: TaskPlan] = dayPlanState.pendingEdits
        for edit in edits {
            byKey[edit.taskId.lowercased()] = edit
        }
        return byKey.keys.sorted().compactMap { byKey[$0] }
    }

    func mergeIrohRoomTaskPlans() {
        guard replicationMode == .iroh else { return }
        guard isRoomOnEventLog else {
            retryPendingIrohDayPlanCapture()
            return
        }
        // Drops the edits that a newer plan in the log has replaced, so
        // that the retry does not record them over it.
        restoreEventLogBoardProjection()
        if retryPendingIrohDayPlanCapture(), let state = roomStore.activeRoomState { showRoomLog(state) }
    }

    /// Whether edits were captured, which changes the state of a log room.
    @discardableResult
    private func retryPendingIrohDayPlanCapture() -> Bool {
        do {
            return try capturePendingIrohDayPlans()
        } catch {
            Self.logger.error("retry of day plan edits failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            return false
        }
    }

    /// Whether there were edits to capture.
    @discardableResult
    private func capturePendingIrohDayPlans() throws -> Bool {
        let pending = pendingIrohEditsToCapture(including: [])
        guard !pending.isEmpty else { return false }
        try roomStore.captureTaskPlanEdits(pending)
        dayPlanState.markIrohEditsCaptured(pending)
        saveDayPlanState()
        return true
    }

    private func roomSeed() -> RoomLogSeed {
        RoomLogSeed(
            canonicalTimer: roomSeedTimer(),
            history: history,
            tasks: tasks,
            taskCompletions: taskBoardPlan.completionEdits,
            durationsMs: timerState.canonicalDurations(),
            autoStartBreaks: autoStartBreaks,
            selectedTaskId: selectedTaskID?.uuidString.lowercased()
        )
    }

    /// The seed timer in the clock of the seed history. A terminal
    /// timer restored from the stored state is published in the physical
    /// clock, while its history row keeps trusted (server) time. Core 0.56
    /// pairs the two only when anchorAt equals the row's end exactly
    /// (`workspace::validate_pair`), so the seed takes the stored timer.
    /// A terminal timer built from a pending command already carries the
    /// command's trusted time and is kept as published.
    private func roomSeedTimer() -> CanonicalTimer? {
        guard let published = canonicalTimer,
              history.contains(where: { $0.timerId == published.id }),
              let stored = timerState.canonicalTimer,
              stored.id == published.id,
              stored.status == published.status else { return canonicalTimer }
        return stored
    }

    func refreshIrohInvite() async {
        guard snapshotLoadFailure == nil else { return }
        guard accountDeletionPurgeState == nil else { return }
        let transition = await roomReplicationController.refreshInvite(
            environment: roomReplicationEnvironment
        )
        if case .inviteRefreshed(let invite) = transition { roomInvite = invite }
        if case .failed(let message) = transition { errorMessage = message }
    }

    func joinIrohRoom(inviteText: String) async -> Bool {
        guard snapshotLoadFailure == nil else { return false }
        guard accountDeletionPurgeState == nil else { return false }
        guard admitsWorkspaceOwnershipChange() else { return false }
        suspendTimerCompletion()
        let transition = await roomReplicationController.joinRoom(
            inviteText: inviteText,
            environment: roomReplicationEnvironment
        )
        resumeTimerCompletion()
        guard case .roomJoined(let state) = transition else {
            presentFailedRoomTransition(transition)
            return false
        }
        replicationMode = .iroh
        defaults.set(ReplicationMode.iroh.rawValue, forKey: Self.replicationModeKey)
        adoptRoomWorkspace(state)
        roomInvite = nil
        errorMessage = nil
        return true
    }

    func requestIrohRoomLeave() {
        guard accountDeletionPurgeState == nil else { return }
        guard replicationMode == .iroh, !isLeavingIrohRoom else { return }
        isIrohRoomLeaveConfirmationPresented = true
        isIrohRoomLeaveAwaitingDecision = true
    }

    func cancelIrohRoomLeave() {
        guard !isLeavingIrohRoom else { return }
        isIrohRoomLeaveConfirmationPresented = false
        isIrohRoomLeaveAwaitingDecision = false
    }

    /// The leave dialog left the screen. This hides the dialog only. The
    /// request stays open for the Leave button's action, which SwiftUI may
    /// run after it reports the dismissal; only Cancel, a confirmed leave or
    /// a new request ends it.
    func dismissIrohRoomLeaveConfirmation() {
        isIrohRoomLeaveConfirmationPresented = false
    }

    // IOS18-02: the dialog's dismissal used to cancel the request. The
    // dismissal always reached the model before the Task the Leave button
    // spawned, so the confirmation found no request and did nothing. The
    // Leave button now calls this synchronously and the request survives
    // the dismissal, so the order of the two no longer matters. Only the
    // room stop is deferred.
    @discardableResult
    func confirmIrohRoomLeave() -> Task<Void, Never>? {
        guard snapshotLoadFailure == nil else { return nil }
        guard accountDeletionPurgeState == nil else { return nil }
        guard replicationMode == .iroh,
              isIrohRoomLeaveAwaitingDecision,
              !isLeavingIrohRoom else { return nil }
        isIrohRoomLeaveConfirmationPresented = false
        isIrohRoomLeaveAwaitingDecision = false
        guard admitsWorkspaceOwnershipChange() else { return nil }
        isLeavingIrohRoom = true
        suspendTimerCompletion()
        return Task { await leaveConfirmedIrohRoom() }
    }

    private func leaveConfirmedIrohRoom() async {
        defer { isLeavingIrohRoom = false }
        let transition = await roomReplicationController.leaveRoom(
            environment: roomReplicationEnvironment
        )
        resumeTimerCompletion()
        guard case .roomLeft(let state) = transition else {
            presentFailedRoomTransition(transition)
            return
        }
        replicationMode = .offline
        defaults.set(ReplicationMode.offline.rawValue, forKey: Self.replicationModeKey)
        roomInvite = nil
        adoptRoomWorkspace(state)
        guard persist() else {
            errorMessage = conflictMessage
            return
        }
    }

    // R54-AP01: mode and room transitions replace the workspace this
    // device owns. Sign-out owns it until it finishes, so they are refused
    // through the sign-out refusal path. Only the sign-out fence is checked,
    // not isWorkspaceMutationBlocked: callers refuse load failure and
    // deletion purge with their own guards, and history resolution or a
    // pending account switch is not sign-out, so it keeps the behaviour
    // these transitions had before the fence and must not surface the
    // sign-out refusal or its breadcrumb. Transitions already suspended
    // when sign-out starts are fenced by the controller's transition lease.
    // An open undo window belongs to the workspace being replaced, so its
    // delete is written first; a refused delete refuses the transition and
    // keeps its sentence.
    private func admitsWorkspaceOwnershipChange() -> Bool {
        guard isSignOutTransitionActive else { return pendingTaskDeletion.flush() }
        refuseWorkspaceMutationDuringSignOut()
        return false
    }

    private func presentFailedRoomTransition(_ transition: RoomReplicationTransition) {
        switch transition {
        case .failed(let message): errorMessage = message
        case .ownershipRevoked: refuseWorkspaceMutationDuringSignOut()
        default: return
        }
    }

    func syncIrohNow() async {
        guard snapshotLoadFailure == nil else { return }
        guard accountDeletionPurgeState == nil else { return }
        await roomReplicationController.syncIroh(environment: roomReplicationEnvironment)
    }

    func refreshForPull(showsActivity: Bool = true) async {
        if replicationMode == .iroh {
            await syncIrohNow()
        } else {
            await sync(force: true, showsActivity: showsActivity)
        }
    }

    private var centralizedWorkspace: CentralizedAccountSessionCoordinator.Workspace {
        CentralizedAccountSessionCoordinator.Workspace(
            state: timerState,
            replicationMode: replicationMode,
            modeGeneration: roomReplicationController.modeGeneration,
            isMutationBlocked: isWorkspaceMutationBlocked
        )
    }

    func nextBreakPhase() -> TimerPhase {
        do {
            return try timerSessionController.phaseAfterFocus(
                history: history,
                on: effectivePhysicalNow() ?? now()
            )
        } catch {
            Self.logger.error("nextBreakPhase fallback: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.capture(error, operation: .timer)
            return timerState.settings.selectedPhase
        }
    }

    /// Idle skip returns breaks to focus; focus uses the existing cycle destination.
    var skipDestination: TimerPhase {
        selectedPhase.isBreak ? .focus : skipDestinationFromFocus()
    }

    /// Skip offers a long break after 3, 7, 11, ... completed focuses today.
    func skipDestinationFromFocus() -> TimerPhase {
        completedFocusCountToday % 4 == 3 ? .longBreak : .shortBreak
    }

    private func enqueue(
        _ type: CommandType,
        timerID: String,
        taskID: String?,
        phase: TimerPhase,
        duration: TimeInterval,
        elapsed: TimeInterval
    ) -> Bool {
        performWorkspaceMutation(.command(.init(
            type: type,
            timerID: timerID,
            taskID: taskID,
            phase: phase,
            duration: duration,
            elapsed: elapsed
        )))
    }

    private func mutationSnapshot(tap: TimerTap?) -> SynchronizedWorkspaceMutationController.Snapshot {
        SynchronizedWorkspaceMutationController.Snapshot(
            state: timerState,
            canonicalTimer: canonicalTimer,
            tasks: tasks,
            projectedAutoStartBreaks: projectedAutoStartBreaks,
            projectedSelectedTaskID: projectedSelectedTaskID,
            replicationMode: replicationMode,
            localDate: tap?.localDate ?? effectivePhysicalNow() ?? now(),
            trustedClockUptime: replayUptime(tap),
            isWorkspaceMutationBlocked: isWorkspaceMutationBlocked,
            history: history
        )
    }

    /// A task hidden by an open undo window must not gain a selection or a
    /// timer. The deletion is committed first, through the same path the
    /// end of the window uses, and the intent then sees the task as gone.
    private func endTaskDeletionUndoWindow(
        before intent: SynchronizedWorkspaceMutationController.Intent
    ) {
        guard let hidden = pendingTaskDeletion.entry?.id,
              self.intent(intent, actsOnTask: hidden) else { return }
        pendingTaskDeletion.flush()
    }

    /// Whether `intent` would start, resume, change or select the task the
    /// undo window hides. Every surface (Tasks board, Timer, menu bar,
    /// Watch, widget links, automatic starts) reaches the workspace through
    /// these intents, so this one check guards all of them.
    private func intent(
        _ intent: SynchronizedWorkspaceMutationController.Intent,
        actsOnTask hidden: UUID
    ) -> Bool {
        let timerTask = canonicalTimer?.taskId.flatMap(UUID.init(uuidString:))
        switch intent {
        case .assignFocus(let assignment, _):
            return assignment.id == hidden
        case .selectTask(let id):
            return id == hidden
        case .startTimer, .startTimerWithOptions:
            return projectedSelectedTaskID == hidden
        case .resumeTimer:
            return timerTask == hidden
        case .task(_, let task), .renameTask(let task, _):
            return task.id == hidden
        case .command(let command):
            let commandTask = command.taskID.flatMap(UUID.init(uuidString:))
            return commandTask == hidden || (command.type == .resume && timerTask == hidden)
        case .selectPhase, .skipToPhase, .setAutoStartBreaks, .setDurationMinutes,
             .pauseTimer, .cancelTimer, .clearTimer, .commit:
            return false
        }
    }

    @discardableResult
    private func performWorkspaceMutation(
        _ intent: SynchronizedWorkspaceMutationController.Intent,
        tap: TimerTap? = nil
    ) -> Bool {
        if intent.isTimerControl { timerControlUsedInProcess = true }
        endTaskDeletionUndoWindow(before: intent)
        do {
            guard let transition = try workspaceMutationController.plan(
                intent,
                from: mutationSnapshot(tap: tap)
            ) else {
                refuseWorkspaceMutationDuringSignOut()
                return false
            }
            let applied = applyWorkspaceMutation(intent.isTimerControl ? .init(
                state: transition.state.withoutDeferredTimerControl,
                projection: transition.projection,
                requirements: transition.requirements,
                effects: transition.effects
            ) : transition)
            if applied && transition.projection == nil { watchSync.push() }
            return applied
        } catch AppError.invalidLocalClock {
            reportInvalidLocalClock()
            return false
        } catch let admission as WorkspaceIntentAdmissionError {
            reportAdmissionFailure(admission)
            return false
        } catch {
            Self.logger.error("performWorkspaceMutation failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.capture(error, operation: .mutation)
            errorMessage = UserFacingFailure.sentence(for: error, during: .changeWorkspace)
            return false
        }
    }

    private func reportAdmissionFailure(_ admission: WorkspaceIntentAdmissionError) {
        switch admission {
        case .coreRejected(let diagnostics):
            Self.logger.error("workspace mutation rejected: \(diagnostics.publicMessage(), privacy: .public)")
            SentryCapture.capture(admission, operation: .mutation)
            errorMessage = UserFacingFailure.sentence(for: admission, during: .changeWorkspace)
        case .invalidCoreResponse(let diagnostics):
            Self.logger.error("workspace mutation invalid Core: \(diagnostics.publicMessage(), privacy: .public)")
            SentryCapture.capture(admission, operation: .mutation)
            errorMessage = UserFacingFailure.sentence(for: admission, during: .changeWorkspace)
        case .ignoredRetarget(let diagnostics):
            Self.logger.error("workspace retarget ignored: \(diagnostics.publicMessage(), privacy: .public)")
            SentryCapture.capture(admission, operation: .mutation)
        }
    }

    private func prepareWorkspacePublication(
        state: PersistedTimerState,
        output: CoreProjectionOutput?
    ) -> AppStatePublisher.Publication? {
        guard let output else { return nil }
        return statePublisher.publication(
            output: output,
            state: state,
            completionAlertTimerID: completionAlertTimerID,
            completionQueuedFor: completionQueuedFor
        )
    }

    private func commitMutationDurableWrite(previous: PersistedTimerState) -> Bool {
        let committed = persistAtomically(previous: previous, rebuildsOnRollback: false)
        if !committed, let tap = deferredTimerControl, snapshotLoadFailure == nil {
            Task { [weak self, retryDelay] in
                do { try await Task.sleep(for: retryDelay) } catch { return }
                // A pull may outlast the storage retry and fail without draining the tap.
                _ = await self?.centralizedSyncTask?.value
                guard let self, self.isSignedIn, self.replicationMode == .centralized,
                      self.deferredTimerControl == tap,
                      !self.isWorkspaceMutationBlocked else { return }
                self.drainDeferredTimerControl(after: [])
            }
        }
        return committed
    }

    private func installPreparedPublication(_ publication: AppStatePublisher.Publication?) {
        guard let publication else { return }
        if canonicalTimer != publication.canonicalTimer { canonicalTimer = publication.canonicalTimer }
        showHistory(publication.history, of: publication.state)
        if tasks != publication.tasks {
            tasks = publication.tasks
            pruneTaskBoardPreferences()
        }
        if projectedAutoStartBreaks != publication.autoStartBreaks { projectedAutoStartBreaks = publication.autoStartBreaks }
        if projectedSelectedTaskID != publication.selectedTaskID { projectedSelectedTaskID = publication.selectedTaskID }
        if completionAlertTimerID != publication.completionAlertTimerID { completionAlertTimerID = publication.completionAlertTimerID }
        completionQueuedFor = publication.completionQueuedFor
        executeAlarmEffects(
            alarmEffectCoordinator.effects(for: publication.effects)
        )
        scheduleTimerCompletion()
        watchSync.push()
    }

    private func applyWorkspaceMutation(
        _ transition: SynchronizedWorkspaceMutationController.Transition
    ) -> Bool {
        if transition.projection == nil {
            return applyLocalWorkspaceMutation(transition)
        }
        var working = transition.state
        for effect in transition.effects {
            if case .setExplicitPhaseSelection(let value) = effect {
                working.hasExplicitPhaseSelection = value
            }
        }
        let publication = prepareWorkspacePublication(state: working, output: transition.projection)
        var nextState = publication?.state ?? working
        timerSessionController.foldCheckpointIfNeeded(
            in: &nextState,
            replicationMode: replicationMode,
            physicalNow: effectivePhysicalNow() ?? now()
        )
        timerState = nextState
        var persistedState = false
        var deferred: [SynchronizedWorkspaceMutationController.Effect] = []
        for effect in transition.effects {
            switch effect {
            case .setExplicitPhaseSelection:
                break
            case .persist:
                // Non-atomic write keeps old success semantics:
                // rollback target is the current proposal.
                guard persistedState || commitMutationDurableWrite(previous: timerState) else {
                    return false
                }
                persistedState = true
            case .persistAtomically(let prev, _):
                guard commitMutationDurableWrite(previous: prev) else {
                    return false
                }
                persistedState = true
            default:
                deferred.append(effect)
            }
        }
        installMutationPublication(publication, from: transition)
        for effect in deferred {
            guard applyWorkspaceMutationEffect(effect) else { return false }
        }
        return true
    }

    private func installMutationPublication(
        _ publication: AppStatePublisher.Publication?,
        from transition: SynchronizedWorkspaceMutationController.Transition
    ) {
        let shownTasks = tasks
        installPreparedPublication(publication)
        installEventLogBoardProjectionIfPresent(from: transition)
        // The log of a room can hold a mark or a plan of a task that came back.
        if isRoomOnEventLog, tasks != shownTasks { restoreEventLogBoardProjection() }
    }

    private func installEventLogBoardProjectionIfPresent(
        from transition: SynchronizedWorkspaceMutationController.Transition
    ) {
        guard let completions = transition.eventLogTaskCompletions,
              let plans = transition.eventLogTaskPlans else { return }
        installEventLogBoardProjection(completions: completions, plans: plans)
        watchSync.push()
    }

    private func applyLocalWorkspaceMutation(
        _ transition: SynchronizedWorkspaceMutationController.Transition
    ) -> Bool {
        var working = transition.state
        var deferred: [SynchronizedWorkspaceMutationController.Effect] = []
        for effect in transition.effects {
            switch effect {
            case .setExplicitPhaseSelection(let value):
                working.hasExplicitPhaseSelection = value
            case .persist, .persistAtomically:
                break
            default:
                deferred.append(effect)
            }
        }
        let previous = transition.effects.compactMap { effect -> PersistedTimerState? in
            if case .persistAtomically(let prev, _) = effect { return prev }
            return nil
        }.first ?? timerState
        let destination = persistenceDestination(for: working)
        let coordinatorTransition = accountSessionCoordinator.persistAtomically(
            previous: previous,
            proposed: working,
            to: destination,
            rebuildsOnRollback: true
        )
        guard applyPersistenceTransition(coordinatorTransition) else { return false }
        for effect in deferred {
            guard applyWorkspaceMutationEffect(effect) else { return false }
        }
        return true
    }

    private func applyWorkspaceMutationEffect(
        _ effect: SynchronizedWorkspaceMutationController.Effect
    ) -> Bool {
        switch effect {
        case .persist:
            _ = persist()
        case .persistAtomically(let previous, let rebuildsOnRollback):
            return persistAtomically(
                previous: previous,
                rebuildsOnRollback: rebuildsOnRollback
            )
        case .launchSync:
            Task { await sync() }
        case .setExplicitPhaseSelection(let value):
            timerState.hasExplicitPhaseSelection = value
        case .clearCompletionAlert(let timerID):
            if completionAlertTimerID == timerID { completionAlertTimerID = nil }
        case .alarm(let plan):
            executeAlarmPlan(plan)
        }
        return true
    }

    private func ownsAutomaticCompletion(for timerID: String) -> Bool {
        timerState.localTimerOwners[timerID] == timerState.deviceId
            || timerState.pendingCommands.contains {
                $0.type == .start && $0.timerId == timerID
            }
    }

    private var durableIrohTimerNeedingCompletion: CanonicalTimer? {
        guard replicationMode == .iroh,
              let timer = timerState.canonicalTimer,
              timer.status == .running || timer.status == .paused else { return nil }
        return timer
    }

    private func pruneLocalTimerOwners() {
        var retainedTimerIDs = Set(timerState.pendingCommands.lazy.filter {
            $0.type == .start
        }.map(\.timerId))
        for provisional in timerState.provisionalBreaks {
            retainedTimerIDs.insert(provisional.focusTimerId)
            retainedTimerIDs.insert(provisional.breakTimerId)
        }
        if let activeTimer {
            retainedTimerIDs.insert(activeTimer.id)
        }
        // Commit order prunes before presentation install, so the
        // projected timer above is still pre-sync. The reconciled base
        // below is already post-sync; without it a restored focus owner
        // is pruned and its alarm never rescheduled after a rejection.
        if let base = timerState.canonicalTimer,
           base.status == .running || base.status == .paused {
            retainedTimerIDs.insert(base.id)
        }
        timerState.localTimerOwners = timerState.localTimerOwners.filter {
            retainedTimerIDs.contains($0.key)
        }
    }

    static func derivedNextPhase(
        from history: [HistoryItem],
        on referenceDate: Date,
        calendar: Calendar = .current
    ) -> TimerPhase? {
        TimerSessionController.derivedNextPhase(
            from: history,
            on: referenceDate,
            calendar: calendar
        )
    }

    /// Swaps in a room workspace, reprojects, and reconciles the alarm
    /// across the swap so a departed running timer is cancelled and an
    /// adopted running timer is scheduled when this device owns it.
    /// Callers must set replicationMode before calling: projection reads it.
    /// Internal (not private) so WatchCommandIdentityTests drives the
    /// room-swap path without a local mutation.
    func adoptRoomWorkspace(_ state: PersistedTimerState) {
        let previousTimer = canonicalTimer
        timerState = state
        rebuildOptimisticState()
        // R52-AP03: room ownership changed, so deferred Watch settings from
        // the previous workspace are rejected as stale from here on.
        rotateWatchWorkspaceGeneration()
        if replicationMode == .iroh {
            mergeIrohRoomTaskPlans()
        } else if hasEventLogState {
            restoreEventLogBoardProjection()
        }
        reconcileAlarm(
            from: previousTimer,
            to: canonicalTimer,
            at: effectivePhysicalNow() ?? now()
        )
        // Non-mutation transition: no performWorkspaceMutation push runs.
        watchSync.push()
    }

    private func reconcileAlarm(
        from previousTimer: CanonicalTimer?,
        to currentTimer: CanonicalTimer?,
        at date: Date
    ) {
        executeAlarmPlan(
            timerSessionController.alarmPlan(
                from: previousTimer,
                to: currentTimer,
                at: date,
                ownsCurrentTimer: currentTimer.map {
                    ownsAutomaticCompletion(for: $0.id)
                } ?? false
            )
        )
    }

    private func enqueueTaskOperation(_ type: TaskOperationType, task: FocusTask) -> Bool {
        performWorkspaceMutation(.task(type, task))
    }

    private func cancelAlarm(timerID: String) {
        executeAlarmEffects([.cancel(timerID: timerID)])
    }

    /// Marks an automatic phase completion: raises the completion alert and
    /// plays the in-app chime when foreground (notification sounds are muted
    /// by the silent switch, so without this the completion is banner-only).
    /// Stopping the pending system alarm stays with stopCompletionAlertIfTimerStarted:
    /// every call site pairs the two, and both cancels would traverse the
    /// same serialized alarm queue, so cancelling here only duplicates it.
    private func noteCompletionAlert(timerID: String, isFresh: Bool = true) {
        guard isFresh else {
            cancelAlarm(timerID: timerID)
            return
        }
        completionAlertTimerID = timerID
        guard CompletionChimePlayer.isForeground else { return }
        CompletionChimePlayer.shared.play { [weak self] in
            self?.clearCompletionAlert(for: timerID, cancelsAlarm: true)
        }
    }

    private func stopCompletionAlertIfTimerStarted() {
        let transition = statePublisher.completionPresentation(
            alertTimerID: completionAlertTimerID,
            currentTimer: canonicalTimer
        )
        completionAlertTimerID = transition.alertTimerID
        executeAlarmEffects(alarmEffectCoordinator.effects(for: transition.effects))
    }

    private func completePermissionIntroduction() {
        defaults.set(true, forKey: Self.permissionIntroductionKey)
        needsPermissionIntroduction = false
    }

    private func executeAlarmPlan(
        _ plan: TimerSessionController.AlarmPlan
    ) {
        executeAlarmEffects(alarmEffectCoordinator.effects(for: plan))
    }

    private func executeAlarmEffects(_ effects: [AlarmEffectCoordinator.Effect]) {
        for effect in effects {
            switch effect {
            case .schedule(let timerID, let phase, _):
                enqueueActiveAlarmEffect(timerID: timerID, phase: phase, isResume: false)
            case .pause(let timerID):
                enqueueAlarmOperation { [alarmScheduler] in
                    try await alarmScheduler.pause(timerID: timerID)
                }
            case .resume(let timerID, let phase, _):
                enqueueActiveAlarmEffect(timerID: timerID, phase: phase, isResume: true)
            case .cancel(let timerID):
                enqueueAlarmOperation { [alarmScheduler] in
                    try await alarmScheduler.cancel(timerID: timerID)
                }
            }
        }
    }

    private func enqueueActiveAlarmEffect(timerID: String, phase: TimerPhase, isResume: Bool) {
        enqueueAlarmOperation { [weak self] in
            guard let self else { return }
            let now = self.effectivePhysicalNow() ?? self.now()
            guard let timer = self.canonicalTimer,
                  timer.id == timerID,
                  timer.status == .running else { return }
            let remaining = timer.remaining(at: now)
            if timer.isOpenEnded && remaining <= 0 {
                try await self.alarmScheduler.cancel(timerID: timerID)
                return
            }
            if isResume {
                try await self.alarmScheduler.resume(
                    timerID: timerID, phase: phase, duration: max(1, remaining), openEnded: timer.isOpenEnded
                )
            } else {
                try await self.alarmScheduler.schedule(
                    timerID: timerID, phase: phase, duration: max(1, remaining), openEnded: timer.isOpenEnded
                )
            }
        }
    }

    private func enqueueAlarmOperation(
        _ operation: @escaping @MainActor () async throws -> Void
    ) {
        let previousOperation = alarmOperationTask
        alarmOperationTask = Task {
            await previousOperation?.value
            guard !Task.isCancelled else { return }
            do {
                try await operation()
            } catch {
                // Alarm failures stay silent: the timer continues in
                // Pomodorough. Sentry still captures the failure.
                Self.logger.error("alarmOperation failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
                SentryCapture.capture(error, operation: .timer)
            }
        }
    }

    @discardableResult
    func rebuildOptimisticState() -> Bool {
        do {
            let output = try project(timerState)
            installProjection(output)
            return true
        } catch {
            Self.logger.error("rebuildOptimisticState failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.capture(error, operation: .projection)
            installUnreducedBaseSnapshot()
            errorMessage = UserFacingFailure.sentence(for: error, during: .changeWorkspace)
            return false
        }
    }

    private func project(
        _ state: PersistedTimerState,
        base override: CoreProjectionBase? = nil,
        now projectionDate: Date? = nil
    ) throws -> CoreProjectionOutput {
        try timerSessionController.project(
            state,
            base: override,
            now: projectionDate,
            replicationMode: replicationMode,
            physicalNow: effectivePhysicalNow() ?? now()
        )
    }

    private func installProjection(_ output: CoreProjectionOutput) {
        let publication = statePublisher.publication(
            output: output,
            state: timerState,
            completionAlertTimerID: completionAlertTimerID,
            completionQueuedFor: completionQueuedFor
        )
        if canonicalTimer != publication.canonicalTimer { canonicalTimer = publication.canonicalTimer }
        showHistory(publication.history, of: publication.state)
        if tasks != publication.tasks {
            tasks = publication.tasks
            pruneTaskBoardPreferences()
        }
        if timerState != publication.state { timerState = publication.state }
        if projectedAutoStartBreaks != publication.autoStartBreaks { projectedAutoStartBreaks = publication.autoStartBreaks }
        if projectedSelectedTaskID != publication.selectedTaskID { projectedSelectedTaskID = publication.selectedTaskID }
        if completionAlertTimerID != publication.completionAlertTimerID { completionAlertTimerID = publication.completionAlertTimerID }
        completionQueuedFor = publication.completionQueuedFor
        executeAlarmEffects(
            alarmEffectCoordinator.effects(for: publication.effects)
        )
        scheduleTimerCompletion()
        // Observation hook: every projection refreshes the watch reply cache,
        // covering room swaps, completions, sync, and bootstrap resolutions.
        watchSync.push()
    }

    /// The state keeps only the recent rows, so an action never writes the sealed ones again.
    private func showHistory(_ recent: [HistoryItem], of state: PersistedTimerState) {
        // Sealing archives only sessions that ended before every retained session started.
        let shown = recent + sealedHistory.rows(leftOutOf: state)
        if history != shown { history = shown }
    }

    private func installUnreducedBaseSnapshot() {
        cancelTimerCompletion()
        let publication = statePublisher.fallbackPublication(from: timerState)
        if canonicalTimer != publication.canonicalTimer { canonicalTimer = publication.canonicalTimer }
        showHistory(publication.history, of: publication.state)
        if tasks != publication.tasks {
            tasks = publication.tasks
            pruneTaskBoardPreferences()
        }
        if projectedAutoStartBreaks != publication.autoStartBreaks { projectedAutoStartBreaks = publication.autoStartBreaks }
        if projectedSelectedTaskID != publication.selectedTaskID { projectedSelectedTaskID = publication.selectedTaskID }
        watchSync.push()
    }

    @discardableResult
    private func commitSynchronizedState(
        _ updated: PersistedTimerState,
        requiringTimerCommandIDs: Set<String> = [],
        requiringTaskOperationIDs: Set<String> = [],
        requiringDurationOperationIDs: Set<String> = [],
        requiringAutoStartOperationIDs: Set<String> = [],
        requiringSelectedTaskOperationIDs: Set<String> = []
    ) -> Bool {
        performWorkspaceMutation(.commit(.init(
            state: updated,
            requirements: .init(
                timerCommandIDs: requiringTimerCommandIDs,
                taskOperationIDs: requiringTaskOperationIDs,
                durationOperationIDs: requiringDurationOperationIDs,
                autoStartOperationIDs: requiringAutoStartOperationIDs,
                selectedTaskOperationIDs: requiringSelectedTaskOperationIDs
            )
        )))
    }

    private func trustedOccurrenceDate(localDate: Date) throws -> Date {
        try timerState.trustedOccurrenceDate(for: localDate, uptime: uptime())
    }

    private func effectivePhysicalNow() -> Date? {
        guard let physicalAnchor else { return nil }
        let currentUptime = uptime()
        let elapsed = currentUptime - physicalAnchor.uptime
        let candidate = physicalAnchor.wall.addingTimeInterval(elapsed)
        guard currentUptime.isFinite,
              currentUptime >= physicalAnchor.uptime,
              WireBounds.nonnegativeMilliseconds(for: elapsed) != nil,
              WireBounds.physicalMilliseconds(for: candidate) != nil else {
            return physicalAnchor.wall
        }
        return candidate
    }

    private func reanchorPhysicalClock<Response>(from response: TimedHTTPResponse<Response>) {
        let currentUptime = uptime()
        let postResponseElapsed = currentUptime - response.responseUptime
        let expectedWall = response.requestWall.addingTimeInterval(
            response.responseUptime - response.requestUptime + postResponseElapsed
        )
        let wallAgreement = abs(now().timeIntervalSince(expectedWall))
        guard WireBounds.physicalMilliseconds(for: response.requestWall) != nil,
              response.requestUptime.isFinite, response.requestUptime >= 0,
              response.responseUptime.isFinite, response.responseUptime >= response.requestUptime,
              currentUptime.isFinite, postResponseElapsed >= 0,
              let elapsedMs = WireBounds.nonnegativeMilliseconds(for: postResponseElapsed),
              elapsedMs <= WireBounds.maxServerTimeUncertaintyMs,
              wallAgreement.isFinite, wallAgreement <= 60 else { return }
        physicalAnchor = (wall: response.requestWall, uptime: response.requestUptime)
    }

    private func completeAuthenticatedSession(
        user: User,
        operation: AccountLifecycleController.Operation
    ) async {
        let route = accountSessionCoordinator.routeAuthenticatedSession(
            user,
            operation: operation,
            state: timerState,
            replicationMode: replicationMode
        )
        applyCoordinatorPublication(route.publication)
        switch route.action {
        case .ignored:
            return
        case .invalidPendingOperations:
            applyCoordinatorEffects(route.effects)
            return
        case .stageAccountSwitch(let state), .stageNoncentralized(let state):
            timerState = state
            applyCoordinatorEffects(route.effects)
        case .resumeCached(let state):
            timerState = state
            applyCoordinatorEffects(route.effects)
            await sync(force: true)
        case .bootstrap(let state, let request):
            timerState = state
            applyCoordinatorEffects(route.effects)
            if let request {
                await submitPersistedBootstrapResolution(
                    request,
                    generation: operation.generation
                )
            } else {
                await preflightBootstrapResolution(generation: operation.generation)
            }
        }
        // Not awaited: a wake waits for the restore that runs this, and a slow
        // registration must not use up the wake's time before its sync starts.
        Task { [weak self] in _ = await self?.registerStoredPushTokenIfSignedIn() }
    }

    private func preflightBootstrapResolution(generation: Int, autoSubmits: Bool = true) async {
#if DEBUG
        guard !centralizedReplicationStoppedForTesting else { return }
#endif
        let operation = accountSessionCoordinator.operation(generation: generation)
        let modeGeneration = roomReplicationController.modeGeneration
        let start = accountSessionCoordinator.beginBootstrapPreflight(
            operation: operation,
            workspace: centralizedWorkspace,
            user: user
        )
        guard case .started = applyCoordinatorTransition(start) else { return }
        do {
            guard let result = try await loadBootstrapPreflight(
                operation: operation,
                modeGeneration: modeGeneration
            ) else { return }
            try await applyBootstrapPreflight(result, autoSubmits: autoSubmits)
        } catch AppError.conflict(let message) where message == "sync v2 required" {
            await adoptEventLogFromBootstrap(
                operation: operation,
                modeGeneration: modeGeneration
            )
        } catch {
            await handleBootstrapFailure(
                error,
                stage: .preflight,
                operation: operation,
                modeGeneration: modeGeneration
            )
        }
    }

    private func adoptEventLogFromBootstrap(
        operation: CentralizedAccountSessionCoordinator.Operation,
        modeGeneration: Int
    ) async {
        guard accountSessionCoordinator.ownsCentralizedReplication(
            operation,
            modeGeneration: modeGeneration,
            workspace: centralizedWorkspace
        ), timerState.cachedUser == nil,
              let bootstrapUser = timerState.bootstrapUser else { return }
        var adopted = timerState
        adopted.cachedUser = bootstrapUser
        adopted.bootstrapUser = nil
        adopted.pendingBootstrapResolution = nil
        let hasUnsyncedLocal = hasLocalBootstrapState
            || !taskBoardPlan.pending.isEmpty
            || !dayPlanState.pendingEdits.isEmpty
        do {
            try EventLogRuntime.beginAdoption(
                state: &adopted,
                cutoverRevision: 0,
                hasPendingBoardEdits: hasUnsyncedLocal
            )
        } catch {
            await handleBootstrapFailure(
                error, stage: .preflight, operation: operation, modeGeneration: modeGeneration
            )
            return
        }
        let previousState = timerState
        timerState = adopted
        guard persistAtomically(previous: previousState, rebuildsOnRollback: true) else {
            await handleBootstrapFailure(
                AppError.invalidResponse, stage: .preflight,
                operation: operation, modeGeneration: modeGeneration
            )
            return
        }
        applyCoordinatorPublication(accountSessionCoordinator.finishBootstrapResolution())
        errorMessage = nil
        await sync(force: true)
    }

    private func loadBootstrapPreflight(
        operation: CentralizedAccountSessionCoordinator.Operation,
        modeGeneration: Int
    ) async throws -> AccountSynchronization.BootstrapPreflightTransition? {
        let sampledResponse = try await accountSessionCoordinator.sendBootstrapPreflight(
            state: timerState
        )
        supportsOpenEndedSync = sampledResponse.supportsOpenEnded
        guard accountSessionCoordinator.ownsCentralizedReplication(
            operation,
            modeGeneration: modeGeneration,
            workspace: centralizedWorkspace
        ), timerState.cachedUser == nil else { return nil }
        let transition = try accountSessionCoordinator.reconcileBootstrapPreflight(
            sampledResponse,
            state: timerState,
            localHistory: history,
            hasLocalState: hasLocalBootstrapState
        )
        let previousState = timerState
        timerState = transition.state
        guard persistAtomically(previous: previousState, rebuildsOnRollback: false) else {
            throw AppError.invalidResponse
        }
        reanchorPhysicalClock(from: sampledResponse)
        return transition
    }

    private func applyBootstrapPreflight(
        _ result: AccountSynchronization.BootstrapPreflightTransition,
        autoSubmits: Bool
    ) async throws {
        let completion = accountSessionCoordinator.finishBootstrapPreflight(
            result,
            autoSubmits: autoSubmits
        )
        errorMessage = nil
        switch applyCoordinatorTransition(completion) {
        case .ignored, .started:
            return
        case .choose:
            return
        case .submit(let strategy, let snapshot):
            await submitBootstrapResolution(strategy: strategy, snapshot: snapshot)
        case .invalidResponse:
            throw AppError.invalidResponse
        }
    }

    private var hasLocalBootstrapState: Bool {
        !timerState.pendingCommands.isEmpty
            || !timerState.pendingTaskOperations.isEmpty
            || !timerState.pendingDurationOperations.isEmpty
            || !timerState.pendingAutoStartOperations.isEmpty
            || !timerState.pendingSelectedTaskOperations.isEmpty
            || timerState.canonicalTimer != nil
            || !timerState.history.isEmpty
            || timerState.sealedMonthIDs?.isEmpty == false
            || !timerState.tasks.isEmpty
            || timerState.settings.durationsMs != .defaults
            || autoStartBreaks
    }

    private func submitBootstrapResolution(
        strategy: BootstrapResolutionStrategy,
        snapshot: BootstrapResponse,
        stagesUncoveredContent: Bool = false
    ) async {
        guard replicationMode == .centralized,
              timerState.pendingBootstrapResolution == nil else { return }
        let includesLocalOperations = strategy != .keepRemote
        guard !includesLocalOperations || timerState.hasValidPendingWireOperations else {
            reportInvalidPendingOperations()
            return
        }
        var staged = timerState
        let request: BootstrapResolveRequest
        do {
            if stagesUncoveredContent {
                let occurredAt = try trustedOccurrenceDate(localDate: effectivePhysicalNow() ?? now())
                try staged.stageUncoveredContent(
                    for: strategy, accountTasks: snapshot.tasks, at: occurredAt
                )
            }
            request = try accountSessionCoordinator.makeBootstrapResolutionRequest(
                strategy: strategy,
                snapshot: snapshot,
                state: staged
            )
            try accountSessionCoordinator.validateBootstrapRequest(request, state: staged)
        } catch {
            await handleBootstrapFailure(error, stage: .submission(strategy),
                operation: accountSessionCoordinator.operation(generation: sessionGeneration),
                modeGeneration: roomReplicationController.modeGeneration)
            return
        }
        var retired = accountSessionCoordinator.retiredStateForBootstrapRequest(
            request, state: timerState.adoptingClock(of: staged)
        )
        retired.pendingBootstrapResolution = request
        let previous = timerState
        timerState = retired
        guard persistAtomically(previous: previous, rebuildsOnRollback: true) else { return }
        await submitPersistedBootstrapResolution(request, generation: sessionGeneration)
    }

    private func submitPersistedBootstrapResolution(
        _ request: BootstrapResolveRequest,
        generation: Int
    ) async {
#if DEBUG
        guard !centralizedReplicationStoppedForTesting else { return }
#endif
        let operation = accountSessionCoordinator.operation(generation: generation)
        let modeGeneration = roomReplicationController.modeGeneration
        let start = accountSessionCoordinator.beginBootstrapSubmission(
            request,
            operation: operation,
            workspace: centralizedWorkspace,
            user: user
        )
        guard case .started = applyCoordinatorTransition(start) else { return }
        do {
            try accountSessionCoordinator.validateBootstrapRequest(
                request,
                state: timerState
            )
            try await performBootstrapSubmission(
                request,
                operation: operation,
                modeGeneration: modeGeneration
            )
        } catch {
            await handleBootstrapFailure(
                error,
                stage: .submission(request.strategy),
                operation: operation,
                modeGeneration: modeGeneration
            )
        }
    }

    private func performBootstrapSubmission(
        _ request: BootstrapResolveRequest,
        operation: CentralizedAccountSessionCoordinator.Operation,
        modeGeneration: Int
    ) async throws {
        let sampledResponse = try await accountSessionCoordinator.sendBootstrapResolution(
            request,
            state: timerState,
            omitOpenEnded: supportsOpenEndedSync == false
        )
        supportsOpenEndedSync = sampledResponse.supportsOpenEnded
        let receivedAt = effectivePhysicalNow() ?? now()
        guard accountSessionCoordinator.ownsCentralizedReplication(
            operation,
            modeGeneration: modeGeneration,
            workspace: centralizedWorkspace
        ), timerState.pendingBootstrapResolution == request,
              let bootstrapUser = timerState.bootstrapUser else { return }
        let previousTimer = activeTimer
        let transition = try accountSessionCoordinator.reconcileBootstrapResolution(
            sampledResponse,
            request: request,
            state: timerState,
            user: bootstrapUser
        )
        let localPlan = taskBoardPlan
        let localOrder = taskBoardOrder
        let localDayPlan = dayPlanState
        try installBootstrapResolution(transition.state, clockSample: sampledResponse)
        if request.strategy != .keepRemote {
            restoreLocalPlansAfterBootstrap(
                taskBoardPlan: localPlan,
                taskBoardOrder: localOrder,
                dayPlanState: localDayPlan
            )
        }
        reconcileAlarm(from: previousTimer, to: activeTimer, at: effectivePhysicalNow() ?? receivedAt)
        watchSync.push()
        await sync(force: true)
    }

    private func restoreLocalPlansAfterBootstrap(
        taskBoardPlan localPlan: TaskBoardPlan,
        taskBoardOrder localOrder: [UUID],
        dayPlanState localDayPlan: DayPlanState
    ) {
        taskBoardPlan = localPlan
        taskBoardPlan.incarnation = nil
        taskBoardPlan.acceptedAtMs = [:]
        taskBoardOrder = localOrder
        for id in localPlan.done where localPlan.pending[id] == nil {
            taskBoardPlan.setDone(true, id: id, at: 0)
        }
        pruneTaskBoardPreferences()
        saveTaskBoardPreferences()
        var restoredDayPlan = localDayPlan
        restoredDayPlan.restoreAfterBootstrap(
            liveTaskIDs: Set(tasks.map { $0.id.uuidString.lowercased() })
        )
        dayPlanState = restoredDayPlan
        saveDayPlanState()
    }

    private func handleBootstrapFailure(
        _ error: Error,
        stage: AccountLifecycleController.BootstrapStage,
        operation: CentralizedAccountSessionCoordinator.Operation,
        modeGeneration: Int
    ) async {
        let failure = accountSessionCoordinator.bootstrapFailure(
            error,
            stage: stage,
            operation: operation,
            modeGeneration: modeGeneration,
            workspace: centralizedWorkspace
        )
        switch applyCoordinatorTransition(failure) {
        case .stale, .retryable:
            return
        case .unauthorized(let operation):
            await invalidateUnauthorizedSession(operation: operation)
        case .restartPreflight:
            timerState.pendingBootstrapResolution = nil
            persist()
            await preflightBootstrapResolution(
                generation: operation.generation,
                autoSubmits: false
            )
        }
    }

    private func installBootstrapResolution(
        _ resolved: PersistedTimerState,
        clockSample: TimedHTTPResponse<BootstrapResponse>
    ) throws {
        // R50-AP02: prepare/commit/install. Never publish the proposed
        // projection or effects before the durable commit. Mirrors
        // commitSyncedState. Uncertain replacement keeps observed
        // durable state under quarantine via persistAtomically.
        let projection = try project(resolved)
        let previousState = timerState
        let publication = prepareWorkspacePublication(state: resolved, output: projection)
        timerState = publication?.state ?? resolved
        pruneLocalTimerOwners()
        guard persistAtomically(previous: previousState, rebuildsOnRollback: true) else {
            reportBootstrapInstallPersistFailure()
            throw AppError.invalidResponse
        }
        reanchorPhysicalClock(from: clockSample)
        // R54-AP02: the durable install replaced the workspace; rotate before
        // installPreparedPublication pushes the first post-install snapshot,
        // so deferred Watch settings from the replaced workspace are stale.
        rotateWatchWorkspaceGeneration()
        installPreparedPublication(publication)
        applyCoordinatorPublication(accountSessionCoordinator.finishBootstrapResolution())
        errorMessage = nil
    }

    private func reportBootstrapInstallPersistFailure() {
        let quarantined = snapshotLoadFailure != nil
        let outcome: BootstrapInstallDiagnostics.Outcome = quarantined ? .uncertain : .failed
        let diagnostic = BootstrapInstallDiagnostics(
            outcome: outcome,
            quarantined: quarantined,
            pendingOperations: pendingChangeCount
        )
        Self.logger.error("\(DiagnosticPrivacy.publicSummary(diagnostic), privacy: .public)")
        SentryCapture.captureRecurring(key: diagnostic.key, limit: 3, error: diagnostic, operation: .bootstrap)
    }

    private func verifyRestoredSession(
        operation: AccountLifecycleController.Operation
    ) async {
#if DEBUG
        guard !centralizedReplicationStoppedForTesting else { return }
#endif
        let verification = await accountSessionCoordinator.verifyRestoredSession(
            operation,
            hasAccountState: timerState.cachedUser != nil || timerState.bootstrapUser != nil
        )
#if DEBUG
        // The test stop hook does not await a verification in flight. Its
        // result could start a sync, a retry or the revision stream on the
        // invalidated session, so it is dropped (R55-AP12).
        guard !centralizedReplicationStoppedForTesting else { return }
#endif
        switch applyCoordinatorTransition(verification) {
        case .ignored, .retry:
            return
        case .verified(let user, let operation):
            await completeAuthenticatedSession(user: user, operation: operation)
        case .unauthorized(let operation):
            await invalidateUnauthorizedSession(operation: operation)
        }
    }

    private func invalidateUnauthorizedSession(generation: Int) async {
        await invalidateUnauthorizedSession(
            operation: accountSessionCoordinator.operation(generation: generation)
        )
    }

    /// A stale 401 changes nothing, the undo window included. A current one
    /// ends the window first; a refused delete keeps its sentence after the
    /// expiry sentence, because the reset clears every message.
    private func invalidateUnauthorizedSession(
        operation: AccountLifecycleController.Operation
    ) async {
        guard accountSessionCoordinator.owns(operation) else { return }
        let deletionRefusal = pendingTaskDeletion.flush() ? nil : errorMessage
        let preservesBootstrapResolution = timerState.cachedUser == nil && timerState.bootstrapUser != nil
        guard let transition = accountSessionCoordinator.invalidateUnauthorized(
            operation,
            preservesBootstrapResolution: preservesBootstrapResolution,
            pendingStrategy: timerState.pendingBootstrapResolution?.strategy
        ) else { return }
        // The server deletes a revoked session's registration, so the next
        // sign-in has to register again even for the same account.
        backgroundSyncCoordinator.clearRegistrationState()
        applyAccountReset(transition)
        signInExpired = true
        clearForegroundSyncGate()
        let showsExpiredBanner = syncAttention == .signInExpired
        let messages = [
            showsExpiredBanner ? nil : AppError.unauthorized.localizedDescription,
            deletionRefusal
        ].compactMap { $0 }
        errorMessage = messages.isEmpty ? nil : messages.joined(separator: " ")
        if sceneIsActive { reconcileTimerCompletion() }
        _ = await accountSessionCoordinator.clearTokens()
    }

    @discardableResult
    private func persist() -> Bool {
        guard snapshotLoadFailure == nil else { return false }
        return applyPersistenceTransition(accountSessionCoordinator.persist(
            timerState,
            to: persistenceDestination(for: timerState)
        ))
    }

    @discardableResult
    private func persistAtomically(
        previous: PersistedTimerState,
        rebuildsOnRollback: Bool
    ) -> Bool {
        guard snapshotLoadFailure == nil else { return false }
        return applyPersistenceTransition(accountSessionCoordinator.persistAtomically(
            previous: previous,
            proposed: timerState,
            to: persistenceDestination(for: timerState),
            rebuildsOnRollback: rebuildsOnRollback
        ))
    }

    private func persistenceDestination(
        for state: PersistedTimerState
    ) -> AppStatePersistenceCoordinator.Destination {
        replicationMode == .iroh
            ? .iroh(roomReplicationController.captureLocalState(state))
            : .local
    }

    private func applyPersistenceTransition(
        _ transition: CentralizedAccountSessionCoordinator.Transition<
            CentralizedAccountSessionCoordinator.PersistenceAction
        >
    ) -> Bool {
        applyCoordinatorPublication(transition.publication)
        if timerState != transition.action.state { timerState = transition.action.state }
        if snapshotLoadFailure != persistence.snapshotLoadFailure {
            snapshotLoadFailure = persistence.snapshotLoadFailure
        }
        if snapshotLoadFailure != nil {
            deferredTimerControl = nil
            roomReplicationController.cancelRetry()
            roomReplicationController.cancelCentralizedStreams()
        }
        applyCoordinatorEffects(transition.effects)
        return transition.action.succeeded
    }

    @discardableResult
    private func applyCoordinatorTransition<Action: Sendable>(
        _ transition: CentralizedAccountSessionCoordinator.Transition<Action>
    ) -> Action {
        applyCoordinatorPublication(transition.publication)
        applyCoordinatorEffects(transition.effects)
        return transition.action
    }

    private func applyCoordinatorPublication(
        _ publication: CentralizedAccountSessionCoordinator.PublicationSnapshot
    ) {
        if sessionState != publication.sessionState { sessionState = publication.sessionState }
        if signInExpired, case .signedIn = publication.sessionState { signInExpired = false }
        if isSyncing != publication.isSyncing { isSyncing = publication.isSyncing }
        if isOffline != publication.isOffline { isOffline = publication.isOffline }
        if historyResolutionState != publication.historyResolutionState {
            historyResolutionState = publication.historyResolutionState
        }
        if localHistoryResolutionCount != publication.localHistoryResolutionCount {
            localHistoryResolutionCount = publication.localHistoryResolutionCount
        }
        if accountPreview != publication.accountPreview {
            accountPreview = publication.accountPreview
        }
        if remoteHistoryResolutionCount != publication.remoteHistoryResolutionCount {
            remoteHistoryResolutionCount = publication.remoteHistoryResolutionCount
        }
        if !isHistoryResolutionOfflineEscapeAllowed && isHistoryResolutionOfflineEscapeActive {
            isHistoryResolutionOfflineEscapeActive = false
        }
        scheduleTimerCompletion()
    }

    private func applyCoordinatorEffects(
        _ effects: [CentralizedAccountSessionCoordinator.Effect]
    ) {
        for effect in effects {
            switch effect {
            case .resetCentralizedLifecycle:
                discardDeferredTimerControl()
                roomReplicationController.resetCentralizedLifecycle()
            case .signOutIdentity:
                accountSessionCoordinator.signOutIdentity()
            case .cancelRetry:
                roomReplicationController.cancelRetry()
            case .scheduleRetry:
                roomReplicationController.scheduleRetry()
            case .cancelCentralizedStreams:
                roomReplicationController.cancelCentralizedStreams()
            case .startCentralizedStreams:
                roomReplicationController.startCentralizedStreams()
            case .persist:
                _ = persist()
            case .rebuildProjection:
                _ = rebuildOptimisticState()
            case .removeLegacyTasks:
                accountSessionCoordinator.removeLegacyTasks()
            case .reportInvalidPendingOperations:
                reportInvalidPendingOperations()
            case .presentError(let message):
                errorMessage = message
            case .presentPersistenceFailure(let message):
                conflictMessage = message
            }
        }
    }

    private func applyRoomProjection(_ projection: RoomReplicationProjection) {
        let transition = roomReplicationController.projectionTransition(for: projection)
        guard case .projectionApplied(let state, let message) = transition else { return }
        let previous = activeTimer
        timerState = state
        if let message { errorMessage = message }
        rebuildOptimisticState()
        mergeIrohRoomTaskPlans()
        reconcileAlarm(from: previous, to: activeTimer, at: effectivePhysicalNow() ?? now())
    }

    private func reportInvalidLocalClock() {
        conflictMessage = String(localized: "Saved sequence or trusted-time state is invalid. No local change was saved.")
        errorMessage = AppError.invalidLocalClock.localizedDescription
    }

    // AP82: per-site clock vs core split. Internal so SentryCaptureTests
    // drives each site with SharedCoreError vs invalidLocalClock.
    func reportFinishPlanFailure(_ error: Error) {
        if error as? AppError == .invalidLocalClock {
            reportInvalidLocalClock()
        } else {
            Self.logger.error("finish failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.captureOnce(key: "timer-finish-plan", error: error, operation: .timer)
            errorMessage = UserFacingFailure.sentence(for: error, during: .changeTimer)
        }
    }

    func reportCentralizedBreakFailure(_ error: Error) {
        if error as? AppError == .invalidLocalClock {
            reportInvalidLocalClock()
        } else {
            Self.logger.error("centralized break failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.captureOnce(key: "timer-finish-centralized-break", error: error, operation: .timer)
            errorMessage = UserFacingFailure.sentence(for: error, during: .changeTimer)
        }
    }

    func reportIrohBreakFailure(_ error: Error) {
        if error as? AppError == .invalidLocalClock {
            reportInvalidLocalClock()
        } else {
            Self.logger.error("iroh break failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.captureOnce(key: "timer-finish-iroh-break", error: error, operation: .timer)
            errorMessage = UserFacingFailure.sentence(for: error, during: .changeTimer)
        }
    }

    func reportCompletionDeadlineFailure(_ error: Error) {
        if error as? AppError == .invalidLocalClock {
            reportInvalidLocalClock()
        } else {
            Self.logger.error("completion deadline failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.captureOnce(key: "timer-completion-deadline", error: error, operation: .timer)
            errorMessage = UserFacingFailure.sentence(for: error, during: .changeTimer)
        }
    }

    private func reportInvalidPendingOperations() {
        conflictMessage = String(localized: "Queued changes contain invalid sequence or trusted-time values.")
        errorMessage = String(localized: "Sync paused because queued changes failed local validation. No queued changes were sent or modified.")
        isOffline = false
        roomReplicationController.cancelCentralizedStreams()
    }

    private static let accountDeletionStateKey = "account-deletion-state-v1"
    private static let accountDeletionRoomIDsKey = "account-deletion-room-ids-v1"
    private static let permissionIntroductionKey = "permission-introduction-completed-v1"
    private static let replicationModeKey = "replication-mode-v1"
    // R52-AP03: phone-owned workspace epoch binding deferred Watch settings
    // to the workspace that was current when the watch built them. Rotated
    // at account and room ownership changes; persisted across restarts.
    private static let watchWorkspaceGenerationKey = "watch-workspace-generation-v1"
    private static let taskBoardOrderKey = "taskBoardOrder"
    private static let taskBoardDoneKey = "taskBoardDone"

    private static var platform: String {
#if os(iOS)
        "ios"
#else
        "macos"
#endif
    }
}

#if DEBUG
extension AppModel {
    /// UI tests show the sync conflict banner with this message, because a
    /// real conflict needs a server rejection. On macOS every UI-test
    /// setting is refused before the model exists (`UITestStorageReset`).
    static let uiTestConflictEnvironmentKey = "POMODOROUGH_UI_TEST_CONFLICT"

    func presentUITestConflictIfRequested(environment: [String: String]) {
        guard let message = environment[Self.uiTestConflictEnvironmentKey] else { return }
        conflictMessage = message
    }
}

extension AppModel {
    enum PreviewScenario {
        case local
        case populated
        case running
        case resolving
        case signedIn
    }

    static func preview(_ scenario: PreviewScenario = .populated) -> AppModel {
        let defaults = UserDefaults(suiteName: "PomodoroughPreview-\(UUID().uuidString)")!
        let roomURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("pomodorough-preview-\(UUID().uuidString).json")
        let roomStore = IrohRoomStore(fileURL: roomURL, secretStore: PreviewRoomSecretStore())
        let api = APIClient(keychain: PreviewTokenStore())
        let model = AppModel(
            api: api,
            defaults: defaults,
            roomStore: roomStore,
            endpointKeyStore: PreviewEndpointKeyStore(),
            alarmScheduler: PreviewAlarmScheduler(),
            googleIdentityProvider: PreviewGoogleIdentityProvider(),
            retryDelay: .seconds(60),
            now: { PreviewFixtures.now },
            uptime: { 10_000 }
        )

        var state = PersistedTimerState.fresh()
        state.deviceId = "preview-device"
        state.tasks = [PreviewFixtures.task, PreviewFixtures.secondTask]
        state.knownTasks = state.tasks
        state.selectedTaskID = PreviewFixtures.task.id
        state.history = PreviewFixtures.history
        state.settings.autoStartBreaks = true
        if scenario == .running {
            state.canonicalTimer = PreviewFixtures.runningTimer
        }

        model.timerState = state
        model.replicationMode = scenario == .resolving || scenario == .signedIn ? .centralized : .offline
        let previewSession: AccountSessionState = scenario == .resolving || scenario == .signedIn
            ? .signedIn(User(id: "preview-user", email: "alex@example.com", name: "Alex", avatarUrl: ""))
            : .localOnly
        model.needsPermissionIntroduction = false
        model.applyCoordinatorPublication(model.accountSessionCoordinator.installPreviewPublication(
            .init(
                sessionState: previewSession,
                historyResolutionState: scenario == .resolving ? .choosing : .none,
                localHistoryResolutionCount: scenario == .resolving ? 2 : 0,
                remoteHistoryResolutionCount: scenario == .resolving ? 4 : 0
            )
        ))
        model.rebuildOptimisticState()
        return model
    }
}
#endif

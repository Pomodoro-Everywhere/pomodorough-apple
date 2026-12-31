import Foundation
import IrohLib
import Sentry
import Testing
@testable import Pomodorough

// AP25: Sentry capture at user-visible failure boundaries.
// Each test asserts the preserved user-visible outcome plus exactly one
// SentryCapture record, and that the record carries no PII (no tokens,
// titles, room IDs, or snapshot payloads).
@Suite("Sentry capture at failure boundaries", .sentryCaptureScope)
struct SentryCaptureTests {
    @Test
    func captureForwardsToBackendOncePerKey() {
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var current = recorded.value
            current.append(error.localizedDescription)
            recorded.value = current
        }
        defer { SentryCapture.resetForTesting() }
        let first = RecordingTokenStoreFailure.load
        let second = RecordingTokenStoreFailure.save
        SentryCapture.captureOnce(key: "sentry-once-a", error: first)
        SentryCapture.captureOnce(key: "sentry-once-a", error: second)
        SentryCapture.captureOnce(key: "sentry-once-b", error: second)
        #expect(recorded.value.count == 2)
    }

    @Test
    func watchAppNotInstalledDropsWithoutBurningOnceBudget() {
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var current = recorded.value
            current.append(error.localizedDescription)
            recorded.value = current
        }
        defer { SentryCapture.resetForTesting() }
        let benign = NSError(
            domain: SentryCapture.watchAppNotInstalledDomain,
            code: SentryCapture.watchAppNotInstalledCode,
            userInfo: [NSLocalizedDescriptionKey: "Watch app is not installed"]
        )
        let real = URLError(.notConnectedToInternet)
        SentryCapture.capture(benign)
        SentryCapture.captureOnce(key: "sentry-7006-once", error: benign)
        SentryCapture.captureRecurring(key: "sentry-7006-recurring", limit: 1, error: benign)
        #expect(recorded.value.isEmpty)
        SentryCapture.captureOnce(key: "sentry-7006-once", error: real)
        SentryCapture.captureRecurring(key: "sentry-7006-recurring", limit: 1, error: real)
        SentryCapture.capture(real)
        #expect(recorded.value.count == 3)
    }

    @Test
    func otherWatchErrorsStillReport() {
        #expect(SentryCapture.shouldDrop(domain: "WCErrorDomain", code: 7006) == true)
        #expect(SentryCapture.shouldDrop(domain: "WCErrorDomain", code: 7003) == false)
        #expect(SentryCapture.shouldDrop(domain: "OtherDomain", code: 7006) == false)
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var current = recorded.value
            current.append(error.localizedDescription)
            recorded.value = current
        }
        defer { SentryCapture.resetForTesting() }
        let other = NSError(domain: "WCErrorDomain", code: 7003, userInfo: [:])
        SentryCapture.capture(other)
        SentryCapture.capture(URLError(.timedOut))
        #expect(recorded.value.count == 2)
    }

    @Test
    func counterpartNotReachableDropsWithoutBurningOnceBudget() {
        #expect(SentryCapture.shouldDrop(domain: "WCErrorDomain", code: 7007) == true)
        #expect(SentryCapture.shouldDrop(domain: "WCErrorDomain", code: 7006) == true)
        #expect(SentryCapture.shouldDrop(domain: "WCErrorDomain", code: 7003) == false)
        #expect(SentryCapture.shouldDrop(domain: "OtherDomain", code: 7007) == false)
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var current = recorded.value
            current.append(error.localizedDescription)
            recorded.value = current
        }
        defer { SentryCapture.resetForTesting() }
        let benign = NSError(
            domain: SentryCapture.watchAppNotInstalledDomain,
            code: SentryCapture.counterpartNotReachableCode,
            userInfo: [NSLocalizedDescriptionKey: "WatchConnectivity session on paired device is not reachable."]
        )
        let real = URLError(.notConnectedToInternet)
        SentryCapture.capture(benign)
        SentryCapture.captureOnce(key: "sentry-7007-once", error: benign)
        SentryCapture.captureRecurring(key: "sentry-7007-recurring", limit: 1, error: benign)
        #expect(recorded.value.isEmpty)
        SentryCapture.captureOnce(key: "sentry-7007-once", error: real)
        SentryCapture.captureRecurring(key: "sentry-7007-recurring", limit: 1, error: real)
        SentryCapture.capture(real)
        #expect(recorded.value.count == 3)
        WatchSyncService.reportSendFailed(benign)
        #expect(recorded.value.count == 3)
        WatchSyncService.reportSendFailed(URLError(.timedOut))
        #expect(recorded.value.count == 4)
    }

    @Test
    func environmentGateSuppressesSimulatorOrTestOnly() {
        #expect(SentryCapture.shouldSuppressForEnvironment(isSimulator: false, isTestProcess: false) == false)
        #expect(SentryCapture.shouldSuppressForEnvironment(isSimulator: true, isTestProcess: false) == true)
        #expect(SentryCapture.shouldSuppressForEnvironment(isSimulator: false, isTestProcess: true) == true)
        #expect(SentryCapture.shouldSuppressForEnvironment(isSimulator: true, isTestProcess: true) == true)
    }

    @Test
    func resetClearsOnceKeysForTestIsolation() {
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var current = recorded.value
            current.append(error.localizedDescription)
            recorded.value = current
        }
        defer { SentryCapture.resetForTesting() }
        SentryCapture.captureOnce(key: "sentry-reset", error: RecordingTokenStoreFailure.load)
        SentryCapture.resetForTesting()
        SentryCapture.setTestBackend { error in
            var current = recorded.value
            current.append(error.localizedDescription)
            recorded.value = current
        }
        SentryCapture.captureOnce(key: "sentry-reset", error: RecordingTokenStoreFailure.load)
        #expect(recorded.value.count == 2)
    }

    // AP123: recurring errors keep a capped count instead of collapsing to
    // the first occurrence per launch.
    @Test
    func recurringCapturesUpToLimitThenStaysSilent() {
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var current = recorded.value
            current.append(error.localizedDescription)
            recorded.value = current
        }
        defer { SentryCapture.resetForTesting() }
        for _ in 0..<10 {
            SentryCapture.captureRecurring(key: "sentry-recurring", limit: 3, error: RecordingTokenStoreFailure.load)
        }
        #expect(recorded.value.count == 3)
    }

    @Test
    func recurringCountsArePerKeyAndResetClearsThem() {
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var current = recorded.value
            current.append(error.localizedDescription)
            recorded.value = current
        }
        defer { SentryCapture.resetForTesting() }
        SentryCapture.captureRecurring(key: "sentry-recurring-a", limit: 1, error: RecordingTokenStoreFailure.load)
        SentryCapture.captureRecurring(key: "sentry-recurring-a", limit: 1, error: RecordingTokenStoreFailure.load)
        SentryCapture.captureRecurring(key: "sentry-recurring-b", limit: 1, error: RecordingTokenStoreFailure.save)
        #expect(recorded.value.count == 2)
        SentryCapture.resetForTesting()
        SentryCapture.setTestBackend { error in
            var current = recorded.value
            current.append(error.localizedDescription)
            recorded.value = current
        }
        SentryCapture.captureRecurring(key: "sentry-recurring-a", limit: 1, error: RecordingTokenStoreFailure.load)
        #expect(recorded.value.count == 3)
    }

    @Test
    func deleteDetachedCredentialFailureReturnsFalseAndCaptures() async throws {
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var current = recorded.value
            current.append(error.localizedDescription)
            recorded.value = current
        }
        defer { SentryCapture.resetForTesting() }
        let tokens = TokenPair(
            accessToken: "sentry-access", accessTokenExpiresAt: .distantFuture,
            refreshToken: "sentry-refresh", refreshTokenExpiresAt: .distantFuture
        )
        let store = RecordingTokenStore(tokens: tokens, failures: [.load])
        let client = APIClient(keychain: store)
        #expect(await client.deleteDetachedCredential(refreshToken: "sentry-refresh") == false)
        try #require(recorded.value.count == 1)
        #expect(!recorded.value[0].contains("sentry-access"))
        #expect(!recorded.value[0].contains("sentry-refresh"))
    }

    @Test
    func revokeRefreshFailureReturnsRetryAndCaptures() async throws {
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var current = recorded.value
            current.append(error.localizedDescription)
            recorded.value = current
        }
        defer { SentryCapture.resetForTesting() }
        let scenario = "sentry-capture-revoke-refresh-\(UUID().uuidString)"
        let session = TestFixtures.session(for: scenario)
        defer { session.cancelRequestsKeepingSessionValid() }
        let client = APIClient(session: session, keychain: StaticTokenStore())
        let obligation = LogoutRevocationObligation(
            tokens: TokenPair(
                accessToken: "revoke-access", accessTokenExpiresAt: .distantFuture,
                refreshToken: "revoke-refresh", refreshTokenExpiresAt: .distantFuture
            ),
            requiresRefresh: true
        )
        #expect(await client.revoke(obligation) == .retry)
        try #require(recorded.value.count == 1)
        #expect(!recorded.value[0].contains("revoke-refresh"))
    }

    @Test(.exclusiveScenarios("apple-api-coverage-account-delete-transport"))
    func deleteAccountTransportFailureStaysUnknownAndCaptures() async throws {
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var current = recorded.value
            current.append(error.localizedDescription)
            recorded.value = current
        }
        defer { SentryCapture.resetForTesting() }
        let scenario = "apple-api-coverage-account-delete-transport"
        let session = TestFixtures.session(for: scenario)
        defer { session.cancelRequestsKeepingSessionValid() }
        let client = APIClient(session: session, keychain: StaticTokenStore())
        #expect(try await client.restoreTokens())
        guard case .unknown = await client.deleteAccount(confirmation: "DELETE") else {
            Issue.record("Transport failure must stay unknown")
            return
        }
        #expect(recorded.value.count == 1)
    }

    @Test(.exclusiveScenarios("apple-api-coverage-logout-server-failure"))
    func submitRevocationServerFailureReturnsRetryAndCaptures() async throws {
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var current = recorded.value
            current.append(error.localizedDescription)
            recorded.value = current
        }
        defer { SentryCapture.resetForTesting() }
        let scenario = "apple-api-coverage-logout-server-failure"
        let session = TestFixtures.session(for: scenario)
        defer { session.cancelRequestsKeepingSessionValid() }
        let client = APIClient(session: session, keychain: StaticTokenStore())
        let obligation = LogoutRevocationObligation(
            tokens: TokenPair(
                accessToken: "logout-access", accessTokenExpiresAt: .distantFuture,
                refreshToken: "logout-refresh", refreshTokenExpiresAt: .distantFuture
            )
        )
        #expect(await client.revoke(obligation) == .retry)
        try #require(recorded.value.count == 1)
        #expect(!recorded.value[0].contains("logout-access"))
    }

    @Test @MainActor
    func addTaskCoreFailureReturnsFalseAndCapturesWithoutTitle() async throws {
        let recorded = LockedTestValue<[String]>([])
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SentryAddTask-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suiteName = "PomodoroughTests.SentryAddTask.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = AppModel(
            api: APIClient(keychain: StaticTokenStore()),
            defaults: defaults,
            roomStore: TestFixtures.emptyIrohRoomStore(in: directory),
            alarmScheduler: RecordingAlarmScheduler(),
            sharedCoreProvider: { throw SharedCoreError.resourceMissing }
        )
        // Isolate the addTask boundary: init already ran rebuildOptimisticState
        // (AP31) without a backend, so only addTask itself is recorded below.
        SentryCapture.setTestBackend { error in
            var current = recorded.value
            current.append(error.localizedDescription)
            recorded.value = current
        }
        defer { SentryCapture.resetForTesting() }
        #expect(await model.addTask("Secret Task Title") == false)
        #expect(model.errorMessage != nil)
        try #require(recorded.value.count == 1)
        #expect(!recorded.value[0].contains("Secret Task Title"))
    }

    @Test(.exclusiveScenarios("apple-api-coverage-account-delete-success")) @MainActor
    func journalSaveFailureQuarantinesDeletionAndCaptures() async throws {
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var current = recorded.value
            current.append(error.localizedDescription)
            recorded.value = current
        }
        defer { SentryCapture.resetForTesting() }
        let scenario = "apple-api-coverage-account-delete-success"
        let session = TestFixtures.session(for: scenario)
        defer { session.cancelRequestsKeepingSessionValid() }
        let suiteName = "PomodoroughTests.SentryJournalSave.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SentryJournalSave-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var state = PersistedTimerState.fresh()
        state.cachedUser = TestFixtures.user
        defaults.set(try JSONEncoder.api.encode(state), forKey: "timer-state-v2")
        let journalURL = directory.appendingPathComponent("deletion.json")
        let journal = AccountDeletionJournal(
            fileURL: journalURL,
            beforeSave: { _ in throw CocoaError(.fileWriteUnknown) }
        )
        let model = AppModel(
            api: APIClient(session: session, keychain: StaticTokenStore()),
            defaults: defaults,
            accountDeletionJournal: journal,
            durableLocalStore: AtomicDurableFileStore(
                fileURL: directory.appendingPathComponent("workspace.json")
            ),
            roomStore: TestFixtures.emptyIrohRoomStore(in: directory),
            alarmScheduler: RecordingAlarmScheduler()
        )
        await model.restore()
        await model.deleteAccount(confirmation: "DELETE")
        #expect(model.errorMessage?.contains("could not be saved") == true)
        #expect(recorded.value.count == 1)
    }

    @Test @MainActor
    func journalClearFailureThrowsAndCapturesWithoutRoomIDs() throws {
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var current = recorded.value
            current.append(error.localizedDescription)
            recorded.value = current
        }
        defer { SentryCapture.resetForTesting() }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SentryJournalClear-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = AccountDeletionJournal(
            fileURL: directory.appendingPathComponent("deletion.json"),
            beforeClear: { throw CocoaError(.fileWriteUnknown) }
        )
        try journal.save(.init(phase: .prepared, roomIDs: ["secret-room"]))
        let suiteName = "PomodoroughTests.SentryJournalClear.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = AppModel(
            api: APIClient(keychain: StaticTokenStore()),
            defaults: defaults,
            accountDeletionJournal: journal,
            roomStore: TestFixtures.emptyIrohRoomStore(in: directory),
            alarmScheduler: RecordingAlarmScheduler()
        )
        #expect(model.clearAccountDeletionState() == false)
        try #require(recorded.value.count == 1)
        #expect(!recorded.value[0].contains("secret-room"))
    }

    @Test
    func corruptWatchCommandDecodeCapturesOnceAndStaysSilent() {
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var current = recorded.value
            current.append(error.localizedDescription)
            recorded.value = current
        }
        defer { SentryCapture.resetForTesting() }
        for payload in [Data("not-json".utf8), Data("{bad".utf8)] {
            do {
                _ = try JSONDecoder().decode(WatchTimerCommand.self, from: payload)
            } catch {
                WatchSyncService.commandDecodeFailed(error)
            }
        }
        #expect(recorded.value.count == 1)
    }

    @Test
    func flakyWatchReportSendCapturesOnce() {
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var current = recorded.value
            current.append(error.localizedDescription)
            recorded.value = current
        }
        defer { SentryCapture.resetForTesting() }
        WatchSyncService.reportSendFailed(URLError(.notConnectedToInternet))
        WatchSyncService.reportSendFailed(URLError(.timedOut))
        #expect(recorded.value.count == 1)
    }

    @Test
    func watchLogDedupeKeepsRepeatsSilent() {
        let key = "watch-dedupe-\(UUID().uuidString)"
        #expect(WatchSyncLogDedupe.shouldLog(key: key) == true)
        #expect(WatchSyncLogDedupe.shouldLog(key: key) == false)
        #expect(WatchSyncLogDedupe.shouldLog(key: key + "-other") == true)
    }

    // AP29: room Iroh failure boundaries keep their user-visible outcome and
    // capture exactly once with no PII (no room names, IDs, or secrets).
    @Test @MainActor
    func roomCreateServiceFailureStaysFailedAndCaptures() async throws {
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var current = recorded.value
            current.append(error.localizedDescription)
            recorded.value = current
        }
        defer { SentryCapture.resetForTesting() }
        let fixture = sentryRoomFixture(mode: .offline)
        await fixture.service.setStartError(SentryRoomServiceError.endpointUnavailable)
        let transition = await fixture.controller.createRoom(
            name: "Secret Room Name",
            environment: sentryRoomEnvironment()
        )
        #expect(transition == .failed("The room was not created. Try again."))
        #expect(fixture.store.activeRoomID == nil)
        try #require(recorded.value.count == 1)
        #expect(!recorded.value[0].contains("Secret Room Name"))
    }

    @Test @MainActor
    func roomPrepareStateSuspendFailureStaysFailedAndCaptures() async {
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var current = recorded.value
            current.append(error.localizedDescription)
            recorded.value = current
        }
        defer { SentryCapture.resetForTesting() }
        let fixture = sentryRoomFixture(mode: .iroh)
        let transition = await fixture.controller.changeMode(
            to: .offline,
            environment: sentryRoomEnvironment()
        )
        guard case .failed = transition else {
            Issue.record("Expected failed, got \(transition)")
            return
        }
        #expect(recorded.value.count == 1)
    }

    @Test @MainActor
    func roomActivateFailureStaysFailedAndCaptures() async throws {
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var current = recorded.value
            current.append(error.localizedDescription)
            recorded.value = current
        }
        defer { SentryCapture.resetForTesting() }
        let fixture = sentryRoomFixture(mode: .offline)
        let secret = Data(repeating: 5, count: 32)
        let roomID = try IrohProtocolV1.roomID(for: secret)
        _ = try fixture.store.prepareJoinedRoom(
            roomID: roomID,
            roomSecret: secret,
            name: "Secret Join Name",
            returnState: .fresh(),
            initialPeer: IrohPeer(
                endpointID: "endpoint-sentry0001",
                endpointTicket: "endpoint-ticket-sentry0001",
                deviceID: nil,
                displayName: nil,
                lastSeenAt: nil
            )
        )
        let transition = await fixture.controller.changeMode(
            to: .iroh,
            environment: sentryRoomEnvironment()
        )
        guard case .failed = transition else {
            Issue.record("Expected failed, got \(transition)")
            return
        }
        try #require(recorded.value.count == 1)
        #expect(!recorded.value[0].contains("Secret Join Name"))
        #expect(!recorded.value[0].contains(roomID))
    }

    @Test @MainActor
    func roomLeaveSuspendFailureStaysFailedAndCaptures() async {
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var current = recorded.value
            current.append(error.localizedDescription)
            recorded.value = current
        }
        defer { SentryCapture.resetForTesting() }
        let fixture = sentryRoomFixture(mode: .iroh)
        let transition = await fixture.controller.leaveRoom(
            environment: sentryRoomEnvironment()
        )
        guard case .failed = transition else {
            Issue.record("Expected failed, got \(transition)")
            return
        }
        #expect(recorded.value.count == 1)
    }

    @Test @MainActor
    func roomStartFailureReportsUnavailableAndCaptures() async throws {
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var current = recorded.value
            current.append(error.localizedDescription)
            recorded.value = current
        }
        defer { SentryCapture.resetForTesting() }
        let fixture = sentryRoomFixture(mode: .iroh)
        let secret = Data(repeating: 9, count: 32)
        let roomID = try IrohProtocolV1.roomID(for: secret)
        var local = PersistedTimerState.fresh()
        local.deviceId = "device-sentry-start"
        _ = try fixture.store.createRoom(
            roomID: roomID,
            roomSecret: secret,
            name: "Secret Start Room",
            returnState: local,
            genesis: sentryRoomGenesis(from: local)
        )
        await fixture.service.setStartError(SentryRoomServiceError.endpointUnavailable)
        let roomState = try #require(fixture.store.activeRoomState)
        fixture.workspace.value = sentryRoomWorkspace(from: roomState)
        fixture.controller.setSceneActive(true, environment: sentryRoomEnvironment(for: roomState))
        let expected = RoomReplicationEvent.statusChanged(
            .unavailable(SentryRoomServiceError.endpointUnavailable.localizedDescription)
        )
        await waitUntil { fixture.events.value.contains(expected) }
        #expect(fixture.events.value.contains(expected))
        try #require(recorded.value.count == 1)
        #expect(!recorded.value[0].contains("Secret Start Room"))
        #expect(!recorded.value[0].contains(roomID))
    }

    @Test
    func corruptRoomStoreLoadStaysEmptyAndCapturesWithoutSecrets() throws {
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var current = recorded.value
            current.append(error.localizedDescription)
            recorded.value = current
        }
        defer { SentryCapture.resetForTesting() }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SentryRoomStore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try "sentry-room-secret not-json".write(
            to: directory.appendingPathComponent("rooms.json"),
            atomically: true,
            encoding: .utf8
        )
        let store = IrohRoomStore(
            fileURL: directory.appendingPathComponent("rooms.json"),
            secretStore: MemoryIrohRoomSecretStore()
        )
        #expect(store.activeSnapshot == nil)
        #expect(store.roomIDs.isEmpty)
        try #require(recorded.value.count == 1)
        #expect(!recorded.value[0].contains("sentry-room-secret"))
    }

    @Test @MainActor
    func accountRestoreFailureStaysLocalOnlyAndCapturesWithoutTokens() async throws {
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var current = recorded.value
            current.append(error.localizedDescription)
            recorded.value = current
        }
        defer { SentryCapture.resetForTesting() }
        let store = RecordingTokenStore(
            tokens: TokenPair(
                accessToken: "restore-access", accessTokenExpiresAt: .distantFuture,
                refreshToken: "restore-refresh", refreshTokenExpiresAt: .distantFuture
            ),
            failures: [.load]
        )
        let controller = AccountLifecycleController(
            api: APIClient(keychain: store),
            googleIdentityProvider: RecordingGoogleIdentityProvider(),
            revocationStore: TestLogoutRevocationStore()
        )
        let transition = await controller.restore(cachedUser: TestFixtures.user)
        #expect(transition == .localOnly(invalidatesSynchronization: false))
        try #require(recorded.value.count == 1)
        #expect(!recorded.value[0].contains("restore-access"))
        #expect(!recorded.value[0].contains("restore-refresh"))
    }

    @Test
    func revocationRetryCancelStaysSilentWithoutCapture() async throws {
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var current = recorded.value
            current.append(error.localizedDescription)
            recorded.value = current
        }
        defer { SentryCapture.resetForTesting() }
        let store = TestLogoutRevocationStore()
        try store.append(LogoutRevocationObligation(tokens: TokenPair(
            accessToken: "revocation-access", accessTokenExpiresAt: .distantFuture,
            refreshToken: "revocation-refresh", refreshTokenExpiresAt: .distantFuture
        )))
        let controller = SessionRevocationController(
            revoker: SentryRetryRevoker(result: .retry),
            store: store,
            retryDelay: .milliseconds(50),
            storageReadRetryDelays: [.milliseconds(50)]
        )
        await controller.resumePending()
        try await Task.sleep(for: .milliseconds(200))
        await controller.cancelRetry()
        #expect(await controller.isRetryRunning == false)
        #expect(recorded.value.count == 0)
    }

#if os(iOS)
    @Test
    func liveActivityStartFailureCapturesOnceAndKeepsTimerUnaffected() {
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var current = recorded.value
            current.append(error.localizedDescription)
            recorded.value = current
        }
        defer { SentryCapture.resetForTesting() }
        TimerLiveActivityCoordinator.startFailed(URLError(.notConnectedToInternet))
        TimerLiveActivityCoordinator.startFailed(URLError(.timedOut))
        #expect(recorded.value.count == 1)
    }
#endif

    @Test
    func sentrySetupWithoutDSNReturnsWithoutCrashing() {
        SentrySetup.startIfConfigured()
    }

    // R43-AP09: startup must stay off in simulator and test processes.
    // Wrapper suppression alone cannot stop automatic SDK paths (crash,
    // watchdog, hang, breadcrumb, session, replay) once start runs.
    @Test
    func sentryStartupGateBlocksSimulatorAndTestProcesses() {
        #expect(SentrySetup.shouldStart(dsn: "", isSimulator: false, isTestProcess: false) == false)
        #expect(SentrySetup.shouldStart(dsn: "https://key@host/1", isSimulator: true, isTestProcess: false) == false)
        #expect(SentrySetup.shouldStart(dsn: "https://key@host/1", isSimulator: false, isTestProcess: true) == false)
        #expect(SentrySetup.shouldStart(dsn: "https://key@host/1", isSimulator: true, isTestProcess: true) == false)
        #expect(SentrySetup.shouldStart(dsn: "https://key@host/1", isSimulator: false, isTestProcess: false) == true)
    }

    // R43-AP09: TestFlight builds must not share the production
    // environment. Earlier backlog claimed this classification shipped,
    // but sentryEnvironment only returned development/production.
    @Test
    func sentryEnvironmentSeparatesTestFlightFromProduction() {
        #expect(SentrySetup.environment(isDebug: true, isTestFlight: false) == "development")
        #expect(SentrySetup.environment(isDebug: true, isTestFlight: true) == "development")
        #expect(SentrySetup.environment(isDebug: false, isTestFlight: true) == "testflight")
        #expect(SentrySetup.environment(isDebug: false, isTestFlight: false) == "production")
    }

    // AP31: silent persistence, migration, replication, and model boundaries
    // keep their user-visible outcome and capture Error-only with no PII.
    // Watch log-only paths are unchanged and not covered here.
    @Test @MainActor
    func rebuildFailureFallsBackAndCaptures() async throws {
        let recorded = LockedTestValue<[String]>([])
        let suite = "PomodoroughTests.SentryRebuild.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SentryRebuild-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = AppModel(
            api: APIClient(keychain: StaticTokenStore()), defaults: defaults,
            roomStore: TestFixtures.emptyIrohRoomStore(in: dir),
            alarmScheduler: RecordingAlarmScheduler(),
            sharedCoreProvider: { throw SharedCoreError.resourceMissing }
        )
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        #expect(model.rebuildOptimisticState() == false)
        #expect(model.errorMessage != nil)
        #expect(recorded.value.count == 1)
    }

    @Test @MainActor
    func workspaceMutationFailureKeepsStateAndCaptures() async throws {
        let recorded = LockedTestValue<[String]>([])
        let suite = "PomodoroughTests.SentryMutation.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SentryMutation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = AppModel(
            api: APIClient(keychain: StaticTokenStore()), defaults: defaults,
            roomStore: TestFixtures.emptyIrohRoomStore(in: dir),
            alarmScheduler: RecordingAlarmScheduler(),
            sharedCoreProvider: { throw SharedCoreError.resourceMissing }
        )
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        model.start()
        #expect(model.errorMessage != nil)
        #expect(recorded.value.count == 1)
    }

    @Test @MainActor
    func alarmScheduleFailureCapturesAndStaysSilent() async throws {
        let recorded = LockedTestValue<[String]>([])
        let suite = "PomodoroughTests.SentryAlarm.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SentryAlarm-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let scheduler = RecordingAlarmScheduler()
        scheduler.schedulingError = URLError(.notConnectedToInternet)
        let model = AppModel(
            api: APIClient(keychain: StaticTokenStore()), defaults: defaults,
            roomStore: TestFixtures.emptyIrohRoomStore(in: dir), alarmScheduler: scheduler
        )
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        model.start()
        for _ in 0..<100 {
            if recorded.value.count == 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(recorded.value.count == 1)
        #expect(model.errorMessage == nil)
    }

    @Test @MainActor
    func alarmCancelFailureWithoutErrorReportStillCapturesAndStaysSilent() async throws {
        let recorded = LockedTestValue<[String]>([])
        let suite = "PomodoroughTests.SentryAlarmCancel.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SentryAlarmCancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let scheduler = RecordingAlarmScheduler()
        let model = AppModel(
            api: APIClient(keychain: StaticTokenStore()), defaults: defaults,
            roomStore: TestFixtures.emptyIrohRoomStore(in: dir), alarmScheduler: scheduler
        )
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        model.start()
        await model.waitForAlarmOperations()
        let timerID = try #require(model.canonicalTimer?.id)
        scheduler.cancellationError = URLError(.notConnectedToInternet)
        model.adoptRoomWorkspace(PersistedTimerState.fresh())
        await model.waitForAlarmOperations()
        #expect(recorded.value.count == 1)
        #expect(model.errorMessage == nil)
        #expect(model.canonicalTimer == nil)
        #expect(scheduler.operations.contains(.cancel(timerID: timerID)))
    }

    @Test @MainActor
    func irohCompletionFailureKeepsMessageAndCaptures() async throws {
        let recorded = LockedTestValue<[String]>([])
        let suite = "PomodoroughTests.SentryIrohCompletion.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SentryIrohCompletion-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = AppModel(
            api: APIClient(keychain: StaticTokenStore()), defaults: defaults,
            roomStore: TestFixtures.emptyIrohRoomStore(in: dir),
            alarmScheduler: RecordingAlarmScheduler(),
            sharedCoreProvider: { throw SharedCoreError.resourceMissing }
        )
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        model.completeIrohTimerIfNeeded(
            TestFixtures.timer(status: .running, elapsed: 1_000), at: TestFixtures.anchor
        )
        #expect(model.errorMessage != nil)
        #expect(recorded.value.count == 1)
    }

    @Test @MainActor
    func purgeAccountDataFailureQuarantinesAndCaptures() async throws {
        let recorded = LockedTestValue<[String]>([])
        let suite = "PomodoroughTests.SentryPurge.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SentryPurge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let secrets = MemoryIrohRoomSecretStore(secrets: ["stuck-room-secret": Data(repeating: 3, count: 32)])
        secrets.setDeleteFailure(true, roomID: "stuck-room-secret")
        let roomStore = IrohRoomStore(
            fileURL: dir.appendingPathComponent("rooms.json"), secretStore: secrets
        )
        let model = AppModel(
            api: APIClient(keychain: StaticTokenStore()), defaults: defaults,
            roomStore: roomStore, alarmScheduler: RecordingAlarmScheduler()
        )
        defaults.set(try JSONEncoder().encode([String]()), forKey: "account-deletion-room-ids-v1")
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        await model.finishConfirmedAccountDeletion()
        #expect(model.errorMessage?.contains("room cleanup") == true)
        try #require(recorded.value.count == 1)
        #expect(!recorded.value[0].contains("stuck-room-secret"))
    }

    @Test @MainActor
    func snapshotLoadFailureFallsBackAndCaptures() throws {
        let recorded = LockedTestValue<[String]>([])
        let suite = "PomodoroughTests.SentryLoad.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data("sentry-secret-task".utf8), forKey: PersistedStateLoader.storageKey)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SentryLoad-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let coordinator = AppStatePersistenceCoordinator(
            defaults: defaults, durableLocalStore: AtomicDurableFileStore(fileURL: dir)
        )
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        let roomStore = TestFixtures.emptyIrohRoomStore(in: dir)
        let transition = coordinator.load(
            replicationMode: .centralized, roomStore: roomStore,
            wallDate: TestFixtures.anchor, uptime: 100
        )
        #expect(transition.snapshotLoadFailure != nil)
        try #require(recorded.value.count == 1)
        #expect(!recorded.value[0].contains("sentry-secret-task"))
    }

    @Test @MainActor
    func persistLocalWriteFailureStaysFailedAndCaptures() throws {
        let recorded = LockedTestValue<[String]>([])
        let suite = "PomodoroughTests.SentryPersist.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SentryPersist-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let blocker = dir.appendingPathComponent("blocker")
        try Data("block".utf8).write(to: blocker)
        let store = AtomicDurableFileStore(fileURL: blocker.appendingPathComponent("state.json"))
        let coordinator = AppStatePersistenceCoordinator(defaults: defaults, durableLocalStore: store)
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        let result = coordinator.persist(PersistedTimerState.fresh(), to: .local)
        guard case .failed = result else { Issue.record("Expected failed"); return }
        #expect(recorded.value.count == 1)
    }

    @Test
    func autoStartMigrationFailureMarksFailedAndCaptures() throws {
        let recorded = LockedTestValue<[String]>([])
        let suite = "PomodoroughTests.SentryAutoStart.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(try sentryStrippedTimerJSON(removing: ["pendingAutoStartOperations"]),
            forKey: PersistedStateLoader.storageKey)
        let loader = PersistedStateLoader(defaults: defaults)
        let load = loader.load()
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        let transition = loader.migrating(.fresh(), from: load, replicationMode: .centralized,
            wallDate: Date(timeIntervalSince1970: 0), uptime: 100, roomStore: nil)
        #expect(transition.migrationFailed)
        #expect(recorded.value.count == 1)
    }

    @Test
    func legacyTasksMigrationFailureMarksFailedAndCaptures() throws {
        let recorded = LockedTestValue<[String]>([])
        let suite = "PomodoroughTests.SentryLegacyTasks.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(try JSONEncoder.api.encode(PersistedTimerState.fresh()),
            forKey: PersistedStateLoader.storageKey)
        let task = try #require(FocusTask(title: "Secret Legacy Task"))
        let legacy = LocalTaskState(tasks: [task], selectedTaskID: task.id, assignments: [:])
        defaults.set(try JSONEncoder.api.encode(legacy), forKey: PersistedStateLoader.localTaskStorageKey)
        let loader = PersistedStateLoader(defaults: defaults)
        let load = loader.load()
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        let transition = loader.migrating(.fresh(), from: load, replicationMode: .centralized,
            wallDate: Date(timeIntervalSince1970: 0), uptime: 100, roomStore: nil)
        #expect(transition.migrationFailed)
        try #require(recorded.value.count == 1)
        #expect(!recorded.value[0].contains("Secret Legacy Task"))
    }

    // AP74: corrupt local-tasks-v1 is decode failure, not absence.
    // Migration is skipped, the blob is kept, capture fires once.
    // MainActor: SentryCapture backend is global.
    @Test @MainActor
    func corruptLegacyTaskBlobSkipsMigrationAndCapturesOnce() throws {
        SentryCapture.resetForTesting()
        let recorded = LockedTestValue<[String]>([])
        let suite = "PomodoroughTests.SentryLegacyDecode.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(try JSONEncoder.api.encode(PersistedTimerState.fresh()),
            forKey: PersistedStateLoader.storageKey)
        let corrupt = Data("corrupt-legacy-tasks".utf8)
        defaults.set(corrupt, forKey: PersistedStateLoader.localTaskStorageKey)
        let loader = PersistedStateLoader(defaults: defaults)
        let load = loader.load()
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        let transition = loader.migrating(.fresh(), from: load, replicationMode: .centralized,
            wallDate: Date(timeIntervalSince1970: 0), uptime: 100, roomStore: nil)
        #expect(!transition.migrations.contains(.tasks))
        #expect(!transition.removesLegacyTasksAfterProjection)
        #expect(!transition.migrationFailed)
        #expect(recorded.value.count == 1)
        #expect(defaults.data(forKey: PersistedStateLoader.localTaskStorageKey) == corrupt)
        _ = loader.migrating(.fresh(), from: load, replicationMode: .centralized,
            wallDate: Date(timeIntervalSince1970: 0), uptime: 100, roomStore: nil)
        #expect(recorded.value.count == 1)
    }

    @Test
    func selectedTaskMigrationFailureMarksFailedAndCaptures() throws {
        let recorded = LockedTestValue<[String]>([])
        let suite = "PomodoroughTests.SentrySelectedTask.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(try sentryStrippedTimerJSON(removing: ["pendingSelectedTaskOperations"]),
            forKey: PersistedStateLoader.storageKey)
        let loader = PersistedStateLoader(defaults: defaults)
        let load = loader.load()
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        let transition = loader.migrating(.fresh(), from: load, replicationMode: .centralized,
            wallDate: Date(timeIntervalSince1970: 0), uptime: 100, roomStore: nil)
        #expect(transition.migrationFailed)
        #expect(recorded.value.count == 1)
    }

    @Test @MainActor
    func peerListFailureStaysUnavailableAndCaptures() async throws {
        let recorded = LockedTestValue<[String]>([])
        let statuses = LockedTestValue<[IrohConnectionStatus]>([])
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SentryPeers-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = IrohRoomStore(
            fileURL: dir.appendingPathComponent("rooms.json"),
            secretStore: MemoryIrohRoomSecretStore()
        )
        let missingRoomID = try IrohProtocolV1.roomID(for: Data(repeating: 9, count: 32))
        let context = IrohServiceContext(roomID: missingRoomID,
            roomSecret: Data(repeating: 9, count: 32), deviceID: "device-sentry-test",
            displayName: nil, platform: "macos")
        let service = IrohReplicationService(store: store,
            keyStore: SentryTestKeyStore(), network: .directOnly,
            statusHandler: { status in var c = statuses.value; c.append(status); statuses.value = c },
            projectionHandler: { _, _ in })
        _ = try await service.start(context)
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        await service.syncNow()
        await service.stop()
        #expect(statuses.value.contains { if case .unavailable = $0 { return true }; return false })
        try #require(recorded.value.count == 1)
        #expect(!recorded.value[0].contains(missingRoomID))
    }

    @Test @MainActor
    func committedRecordsCheckFailureStaysFalseAndCaptures() async throws {
        let recorded = LockedTestValue<[String]>([])
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SentryCommitted-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let secret = Data(repeating: 5, count: 32)
        let roomID = try IrohProtocolV1.roomID(for: secret)
        let source = try JSONEncoder.api.encode(LocalTaskState(tasks: [], selectedTaskID: nil, assignments: [:]))
        let task1 = try #require(FocusTask(title: "Secret Committed Task"))
        let task2 = try #require(FocusTask(title: "Secret Missing Task"))
        let op1 = TaskOperation(id: "sentry-op-1", taskId: task1.id.uuidString.lowercased(),
            type: .upsert, title: task1.title, occurredAt: TestFixtures.anchor, hlcWallMs: 1_000_000, hlcCounter: 0)
        var base = PersistedTimerState.fresh()
        base.deviceId = "device-sentry-check"
        base.tasks = [task1]; base.knownTasks = [task1]
        base.pendingTaskOperations = [op1]
        base.irohLegacyTaskMigration = IrohLegacyTaskMigration(roomID: roomID, source: source, state: base)
        let store = IrohRoomStore(fileURL: dir.appendingPathComponent("rooms.json"),
            secretStore: MemoryIrohRoomSecretStore())
        _ = try store.createRecordRoom(roomID: roomID, roomSecret: secret, name: "Secret Room",
            returnState: base, genesis: sentryEmptyGenesis())
        // Capture the receipt-bearing local state into the room: roomState
        // gains the receipt and op1 is committed, so the later extra op2 is
        // the only missing record when the coordinator re-checks.
        _ = try store.captureLocalOperations(from: base)
        let stored = try #require(store.activeRoomState)
        try #require(stored.irohLegacyTaskMigration == base.irohLegacyTaskMigration)
        let op2 = TaskOperation(id: "sentry-op-2", taskId: task2.id.uuidString.lowercased(),
            type: .upsert, title: task2.title, occurredAt: TestFixtures.anchor, hlcWallMs: 1_000_000, hlcCounter: 0)
        var migrated = stored
        migrated.pendingTaskOperations.append(op2)
        migrated.tasks.append(task2); migrated.knownTasks.append(task2)
        let api = APIClient(keychain: StaticTokenStore())
        let coordinator = CentralizedAccountSessionCoordinator(
            lifecycle: AccountLifecycleController(api: api, googleIdentityProvider: RecordingGoogleIdentityProvider()),
            synchronization: AccountSynchronization(api: api, sharedCoreProvider: { try SharedCore.bundled() }),
            initialPublication: .init(sessionState: .localOnly), roomStore: store)
        let transition = AppStatePersistenceCoordinator.LoadTransition(
            replicationMode: .iroh, state: migrated, removesLegacyTasksAfterProjection: false,
            shouldPersistAfterProjection: false, shouldReportInvalidLocalClock: false,
            snapshotLoadFailure: nil, legacyTaskSource: source)
        coordinator.setLegacyMigrationForTesting(transition: transition, roomID: roomID)
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        #expect(coordinator.containsCommittedLegacyRecords(migrated, in: stored) == false)
        #expect(recorded.value.count == 1)
        if let first = recorded.value.first {
            #expect(!first.contains("Secret Committed Task"))
            #expect(!first.contains("Secret Missing Task"))
            #expect(!first.contains(roomID))
        }
    }

    // AP33: remaining silent try?/log-only sites keep their user-visible
    // outcome and capture Error-only with no PII. watchOS stays log-only by
    // design (no Sentry dependency); the iOS seams below are the captured side.
    @Test
    func watchSnapshotEncodeFailureCapturesOnce() {
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var current = recorded.value
            current.append(error.localizedDescription)
            recorded.value = current
        }
        defer { SentryCapture.resetForTesting() }
        WatchSyncService.snapshotEncodeFailed(URLError(.cannotParseResponse))
        WatchSyncService.snapshotEncodeFailed(URLError(.cannotDecodeContentData))
        #expect(recorded.value.count == 1)
    }

    @Test
    func watchContextUpdateFailureCapturesOnce() {
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var current = recorded.value
            current.append(error.localizedDescription)
            recorded.value = current
        }
        defer { SentryCapture.resetForTesting() }
        WatchSyncService.contextUpdateFailed(URLError(.notConnectedToInternet))
        WatchSyncService.contextUpdateFailed(URLError(.timedOut))
        #expect(recorded.value.count == 1)
    }

    @Test
    func irohEndpointCloseFailureCapturesWithoutTickets() {
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var current = recorded.value
            current.append(error.localizedDescription)
            recorded.value = current
        }
        defer { SentryCapture.resetForTesting() }
        IrohReplicationService.endpointCloseFailed(URLError(.cannotCloseFile))
        #expect(recorded.value.count == 1)
    }

    @Test
    func uiTestResetFailureCapturesWithoutTokens() throws {
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var current = recorded.value
            current.append(error.localizedDescription)
            recorded.value = current
        }
        defer { SentryCapture.resetForTesting() }
        PomodoroughApp.uiTestResetFailed(
            KeychainError(operation: "delete", status: -25293, message: "test-reset"),
            step: "keychain-delete"
        )
        try #require(recorded.value.count == 1)
        #expect(!recorded.value[0].contains("sentry-access"))
    }

    @Test @MainActor
    func allowTimerAlertsAuthFailureCompletesIntroAndCaptures() async throws {
        let recorded = LockedTestValue<[String]>([])
        let suite = "PomodoroughTests.SentryAllowAlerts.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SentryAllowAlerts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let scheduler = RecordingAlarmScheduler()
        scheduler.authorizationError = URLError(.notConnectedToInternet)
        let model = AppModel(
            api: APIClient(keychain: StaticTokenStore()), defaults: defaults,
            roomStore: TestFixtures.emptyIrohRoomStore(in: dir), alarmScheduler: scheduler
        )
        #expect(model.needsPermissionIntroduction == true)
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        await model.allowTimerAlerts()
        #expect(model.needsPermissionIntroduction == false)
        #expect(recorded.value.count == 1)
    }

    @Test @MainActor
    func corruptRoomIDsDecodeQuarantinesAndCaptures() async throws {
        let recorded = LockedTestValue<[String]>([])
        let suite = "PomodoroughTests.SentryRoomIDsDecode.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SentryRoomIDsDecode-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        defaults.set(Data("secret-room-corrupt".utf8), forKey: "account-deletion-room-ids-v1")
        let model = AppModel(
            api: APIClient(keychain: StaticTokenStore()), defaults: defaults,
            roomStore: TestFixtures.emptyIrohRoomStore(in: dir),
            alarmScheduler: RecordingAlarmScheduler()
        )
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        await model.finishConfirmedAccountDeletion()
        #expect(model.errorMessage?.contains("room cleanup") == true)
        try #require(recorded.value.count == 1)
        #expect(!recorded.value[0].contains("secret-room-corrupt"))
    }

    @Test
    func detachLogoutKeychainDeleteFailureReturnsObligationAndCaptures() async throws {
        let recorded = LockedTestValue<[String]>([])
        let tokens = TokenPair(
            accessToken: "detach-access", accessTokenExpiresAt: .distantFuture,
            refreshToken: "detach-refresh", refreshTokenExpiresAt: .distantFuture
        )
        let store = RecordingTokenStore(tokens: tokens, failures: [.delete])
        let client = APIClient(keychain: store)
        #expect(try await client.restoreTokens() == true)
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        let obligation = try await client.detachLogoutObligation(into: TestLogoutRevocationStore())
        #expect(obligation?.tokens.refreshToken == "detach-refresh")
        try #require(recorded.value.count == 1)
        #expect(!recorded.value[0].contains("detach-access"))
        #expect(!recorded.value[0].contains("detach-refresh"))
    }

    @Test @MainActor
    func restoreClearTokensFailureStaysLocalOnlyAndCaptures() async throws {
        let recorded = LockedTestValue<[String]>([])
        let store = RecordingTokenStore(
            tokens: TokenPair(
                accessToken: "restore-clear-access", accessTokenExpiresAt: .distantFuture,
                refreshToken: "restore-clear-refresh", refreshTokenExpiresAt: .distantFuture
            ),
            failures: [.delete]
        )
        let controller = AccountLifecycleController(
            api: APIClient(keychain: store),
            googleIdentityProvider: RecordingGoogleIdentityProvider(),
            revocationStore: TestLogoutRevocationStore()
        )
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        let transition = await controller.restore(cachedUser: nil)
        #expect(transition == .localOnly(invalidatesSynchronization: true))
        try #require(recorded.value.count == 1)
        #expect(!recorded.value[0].contains("restore-clear-access"))
        #expect(!recorded.value[0].contains("restore-clear-refresh"))
    }

    // AP36: remaining auth, phase, and invite boundaries keep their
    // user-visible outcome and capture Error-only with no PII.
    @Test(.exclusiveScenarios("apple-api-coverage-account-delete-transport")) @MainActor
    func authenticateTransportFailureStaysFailedAndCaptures() async throws {
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        let scenario = "apple-api-coverage-account-delete-transport"
        let session = TestFixtures.session(for: scenario)
        defer { session.cancelRequestsKeepingSessionValid() }
        let controller = AccountLifecycleController(
            api: APIClient(session: session, keychain: StaticTokenStore()),
            googleIdentityProvider: RecordingGoogleIdentityProvider(),
            revocationStore: TestLogoutRevocationStore()
        )
        let operation = controller.currentOperation
        let secretDevice = "secret-device-auth-0001"
        let transition = await controller.authenticate(
            operation, deviceID: secretDevice, platform: "macos"
        )
        guard case .failed = transition else {
            Issue.record("Expected failed, got \(transition)")
            return
        }
        try #require(recorded.value.count == 1)
        #expect(!recorded.value[0].contains(secretDevice))
    }

    @Test(.exclusiveScenarios("apple-api-coverage-account-delete-transport")) @MainActor
    func verifyRetryFailureStaysRetryAndCaptures() async throws {
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        let scenario = "apple-api-coverage-account-delete-transport"
        let session = TestFixtures.session(for: scenario)
        defer { session.cancelRequestsKeepingSessionValid() }
        let client = APIClient(session: session, keychain: StaticTokenStore())
        #expect(try await client.restoreTokens())
        let controller = AccountLifecycleController(
            api: client,
            googleIdentityProvider: RecordingGoogleIdentityProvider(),
            revocationStore: TestLogoutRevocationStore()
        )
        let operation = controller.currentOperation
        let transition = await controller.verifyRestoredSession(
            operation, isSignedIn: true, hasAccountState: true
        )
        #expect(transition == .retry)
        #expect(recorded.value.count == 1)
    }

    @Test @MainActor
    func clearTokensFailureStaysFalseAndCaptures() async throws {
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        let store = RecordingTokenStore(
            tokens: TokenPair(
                accessToken: "clear-access", accessTokenExpiresAt: .distantFuture,
                refreshToken: "clear-refresh", refreshTokenExpiresAt: .distantFuture
            ),
            failures: [.delete]
        )
        let controller = AccountLifecycleController(
            api: APIClient(keychain: store),
            googleIdentityProvider: RecordingGoogleIdentityProvider(),
            revocationStore: TestLogoutRevocationStore()
        )
        #expect(await controller.clearTokens() == false)
        try #require(recorded.value.count == 1)
        #expect(!recorded.value[0].contains("clear-access"))
        #expect(!recorded.value[0].contains("clear-refresh"))
    }

    @Test @MainActor
    func nextBreakPhaseFallbackKeepsSelectionAndCaptures() async throws {
        let recorded = LockedTestValue<[String]>([])
        let suite = "PomodoroughTests.SentryNextBreak.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SentryNextBreak-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = AppModel(
            api: APIClient(keychain: StaticTokenStore()), defaults: defaults,
            roomStore: TestFixtures.emptyIrohRoomStore(in: dir),
            alarmScheduler: RecordingAlarmScheduler(),
            sharedCoreProvider: { throw SharedCoreError.resourceMissing }
        )
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        #expect(model.nextBreakPhase() == .focus)
        #expect(recorded.value.count == 1)
    }

    @Test @MainActor
    func refreshInviteTicketFailureStaysFailedAndCaptures() async throws {
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        let fixture = sentryRoomFixture(mode: .iroh)
        let secret = Data(repeating: 11, count: 32)
        let roomID = try IrohProtocolV1.roomID(for: secret)
        var local = PersistedTimerState.fresh()
        local.deviceId = "device-sentry-invite"
        _ = try fixture.store.createRoom(
            roomID: roomID, roomSecret: secret, name: "Secret Invite Room",
            returnState: local, genesis: sentryRoomGenesis(from: local)
        )
        let roomState = try #require(fixture.store.activeRoomState)
        fixture.workspace.value = sentryRoomWorkspace(from: roomState)
        fixture.controller.setSceneActive(true, environment: sentryRoomEnvironment(for: roomState))
        await fixture.service.setTicketError(.endpointUnavailable)
        let transition = await fixture.controller.refreshInvite(
            environment: sentryRoomEnvironment(for: roomState)
        )
        guard case .failed = transition else {
            Issue.record("Expected failed, got \(transition)")
            return
        }
        try #require(recorded.value.count == 1)
        #expect(!recorded.value[0].contains("Secret Invite Room"))
        #expect(!recorded.value[0].contains(roomID))
    }

    // AP78: AlarmKit fallback still notifies and captures once.
    @Test @MainActor
    func timerAlarmScheduleFallbackNotifiesAndCapturesOnce() async throws {
        SentryCapture.resetForTesting()
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        let uuid = try #require(UUID(uuidString: "83A06D73-1D2D-441E-AFC2-E36DA0518613"))
        let timerID = "timer-\(uuid.uuidString.lowercased())"
        let notificationID = TimerAlarmScheduler.notificationID(for: timerID)
        let notifications = RecordingNotificationBackend()
        notifications.canScheduleResult = true
        let alarms = RecordingSystemAlarmBackend()
        alarms.authorizationState = .authorized
        alarms.operationError = AppError.invalidResponse
        let durations = AlarmDurationWindow()
        let scheduler = TimerAlarmScheduler(notifications: notifications, alarms: alarms)
        try await scheduler.schedule(timerID: timerID, phase: .focus, duration: 60)
        try await scheduler.resume(timerID: timerID, phase: .focus, duration: 30)
        durations.expect(
            notifications.operations,
            contains: .schedule(identifier: notificationID, phase: .focus, duration: 60)
        )
        durations.expect(
            notifications.operations,
            contains: .schedule(identifier: notificationID, phase: .focus, duration: 30)
        )
        #expect(recorded.value.count == 1)
    }

    // AP79: restoreAccountDeletionCredentials distinguishes absent from throw.
    @Test @MainActor
    func restoreAccountDeletionCredentialsThrowReturnsFalseAndCaptures() async throws {
        SentryCapture.resetForTesting()
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        let store = RecordingTokenStore(tokens: nil, failures: [])
        let controller = AccountLifecycleController(
            api: APIClient(keychain: store),
            googleIdentityProvider: RecordingGoogleIdentityProvider(),
            revocationStore: TestLogoutRevocationStore()
        )
        #expect(await controller.restoreAccountDeletionCredentials() == false)
        #expect(recorded.value.count == 0)
        store.replaceTokens(TokenPair(
            accessToken: "deletion-access", accessTokenExpiresAt: .distantFuture,
            refreshToken: "deletion-refresh", refreshTokenExpiresAt: .distantFuture
        ))
        store.setFailures([.load])
        #expect(await controller.restoreAccountDeletionCredentials() == false)
        try #require(recorded.value.count == 1)
        #expect(!recorded.value[0].contains("deletion-access"))
        #expect(!recorded.value[0].contains("deletion-refresh"))
    }

    // AP81: logout append throw returns message and captures without tokens.
    @Test @MainActor
    func logoutAppendFailureReturnsMessageAndCaptures() async throws {
        SentryCapture.resetForTesting()
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        let tokenStore = RecordingTokenStore(tokens: TokenPair(
            accessToken: "logout-append-access", accessTokenExpiresAt: .distantFuture,
            refreshToken: "logout-append-refresh", refreshTokenExpiresAt: .distantFuture
        ))
        let api = APIClient(keychain: tokenStore)
        #expect(try await api.restoreTokens())
        let controller = AccountLifecycleController(
            api: api,
            googleIdentityProvider: RecordingGoogleIdentityProvider(),
            revocationStore: FailingAppendRevocationStore()
        )
        let message = await controller.logout()
        let returned = try #require(message)
        #expect(!returned.isEmpty)
        try #require(recorded.value.count == 1)
        #expect(!returned.contains("logout-append-access"))
        #expect(!returned.contains("logout-append-refresh"))
        #expect(!recorded.value[0].contains("logout-append-access"))
        #expect(!recorded.value[0].contains("logout-append-refresh"))
    }

    /// An offline model for the AP82 splits: isolated defaults and files, a
    /// fixture URL session and fake key, revocation and sign-in stores, so
    /// no AP82 test reaches the Keychain, the network or Google.
    @MainActor
    private func makeAP82Model(suite: String, defaults: UserDefaults, directory: URL) -> AppModel {
        AppModel(
            api: APIClient(
                session: TestFixtures.session(for: suite),
                keychain: StaticTokenStore(),
                logoutRevocationStore: TestLogoutRevocationStore()
            ),
            defaults: defaults,
            roomStore: TestFixtures.emptyIrohRoomStore(in: directory),
            endpointKeyStore: PreviewEndpointKeyStore(),
            alarmScheduler: RecordingAlarmScheduler(),
            googleIdentityProvider: RecordingGoogleIdentityProvider()
        )
    }

    // AP82: finish plan keeps clock message, captures core once.
    @Test @MainActor
    func finishPlanClockVsCoreSplit() async throws {
        SentryCapture.resetForTesting()
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        let suite = "PomodoroughTests.AP82Finish.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("AP82Finish-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = makeAP82Model(suite: suite, defaults: defaults, directory: dir)
        model.reportFinishPlanFailure(AppError.invalidLocalClock)
        #expect(model.errorMessage == AppError.invalidLocalClock.localizedDescription)
        #expect(recorded.value.isEmpty)
        SentryCapture.resetForTesting()
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        let core = SharedCoreError.core("ap82-finish")
        model.reportFinishPlanFailure(core)
        #expect(model.errorMessage == "The timer change was not saved. Try again.")
        #expect(model.errorMessage?.contains("ap82") == false, "the raw core text must not reach the person")
        #expect(recorded.value.count == 1)
        model.reportFinishPlanFailure(SharedCoreError.core("ap82-finish-retry"))
        #expect(recorded.value.count == 1)
    }

    // AP82: centralized break keeps clock message, captures core once.
    @Test @MainActor
    func centralizedBreakClockVsCoreSplit() async throws {
        SentryCapture.resetForTesting()
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        let suite = "PomodoroughTests.AP82Central.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("AP82Central-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = makeAP82Model(suite: suite, defaults: defaults, directory: dir)
        model.reportCentralizedBreakFailure(AppError.invalidLocalClock)
        #expect(model.errorMessage == AppError.invalidLocalClock.localizedDescription)
        #expect(recorded.value.isEmpty)
        SentryCapture.resetForTesting()
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        let core = SharedCoreError.core("ap82-central")
        model.reportCentralizedBreakFailure(core)
        #expect(model.errorMessage == "The timer change was not saved. Try again.")
        #expect(model.errorMessage?.contains("ap82") == false, "the raw core text must not reach the person")
        #expect(recorded.value.count == 1)
        model.reportCentralizedBreakFailure(SharedCoreError.core("ap82-central-retry"))
        #expect(recorded.value.count == 1)
    }

    // AP82: iroh break keeps clock message, captures core once.
    @Test @MainActor
    func irohBreakClockVsCoreSplit() async throws {
        SentryCapture.resetForTesting()
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        let suite = "PomodoroughTests.AP82Iroh.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("AP82Iroh-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = makeAP82Model(suite: suite, defaults: defaults, directory: dir)
        model.reportIrohBreakFailure(AppError.invalidLocalClock)
        #expect(model.errorMessage == AppError.invalidLocalClock.localizedDescription)
        #expect(recorded.value.isEmpty)
        SentryCapture.resetForTesting()
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        let core = SharedCoreError.core("ap82-iroh")
        model.reportIrohBreakFailure(core)
        #expect(model.errorMessage == "The timer change was not saved. Try again.")
        #expect(model.errorMessage?.contains("ap82") == false, "the raw core text must not reach the person")
        #expect(recorded.value.count == 1)
        model.reportIrohBreakFailure(SharedCoreError.core("ap82-iroh-retry"))
        #expect(recorded.value.count == 1)
    }

    // AP82: completion deadline keeps clock message, captures core once.
    @Test @MainActor
    func completionDeadlineClockVsCoreSplit() async throws {
        SentryCapture.resetForTesting()
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        let suite = "PomodoroughTests.AP82Deadline.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("AP82Deadline-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = makeAP82Model(suite: suite, defaults: defaults, directory: dir)
        model.reportCompletionDeadlineFailure(AppError.invalidLocalClock)
        #expect(model.errorMessage == AppError.invalidLocalClock.localizedDescription)
        #expect(recorded.value.isEmpty)
        SentryCapture.resetForTesting()
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        let core = SharedCoreError.core("ap82-deadline")
        model.reportCompletionDeadlineFailure(core)
        #expect(model.errorMessage == "The timer change was not saved. Try again.")
        #expect(model.errorMessage?.contains("ap82") == false, "the raw core text must not reach the person")
        #expect(recorded.value.count == 1)
        model.reportCompletionDeadlineFailure(SharedCoreError.core("ap82-deadline-retry"))
        #expect(recorded.value.count == 1)
    }

    // AP83: per-peer sync failures dedupe, Error-only.
    @Test
    func peerSyncFailureCapturesOnce() {
        SentryCapture.resetForTesting()
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        IrohReplicationService.peerSyncFailed(URLError(.notConnectedToInternet))
        IrohReplicationService.peerSyncFailed(URLError(.timedOut))
        #expect(recorded.value.count == 1)
    }

    // AP83: failing peers stay waiting and capture once, Error-only.
    @Test @MainActor
    func failingPeersStayWaitingAndCaptureOnce() async throws {
        SentryCapture.resetForTesting()
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("AP83Peers-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let secret = Data(repeating: 9, count: 32)
        let roomID = try IrohProtocolV1.roomID(for: secret)
        let store = IrohRoomStore(fileURL: dir.appendingPathComponent("rooms.json"), secretStore: MemoryIrohRoomSecretStore())
        _ = try store.createRoom(roomID: roomID, roomSecret: secret, name: nil, returnState: .fresh(), genesis: sentryEmptyGenesis())
        try store.upsertPeer(IrohPeer(endpointID: "peer-bad-0001", endpointTicket: "not-a-ticket", deviceID: nil, displayName: nil, lastSeenAt: nil), roomID: roomID)
        try store.upsertPeer(IrohPeer(endpointID: "peer-bad-0002", endpointTicket: "not-a-ticket", deviceID: nil, displayName: nil, lastSeenAt: nil), roomID: roomID)
        let context = IrohServiceContext(roomID: roomID, roomSecret: secret, deviceID: "device-ap83", displayName: nil, platform: "macos")
        let service = IrohReplicationService(store: store, keyStore: SentryTestKeyStore(), network: .directOnly, statusHandler: { _ in }, projectionHandler: { _, _ in })
        _ = try await service.start(context)
        await service.syncNow()
        await service.stop()
        try #require(recorded.value.count == 1)
        #expect(!recorded.value[0].contains(roomID))
        #expect(!recorded.value[0].contains("peer-bad-0001"))
        #expect(!recorded.value[0].contains("not-a-ticket"))
    }

    // AP85: syncFailure keeps clock message Sentry-dark, captures core once.
    @Test @MainActor
    func syncFailureClockVsCoreSplit() {
        SentryCapture.resetForTesting()
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        let user = User(id: "ap85", email: "ap85@example.com", name: "ap85", avatarUrl: "")
        let api = APIClient(keychain: StaticTokenStore())
        let coordinator = CentralizedAccountSessionCoordinator(
            lifecycle: AccountLifecycleController(api: api, googleIdentityProvider: RecordingGoogleIdentityProvider()),
            synchronization: AccountSynchronization(api: api, sharedCoreProvider: { try SharedCore.bundled() }),
            initialPublication: .init(sessionState: .signedIn(user))
        )
        let operation = coordinator.currentOperation
        let lease = CentralizedAccountSessionCoordinator.SyncLease(id: UUID(), operation: operation, modeGeneration: 0, showsActivity: false)
        let workspace = CentralizedAccountSessionCoordinator.Workspace(state: .fresh(), replicationMode: .centralized, modeGeneration: 0, isMutationBlocked: false)
        let clock = coordinator.syncFailure(AppError.invalidLocalClock, lease: lease, workspace: workspace, pendingChangeCount: 3)
        #expect(clock.action == .blocksFollowUp)
        #expect(!clock.publication.isOffline)
        #expect(clock.effects.contains(.presentError(AppError.invalidLocalClock.localizedDescription)))
        #expect(recorded.value.isEmpty)
        SentryCapture.resetForTesting()
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        let core = coordinator.syncFailure(SharedCoreError.core("ap85-core"), lease: lease, workspace: workspace, pendingChangeCount: 3)
        #expect(core.action == .blocksFollowUp)
        #expect(core.effects.contains(.presentError(String(localized: "Sync paused because the server response did not match queued changes. \(3) queued changes remain on this device."))))
        #expect(recorded.value.count == 1)
        _ = coordinator.syncFailure(AppError.invalidResponse, lease: lease, workspace: workspace, pendingChangeCount: 3)
        #expect(recorded.value.count == 1)
    }

    // AP86: bootstrapFailure core branch keeps retryable shape, captures once.
    @Test @MainActor
    func bootstrapFailureCoreCapturesOnce() {
        SentryCapture.resetForTesting()
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        let lifecycle = AccountLifecycleController(api: APIClient(), googleIdentityProvider: RecordingGoogleIdentityProvider())
        let invalid = lifecycle.bootstrapFailure(AppError.invalidResponse, stage: .preflight)
        #expect(invalid.historyResolutionState == .retryable(nil))
        #expect(!invalid.isOffline)
        #expect(invalid.errorMessage == String(localized: "History setup paused because the server returned an invalid response. Local data remains on this device."))
        #expect(invalid.effects.isEmpty)
        #expect(recorded.value.count == 1)
        let core = lifecycle.bootstrapFailure(SharedCoreError.core("ap86-core"), stage: .submission(.keepRemote))
        #expect(core.historyResolutionState == .retryable(.keepRemote))
        #expect(!core.isOffline)
        #expect(core.effects.isEmpty)
        #expect(recorded.value.count == 1)
    }

    // AP87: duplicate inventory references reject with invalidMessage.
    @Test
    func duplicateInventoryEntriesReject() throws {
        let first = IrohInventoryEntry(domain: .timer, id: "op-1", digest: "d1")
        let second = IrohInventoryEntry(domain: .timer, id: "op-2", digest: "d2")
        #expect(try IrohReplicationService.advertisedDigests(for: [first, second]).count == 2)
        do {
            _ = try IrohReplicationService.advertisedDigests(for: [first, first])
            Issue.record("Duplicate inventory entries must reject")
        } catch IrohProtocolError.invalidMessage(let reason) {
            #expect(reason.contains("duplicate"))
        }
    }

    // AP88: duplicate server acks reject with invalidResponse.
    @Test
    func duplicateServerAcksReject() throws {
        let first = Acknowledgement(commandId: "cmd-1", outcome: .applied, reason: "")
        let second = Acknowledgement(commandId: "cmd-2", outcome: .applied, reason: "")
        #expect(try AccountSynchronization.acknowledgementsByID([first, second]).count == 2)
        do {
            _ = try AccountSynchronization.acknowledgementsByID([first, first])
            Issue.record("Duplicate server acks must reject")
        } catch AppError.invalidResponse {
        }
    }

    // AP90: duplicate task IDs reject instead of trapping in
    // Dictionary(uniqueKeysWithValues:), both in the local-core
    // projection validator (false) and the peer-reachable room
    // projection (invalidMessage).
    @Test
    func duplicateProjectedTaskIDsReject() throws {
        let first = try duplicateIDTask(title: "First task")
        let second = try duplicateIDTask(title: "Second task")
        let distinct = try #require(CoreProjectionOutput.projectedTasksByID([first, second]))
        #expect(distinct.count == 2)
        #expect(distinct[first.id.uuidString.lowercased()]?.title == "First task")
        #expect(distinct[second.id.uuidString.lowercased()]?.title == "Second task")
        #expect(CoreProjectionOutput.projectedTasksByID([])?.isEmpty == true)
        #expect(CoreProjectionOutput.projectedTasksByID([first, first]) == nil)
        let renamed = try duplicateIDTask(id: first.id, title: "Renamed task")
        #expect(CoreProjectionOutput.projectedTasksByID([first, renamed]) == nil)
    }

    @Test
    func duplicateGenesisTaskIDsReject() throws {
        let first = try duplicateIDTask(title: "First task")
        let second = try duplicateIDTask(title: "Second task")
        let distinct = try IrohRoomProjection.knownTasksByID([first, second])
        #expect(distinct.count == 2)
        #expect(distinct[first.id]?.title == "First task")
        #expect(try IrohRoomProjection.knownTasksByID([first]).count == 1)
        #expect(try IrohRoomProjection.knownTasksByID([]).isEmpty)
        let renamed = try duplicateIDTask(id: first.id, title: "Renamed task")
        do {
            _ = try IrohRoomProjection.knownTasksByID([first, renamed])
            Issue.record("Duplicate genesis task IDs must reject")
        } catch IrohProtocolError.invalidMessage(let reason) {
            #expect(reason.contains("duplicate"))
        } catch {
            Issue.record("Duplicate genesis IDs must throw invalidMessage, got \(error)")
        }
    }

    private func duplicateIDTask(id: UUID = UUID(), title: String) throws -> FocusTask {
        let payload = ["id": id.uuidString.lowercased(), "title": title]
        let data = try JSONEncoder.api.encode(payload)
        return try JSONDecoder.api.decode(FocusTask.self, from: data)
    }

    // Join failures after invite decode are system failures (transport,
    // projection including AP90 duplicate genesis IDs) and must capture
    // Error-only like createRoom. User-dark: bad paste, already in the
    // same room, and joining a second room while one is active.
    @Test @MainActor
    func joinTransportFailureCapturesWithoutSecrets() async throws {
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        let fixture = sentryRoomFixture(mode: .offline)
        let secret = Data(repeating: 42, count: 32)
        let roomID = try IrohProtocolV1.roomID(for: secret)
        let invite = try sentryJoinInvite(roomID: roomID, secret: secret)
        await fixture.service.setStartError(.endpointUnavailable)
        let transition = await fixture.controller.joinRoom(
            inviteText: invite, environment: sentryRoomEnvironment()
        )
        guard case .failed(let message) = transition else {
            Issue.record("Expected failed, got \(transition)"); return
        }
        #expect(message == "Joining the room did not finish. Check the invite and try again.")
        try #require(recorded.value.count == 1)
        // R53-L01: the capture boundary rebuilds diagnostics from an
        // allowlist, so transport errors arrive collapsed. Exactly one
        // bounded capture with no room secret is the contract now.
        #expect(recorded.value[0] == "OtherError (0)")
        #expect(!recorded.value[0].contains(roomID))
        #expect(!message.contains(roomID))
        #expect(await fixture.service.startedContexts.count == 1)
        #expect(fixture.store.activeRoomID == nil)
    }

    @Test(arguments: [
        ("not-an-iroh-invite", IrohProtocolError.invalidInvite("expected pomodorough3. prefix")),
        ("pomodorough1.eyJ2IjoyfQ", IrohProtocolError.outdatedInvite),
    ])
    @MainActor
    func joinWithAnUnusableInviteStaysDark(inviteText: String, failure: IrohProtocolError) async {
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        let fixture = sentryRoomFixture(mode: .offline)
        let transition = await fixture.controller.joinRoom(
            inviteText: inviteText, environment: sentryRoomEnvironment()
        )
        guard case .failed(let message) = transition else {
            Issue.record("Expected failed, got \(transition)"); return
        }
        #expect(message == failure.localizedDescription)
        #expect(recorded.value.isEmpty)
        #expect(fixture.store.activeRoomID == nil)
        #expect(await fixture.service.startedContexts.isEmpty)
    }

    @Test @MainActor
    func joinAlreadyActiveStaysDark() async throws {
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        let fixture = sentryRoomFixture(mode: .iroh)
        let secret = Data(repeating: 43, count: 32)
        let roomID = try IrohProtocolV1.roomID(for: secret)
        var local = PersistedTimerState.fresh()
        local.deviceId = "device-sentry-join-active"
        _ = try fixture.store.createRoom(
            roomID: roomID, roomSecret: secret, name: "Secret Active",
            returnState: local, genesis: sentryRoomGenesis(from: local)
        )
        let roomState = try #require(fixture.store.activeRoomState)
        fixture.workspace.value = sentryRoomWorkspace(from: roomState)
        let invite = try sentryJoinInvite(roomID: roomID, secret: secret)
        let transition = await fixture.controller.joinRoom(
            inviteText: invite, environment: sentryRoomEnvironment(for: roomState)
        )
        #expect(transition == .failed(String(localized: "You're already in this room.")))
        #expect(recorded.value.isEmpty)
        #expect(fixture.store.activeRoomID == roomID)
        #expect(await fixture.service.startedContexts.isEmpty)
    }

    @Test @MainActor
    func joinSecondRoomWhileActiveStaysDark() async throws {
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        let fixture = sentryRoomFixture(mode: .iroh)
        let secretA = Data(repeating: 44, count: 32)
        let roomA = try IrohProtocolV1.roomID(for: secretA)
        var local = PersistedTimerState.fresh()
        local.deviceId = "device-sentry-join-second"
        _ = try fixture.store.createRoom(
            roomID: roomA, roomSecret: secretA, name: "Secret Room A",
            returnState: local, genesis: sentryRoomGenesis(from: local)
        )
        let roomState = try #require(fixture.store.activeRoomState)
        fixture.workspace.value = sentryRoomWorkspace(from: roomState)
        // iOS only (re)starts Iroh transport while the scene is active: mark it
        // active so the failed-join restart executes on iOS too. Activation
        // starts room A once; the failed join below restarts it.
        fixture.controller.setSceneActive(true, environment: sentryRoomEnvironment(for: roomState))
        // Scene activation and the failed-join restart race as unstructured
        // work; wait until the stub records exactly the expected starts.
        await waitUntil { await fixture.service.startedContexts.count == 1 }
        let secretB = Data(repeating: 45, count: 32)
        let roomB = try IrohProtocolV1.roomID(for: secretB)
        let inviteB = try sentryJoinInvite(roomID: roomB, secret: secretB)
        let transition = await fixture.controller.joinRoom(
            inviteText: inviteB, environment: sentryRoomEnvironment(for: roomState)
        )
        guard case .failed(let message) = transition else {
            Issue.record("Expected failed, got \(transition)"); return
        }
        let expected = IrohProtocolError.roomAlreadyActive.localizedDescription
        #expect(message == expected)
        #expect(message.contains("Leave the current room"))
        #expect(!message.contains("already in this room"))
        #expect(recorded.value.isEmpty)
        #expect(fixture.store.activeRoomID == roomA)
        await waitUntil { await fixture.service.startedContexts.count == 2 }
        let restarted = await fixture.service.startedContexts
        #expect(restarted.count == 2)
        #expect(restarted.allSatisfy { $0.roomID == roomA })
    }

    private func sentryJoinInvite(roomID: String, secret: Data) throws -> String {
        let identity = try SecretKey.fromBytes(bytes: Data(repeating: 41, count: 32))
        let address = EndpointAddr(id: identity.public(), relayUrl: nil, addresses: [])
        let ticket = try EndpointTicket.fromAddr(addr: address).description
        return try IrohRoomInvite(
            roomID: roomID, roomName: nil, endpointTicket: ticket, roomSecret: secret
        ).encoded()
    }

    // AP80: receipt throw captures, nil/mismatch stays silent.
    // createRoom clears the receipt and capture validates it, so the
    // corrupt receipt is staged via the persisted state file instead.
    @Test @MainActor
    func committedReceiptThrowReturnsFalseAndCaptures() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SentryReceipt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let secret = Data(repeating: 5, count: 32)
        let roomID = try IrohProtocolV1.roomID(for: secret)
        let secrets = MemoryIrohRoomSecretStore()
        let fileURL = dir.appendingPathComponent("rooms.json")
        let setup = IrohRoomStore(fileURL: fileURL, secretStore: secrets)
        _ = try setup.createRoom(
            roomID: roomID, roomSecret: secret, name: "Secret Room",
            returnState: .fresh(), genesis: sentryEmptyGenesis()
        )
        let changedSource = Data("receipt-source-changed".utf8)
        var saved = try JSONDecoder.api.decode(IrohReplicationState.self, from: Data(contentsOf: fileURL))
        var roomState = saved.rooms[0].roomState
        roomState.irohLegacyTaskMigration = IrohLegacyTaskMigration(roomID: roomID, source: changedSource, state: roomState)
        saved.rooms[0].roomState = roomState
        try JSONEncoder.api.encode(saved).write(to: fileURL, options: .atomic)
        let store = IrohRoomStore(fileURL: fileURL, secretStore: secrets)
        let stored = try #require(store.activeRoomState)
        let api = APIClient(keychain: StaticTokenStore())
        let coordinator = CentralizedAccountSessionCoordinator(
            lifecycle: AccountLifecycleController(api: api, googleIdentityProvider: RecordingGoogleIdentityProvider()),
            synchronization: AccountSynchronization(api: api, sharedCoreProvider: { try SharedCore.bundled() }),
            initialPublication: .init(sessionState: .localOnly),
            roomStore: store
        )
        let transition = AppStatePersistenceCoordinator.LoadTransition(
            replicationMode: .iroh, state: stored, removesLegacyTasksAfterProjection: false,
            shouldPersistAfterProjection: false, shouldReportInvalidLocalClock: false,
            snapshotLoadFailure: nil, legacyTaskSource: changedSource
        )
        coordinator.setLegacyMigrationForTesting(transition: transition, roomID: roomID)
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error.localizedDescription); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        #expect(coordinator.containsCommittedLegacyRecords(stored, in: stored) == false)
        try #require(recorded.value.count == 1)
        #expect(!recorded.value[0].contains(roomID))
    }

    // Sentry sweep: post-rename durability failure blocks with uncertainty
    // and captures Error-only (persist-side counterpart of the load-side
    // snapshotLoadFailure capture; the pre-rename write path already captures).
    @Test @MainActor
    func persistReplacementFailureReportsUncertaintyAndCapturesOnce() throws {
        SentryCapture.resetForTesting()
        let recorded = LockedTestValue<[NSError]>([])
        SentryCapture.setTestBackend { error in
            var c = recorded.value; c.append(error as NSError); recorded.value = c
        }
        defer { SentryCapture.resetForTesting() }
        let suite = "PomodoroughTests.SentryReplacement.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SentryReplacement-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AtomicDurableFileStore(
            fileURL: dir.appendingPathComponent("workspace.json"),
            afterReplacement: { throw POSIXError(.EIO) }
        )
        let coordinator = AppStatePersistenceCoordinator(defaults: defaults, durableLocalStore: store)
        let proposed = PersistedTimerState.fresh()
        let result = coordinator.persist(proposed, to: .local)
        guard case .recoveryRequired = result else {
            Issue.record("Expected recoveryRequired, got \(result)"); return
        }
        #expect(coordinator.snapshotLoadFailure != nil)
        try #require(recorded.value.count == 1)
        let diagnostic = recorded.value[0]
        #expect(diagnostic.userInfo["identity"] as? String == "AtomicDurableFileStore.replacementFailure")
        #expect(diagnostic.localizedDescription == "replacement-failed")
        #expect(!diagnostic.localizedDescription.contains(proposed.deviceId))
        #expect(!diagnostic.localizedDescription.contains("pendingCommands"))
        let clean = try #require(DiagnosticPrivacy.scrub(Event(error: diagnostic)))
        #expect(clean.tags?["operation"] == "persistence.failure")
        #expect(clean.tags?["error_identity"] == "AtomicDurableFileStore.replacementFailure")
        #expect(clean.exceptions?.first?.type == "AtomicDurableFileStore.replacementFailure")
        #expect(clean.exceptions?.first?.value == "replacement-failed")
        #expect(clean.message?.formatted == "persistence.failure: AtomicDurableFileStore.replacementFailure: replacement-failed")
        let application = coordinator.application(for: result, current: .fresh(), rebuildsOnFailure: true)
        #expect(!application.succeeded)
        #expect(application.conflictMessage != nil)
        let blocked = coordinator.persist(PersistedTimerState.fresh(), to: .local)
        guard case .recoveryRequired = blocked else {
            Issue.record("Expected still blocked, got \(blocked)"); return
        }
        #expect(recorded.value.count == 1)
    }

    private func sentryStrippedTimerJSON(removing keys: [String]) throws -> Data {
        let data = try JSONEncoder.api.encode(PersistedTimerState.fresh())
        let object = try JSONSerialization.jsonObject(with: data)
        var dict = try #require(object as? [String: Any])
        for key in keys { dict.removeValue(forKey: key) }
        return try JSONSerialization.data(withJSONObject: dict)
    }

    private func sentryEmptyGenesis() -> IrohGenesis {
        IrohGenesis(canonicalTimer: nil, history: [], tasks: [], durationsMs: .defaults,
            autoStartBreaks: false, hlcWallMs: 0, hlcCounter: 0)
    }

    // AP29: compact room fixture mirroring RoomReplicationControllerTests so
    // Sentry tests drive the real controller failure boundaries.
    @MainActor
    private func sentryRoomFixture(mode: ReplicationMode) -> SentryRoomFixture {
        let store = IrohRoomStore(
            fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("SentryRoom-\(UUID().uuidString)")
                .appendingPathComponent("rooms.json"),
            secretStore: MemoryIrohRoomSecretStore()
        )
        let service = SentryRoomServiceStub()
        let state = LockedTestValue(RoomReplicationCentralizedState(
            sessionGeneration: 7,
            isSignedIn: true,
            isWorkspaceMutationBlocked: false,
            isSessionVerified: true,
            localRevision: 0,
            isSyncing: false,
            isTimerActive: false,
            isHistoryResolutionBlocking: false
        ))
        let events = LockedTestValue<[RoomReplicationEvent]>([])
        let operations = LockedTestValue<[RoomReplicationOperation]>([])
        let workspace = LockedTestValue(sentryRoomWorkspace(from: .fresh()))
        let dependencies = RoomReplicationController.Dependencies(
            roomStore: store,
            retryDelay: .seconds(5),
            centralizedState: { state.value },
            workspaceSnapshot: { workspace.value },
            revisionEvents: { AsyncThrowingStream { $0.finish() } },
            sleep: { _ in throw CancellationError() },
            secureRandomBytes: { _ in Data(repeating: 7, count: 32) },
            encodeInvite: { _, _, _, _ in "encoded-invite" },
            makeService: { _ in service }
        )
        let controller = RoomReplicationController(
            mode: mode,
            dependencies: dependencies,
            eventHandler: { event in events.value.append(event) },
            operationHandler: { operation in operations.value.append(operation) }
        )
        return SentryRoomFixture(
            controller: controller,
            store: store,
            service: service,
            events: events,
            operations: operations,
            workspace: workspace
        )
    }

    @MainActor
    private func sentryRoomEnvironment(for state: PersistedTimerState = .fresh()) -> RoomReplicationEnvironment {
        RoomReplicationEnvironment(deviceID: state.deviceId, displayName: nil, platform: "macos")
    }

    private func sentryRoomWorkspace(from state: PersistedTimerState) -> RoomReplicationWorkspaceSnapshot {
        RoomReplicationWorkspaceSnapshot(state: state, genesis: sentryRoomGenesis(from: state))
    }

    private func sentryRoomGenesis(from state: PersistedTimerState) -> IrohGenesis {
        IrohGenesis(
            canonicalTimer: state.canonicalTimer,
            history: state.history,
            tasks: state.tasks,
            durationsMs: state.settings.durationsMs,
            autoStartBreaks: state.autoStartBreaks,
            selectedTaskId: state.selectedTaskID?.uuidString.lowercased(),
            hlcWallMs: state.hlcWallMs,
            hlcCounter: state.hlcCounter
        )
    }
}

private enum SentryRoomServiceError: Error {
    case endpointUnavailable
}

private actor SentryRoomServiceStub: RoomReplicationServing {
    private(set) var startedContexts: [IrohServiceContext] = []
    private var startError: SentryRoomServiceError?
    private var ticketError: SentryRoomServiceError?

    func setStartError(_ error: SentryRoomServiceError?) {
        startError = error
    }

    func setTicketError(_ error: SentryRoomServiceError?) {
        ticketError = error
    }

    func start(_ context: IrohServiceContext) async throws -> String {
        startedContexts.append(context)
        if let startError { throw startError }
        return "endpoint-ticket"
    }

    func stop() async {}
    func currentEndpointTicket() async throws -> String {
        if let ticketError { throw ticketError }
        return "endpoint-ticket"
    }
    func syncNow() async {}
    func markConflict(roomID: String?) async {}
    func join(invite: IrohRoomInvite) async throws {}
}

@MainActor
private struct SentryRoomFixture {
    let controller: RoomReplicationController
    let store: IrohRoomStore
    let service: SentryRoomServiceStub
    let events: LockedTestValue<[RoomReplicationEvent]>
    let operations: LockedTestValue<[RoomReplicationOperation]>
    let workspace: LockedTestValue<RoomReplicationWorkspaceSnapshot>
}

private struct SentryRetryRevoker: LogoutRevoking, Sendable {
    let result: LogoutRevocationResult

    func revoke(_ obligation: LogoutRevocationObligation) async -> LogoutRevocationResult {
        result
    }
}

private final class FailingAppendRevocationStore: LogoutRevocationStoring, @unchecked Sendable {
    func load() throws -> [LogoutRevocationObligation] { [] }
    func append(_ obligation: LogoutRevocationObligation) throws {
        throw CocoaError(.fileWriteNoPermission)
    }
    func replace(_ obligation: LogoutRevocationObligation) throws {}
    func remove(id: UUID) throws {}
}

private struct SentryTestKeyStore: IrohEndpointKeyStoring {
    func load() throws -> Data? { Data(repeating: 7, count: 32) }
    func save(_ secret: Data) throws {}
}

// R50-L03: malformed batch plans report bounded diagnostics at the
// bootstrap and sync pre-send boundaries. Expected limit/dependency
// outcomes stay quiet. Payload strings never enter keys or messages.
@Suite("R50-L03 invalid batch-plan diagnostics", .sentryCaptureScope)
struct R50L03BatchPlanDiagnosticsTests {
    private func counts(
        commands: Int = 0, tasks: Int = 0, durations: Int = 0,
        autoStarts: Int = 0, selected: Int = 0
    ) -> CoreBatchPlanCounts {
        CoreBatchPlanCounts(
            commands: commands, taskOperations: tasks,
            durationOperations: durations,
            autoStartOperations: autoStarts,
            selectedTaskOperations: selected
        )
    }

    private func ids(_ commands: [String] = []) -> CoreBatchPlanSelected {
        CoreBatchPlanSelected(
            commands: commands, taskOperations: [],
            durationOperations: [], autoStartOperations: [],
            selectedTaskOperations: []
        )
    }

    private func plan(
        status: String, selected: CoreBatchPlanSelected,
        nextDomain: String? = "commands", held: String? = nil,
        counts: CoreBatchPlanCounts, total: Int
    ) -> CoreBatchPlan {
        CoreBatchPlan(
            status: status, selected: selected,
            nextDomain: nextDomain, heldTimerOperationId: held,
            counts: counts, total: total
        )
    }

    private func record() -> LockedTestValue<[String]> {
        SentryCapture.resetForTesting()
        let recorded = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var current = recorded.value
            current.append(error.localizedDescription)
            recorded.value = current
        }
        return recorded
    }

    @Test
    func malformedSyncValidatorsShareOneFixedCategory() throws {
        #expect(SyncBatchPlanError.oversizedSaved.isInvalidResponse == false)
        #expect(SyncBatchPlanError.blockedSync.isInvalidResponse == false)
        #expect(SyncBatchPlanError.blockedBootstrap.isInvalidResponse == false)
        #expect(SyncBatchPlanError.oversizedBootstrap.isInvalidResponse == false)
        #expect(SyncBatchPlanError.invalidResponse("secret-op-1").isInvalidResponse)
        try SyncBatchPlanner.checkStatus("planned")
        try SyncBatchPlanner.checkStatus("oversized")
        try SyncBatchPlanner.checkStatus("blocked_dependency")
        do {
            try SyncBatchPlanner.checkStatus("secret-status")
            Issue.record("unknown status must reject")
        } catch let error as SyncBatchPlanError {
            #expect(error.isInvalidResponse)
        }
        let mismatched = plan(
            status: "planned", selected: ids(["a"]),
            counts: counts(commands: 2), total: 2
        )
        do {
            try SyncBatchPlanner.checkCounts(
                mismatched, commandCount: 1, taskCount: 0,
                durationCount: 0, autoStartCount: 0, selectedCount: 0
            )
            Issue.record("count mismatch must reject")
        } catch let error as SyncBatchPlanError {
            #expect(error.isInvalidResponse)
        }
        do {
            try SyncBatchPlanner.checkSubset(
                mismatched, commandIDs: [], taskIDs: [],
                durationIDs: [], autoStartIDs: [], selectedIDs: []
            )
            Issue.record("unknown IDs must reject")
        } catch let error as SyncBatchPlanError {
            #expect(error.isInvalidResponse)
        }
    }

    @Test
    func malformedCursorAndSavedClaimsShareFixedCategory() throws {
        let empty = ids()
        let zero = counts()
        for status in ["planned", "blocked_dependency"] {
            do {
                try SyncBatchPlanner.checkSyncCursor(
                    plan(status: status, selected: empty, nextDomain: "secret-cursor", counts: zero, total: 0),
                    cursor: "commands"
                )
                Issue.record("invalid sync cursor must reject")
            } catch let error as SyncBatchPlanError {
                #expect(error.isInvalidResponse)
            }
        }
        do {
            try SyncBatchPlanner.checkBootstrapCursor(
                plan(status: "planned", selected: empty, nextDomain: nil, counts: zero, total: 0)
            )
            Issue.record("missing bootstrap cursor must reject")
        } catch let error as SyncBatchPlanError {
            #expect(error.isInvalidResponse)
        }
        let replay = plan(
            status: "replay_saved", selected: ids(["a"]),
            nextDomain: nil, counts: counts(commands: 1), total: 1
        )
        #expect(try SyncBatchPlanner.validatedSaved(replay, ids: ids(["a"])) == replay)
        do {
            _ = try SyncBatchPlanner.validatedSaved(replay, ids: ids(["mine"]))
            Issue.record("saved-claim mismatch must reject")
        } catch let error as SyncBatchPlanError {
            #expect(error.isInvalidResponse)
        }
        do {
            _ = try SyncBatchPlanner.validatedSaved(
                plan(status: "planned", selected: empty, counts: zero, total: 0),
                ids: empty
            )
            Issue.record("non-saved status must reject")
        } catch let error as SyncBatchPlanError {
            #expect(error.isInvalidResponse)
        }
    }

    @Test @MainActor
    func bootstrapInvalidBatchPlanCapturesBoundedFixedDiagnostic() throws {
        let recorded = record()
        defer { SentryCapture.resetForTesting() }
        let lifecycle = AccountLifecycleController(
            api: APIClient(),
            googleIdentityProvider: RecordingGoogleIdentityProvider()
        )
        let first = lifecycle.bootstrapFailure(
            SyncBatchPlanError.invalidResponse("secret-op-1"), stage: .preflight
        )
        #expect(first.historyResolutionState == .retryable(nil))
        #expect(!first.isOffline)
        #expect(first.errorMessage == String(localized: "History setup paused because the server returned an invalid response. Local data remains on this device."))
        #expect(first.effects.isEmpty)
        let second = lifecycle.bootstrapFailure(
            SyncBatchPlanError.invalidResponse("secret-op-2"), stage: .submission(.merge)
        )
        #expect(second.historyResolutionState == .retryable(.merge))
        #expect(!second.isOffline)
        #expect(second.effects.isEmpty)
        try #require(recorded.value.count == 2)
        #expect(recorded.value[0].contains("stage=preflight reason=invalid-plan core="))
        #expect(!recorded.value[0].contains("secret"))
        #expect(recorded.value[1].contains("stage=submission reason=invalid-plan core="))
        #expect(!recorded.value[1].contains("secret"))
        for index in 3...5 {
            _ = lifecycle.bootstrapFailure(
                SyncBatchPlanError.invalidResponse("secret-op-\(index)"), stage: .preflight
            )
        }
        #expect(recorded.value.filter { $0.contains("stage=preflight") }.count == 3)
        #expect(recorded.value.count == 4)
    }

    @MainActor
    private func quietCoordinator() -> (
        CentralizedAccountSessionCoordinator,
        CentralizedAccountSessionCoordinator.SyncLease,
        CentralizedAccountSessionCoordinator.Workspace
    ) {
        let api = APIClient(keychain: StaticTokenStore())
        let coordinator = CentralizedAccountSessionCoordinator(
            lifecycle: AccountLifecycleController(api: api, googleIdentityProvider: RecordingGoogleIdentityProvider()),
            synchronization: AccountSynchronization(api: api, sharedCoreProvider: { try SharedCore.bundled() }),
            initialPublication: .init(sessionState: .signedIn(TestFixtures.user))
        )
        let lease = CentralizedAccountSessionCoordinator.SyncLease(
            id: UUID(), operation: coordinator.currentOperation, modeGeneration: 0, showsActivity: false
        )
        let workspace = CentralizedAccountSessionCoordinator.Workspace(
            state: .fresh(), replicationMode: .centralized, modeGeneration: 0, isMutationBlocked: false
        )
        return (coordinator, lease, workspace)
    }

    @Test @MainActor
    func expectedBootstrapLimitTransportAndCancelStayQuiet() {
        let recorded = record()
        defer { SentryCapture.resetForTesting() }
        let lifecycle = AccountLifecycleController(
            api: APIClient(keychain: StaticTokenStore()),
            googleIdentityProvider: RecordingGoogleIdentityProvider()
        )
        for error: Error in [
            SyncBatchPlanError.oversizedBootstrap, SyncBatchPlanError.blockedBootstrap,
            URLError(.networkConnectionLost), CancellationError()
        ] {
            let transition = lifecycle.bootstrapFailure(error, stage: .submission(.keepRemote))
            #expect(transition.historyResolutionState == .retryable(.keepRemote))
            #expect(transition.isOffline)
            #expect(transition.errorMessage == nil)
            #expect(transition.effects == [.scheduleRetry])
        }
        #expect(recorded.value.isEmpty)
    }

    @Test @MainActor
    func expectedSyncLimitTransportCancelAndStaleStayQuiet() {
        let recorded = record()
        defer { SentryCapture.resetForTesting() }
        let (coordinator, lease, workspace) = quietCoordinator()
        for error: Error in [
            SyncBatchPlanError.oversizedSaved, SyncBatchPlanError.blockedSync,
            SyncBatchPlanError.invalidResponse("secret-op-9")
        ] {
            let failure = coordinator.syncFailure(error, lease: lease, workspace: workspace, pendingChangeCount: 2)
            #expect(failure.action == .blocksFollowUp)
            #expect(!failure.publication.isOffline)
            #expect(!failure.effects.contains(.scheduleRetry))
        }
        for error: Error in [URLError(.networkConnectionLost), CancellationError()] {
            let failure = coordinator.syncFailure(error, lease: lease, workspace: workspace, pendingChangeCount: 2)
            #expect(failure.action == .schedulesRetry)
        }
        let staleLease = CentralizedAccountSessionCoordinator.SyncLease(
            id: UUID(), operation: coordinator.currentOperation, modeGeneration: 9, showsActivity: false
        )
        let stale = coordinator.syncFailure(
            SyncBatchPlanError.invalidResponse("secret-op-9"),
            lease: staleLease, workspace: workspace, pendingChangeCount: 2
        )
        #expect(stale.action == .stale)
        let staleBootstrap = coordinator.bootstrapFailure(
            SyncBatchPlanError.invalidResponse("secret-op-9"), stage: .preflight,
            operation: coordinator.currentOperation, modeGeneration: 9, workspace: workspace
        )
        #expect(staleBootstrap.action == .stale)
        #expect(recorded.value.isEmpty)
    }

    @MainActor
    private func deviceMismatchedClaimState() -> PersistedTimerState {
        // Commands, tasks, and durations carry no device identity, so the
        // mismatched claim device passes the beginSync gate and reaches
        // the saved-plan validator that reports it.
        let batch = R48AP05BatchPlanTests()
        var seed = PersistedTimerState.fresh()
        seed.cachedUser = TestFixtures.user
        seed.pendingCommands = batch.makeCommands(count: 1, baseWallMs: 1_710_000_000_000)
        seed.pendingTaskOperations = batch.makeTasks(count: 1, baseWallMs: 1_710_001_000_000)
        seed.pendingDurationOperations = batch.makeDurations(count: 1, baseWallMs: 1_710_002_000_000)
        seed.outgoingSyncClaim = batch.requestForAll(seed)
        seed.deviceId = "secret-device-r50-l03"
        return seed
    }

    @Test @MainActor
    func syncPreSendInvalidPlanReportsOnceWithoutTransport() async throws {
        let recorded = record()
        defer { SentryCapture.resetForTesting() }
        let scenario = "r50-l03-sync-presend-\(UUID().uuidString)"
        R48AP04StubState.shared.configure(scenario: scenario, mode: .succeed)
        let suite = "PomodoroughTests.R50L03SyncPreSend.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AtomicDurableFileStore(fileURL: dir.appendingPathComponent("workspace.json"))
        try store.write(JSONEncoder.api.encode(deviceMismatchedClaimState()))
        let before = try #require(try store.read())
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [R48AP04StubProtocol.self]
        configuration.httpAdditionalHeaders = ["X-R48AP04-Scenario": scenario]
        let model = AppModel(
            api: APIClient(session: URLSession(configuration: configuration), keychain: StaticTokenStore()),
            defaults: defaults, durableLocalStore: store,
            roomStore: TestFixtures.emptyIrohRoomStore(in: dir),
            alarmScheduler: RecordingAlarmScheduler(), retryDelay: .seconds(3600),
            now: { Date(timeIntervalSince1970: 1_710_100_000) }, uptime: { 100 }
        )
        await model.restore()
        // Restore replays the same saved claim through resumeCached, so
        // clear its identical report and assert one report per sync.
        recorded.value = []
        #expect(await model.sync(force: true) == false)
        #expect(R48AP04StubState.shared.postCount(for: scenario) == 0)
        #expect(try store.read() == before)
        #expect(recorded.value.count == 1)
        let message = try #require(recorded.value.first)
        #expect(message.contains("stage=preSend rollback=notEligible reason=batch"))
        #expect(message.contains("pending=1/1/1/0/0 claim=true core="))
        #expect(!message.contains("secret-device-r50-l03"))
        #expect(!message.contains("batch-command-00000"))
        #expect(!message.contains("Batch task"))
    }

    @Test @MainActor
    func correctedClaimReplansThroughRealPlanner() throws {
        var state = deviceMismatchedClaimState()
        let sync = AccountSynchronization(
            api: APIClient(keychain: StaticTokenStore()),
            sharedCoreProvider: { try SharedCore.bundled() }
        )
        do {
            _ = try sync.prepareSyncPlan(state: state)
            Issue.record("device-mismatched claim must reject")
        } catch let error as SyncBatchPlanError {
            #expect(error.isInvalidResponse)
        }
        state.deviceId = try #require(state.outgoingSyncClaim?.deviceId)
        let prepared = try sync.prepareSyncPlan(state: state)
        #expect(prepared.plan.isSavedReplay)
        #expect(prepared.plan.coreStatus == "replay_saved")
        #expect(prepared.plan.batch.commands == state.pendingCommands)
        #expect(prepared.plan.batch.taskOperations == state.pendingTaskOperations)
        #expect(prepared.retired.outgoingSyncClaim == state.outgoingSyncClaim)
        #expect(prepared.retired.syncBatchCursor == state.syncBatchCursor)
    }
}

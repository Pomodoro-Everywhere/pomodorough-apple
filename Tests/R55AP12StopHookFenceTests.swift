import Foundation
import Testing
@testable import Pomodorough

// R55-AP12: TestFixtures.invalidate(_:after:) stops each model before it
// invalidates the session. A task created on an invalidated session raises
// an Objective-C exception that ends the test process, so a regression here
// fails the run by crashing it, and the request counts below fail it when
// the session stays valid.
@MainActor
private struct StopHookFixture {
    enum Account {
        case cached
        case bootstrap
    }

    let scenario: String
    let suiteName = "PomodoroughTests.R55AP12StopHook.\(UUID().uuidString)"
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let defaults: UserDefaults
    let session: URLSession
    let model: AppModel

    init(scenario: String, account: Account = .cached, retryDelay: Duration) throws {
        self.scenario = scenario
        defaults = try #require(UserDefaults(suiteName: suiteName))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defaults.set(try JSONEncoder.api.encode(Self.state(for: account)), forKey: "timer-state-v2")
        session = TestFixtures.session(for: scenario)
        model = AppModel(
            api: APIClient(session: session, keychain: StaticTokenStore()),
            defaults: defaults,
            roomStore: TestFixtures.emptyIrohRoomStore(in: directory),
            alarmScheduler: RecordingAlarmScheduler(),
            retryDelay: retryDelay
        )
    }

    // The cached account carries one pending task operation, so every sync
    // round has something to send.
    private static func state(for account: Account) throws -> PersistedTimerState {
        var state = PersistedTimerState.fresh()
        guard account == .cached else {
            state.bootstrapUser = TestFixtures.user
            return state
        }
        let task = try #require(FocusTask(title: "Stop hook task"))
        state.cachedUser = TestFixtures.user
        state.knownTasks = [task]
        state.pendingTaskOperations = [TaskOperation(
            id: "task-operation-r55ap12-\(UUID().uuidString.lowercased())",
            taskId: task.id.uuidString.lowercased(),
            type: .upsert,
            title: task.title,
            occurredAt: TestFixtures.anchor,
            hlcWallMs: 1_000_001,
            hlcCounter: 0
        )]
        return state
    }

    var requestPaths: [String] {
        TestFixtures.recordedRequests(for: scenario).map(\.path)
    }

    var syncCount: Int {
        requestPaths.count { $0 == "/api/v1/sync" }
    }

    func cleanUp() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
    }
}

@Suite("R55-AP12 stop hook fence")
struct R55AP12StopHookFenceTests {
    // No request of a stopped model is expected, so the tests watch for one
    // over a window several times longer than the retry delay.
    private static let quietWindow: Duration = .milliseconds(350)

    @Test @MainActor
    func scheduledRetryDoesNotFireAfterTheHook() async throws {
        let fixture = try StopHookFixture(
            scenario: "sync-restart-checkpoints-r55ap12-retry",
            retryDelay: .milliseconds(80)
        )
        defer { fixture.cleanUp() }
        await fixture.model.restore()
        // The first sync fails with a lost connection and schedules a retry.
        #expect(fixture.syncCount == 1)
        await TestFixtures.invalidate(fixture.session, after: [fixture.model])
        try await Task.sleep(for: Self.quietWindow)
        withExtendedLifetime(fixture.model) {}
        #expect(fixture.syncCount == 1)
    }

    // A follow-up round or a caller's sync can already sit in the main-actor
    // queue when the hook starts; it runs after the hook returned.
    @Test @MainActor
    func syncQueuedBeforeTheHookSendsNothing() async throws {
        let fixture = try StopHookFixture(
            scenario: "auto-start-owner-expiry-r55ap12-queued",
            retryDelay: .seconds(3600)
        )
        defer { fixture.cleanUp() }
        await fixture.model.restore()
        let before = fixture.syncCount
        let queued = Task { await fixture.model.sync(force: true) }
        await TestFixtures.invalidate(fixture.session, after: [fixture.model])
        #expect(await queued.value == false)
        try await Task.sleep(for: Self.quietWindow)
        #expect(fixture.syncCount == before)
    }

    @Test @MainActor
    func syncAfterTheHookSendsNothing() async throws {
        let fixture = try StopHookFixture(
            scenario: "auto-start-owner-expiry-r55ap12-direct",
            retryDelay: .seconds(3600)
        )
        defer { fixture.cleanUp() }
        await fixture.model.restore()
        let before = fixture.syncCount
        await TestFixtures.invalidate(fixture.session, after: [fixture.model])
        #expect(await fixture.model.sync(force: true) == false)
        try await Task.sleep(for: Self.quietWindow)
        #expect(fixture.syncCount == before)
    }

    @Test @MainActor
    func restoreAfterTheHookDoesNotVerify() async throws {
        let fixture = try StopHookFixture(
            scenario: "auto-start-owner-expiry-r55ap12-restore",
            retryDelay: .seconds(3600)
        )
        defer { fixture.cleanUp() }
        await TestFixtures.invalidate(fixture.session, after: [fixture.model])
        await fixture.model.restore()
        try await Task.sleep(for: Self.quietWindow)
        #expect(fixture.requestPaths.isEmpty)
    }

    // The hook does not await a verification in flight. When its /me
    // response arrives after the hook, the verified account must not start
    // the bootstrap, a sync or the revision stream.
    @Test(.mainActorTimeBounded) @MainActor
    func verificationInFlightAtTheHookStartsNothing() async throws {
        let fixture = try StopHookFixture(
            scenario: "\(StubURLProtocol.heldVerificationPrefix)-bootstrap",
            account: .bootstrap,
            retryDelay: .seconds(3600)
        )
        defer { fixture.cleanUp() }
        let restore = Task { await fixture.model.restore() }
        #expect(await TestFixtures.waitForRequest(in: fixture.scenario, path: "/api/v1/me"))
        await fixture.model.stopCentralizedReplicationForTesting()
        TestFixtures.releaseScenario(fixture.scenario)
        await restore.value
        try await Task.sleep(for: Self.quietWindow)
        #expect(fixture.requestPaths == ["/api/v1/me"])
        await TestFixtures.invalidate(fixture.session, after: [fixture.model])
    }
}

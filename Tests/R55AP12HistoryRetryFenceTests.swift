import Foundation
import Testing
@testable import Pomodorough

// R55-AP12: the test stop hook also fences the history-resolution retry.
// That retry ends in a bootstrap submission or preflight, not in sync(), so
// it needs its own guards. As in R55AP12StopHookFenceTests, a request on the
// invalidated session crashes the test process, and the request counts fail
// the run when the session stays valid. The first two tests come from the
// verifier's probe (VerAP12BootstrapRetryProbeTests).
@MainActor
private struct HistoryRetryFixture {
    enum Account {
        // Local commands against remote history: restore asks for a choice.
        case unresolvedCommands
        // A queued task operation: restore goes straight to the preflight.
        case queuedTaskOperation
    }

    let scenario: String
    let suiteName = "PomodoroughTests.R55AP12HistoryRetry.\(UUID().uuidString)"
    let defaults: UserDefaults
    let session: URLSession
    let model: AppModel

    init(scenario: String, account: Account = .unresolvedCommands, retryDelay: Duration) throws {
        self.scenario = scenario
        defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.set(try JSONEncoder.api.encode(Self.state(for: account)), forKey: "timer-state-v2")
        session = TestFixtures.session(for: scenario)
        model = AppModel(
            api: APIClient(session: session, keychain: StaticTokenStore()),
            defaults: defaults,
            alarmScheduler: RecordingAlarmScheduler(),
            retryDelay: retryDelay
        )
    }

    private static func state(for account: Account) throws -> PersistedTimerState {
        var state = PersistedTimerState.fresh()
        state.bootstrapUser = TestFixtures.user
        guard account == .unresolvedCommands else {
            let task = try #require(FocusTask(title: "History retry task"))
            state.knownTasks = [task]
            state.pendingTaskOperations = [TaskOperation(
                id: "task-operation-r55ap12-\(UUID().uuidString.lowercased())",
                taskId: task.id.uuidString.lowercased(),
                type: .upsert,
                title: task.title,
                occurredAt: TestFixtures.anchor,
                hlcWallMs: 1_000_002,
                hlcCounter: 0
            )]
            return state
        }
        state.pendingCommands = [
            TestFixtures.command(.start, sequence: 1, elapsed: 0, timerID: "local-timer"),
            TestFixtures.command(.finish, sequence: 2, elapsed: 60_000, timerID: "local-timer")
        ]
        for command in state.pendingCommands {
            state.recordNeverSentCommand(id: command.id)
        }
        return state
    }

    func count(of path: String) -> Int {
        TestFixtures.recordedRequests(for: scenario).count { $0.path == path }
    }

    var resolveCount: Int { count(of: "/api/v1/bootstrap/resolve") }

    var pendingResolution: BootstrapResolveRequest? {
        get throws {
            let data = try #require(defaults.data(forKey: "timer-state-v2"))
            return try JSONDecoder.api.decode(PersistedTimerState.self, from: data).pendingBootstrapResolution
        }
    }

    // Restores, asks for a merge and confirms it. Under "bootstrap-network-retry"
    // the resolve fails with a lost connection and the resolution stays
    // retryable, with a retry scheduled.
    func confirmMerge() async {
        await model.restore()
        model.requestHistoryResolution(.merge)
        await model.confirmHistoryResolution()
    }

    func cleanUp() {
        defaults.removePersistentDomain(forName: suiteName)
    }
}

@Suite("R55-AP12 history retry fence")
struct R55AP12HistoryRetryFenceTests {
    // Several times the 60 ms retry delay; see R55AP12StopHookFenceTests.
    private static let quietWindow: Duration = .milliseconds(350)

    @Test(.exclusiveScenarios("bootstrap-network-retry")) @MainActor
    func controlRetryResubmitsWithoutTheHook() async throws {
        let fixture = try HistoryRetryFixture(scenario: "bootstrap-network-retry", retryDelay: .milliseconds(60))
        defer { fixture.cleanUp() }
        await fixture.confirmMerge()
        #expect(fixture.model.historyResolutionState == .retryable(.merge))
        #expect(fixture.resolveCount == 1)
        var resubmitted = false
        for _ in 0..<300 where !resubmitted {
            try await Task.sleep(for: .milliseconds(10))
            resubmitted = fixture.resolveCount >= 2
        }
        #expect(resubmitted)
        await TestFixtures.invalidate(fixture.session, after: [fixture.model])
    }

    @Test(.exclusiveScenarios("bootstrap-network-retry")) @MainActor
    func hookStopsTheHistoryRetry() async throws {
        let fixture = try HistoryRetryFixture(scenario: "bootstrap-network-retry", retryDelay: .milliseconds(60))
        defer { fixture.cleanUp() }
        await fixture.confirmMerge()
        #expect(fixture.model.historyResolutionState == .retryable(.merge))
        #expect(fixture.resolveCount == 1)
        await TestFixtures.invalidate(fixture.session, after: [fixture.model])
        try await Task.sleep(for: Self.quietWindow)
        withExtendedLifetime(fixture.model) {}
        #expect(fixture.resolveCount == 1)
    }

    // The retry button calls retryHistoryResolution() directly, so the
    // submission needs the flag even when no retry is scheduled.
    @Test(.exclusiveScenarios("bootstrap-network-retry")) @MainActor
    func submissionRetryAfterTheHookSendsNothing() async throws {
        let fixture = try HistoryRetryFixture(scenario: "bootstrap-network-retry", retryDelay: .seconds(3600))
        defer { fixture.cleanUp() }
        await fixture.confirmMerge()
        #expect(fixture.model.historyResolutionState == .retryable(.merge))
        await TestFixtures.invalidate(fixture.session, after: [fixture.model])
        await fixture.model.retryHistoryResolution()
        #expect(fixture.resolveCount == 1)
    }

    @Test(.exclusiveScenarios("bootstrap-preflight-offline")) @MainActor
    func preflightRetryAfterTheHookSendsNothing() async throws {
        let fixture = try HistoryRetryFixture(
            scenario: "bootstrap-preflight-offline",
            account: .queuedTaskOperation,
            retryDelay: .seconds(3600)
        )
        defer { fixture.cleanUp() }
        await fixture.model.restore()
        #expect(fixture.model.historyResolutionState == .retryable(nil))
        #expect(fixture.count(of: "/api/v1/bootstrap") == 1)
        await TestFixtures.invalidate(fixture.session, after: [fixture.model])
        await fixture.model.retryHistoryResolution()
        #expect(fixture.count(of: "/api/v1/bootstrap") == 1)
    }

    // A submission in flight at the hook is not awaited. Its response must
    // not be installed: quiesceCentralized() moves the mode generation, so
    // the ownership check after the request drops it.
    @Test(.mainActorTimeBounded) @MainActor
    func submissionInFlightAtTheHookInstallsNothing() async throws {
        let fixture = try HistoryRetryFixture(
            scenario: "\(StubURLProtocol.heldResolutionPrefix)-in-flight",
            retryDelay: .seconds(3600)
        )
        defer { fixture.cleanUp() }
        await fixture.model.restore()
        fixture.model.requestHistoryResolution(.merge)
        let confirm = Task { await fixture.model.confirmHistoryResolution() }
        #expect(await TestFixtures.waitForRequest(in: fixture.scenario, path: "/api/v1/bootstrap/resolve"))
        await fixture.model.stopCentralizedReplicationForTesting()
        TestFixtures.releaseScenario(fixture.scenario)
        await confirm.value
        try await Task.sleep(for: Self.quietWindow)
        #expect(try fixture.pendingResolution != nil)
        #expect(fixture.resolveCount == 1)
        #expect(fixture.count(of: "/api/v1/sync") == 0)
        await TestFixtures.invalidate(fixture.session, after: [fixture.model])
    }
}

import Foundation
import Testing
@testable import Pomodorough

/// Tasks and sessions that no queued operation covers never reach the server,
/// so an automatic bootstrap would replace them with an empty account.
@Suite("Bootstrap Local Content")
@MainActor
struct BootstrapLocalContentTests {
    @Test(.exclusiveScenarios("bootstrap-empty-uncovered-history"))
    func uncoveredTasksAndHistoryAskBeforeReplacingAnything() async throws {
        try await withModel("bootstrap-empty-uncovered-history", state: uncoveredState()) { model, defaults in
            #expect(model.historyResolutionState == .choosing)
            #expect(resolveRequests("bootstrap-empty-uncovered-history").isEmpty)
            #expect(model.tasks.map(\.title) == ["Room task"])
            #expect(model.history.map(\.id) == ["room-history"])
            let content = try #require(model.uncoveredLocalContent)
            #expect(content.tasks.map(\.title) == ["Room task"])
            #expect(content.holdsSessions)
            let saved = try persistedState(defaults)
            #expect(saved.tasks.map(\.title) == ["Room task"])
        }
    }

    @Test(.exclusiveScenarios("bootstrap-empty-uncovered-tasks"))
    func uncoveredTasksAloneAskBeforeReplacingAnything() async throws {
        var state = try uncoveredState()
        state.history = []
        try await withModel("bootstrap-empty-uncovered-tasks", state: state) { model, _ in
            #expect(model.historyResolutionState == .choosing)
            #expect(resolveRequests("bootstrap-empty-uncovered-tasks").isEmpty)
            #expect(model.tasks.map(\.title) == ["Room task"])
            #expect(model.uncoveredLocalContent?.holdsSessions == false)
        }
    }

    @Test(.exclusiveScenarios("bootstrap-empty-uncovered-merge"))
    func keepingBothUploadsUncoveredTasks() async throws {
        try await withModel("bootstrap-empty-uncovered-merge", state: uncoveredState()) { model, _ in
            model.requestHistoryResolution(.merge)
            await model.confirmHistoryResolution()

            let body = try submittedBody("bootstrap-empty-uncovered-merge")
            #expect(body["strategy"] as? String == "merge")
            #expect(uploadedTitles(body) == ["Room task"])
            #expect((body["durationOperations"] as? [Any])?.isEmpty == true)
            #expect(model.historyResolutionState == .none)
            #expect(model.tasks.map(\.title) == ["Room task"])
        }
    }

    @Test(.exclusiveScenarios("bootstrap-empty-uncovered-replace"))
    func usingThisDeviceUploadsUncoveredTasksAndSettings() async throws {
        var state = try uncoveredState()
        state.settings.setMinutes(40, for: .focus)
        state.autoStartBreaks = true
        state.selectedTaskID = state.tasks.first?.id
        try await withModel("bootstrap-empty-uncovered-replace", state: state) { model, _ in
            model.requestHistoryResolution(.replaceRemote)
            await model.confirmHistoryResolution()

            let body = try submittedBody("bootstrap-empty-uncovered-replace")
            #expect(body["strategy"] as? String == "replace_remote")
            #expect(uploadedTitles(body) == ["Room task"])
            let durations = try #require(body["durationOperations"] as? [[String: Any]])
            #expect(durations.map { $0["durationMs"] as? Int } == [40 * 60_000])
            let autoStart = try #require(body["autoStartOperations"] as? [[String: Any]])
            #expect(autoStart.map { $0["enabled"] as? Bool } == [true])
            #expect((body["selectedTaskOperations"] as? [Any])?.count == 1)
        }
    }

    @Test(.exclusiveScenarios("bootstrap-empty-uncovered-conflict"))
    func mergeAfterARejectedReplaceSendsOnlyWhatMergePromises() async throws {
        let scenario = "bootstrap-empty-uncovered-conflict"
        var state = try uncoveredState()
        state.settings.setMinutes(40, for: .focus)
        state.autoStartBreaks = true
        state.selectedTaskID = state.tasks.first?.id
        let queuedID = "duration-operation-\(UUID().uuidString.lowercased())"
        state.hlcWallMs = Int64(TestFixtures.anchor.timeIntervalSince1970 * 1_000)
        state.pendingDurationOperations = [DurationOperation(
            id: queuedID, phase: .shortBreak, durationMs: 7 * 60_000,
            occurredAt: TestFixtures.anchor, hlcWallMs: state.hlcWallMs, hlcCounter: 0
        )]
        #expect(state.hasValidPendingWireOperations)
        try await withModel(scenario, state: state) { model, defaults in
            model.requestHistoryResolution(.replaceRemote)
            await model.confirmHistoryResolution()

            #expect(model.historyResolutionState == .choosing)
            #expect(try resolveBody(scenario, at: 0)["strategy"] as? String == "replace_remote")
            let saved = try persistedState(defaults)
            #expect(saved.pendingBootstrapResolution == nil)
            #expect(saved.pendingTaskOperations.isEmpty)
            #expect(saved.pendingDurationOperations.map(\.id) == [queuedID])

            model.requestHistoryResolution(.merge)
            await model.confirmHistoryResolution()

            let merged = try resolveBody(scenario, at: 1)
            #expect(merged["strategy"] as? String == "merge")
            #expect(uploadedTitles(merged) == ["Room task"])
            let durations = try #require(merged["durationOperations"] as? [[String: Any]])
            #expect(durations.map { $0["id"] as? String } == [queuedID])
            #expect((merged["autoStartOperations"] as? [Any])?.isEmpty == true)
            #expect((merged["selectedTaskOperations"] as? [Any])?.isEmpty == true)
        }
    }

    @Test(.exclusiveScenarios("bootstrap-empty-uncovered-keep"))
    func usingTheAccountUploadsNothing() async throws {
        try await withModel("bootstrap-empty-uncovered-keep", state: uncoveredState()) { model, _ in
            model.requestHistoryResolution(.keepRemote)
            await model.confirmHistoryResolution()

            let body = try submittedBody("bootstrap-empty-uncovered-keep")
            #expect(body["strategy"] as? String == "keep_remote")
            #expect(uploadedTitles(body).isEmpty)
        }
    }

    @Test(.exclusiveScenarios("bootstrap-empty-uncovered-stay"))
    func stayingOnDeviceKeepsTasksAndHistory() async throws {
        try await withModel("bootstrap-empty-uncovered-stay", state: uncoveredState()) { model, defaults in
            await model.setReplicationMode(.offline)

            #expect(model.replicationMode == .offline)
            #expect(!model.isHistoryResolutionBlocking)
            #expect(!model.isWorkspaceMutationBlocked)
            #expect(model.tasks.map(\.title) == ["Room task"])
            #expect(model.history.map(\.id) == ["room-history"])
            #expect(resolveRequests("bootstrap-empty-uncovered-stay").isEmpty)
            let saved = try persistedState(defaults)
            #expect(saved.history.map(\.id) == ["room-history"])
        }
    }

    @Test func queuedContentIsCoveredAndDeletedTasksAreIgnored() throws {
        var state = try uncoveredState()
        let task = try #require(state.tasks.first)
        state.history = []
        state.pendingTaskOperations = [TaskOperation(
            id: "task-operation-covered", taskId: task.id.uuidString.lowercased(), type: .delete,
            title: nil, occurredAt: TestFixtures.anchor, hlcWallMs: 1, hlcCounter: 0
        )]
        #expect(state.uncoveredLocalContent == nil)

        state.pendingTaskOperations = []
        #expect(state.uncoveredLocalContent?.tasks == [task])
        #expect(PersistedTimerState.fresh().uncoveredLocalContent == nil)
    }

    @Test func mergeLeavesTasksTheAccountAlreadyHas() throws {
        var state = try uncoveredState()
        let known = state.tasks
        try state.stageUncoveredContent(for: .merge, accountTasks: known, at: TestFixtures.anchor)
        #expect(state.pendingTaskOperations.isEmpty)

        try state.stageUncoveredContent(for: .replaceRemote, accountTasks: known, at: TestFixtures.anchor)
        #expect(state.pendingTaskOperations.map(\.title) == ["Room task"])
    }

    private func uncoveredState() throws -> PersistedTimerState {
        var state = PersistedTimerState.fresh()
        state.bootstrapUser = TestFixtures.user
        state.tasks = [try #require(FocusTask(title: "Room task"))]
        state.history = [TestFixtures.history(
            id: "room-history", phase: .focus, status: "completed", durationMs: 1_500_000,
            elapsedMs: 1_500_000, date: TestFixtures.anchor
        )]
        return state
    }

    private func withModel(
        _ scenario: String, state: PersistedTimerState,
        _ check: @MainActor (AppModel, UserDefaults) async throws -> Void
    ) async throws {
        let suiteName = "PomodoroughTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(try JSONEncoder.api.encode(state), forKey: "timer-state-v2")
        let session = TestFixtures.session(for: scenario)
        defer { session.cancelRequestsKeepingSessionValid() }
        let model = AppModel(
            api: APIClient(session: session, keychain: StaticTokenStore()),
            defaults: defaults,
            alarmScheduler: RecordingAlarmScheduler()
        )
        await model.restore()
        try await check(model, defaults)
    }

    private func resolveRequests(_ scenario: String) -> [RecordedRequest] {
        TestFixtures.recordedRequests(for: scenario).filter { $0.path == "/api/v1/bootstrap/resolve" }
    }

    private func submittedBody(_ scenario: String) throws -> [String: Any] {
        try resolveBody(scenario, at: 0)
    }

    private func resolveBody(_ scenario: String, at index: Int) throws -> [String: Any] {
        let requests = resolveRequests(scenario)
        try #require(requests.indices.contains(index))
        let data = try #require(requests[index].body)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func uploadedTitles(_ body: [String: Any]) -> [String] {
        (body["taskOperations"] as? [[String: Any]] ?? []).compactMap { $0["title"] as? String }
    }

    private func persistedState(_ defaults: UserDefaults) throws -> PersistedTimerState {
        let data = try #require(defaults.data(forKey: "timer-state-v2"))
        return try JSONDecoder.api.decode(PersistedTimerState.self, from: data)
    }
}

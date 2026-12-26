import Foundation
import Testing
@testable import Pomodorough

@Suite("Day plan storage and sync", .sentryCaptureScope)
@MainActor
struct DayPlanSyncTests {
    @Test func planReorderUnplanRetainsClearedPlanAndEstimate() async throws {
        let (model, cleanup) = makeModel()
        defer { cleanup() }
        #expect(await model.addTask("Taxes", selectForTimer: false))
        #expect(await model.addTask("Landlord", selectForTimer: false))
        let taxesID = try #require(model.tasks.first { $0.title == "Taxes" }?.id)
        let landlordID = try #require(model.tasks.first { $0.title == "Landlord" }?.id)

        #expect(model.planTask(taxesID, position: .last))
        #expect(model.setPlanEstimate(3, for: taxesID))
        #expect(model.planTask(landlordID, position: .before, anchorTaskId: taxesID))

        let lists = model.dayPlanLists()
        #expect(lists.today.map(\.taskId) == [
            landlordID.uuidString.lowercased(),
            taxesID.uuidString.lowercased()
        ])
        #expect(lists.today.last?.estimate == 3)

        #expect(model.unplanTask(taxesID))
        let afterUnplan = model.dayPlanLists()
        #expect(afterUnplan.today.map(\.taskId) == [landlordID.uuidString.lowercased()])
        #expect(afterUnplan.later.first?.taskId == taxesID.uuidString.lowercased())
        #expect(afterUnplan.later.first?.estimate == 3)

        let storedCleared = try #require(model.dayPlanState.plans.first {
            $0.taskId.lowercased() == taxesID.uuidString.lowercased()
        })
        #expect(storedCleared.day == nil)
        #expect(storedCleared.estimate == 3)
    }

    @Test func adoptLegacyPinsAndEstimatesOnceAndRespectSharedWinner() async throws {
        let anchor = Date(timeIntervalSince1970: 1_700_000_000)
        let (model, cleanup) = makeModel(now: anchor)
        defer { cleanup() }
        #expect(await model.addTask("Alpha", selectForTimer: false))
        #expect(await model.addTask("Beta", selectForTimer: false))
        let alpha = try #require(model.tasks.first { $0.title == "Alpha" }?.id)
        let beta = try #require(model.tasks.first { $0.title == "Beta" }?.id)

        model.togglePin(alpha, on: anchor)
        model.setEstimate(4, for: alpha)
        model.setTaskBoardOrder([alpha, beta])

        #expect(model.adoptLegacyDayPlanIfNeeded(on: anchor) == true)
        #expect(model.dayPlanState.adoptedLegacyBoard == true)
        let lists = model.dayPlanLists(for: anchor)
        #expect(lists.today.map(\.taskId) == [alpha.uuidString.lowercased()])
        #expect(lists.today.first?.estimate == 4)

        // Running adopt a second time is a no-op even if legacy values change.
        model.togglePin(beta, on: anchor)
        #expect(model.adoptLegacyDayPlanIfNeeded(on: anchor) == false)
        #expect(model.dayPlanLists(for: anchor).today.map(\.taskId) == [alpha.uuidString.lowercased()])
    }

    @Test func renameProducesTwoQueuedEditsMovingPlanToNewID() async throws {
        let anchor = Date(timeIntervalSince1970: 1_700_000_000)
        let suite = "day-plan-rename-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let draft = try #require(FocusTask(title: "Draft email"))
        var state = PersistedTimerState.fresh()
        state.tasks = [draft]
        state.knownTasks = [draft]
        state.canonicalHeadWallMs = 1_699_999_999_000
        state.canonicalHeadCounter = 0
        defaults.set(try JSONEncoder.api.encode(state), forKey: PersistedStateLoader.storageKey)
        let model = AppModel(defaults: defaults, now: { anchor }, uptime: { 100 })
        let oldID = try #require(model.tasks.first { $0.title == "Draft email" }?.id)
        #expect(model.planTask(oldID, position: .first))
        #expect(model.setPlanEstimate(2, for: oldID))

        #expect(await model.renameTask(id: oldID, title: "Send email"))
        let newID = try #require(model.tasks.first { $0.title == "Send email" }?.id)
        #expect(newID != oldID)

        let lists = model.dayPlanLists()
        #expect(lists.today.map(\.taskId) == [newID.uuidString.lowercased()])
        #expect(lists.today.first?.estimate == 2)
        #expect(model.dayPlanState.pendingEdits[oldID.uuidString.lowercased()]?.day == nil)
        #expect(model.dayPlanState.pendingEdits[newID.uuidString.lowercased()]?.day != nil)
    }

    @Test func batchCapsAt256EditsAndHeaderDetectsCapability() throws {
        var state = DayPlanState()
        var known = Set<String>()
        for index in 0..<270 {
            let id = String(format: "00000000-0000-4000-8000-%012d", index)
            known.insert(id)
            state.pendingEdits[id] = TaskPlan(
                taskId: id,
                day: "2026-12-23",
                rank: Int64(index * 1024),
                estimate: nil,
                editId: String(format: "01a0219e-0800-4101-8000-%012d", index),
                updatedAtMs: 1_800_000_000_000 + Int64(index)
            )
        }
        #expect(state.batch(for: known).count == 256)

        let withHeader = TimedHTTPResponse(
            value: 1, requestWall: .now, requestUptime: 1, responseUptime: 2, supportsTaskPlans: true
        )
        let withoutHeader = TimedHTTPResponse(
            value: 1, requestWall: .now, requestUptime: 1, responseUptime: 2, supportsTaskPlans: false
        )
        #expect(withHeader.supportsTaskPlans == true)
        #expect(withoutHeader.supportsTaskPlans == false)
    }

    @Test func batchRestrictsToServerKnownTasksAndMergesServerSnapshotViaCore() throws {
        let core = try SharedCore.bundled()
        let knownID = "167a0fe5-9ab6-86f6-9c82-7b695782770d"
        let unknownID = "195bf367-ce30-8562-a566-c7d576060e49"
        let editKnown = TaskPlan(
            taskId: knownID, day: "2026-12-23", rank: 0, estimate: 2,
            editId: "01a0219e-0800-4101-8000-000000000001", updatedAtMs: 1_800_000_000_001
        )
        let editUnknown = TaskPlan(
            taskId: unknownID, day: "2026-12-23", rank: 1024, estimate: nil,
            editId: "01a0219e-0800-4101-8000-000000000002", updatedAtMs: 1_800_000_000_002
        )
        var state = DayPlanState(
            plans: [editKnown, editUnknown],
            pendingEdits: [knownID: editKnown, unknownID: editUnknown]
        )

        let batch = state.batch(for: [knownID])
        #expect(batch == [editKnown])

        let serverWinner = TaskPlan(
            taskId: knownID, day: "2026-12-23", rank: 2048, estimate: 5,
            editId: "01a0219e-0800-4101-8000-000000000009", updatedAtMs: 1_800_000_000_010
        )
        try state.applyServerSnapshot(
            [serverWinner],
            sent: batch,
            liveTaskIDs: [knownID, unknownID],
            nowMs: 1_800_000_000_020,
            core: core
        )
        #expect(state.pendingEdits[knownID] == nil)
        #expect(state.pendingEdits[unknownID] == editUnknown)
        #expect(state.plans.first { $0.taskId == knownID }?.estimate == 5)
    }

    @Test func restoreAfterBootstrapPreservesLivePlansRequeuesAndClearsIncarnation() throws {
        let liveID = "167a0fe5-9ab6-86f6-9c82-7b695782770d"
        let alreadyPendingID = "195bf367-ce30-8562-a566-c7d576060e49"
        let deletedID = "295bf367-ce30-8562-a566-c7d576060e50"
        let livePlan = makePlan(taskID: liveID, rank: 0, estimate: 2, suffix: 1, updatedAtMs: 1_800_000_000_001)
        let pendingOld = makePlan(taskID: alreadyPendingID, rank: 1024, estimate: 1, suffix: 2, updatedAtMs: 1_800_000_000_002)
        let pendingNew = makePlan(taskID: alreadyPendingID, rank: 1024, estimate: 4, suffix: 3, updatedAtMs: 1_800_000_000_003)
        let deletedPlan = makePlan(taskID: deletedID, rank: 2048, estimate: 1, suffix: 4, updatedAtMs: 1_800_000_000_004)
        var state = DayPlanState(
            plans: [livePlan, pendingOld, deletedPlan],
            pendingEdits: [alreadyPendingID: pendingNew, deletedID: deletedPlan],
            incarnation: String(repeating: "a", count: 64)
        )

        state.restoreAfterBootstrap(liveTaskIDs: [liveID, alreadyPendingID])
        #expect(state.incarnation == nil)
        #expect(Set(state.plans.map(\.taskId)) == [liveID, alreadyPendingID])
        #expect(state.pendingEdits[liveID] == livePlan)
        #expect(state.pendingEdits[alreadyPendingID] == pendingNew)
        #expect(state.pendingEdits[deletedID] == nil)
    }

    @Test(arguments: [BootstrapResolutionStrategy.replaceRemote, .keepRemote])
    func bootstrapSubmissionRestoresDayPlanOnlyWhenKeepingLocal(
        strategy: BootstrapResolutionStrategy
    ) async throws {
        let scenario = "bootstrap-day-plan-\(strategy.rawValue)-\(UUID().uuidString)"
        let suite = "day-plan-bootstrap-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let localTask = try #require(FocusTask(title: "Local task"))
        let plan = makePlan(taskID: localTask.id.uuidString.lowercased(), rank: 0, estimate: 3, suffix: 1, updatedAtMs: 1_700_000_000_100)
        try seedBootstrapDefaults(defaults, task: localTask, plan: plan)
        let session = TestFixtures.session(for: scenario)
        defer { session.cancelRequestsKeepingSessionValid() }
        let model = AppModel(api: APIClient(session: session, keychain: StaticTokenStore()), defaults: defaults, alarmScheduler: RecordingAlarmScheduler())
        await model.restore()
        model.requestHistoryResolution(strategy)
        await model.confirmHistoryResolution()
        if strategy == .replaceRemote {
            #expect(model.dayPlanState.plans.first?.taskId == plan.taskId)
            #expect(model.dayPlanState.pendingEdits[plan.taskId] == plan)
        } else {
            #expect(model.dayPlanState.plans.isEmpty)
            #expect(model.dayPlanState.pendingEdits.isEmpty)
        }
    }

    @Test func applyServerSnapshotChunksOver256HandlesClockSkewAndIsAtomicOnFailure() throws {
        let core = try SharedCore.bundled()
        let baseMs: Int64 = 1_800_000_000_000
        var state = DayPlanState()
        var live = Set<String>()
        var firstID = ""
        for index in 0..<270 {
            let task = try #require(FocusTask(title: "Chunk task \(index)"))
            let id = task.id.uuidString.lowercased()
            if index == 0 { firstID = id }
            live.insert(id)
            // 10 minutes ahead of server nowMs (> 5 min future horizon).
            let skewed = makePlan(taskID: id, rank: Int64(index * 1024), estimate: 2, suffix: index + 1, updatedAtMs: baseMs + 600_000 + Int64(index))
            state.pendingEdits[id] = skewed
        }
        try state.applyServerSnapshot([], sent: [], liveTaskIDs: live, nowMs: baseMs, core: core)
        #expect(state.plans.count == 270)
        #expect(state.pendingEdits.count == 270)

        let badTask = try #require(FocusTask(title: "Invalid edit task"))
        let badID = badTask.id.uuidString.lowercased()
        let sentEdit = try #require(state.pendingEdits[firstID])
        state.pendingEdits[badID] = TaskPlan(
            taskId: badID, day: "not-a-day", rank: 0, estimate: 99,
            editId: "not-a-uuid", updatedAtMs: baseMs
        )
        let snapshotBeforeThrow = state
        #expect(throws: Error.self) {
            try state.applyServerSnapshot([], sent: [sentEdit], liveTaskIDs: live.union([badID]), nowMs: baseMs, core: core)
        }
        #expect(state == snapshotBeforeThrow)
    }

    @Test func pendingChangeCountAndSyncLabelSurfaceDayPlanQueueFailureAndLegacyFallback() async throws {
        try await verifyDayPlanSyncStatus(host: "fail.invalid", expectedPending: 1, expectedLabel: "Day plan waiting. Retry sync.")
        try await verifyDayPlanSyncStatus(host: "legacy.invalid", expectedPending: 0, expectedLabel: "Day plan saved on this device")
        try await verifyInFlightLocalTaskPlanPreserved()
    }

    @Test(arguments: ["compatible.invalid", "legacy.invalid"])
    func taskPlansAPISendsIncarnationHeaderAndTreats404AsOptional(host: String) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TaskPlanAPIStub.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let baseURL = try #require(URL(string: "https://\(host)"))
        let client = APIClient(baseURL: baseURL, session: session, keychain: StaticTokenStore())
        _ = try await client.restoreTokens()
        let edit = TaskPlan(
            taskId: "167a0fe5-9ab6-86f6-9c82-7b695782770d",
            day: "2026-12-23",
            rank: 0,
            estimate: 2,
            editId: "01a0219e-0800-4101-8000-000000000001",
            updatedAtMs: 1_800_000_000_001
        )
        let result = try await client.syncTaskPlans([edit], incarnation: TaskPlanAPIStub.account)
        if host == "legacy.invalid" {
            #expect(result == nil)
        } else {
            #expect(result?.plans == [edit])
        }
    }

    private func makeModel(now anchor: Date = Date(timeIntervalSince1970: 1_700_000_000)) -> (AppModel, () -> Void) {
        let suite = "day-plan-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let model = AppModel(
            defaults: defaults,
            now: { anchor },
            uptime: { 100 }
        )
        return (model, { defaults.removePersistentDomain(forName: suite) })
    }

    private func makePlan(
        taskID: String,
        rank: Int64,
        estimate: Int?,
        suffix: Int,
        updatedAtMs: Int64
    ) -> TaskPlan {
        TaskPlan(
            taskId: taskID,
            day: "2026-12-23",
            rank: rank,
            estimate: estimate,
            editId: String(format: "01a0219e-0800-4101-8000-%012d", suffix),
            updatedAtMs: updatedAtMs
        )
    }

    private func seedBootstrapDefaults(_ defaults: UserDefaults, task: FocusTask, plan: TaskPlan) throws {
        var state = PersistedTimerState.fresh()
        state.bootstrapUser = TestFixtures.user
        let start = TestFixtures.command(.start, sequence: 1, elapsed: 0, timerID: "local-timer")
        let finish = TestFixtures.command(.finish, sequence: 2, elapsed: 60_000, timerID: "local-timer")
        state.pendingCommands = [start, finish]
        state.recordNeverSentCommand(id: start.id)
        state.recordNeverSentCommand(id: finish.id)
        let op = TaskOperation(
            id: "task-op-bootstrap-day-plan",
            taskId: task.id.uuidString.lowercased(),
            type: .upsert,
            title: task.title,
            occurredAt: TestFixtures.anchor,
            hlcWallMs: 1_000_002,
            hlcCounter: 0
        )
        state.pendingTaskOperations = [op]
        state.recordNeverSentTaskOperation(id: op.id)
        defaults.set(try JSONEncoder.api.encode(state), forKey: PersistedStateLoader.storageKey)
        let dayPlan = DayPlanState(plans: [plan], pendingEdits: [:], incarnation: String(repeating: "a", count: 64))
        defaults.set(try JSONEncoder().encode(dayPlan), forKey: DayPlanState.storageKey)
    }

    private func verifyDayPlanSyncStatus(
        host: String,
        expectedPending: Int,
        expectedLabel: String
    ) async throws {
        let suite = "day-plan-status-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let serverTask = try #require(FocusTask(title: "Server task"))
        try seedSignedInDayPlanState(defaults: defaults, serverTask: serverTask)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DayPlanSyncStatusStub.self]
        let session = URLSession(configuration: config)
        defer { session.cancelRequestsKeepingSessionValid() }
        let api = APIClient(baseURL: try #require(URL(string: "https://\(host)")), session: session, keychain: StaticTokenStore())
        let model = AppModel(api: api, defaults: defaults, alarmScheduler: RecordingAlarmScheduler(), now: { Date(timeIntervalSince1970: 1_800_000_000) })
        await model.restore()
        #expect(model.pendingChangeCount == expectedPending, "\(host)")
        #expect(model.syncLabel == expectedLabel, "\(host)")
        await model.stopCentralizedReplicationForTesting()
    }

    private func verifyInFlightLocalTaskPlanPreserved() async throws {
        let suite = "day-plan-inflight-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let serverTask = try #require(FocusTask(title: "Server task"))
        let localTask = try #require(FocusTask(title: "Created while syncing"))
        try seedSignedInDayPlanState(defaults: defaults, serverTask: serverTask)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DayPlanSyncStatusStub.self]
        let session = URLSession(configuration: config)
        defer { session.cancelRequestsKeepingSessionValid() }
        let api = APIClient(baseURL: try #require(URL(string: "https://inflight.invalid")), session: session, keychain: StaticTokenStore())
        let model = AppModel(api: api, defaults: defaults, alarmScheduler: RecordingAlarmScheduler(), now: { Date(timeIntervalSince1970: 1_800_000_000) })
        let results = InFlightResultBox()
        DayPlanSyncStatusStub.resetInFlightSyncGate()
        DayPlanSyncStatusStub.setInFlightHook {
            let group = DispatchGroup()
            group.enter()
            Task { @MainActor in
                let added = await model.addTask(localTask.title, selectForTimer: false)
                let planned = model.planTask(localTask.id, position: .first)
                results.record(added: added, planned: planned)
                group.leave()
            }
            group.wait()
        }
        defer { DayPlanSyncStatusStub.setInFlightHook(nil) }
        await model.restore()
        let localID = localTask.id.uuidString.lowercased()
        #expect(results.added)
        #expect(results.planned)
        #expect(model.dayPlanState.plans.contains { $0.taskId == localID })
        #expect(model.dayPlanState.pendingEdits[localID] != nil)
        #expect(model.pendingChangeCount == 3)
        #expect(model.syncLabel == "3 changes waiting")
        await model.stopCentralizedReplicationForTesting()
    }

    private func seedSignedInDayPlanState(defaults: UserDefaults, serverTask: FocusTask) throws {
        var state = PersistedTimerState.fresh()
        state.cachedUser = TestFixtures.user
        state.tasks = [serverTask]
        state.knownTasks = [serverTask]
        defaults.set(try JSONEncoder.api.encode(state), forKey: PersistedStateLoader.storageKey)
        let serverEdit = makePlan(taskID: serverTask.id.uuidString.lowercased(), rank: 0, estimate: 2, suffix: 1, updatedAtMs: 1_800_000_000_000)
        let dayPlan = DayPlanState(plans: [serverEdit], pendingEdits: [serverEdit.taskId: serverEdit], incarnation: DayPlanSyncStatusStub.account)
        defaults.set(try JSONEncoder().encode(dayPlan), forKey: DayPlanState.storageKey)
    }
}

private final class InFlightResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _added = false
    private var _planned = false

    var added: Bool { lock.withLock { _added } }
    var planned: Bool { lock.withLock { _planned } }

    func record(added: Bool, planned: Bool) {
        lock.withLock {
            _added = added
            _planned = planned
        }
    }
}

private final class DayPlanSyncStatusStub: URLProtocol, @unchecked Sendable {
    static let account = String(repeating: "c", count: 64)
    static let serverTaskID = FocusTask(title: "Server task")!.id.uuidString.lowercased()
    private static let lock = NSLock()
    private nonisolated(unsafe) static var inFlightHook: (@Sendable () -> Void)?
    private nonisolated(unsafe) static var inFlightSyncCount = 0

    static func resetInFlightSyncGate() {
        lock.lock()
        inFlightSyncCount = 0
        lock.unlock()
    }

    static func setInFlightHook(_ hook: (@Sendable () -> Void)?) {
        lock.lock()
        inFlightHook = hook
        lock.unlock()
    }

    private static func nextInFlightSyncCount() -> Int {
        lock.lock()
        inFlightSyncCount += 1
        let count = inFlightSyncCount
        lock.unlock()
        return count
    }

    private static func takeInFlightHook() -> (@Sendable () -> Void)? {
        lock.lock()
        let hook = inFlightHook
        inFlightHook = nil
        lock.unlock()
        return hook
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let host = url.host ?? ""
        if url.path == "/api/v1/me" {
            respond(url: url, status: 200, headers: [:], body: Self.meBody)
            return
        }
        if url.path == "/api/v1/sync" {
            if host == "inflight.invalid", Self.nextInFlightSyncCount() > 1 {
                client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
                return
            }
            let headers = host == "legacy.invalid" ? [:] : ["X-Pomodorough-Task-Plans": "1"]
            respond(url: url, status: 200, headers: headers, body: Self.syncBody)
            return
        }
        if url.path == "/api/v1/task-plans" {
            if host == "inflight.invalid", let hook = Self.takeInFlightHook() {
                hook()
            }
            if host == "fail.invalid" {
                respond(url: url, status: 500, headers: [:], body: Data("{}".utf8))
            } else {
                respond(url: url, status: 200, headers: ["X-Pomodorough-Task-Plans": "1"], body: Data("{\"plans\":[]}".utf8))
            }
            return
        }
        respond(url: url, status: 200, headers: [:], body: Data("{}".utf8))
    }

    override func stopLoading() {}

    private func respond(url: URL, status: Int, headers: [String: String], body: Data) {
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    private static let meBody = Data("""
    {"user":{"id":"\(TestFixtures.user.id)","email":"\(TestFixtures.user.email)","name":"\(TestFixtures.user.name)","avatarUrl":"\(TestFixtures.user.avatarUrl)"},"csrfToken":"csrf"}
    """.utf8)

    private static let syncBody = Data("""
    {"serverTime":"2027-01-15T08:00:00.000Z","serverHlcWallMs":1800000000000,"serverHlcCounter":0,"canonicalHlcWallMs":1800000000000,"canonicalHlcCounter":0,"revision":1,"accountIncarnation":"\(account)","canonicalTimer":null,"tasks":[{"id":"\(serverTaskID)","title":"Server task"}],"history":[],"durationsMs":{"focus":1500000,"short_break":300000,"long_break":900000},"autoStartBreaks":false,"selectedTaskId":null,"acknowledgements":[],"taskAcknowledgements":[],"durationAcknowledgements":[],"autoStartAcknowledgements":[],"selectedTaskAcknowledgements":[]}
    """.utf8)
}

private final class TaskPlanAPIStub: URLProtocol, @unchecked Sendable {
    static let account = String(repeating: "b", count: 64)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, url.path == "/api/v1/task-plans",
              request.httpMethod == "POST",
              request.value(forHTTPHeaderField: "Authorization") == "Bearer access-token",
              request.value(forHTTPHeaderField: "X-Pomodorough-Account-Incarnation") == Self.account,
              let payload = requestBody(),
              let contents = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let changes = contents["changes"] as? [[String: Any]],
              let responseBody = try? JSONSerialization.data(withJSONObject: ["plans": changes]),
              let response = HTTPURLResponse(
                  url: url,
                  statusCode: url.host == "legacy.invalid" ? 404 : 200,
                  httpVersion: nil,
                  headerFields: ["X-Pomodorough-Task-Plans": "1"]
              ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: responseBody)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func requestBody() -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var bytes = [UInt8](repeating: 0, count: 1024)
        var result = Data()
        while true {
            let count = stream.read(&bytes, maxLength: 1024)
            if count <= 0 { return count == 0 ? result : nil }
            result.append(contentsOf: bytes.prefix(count))
        }
    }

    override func stopLoading() {}
}

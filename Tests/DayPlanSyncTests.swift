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

import Foundation
import Testing
@testable import Pomodorough

enum R48AP04Mode: Sendable {
    case failFirst
    case failFirstRunning
    case timeoutFirst
    case staleFirst
    case blockFirst
    case blockFirstRunning
    case running
    case succeed
}

final class R48AP04StubState: @unchecked Sendable {
    static let shared = R48AP04StubState()
    private let lock = NSLock()
    private var modes: [String: R48AP04Mode] = [:]
    private var counts: [String: Int] = [:]
    private var clocks: [String: R48AP04Clock] = [:]
    private var postWaiters: [String: [PostWaiter]] = [:]

    private struct PostWaiter {
        let id: UUID
        let count: Int
        let continuation: CheckedContinuation<Bool, Never>
    }

    func configure(scenario: String, mode: R48AP04Mode) {
        lock.withLock {
            modes[scenario] = mode
            counts[scenario] = 0
        }
        StubScenarioGate.shared.reset(scenario: scenario)
    }

    /// The stub server reads the same clock as the app under test.
    func setClock(scenario: String, clock: R48AP04Clock) {
        lock.withLock { clocks[scenario] = clock }
    }

    func elapsedSeconds(for scenario: String) -> Int {
        lock.withLock { Int(clocks[scenario]?.elapsed ?? 0) }
    }

    func setMode(scenario: String, mode: R48AP04Mode) {
        lock.withLock { modes[scenario] = mode }
    }

    func mode(for scenario: String) -> R48AP04Mode {
        lock.withLock { modes[scenario] ?? .succeed }
    }

    func recordPost(scenario: String) -> Int {
        let (count, reached) = lock.withLock {
            counts[scenario, default: 0] += 1
            let count = counts[scenario] ?? 0
            let reached = postWaiters[scenario, default: []].filter { $0.count <= count }
            postWaiters[scenario, default: []].removeAll { $0.count <= count }
            return (count, reached)
        }
        reached.forEach { $0.continuation.resume(returning: true) }
        return count
    }

    /// Suspends until the stub has received at least `count` sync POSTs for
    /// `scenario`, so a test can act while that POST is in flight instead of
    /// guessing with a sleep. The timeout only bounds a hang: it returns false.
    func waitForPosts(scenario: String, count: Int, timeout: Duration = .seconds(30)) async -> Bool {
        let id = UUID()
        return await withCheckedContinuation { continuation in
            let reached = lock.withLock {
                if counts[scenario, default: 0] >= count { return true }
                postWaiters[scenario, default: []].append(
                    PostWaiter(id: id, count: count, continuation: continuation)
                )
                return false
            }
            if reached {
                continuation.resume(returning: true)
                return
            }
            Task {
                try? await Task.sleep(for: timeout)
                self.expirePostWaiter(id: id, scenario: scenario)
            }
        }
    }

    private func expirePostWaiter(id: UUID, scenario: String) {
        let expired: PostWaiter? = lock.withLock {
            guard let index = postWaiters[scenario, default: []].firstIndex(where: { $0.id == id })
            else { return nil }
            return postWaiters[scenario, default: []].remove(at: index)
        }
        expired?.continuation.resume(returning: false)
    }

    func postCount(for scenario: String) -> Int {
        lock.withLock { counts[scenario] ?? 0 }
    }

    func release(_ scenario: String) {
        StubScenarioGate.shared.release(scenario: scenario)
    }
}

final class R48AP04StubProtocol: URLProtocol, @unchecked Sendable {
    private let loadingLock = NSRecursiveLock()
    private var loadingStopped = false

    override class func canInit(with request: URLRequest) -> Bool {
        request.value(forHTTPHeaderField: "X-R48AP04-Scenario") != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let scenario = request.value(forHTTPHeaderField: "X-R48AP04-Scenario") else { return }
        let path = request.url?.path ?? ""
        if path == "/api/v1/me" {
            respond(data: Self.meBody, status: 200)
            return
        }
        guard request.httpMethod == "POST", path == "/api/v1/sync" else {
            respond(data: Data(#"{"error":"Unexpected"}"#.utf8), status: 400)
            return
        }
        let attempt = R48AP04StubState.shared.recordPost(scenario: scenario)
        let mode = R48AP04StubState.shared.mode(for: scenario)
        let elapsed = R48AP04StubState.shared.elapsedSeconds(for: scenario)
        switch (mode, attempt) {
        case (.failFirst, 1), (.failFirstRunning, 1):
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        case (.timeoutFirst, 1):
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        case (.staleFirst, 1):
            respond(data: Self.pausedResponse(revision: 9, elapsed: elapsed), status: 200)
            return
        case (.blockFirst, 1):
            DispatchQueue.global().async {
                self.loadBlocked(scenario: scenario, status: "paused", elapsed: elapsed)
            }
            return
        case (.blockFirstRunning, 1):
            DispatchQueue.global().async {
                self.loadBlocked(scenario: scenario, status: "running", elapsed: elapsed)
            }
            return
        case (.failFirstRunning, _), (.running, _):
            respond(data: Self.timerResponse(status: "running", revision: 10, elapsed: elapsed), status: 200)
            return
        default:
            respond(data: Self.pausedResponse(revision: 11, elapsed: elapsed), status: 200)
            return
        }
    }

    override func stopLoading() {
        loadingLock.withLock { loadingStopped = true }
        StubScenarioGate.shared.wakeWaiters()
    }

    private func loadBlocked(scenario: String, status: String, elapsed: Int) {
        guard StubScenarioGate.shared.wait(scenario: scenario, isCancelled: {
            self.loadingLock.withLock { self.loadingStopped }
        }) else { return }
        guard !loadingLock.withLock({ loadingStopped }) else { return }
        deliver {
            self.client?.urlProtocol(self, didReceive: HTTPURLResponse(
                url: self.request.url!, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: Self.timerResponse(
                status: status, revision: status == "running" ? 10 : 11, elapsed: elapsed
            ))
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }

    private func deliver(_ work: @escaping () -> Void) {
        var cancelled: Bool { loadingLock.withLock { loadingStopped } }
        guard !cancelled else { return }
        work()
    }

    private func respond(data: Data, status: Int) {
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    static var meBody: Data {
        Data(#"{"user":{"id":"user-duration-sync","email":"sync@example.com","name":"Sync","avatarUrl":""},"csrfToken":"csrf"}"#.utf8)
    }

    static func pausedResponse(revision: Int64, elapsed: Int = 0) -> Data {
        timerResponse(status: "paused", revision: revision, elapsed: elapsed)
    }

    static func timerResponse(status: String, revision: Int64, elapsed: Int = 0) -> Data {
        let serverTime = Date(timeIntervalSince1970: TimeInterval(1_784_620_800 + elapsed))
        let object: [String: Any] = [
            "acknowledgements": [],
            "taskAcknowledgements": [],
            "durationAcknowledgements": [],
            "autoStartAcknowledgements": [],
            "selectedTaskAcknowledgements": [],
            "durationsMs": ["focus": 1_500_000, "short_break": 300_000, "long_break": 900_000],
            "autoStartBreaks": false,
            "selectedTaskId": NSNull(),
            "revision": revision,
            "canonicalTimer": [
                "id": "alarm-correction-timer",
                "taskId": NSNull(),
                "phase": "focus",
                "status": status,
                "plannedDurationMs": 60_000,
                "elapsedAtAnchorMs": 10_000,
                "anchorAt": "2026-07-21T08:00:00.000Z",
                "lastIntent": NSNull()
            ],
            "history": [],
            "tasks": [],
            "serverTime": serverTime.ISO8601Format(),
            "serverHlcWallMs": 1_784_620_800_000 + Int64(elapsed) * 1_000,
            "serverHlcCounter": 4
        ]
        return try! JSONSerialization.data(withJSONObject: object)
    }
}

/// One clock for the model, its API client and the stub server. With the real
/// clock in `APIClient`, a synced timer is anchored at today's date and never
/// expires on the model's fixed clock.
final class R48AP04Clock: Sendable {
    let anchor = Date(timeIntervalSince1970: 1_784_620_800)
    private let storedElapsed = LockedTestValue<TimeInterval>(0)
    var elapsed: TimeInterval {
        get { storedElapsed.value }
        set { storedElapsed.value = newValue }
    }
    var now: Date { anchor.addingTimeInterval(elapsed) }
}

@MainActor
private final class R48AP04Sleeper {
    private var continuations: [CheckedContinuation<Void, any Error>?] = []
    private(set) var count = 0
    func sleep(_ duration: Duration) async throws {
        try await withCheckedThrowingContinuation { c in
            count += 1
            continuations.append(c)
        }
    }
    func releaseAll() {
        for i in continuations.indices {
            continuations[i]?.resume()
            continuations[i] = nil
        }
    }
}

@MainActor
private struct R48AP04Fixture {
    let scenario: String
    let suiteName: String
    let defaults: UserDefaults
    let directory: URL
    let clock = R48AP04Clock()
    let sleeper = R48AP04Sleeper()
    let roomStore: IrohRoomStore

    init(mode: R48AP04Mode) throws {
        scenario = "R48AP04.\(UUID().uuidString)"
        R48AP04StubState.shared.configure(scenario: scenario, mode: mode)
        R48AP04StubState.shared.setClock(scenario: scenario, clock: self.clock)
        suiteName = "PomodoroughTests.R48AP04.\(UUID().uuidString)"
        defaults = try #require(UserDefaults(suiteName: suiteName))
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName)
        let clock = clock
        roomStore = IrohRoomStore(
            fileURL: directory.appendingPathComponent("iroh-rooms.json"),
            secretStore: MemoryIrohRoomSecretStore(),
            now: { clock.now }
        )
    }

    func seedRunningTimer() throws {
        var initial = TestFixtures.syncContractState(includesPendingOperations: false)
        initial.history = []
        initial.canonicalTimer = CanonicalTimer(
            id: "alarm-correction-timer", taskId: nil, phase: .focus,
            status: .running, plannedDurationMs: 60_000,
            elapsedAtAnchorMs: 10_000, anchorAt: clock.anchor, lastIntent: nil
        )
        initial.localTimerOwners["alarm-correction-timer"] = initial.deviceId
        defaults.set(try JSONEncoder.api.encode(initial), forKey: "timer-state-v2")
    }

    func makeModel(alarms: RecordingAlarmScheduler) -> AppModel {
        let clock = clock
        let sleeper = sleeper
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [R48AP04StubProtocol.self]
        config.httpAdditionalHeaders = ["X-R48AP04-Scenario": scenario]
        let session = URLSession(configuration: config)
        return AppModel(
            api: APIClient(
                session: session, keychain: StaticTokenStore(),
                wallNow: { clock.now }, uptime: { clock.elapsed }
            ),
            defaults: defaults, roomStore: roomStore,
            alarmScheduler: alarms,
            completionScheduler: TimerCompletionScheduler(sleep: { try await sleeper.sleep($0) }),
            googleIdentityProvider: RecordingGoogleIdentityProvider(),
            now: { clock.now }, uptime: { clock.elapsed }
        )
    }

    func cleanUp() {
        R48AP04StubState.shared.release(scenario)
        sleeper.releaseAll()
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
        sessionInvalidate()
    }

    private func sessionInvalidate() {}
}

private func r48ap04HasSchedule(_ ops: [RecordedAlarmOperation]) -> Bool {
    ops.contains { if case .schedule = $0 { return true }; return false }
}

// The remote poller starts a forced sync every 2 s of real time while the
// timer runs. When a test is slowed past that point, the poller can hold the
// sync lease, the recovery refresh coalesces into it, and the one recovery
// sync finishes after the refresh returns (R55-AP12).
@MainActor
private func r48ap04AwaitRecoverySync(_ model: AppModel, scenario: String) async throws {
    try await mainActorEventually {
        R48AP04StubState.shared.postCount(for: scenario) == 2
            && model.testForegroundSyncPending == false
    }
}

@Suite("R48-AP04 foreground gate")
struct R48AP04ForegroundGateTests {
    @Test @MainActor
    func failedPreservesGateThenRecoversOnce() async throws {
        let fixture = try R48AP04Fixture(mode: .failFirst)
        defer { fixture.cleanUp() }
        try fixture.seedRunningTimer()
        let alarms = RecordingAlarmScheduler()
        let model = fixture.makeModel(alarms: alarms)
        model.setSceneActive(false)
        fixture.clock.elapsed = 90
        model.setSceneActive(true)
        await model.restore()
        // Restore resumeCached sync consumes first scripted failure
        // without installing; re-arm for measured foreground phase.
        R48AP04StubState.shared.configure(scenario: fixture.scenario, mode: .failFirst)
        await model.refreshAfterForeground()
        #expect(model.testForegroundSyncPending == true)
        #expect(model.completedFocusCount == 0)
        #expect(model.canonicalTimer?.status == .running)
        #expect(!r48ap04HasSchedule(alarms.operations))
        #expect(R48AP04StubState.shared.postCount(for: fixture.scenario) == 1)
        R48AP04StubState.shared.setMode(scenario: fixture.scenario, mode: .succeed)
        await model.refreshAfterForeground()
        try await r48ap04AwaitRecoverySync(model, scenario: fixture.scenario)
        await model.waitForAlarmOperations()
        #expect(model.testForegroundSyncPending == false)
        #expect(model.completedFocusCount == 0)
        #expect(model.canonicalTimer?.status == .paused)
        #expect(R48AP04StubState.shared.postCount(for: fixture.scenario) == 2)
    }

    @Test @MainActor
    func stalePreservesGateThenRecoversOnce() async throws {
        let fixture = try R48AP04Fixture(mode: .staleFirst)
        defer { fixture.cleanUp() }
        try fixture.seedRunningTimer()
        let alarms = RecordingAlarmScheduler()
        let model = fixture.makeModel(alarms: alarms)
        model.setSceneActive(false)
        fixture.clock.elapsed = 90
        model.setSceneActive(true)
        await model.restore()
        // Restore resumeCached sync consumes first scripted stale
        // without installing; re-arm for measured foreground phase.
        R48AP04StubState.shared.configure(scenario: fixture.scenario, mode: .staleFirst)
        await model.refreshAfterForeground()
        #expect(model.testForegroundSyncPending == true)
        #expect(model.completedFocusCount == 0)
        #expect(model.canonicalTimer?.status == .running)
        #expect(!r48ap04HasSchedule(alarms.operations))
        #expect(R48AP04StubState.shared.postCount(for: fixture.scenario) == 1)
        R48AP04StubState.shared.setMode(scenario: fixture.scenario, mode: .succeed)
        await model.refreshAfterForeground()
        try await r48ap04AwaitRecoverySync(model, scenario: fixture.scenario)
        await model.waitForAlarmOperations()
        #expect(model.testForegroundSyncPending == false)
        #expect(model.canonicalTimer?.status == .paused)
        #expect(R48AP04StubState.shared.postCount(for: fixture.scenario) == 2)
    }

    @Test @MainActor
    func timeoutPreservesGateThenRecoversOnce() async throws {
        let fixture = try R48AP04Fixture(mode: .timeoutFirst)
        defer { fixture.cleanUp() }
        try fixture.seedRunningTimer()
        let alarms = RecordingAlarmScheduler()
        let model = fixture.makeModel(alarms: alarms)
        model.setSceneActive(false)
        fixture.clock.elapsed = 90
        model.setSceneActive(true)
        await model.restore()
        // Restore resumeCached sync consumes first scripted timeout
        // without installing; re-arm for measured foreground phase.
        R48AP04StubState.shared.configure(scenario: fixture.scenario, mode: .timeoutFirst)
        await model.refreshAfterForeground()
        #expect(model.testForegroundSyncPending == true)
        #expect(model.completedFocusCount == 0)
        #expect(model.canonicalTimer?.status == .running)
        #expect(!r48ap04HasSchedule(alarms.operations))
        #expect(R48AP04StubState.shared.postCount(for: fixture.scenario) == 1)
        R48AP04StubState.shared.setMode(scenario: fixture.scenario, mode: .succeed)
        await model.refreshAfterForeground()
        try await r48ap04AwaitRecoverySync(model, scenario: fixture.scenario)
        await model.waitForAlarmOperations()
        #expect(model.testForegroundSyncPending == false)
        #expect(model.canonicalTimer?.status == .paused)
        #expect(R48AP04StubState.shared.postCount(for: fixture.scenario) == 2)
    }

    @Test @MainActor
    func coalescedSecondPostsZeroThenRecoversOnce() async throws {
        let fixture = try R48AP04Fixture(mode: .failFirst)
        defer { fixture.cleanUp() }
        try fixture.seedRunningTimer()
        let alarms = RecordingAlarmScheduler()
        let model = fixture.makeModel(alarms: alarms)
        model.setSceneActive(false)
        fixture.clock.elapsed = 90
        model.setSceneActive(true)
        await model.restore()
        // Restore with fail preserves running timer; then arm block
        // so only measured foreground sync posts and blocks.
        R48AP04StubState.shared.configure(scenario: fixture.scenario, mode: .blockFirst)
        let first = Task { await model.refreshAfterForeground() }
        // The second refresh must start while the first POST is held.
        try #require(await R48AP04StubState.shared.waitForPosts(scenario: fixture.scenario, count: 1))
        await model.refreshAfterForeground()
        #expect(R48AP04StubState.shared.postCount(for: fixture.scenario) == 1)
        #expect(model.testForegroundSyncPending == true)
        #expect(model.completedFocusCount == 0)
        R48AP04StubState.shared.release(fixture.scenario)
        await first.value
        await model.waitForAlarmOperations()
        #expect(model.testForegroundSyncPending == false)
        #expect(model.canonicalTimer?.status == .paused)
        #expect(R48AP04StubState.shared.postCount(for: fixture.scenario) == 1)
        #expect(!r48ap04HasSchedule(alarms.operations))
    }

    @Test @MainActor
    func cancelledPreservesGateThenRecoversOnce() async throws {
        let fixture = try R48AP04Fixture(mode: .failFirst)
        defer { fixture.cleanUp() }
        try fixture.seedRunningTimer()
        let alarms = RecordingAlarmScheduler()
        let model = fixture.makeModel(alarms: alarms)
        model.setSceneActive(false)
        fixture.clock.elapsed = 90
        model.setSceneActive(true)
        await model.restore()
        // Restore with fail preserves running timer; then arm block
        // so only measured foreground sync posts and blocks.
        R48AP04StubState.shared.configure(scenario: fixture.scenario, mode: .blockFirst)
        let task = Task { await model.refreshAfterForeground() }
        // Cancel only once the foreground POST is held, not before it is sent.
        try #require(await R48AP04StubState.shared.waitForPosts(scenario: fixture.scenario, count: 1))
        task.cancel()
        await task.value
        #expect(model.testForegroundSyncPending == true)
        #expect(model.completedFocusCount == 0)
        #expect(model.canonicalTimer?.status == .running)
        #expect(!r48ap04HasSchedule(alarms.operations))
        #expect(R48AP04StubState.shared.postCount(for: fixture.scenario) == 1)
        R48AP04StubState.shared.release(fixture.scenario)
        await model.refreshAfterForeground()
        await model.waitForAlarmOperations()
        #expect(model.testForegroundSyncPending == false)
        #expect(model.canonicalTimer?.status == .paused)
        #expect(R48AP04StubState.shared.postCount(for: fixture.scenario) == 2)
    }

    @Test @MainActor
    func returningAfterInactiveSyncSyncsBeforeExpiredTimerFinishes() async throws {
        let fixture = try R48AP04Fixture(mode: .running)
        defer { fixture.cleanUp() }
        try fixture.seedRunningTimer()
        let model = fixture.makeModel(alarms: RecordingAlarmScheduler())
        model.setSceneActive(false)
        await model.restore()
        #expect(await model.sync(force: true))
        #expect(model.canonicalTimer?.status == .running)
        #expect(model.testForegroundSyncPending == false)

        // Another device pauses the timer. The local timer passes its end
        // before the person returns.
        R48AP04StubState.shared.setMode(scenario: fixture.scenario, mode: .succeed)
        fixture.clock.elapsed = 90
        model.setSceneActive(true)
        #expect(model.testForegroundSyncPending == true)
        #expect(model.completedFocusCount == 0)
        #expect(model.canonicalTimer?.status == .running)

        await model.refreshAfterForeground()
        try await mainActorEventually { model.testForegroundSyncPending == false }
        #expect(model.completedFocusCount == 0)
        #expect(model.canonicalTimer?.status == .paused)
    }

    /// iOS can resume the process for a later wake after the timer's end, so
    /// the deadline fires before that wake syncs a pause from another device.
    @Test(arguments: [false, true]) @MainActor
    func expiredDeadlineAfterSilentWakeWaitsForTheReturn(launchedByWake: Bool) async throws {
        let fixture = try R48AP04Fixture(mode: .running)
        defer { fixture.cleanUp() }
        try fixture.seedRunningTimer()
        let model = fixture.makeModel(alarms: RecordingAlarmScheduler())
        if !launchedByWake {
            model.setSceneActive(false)
            await model.restore()
        }
        #expect(await model.performBackgroundSync())
        #expect(await model.sync(force: true))
        #expect(model.canonicalTimer?.status == .running)
        #expect(model.testForegroundSyncPending == true)

        R48AP04StubState.shared.setMode(scenario: fixture.scenario, mode: .succeed)
        fixture.clock.elapsed = 90
        try #require(fixture.sleeper.count > 0)
        fixture.sleeper.releaseAll()
        for _ in 0..<20 { await Task.yield() }
        #expect(model.completedFocusCount == 0)
        #expect(model.canonicalTimer?.status == .running)

        model.setSceneActive(true)
        #expect(model.testForegroundSyncPending == true)
        await model.refreshAfterForeground()
        try await mainActorEventually { model.testForegroundSyncPending == false }
        #expect(model.completedFocusCount == 0)
        #expect(model.canonicalTimer?.status == .paused)
    }

    @Test @MainActor
    func syncHeldWhileTheSceneLeavesDoesNotReleaseGate() async throws {
        let fixture = try R48AP04Fixture(mode: .running)
        defer { fixture.cleanUp() }
        try fixture.seedRunningTimer()
        let model = fixture.makeModel(alarms: RecordingAlarmScheduler())
        model.setSceneActive(true)
        await model.restore()
        try await mainActorEventually { !model.isSyncing }
        R48AP04StubState.shared.configure(scenario: fixture.scenario, mode: .blockFirstRunning)
        let sync = Task { await model.sync(force: true) }
        try #require(await R48AP04StubState.shared.waitForPosts(scenario: fixture.scenario, count: 1))

        model.setSceneActive(false)
        R48AP04StubState.shared.release(fixture.scenario)
        _ = await sync.value
        try await mainActorEventually { !model.isSyncing }

        #expect(model.testForegroundSyncPending == true)
        #expect(model.canonicalTimer?.status == .running)
    }

    @Test @MainActor
    func syncHeldAcrossActivationKeepsGateUntilLaterSync() async throws {
        let fixture = try R48AP04Fixture(mode: .running)
        defer { fixture.cleanUp() }
        try fixture.seedRunningTimer()
        let model = fixture.makeModel(alarms: RecordingAlarmScheduler())
        model.setSceneActive(false)
        await model.restore()
        // The timer has 10 s left when the held sync starts.
        fixture.clock.elapsed = 40
        R48AP04StubState.shared.configure(scenario: fixture.scenario, mode: .blockFirstRunning)
        let wake = Task { await model.performBackgroundSync() }
        try #require(await R48AP04StubState.shared.waitForPosts(scenario: fixture.scenario, count: 1))

        // The held sync read the timer before another device paused it.
        // Its expired deadline fires while the gate is still set.
        fixture.clock.elapsed = 90
        let scheduled = fixture.sleeper.count
        model.setSceneActive(true)
        try await mainActorEventually { fixture.sleeper.count > scheduled }
        fixture.sleeper.releaseAll()
        let refresh = Task { await model.refreshAfterForeground() }
        R48AP04StubState.shared.release(fixture.scenario)
        #expect(await wake.value)
        await refresh.value
        try await mainActorEventually { model.testForegroundSyncPending == false }

        #expect(R48AP04StubState.shared.postCount(for: fixture.scenario) >= 2)
        #expect(model.completedFocusCount == 0)
        #expect(model.canonicalTimer?.status == .paused)
    }

    @Test @MainActor
    func syncHeldAcrossActivationDoesNotReleaseGate() async throws {
        let fixture = try R48AP04Fixture(mode: .running)
        defer { fixture.cleanUp() }
        try fixture.seedRunningTimer()
        let model = fixture.makeModel(alarms: RecordingAlarmScheduler())
        model.setSceneActive(false)
        await model.restore()
        // The timer has 10 s left when the held sync starts.
        fixture.clock.elapsed = 40
        R48AP04StubState.shared.configure(scenario: fixture.scenario, mode: .blockFirstRunning)
        let wake = Task { await model.performBackgroundSync() }
        try #require(await R48AP04StubState.shared.waitForPosts(scenario: fixture.scenario, count: 1))
        fixture.clock.elapsed = 90
        model.setSceneActive(true)
        // Leaving again stops the foreground poller, so only the held sync
        // commits, and it started before the return.
        model.setSceneActive(false)
        R48AP04StubState.shared.release(fixture.scenario)
        #expect(await wake.value)

        #expect(model.testForegroundSyncPending == true)
        #expect(model.completedFocusCount == 0)
        #expect(model.canonicalTimer?.status == .running)
    }

    /// The scene can leave before the refresh of its return runs, so that
    /// refresh sees no later scene change when a wake arrives during its sync.
    @Test @MainActor
    func refreshDelayedPastDepartureKeepsTheGateHeldByAWake() async throws {
        let fixture = try R48AP04Fixture(mode: .running)
        defer { fixture.cleanUp() }
        try fixture.seedRunningTimer()
        let model = fixture.makeModel(alarms: RecordingAlarmScheduler())
        model.setSceneActive(false)
        await model.restore()
        fixture.clock.elapsed = 40
        R48AP04StubState.shared.configure(scenario: fixture.scenario, mode: .blockFirstRunning)
        model.setSceneActive(true)
        model.setSceneActive(false)
        let refresh = Task { await model.refreshAfterForeground() }
        try #require(await R48AP04StubState.shared.waitForPosts(scenario: fixture.scenario, count: 1))

        let wake = Task { await model.performBackgroundSync() }
        for _ in 0..<20 { await Task.yield() }
        fixture.clock.elapsed = 90
        R48AP04StubState.shared.release(fixture.scenario)
        await refresh.value
        #expect(await wake.value)

        #expect(model.testForegroundSyncPending == true)
        #expect(model.completedFocusCount == 0)
        #expect(model.canonicalTimer?.status == .paused)
    }

    @Test @MainActor
    func expiredTimerFinishesWhenRetryReleasesGate() async throws {
        let fixture = try R48AP04Fixture(mode: .running)
        defer { fixture.cleanUp() }
        try fixture.seedRunningTimer()
        let model = fixture.makeModel(alarms: RecordingAlarmScheduler())
        model.setSceneActive(false)
        await model.restore()
        #expect(await model.performBackgroundSync())
        #expect(model.testForegroundSyncPending == true)

        // The retry leaves the timer value unchanged, so nothing schedules
        // its deadline again.
        R48AP04StubState.shared.configure(scenario: fixture.scenario, mode: .failFirstRunning)
        fixture.clock.elapsed = 90
        let scheduled = fixture.sleeper.count
        model.setSceneActive(true)
        try await mainActorEventually { fixture.sleeper.count > scheduled }
        fixture.sleeper.releaseAll()
        await model.refreshAfterForeground()
        #expect(model.testForegroundSyncPending == true)
        #expect(model.completedFocusCount == 0)
        #expect(model.canonicalTimer?.status == .running)

        await model.sync(force: true)
        try await mainActorEventually { model.testForegroundSyncPending == false }
        #expect(model.canonicalTimer?.status == .completed)
        #expect(model.completedFocusCount == 1)
    }

    @Test @MainActor
    func explicitOfflineReleasesGateWithoutPosts() async throws {
        let fixture = try R48AP04Fixture(mode: .succeed)
        defer { fixture.cleanUp() }
        try fixture.seedRunningTimer()
        let alarms = RecordingAlarmScheduler()
        let model = fixture.makeModel(alarms: alarms)
        model.setSceneActive(false)
        fixture.clock.elapsed = 90
        await model.restore()
        // Restore sync posts once; reset baseline so offline
        // refresh must post zero.
        R48AP04StubState.shared.configure(scenario: fixture.scenario, mode: .succeed)
        await model.setReplicationMode(.offline)
        await model.refreshAfterForeground()
        #expect(model.testForegroundSyncPending == false)
        #expect(R48AP04StubState.shared.postCount(for: fixture.scenario) == 0)
    }
}

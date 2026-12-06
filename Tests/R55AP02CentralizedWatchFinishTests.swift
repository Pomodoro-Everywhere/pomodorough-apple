import Foundation
import Testing
@testable import Pomodorough

// R55-AP02: a Watch Finish reaches the phone while its scene is inactive,
// which is the normal state while a person uses the Watch. The scene change
// set the foreground gate, and before this fix the gated `finish()` refused
// the command silently. Signed-in mode: the phone runs one server sync for
// the command, then finishes only if the Watch still names the current timer,
// or records a typed refusal for the next Watch snapshot.

enum R55AP02ServerMode: Sendable {
    /// The server answers with the same running timer.
    case echoRunning
    /// The network drops every sync.
    case fail
    /// The server answers with a timer another device started.
    case replaced
    /// The sync blocks until the test releases it, then echoes.
    case block
}

final class R55AP02ServerState: @unchecked Sendable {
    static let shared = R55AP02ServerState()
    private let lock = NSLock()
    private var modes: [String: R55AP02ServerMode] = [:]
    private var posts: [String: Int] = [:]
    private var anchors: [String: Date] = [:]

    func configure(scenario: String, mode: R55AP02ServerMode) {
        lock.withLock {
            modes[scenario] = mode
            posts[scenario] = 0
        }
        StubScenarioGate.shared.reset(scenario: scenario)
    }

    func setAnchor(_ anchor: Date, for scenario: String) {
        lock.withLock { anchors[scenario] = anchor }
    }

    func anchor(for scenario: String) -> Date {
        lock.withLock { anchors[scenario] ?? Date() }
    }

    func mode(for scenario: String) -> R55AP02ServerMode {
        lock.withLock { modes[scenario] ?? .fail }
    }

    func recordPost(scenario: String) {
        lock.withLock { posts[scenario, default: 0] += 1 }
    }

    func postCount(for scenario: String) -> Int {
        lock.withLock { posts[scenario] ?? 0 }
    }
}

final class R55AP02ServerProtocol: URLProtocol, @unchecked Sendable {
    static let header = "X-R55AP02-Scenario"
    private let loadingLock = NSRecursiveLock()
    private var loadingStopped = false

    override class func canInit(with request: URLRequest) -> Bool {
        request.value(forHTTPHeaderField: header) != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let scenario = request.value(forHTTPHeaderField: Self.header) else { return }
        let path = request.url?.path ?? ""
        if path == "/api/v1/me" {
            respond(Self.meBody)
            return
        }
        guard request.httpMethod == "POST", path == "/api/v1/sync" else {
            respond(Data(#"{"error":"Unexpected"}"#.utf8), status: 400)
            return
        }
        R55AP02ServerState.shared.recordPost(scenario: scenario)
        let anchor = R55AP02ServerState.shared.anchor(for: scenario)
        switch R55AP02ServerState.shared.mode(for: scenario) {
        case .echoRunning:
            respond(Self.runningResponse(timerID: R55AP02Server.timerID, anchor: anchor))
        case .fail:
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
        case .replaced:
            respond(Self.runningResponse(timerID: "r55-ap02-other-device-timer", anchor: anchor))
        case .block:
            DispatchQueue.global().async { self.respondAfterRelease(scenario: scenario) }
        }
    }

    override func stopLoading() {
        loadingLock.withLock { loadingStopped = true }
        StubScenarioGate.shared.wakeWaiters()
    }

    private func respondAfterRelease(scenario: String) {
        let stopped = { self.loadingLock.withLock { self.loadingStopped } }
        guard StubScenarioGate.shared.wait(scenario: scenario, isCancelled: stopped),
              !stopped() else { return }
        let anchor = R55AP02ServerState.shared.anchor(for: scenario)
        respond(Self.runningResponse(timerID: R55AP02Server.timerID, anchor: anchor))
    }

    private func respond(_ data: Data, status: Int = 200) {
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    static let meBody = Data(
        #"{"user":{"id":"user-duration-sync","email":"sync@example.com","name":"Sync","avatarUrl":""},"csrfToken":"csrf"}"#.utf8
    )

    /// The phone, the server stub and the API client's wall clock share the
    /// real time frame, as on a device: the timer started at the fixture's
    /// anchor and the server answers at the real current time.
    /// The server clock runs this far ahead of the phone, so every sync
    /// resamples a nonzero server offset and moves the physical anchor of
    /// the unchanged timer, as after time away on a device.
    static let serverLeadMs: Int64 = 5_000

    /// `serverTime` and `serverHlcWallMs` name the same whole millisecond.
    /// A `serverTime` one millisecond above the HLC wall makes Core reject
    /// the response as an invalid server HLC.
    static func runningResponse(timerID: String, anchor: Date) -> Data {
        let serverNow = R55AP02Clock.wholeMillisecondNow(addingMilliseconds: serverLeadMs)
        let serverMs = Int64((serverNow.timeIntervalSince1970 * 1000).rounded())
        let object: [String: Any] = [
            "acknowledgements": [],
            "taskAcknowledgements": [],
            "durationAcknowledgements": [],
            "autoStartAcknowledgements": [],
            "selectedTaskAcknowledgements": [],
            "durationsMs": ["focus": 1_500_000, "short_break": 300_000, "long_break": 900_000],
            "autoStartBreaks": false,
            "selectedTaskId": NSNull(),
            "revision": 11,
            "canonicalTimer": [
                "id": timerID,
                "taskId": NSNull(),
                "phase": "focus",
                "status": "running",
                "plannedDurationMs": 60_000,
                "elapsedAtAnchorMs": 10_000,
                "anchorAt": iso(anchor),
                "lastIntent": NSNull()
            ],
            "history": [],
            "tasks": [],
            "serverTime": iso(serverNow),
            "serverHlcWallMs": serverMs,
            "serverHlcCounter": 4
        ]
        return try! JSONSerialization.data(withJSONObject: object)
    }

    /// The stub encodes times as the app does, so an anchor the phone
    /// stored comes back from the server unchanged.
    private static func iso(_ date: Date) -> String {
        APIDateCodec.string(from: date)!
    }
}

enum R55AP02Server {
    static let timerID = "alarm-correction-timer"
}

@MainActor
private final class R55AP02Clock {
    /// The real current time, whole milliseconds, when the phone is made.
    let anchor = R55AP02Clock.wholeMillisecondNow()

    /// The current time on a whole millisecond as the app's date codec
    /// counts it: from the 2001 reference date. A whole millisecond built
    /// from 1970 can land just below the boundary there, so the phone
    /// stored the anchor one millisecond earlier than the server echoed it
    /// and the Watch's named timer no longer matched after the sync.
    nonisolated static func wholeMillisecondNow(addingMilliseconds lead: Int64 = 0) -> Date {
        let milliseconds = (Date().timeIntervalSinceReferenceDate * 1000).rounded(.down)
        return Date(timeIntervalSinceReferenceDate: (milliseconds + Double(lead)) / 1000)
    }
    var elapsed: TimeInterval = 0
    var now: Date { anchor.addingTimeInterval(elapsed) }
}

@MainActor
private final class R55AP02Sleeper {
    private var continuations: [CheckedContinuation<Void, any Error>?] = []
    func sleep(_ duration: Duration) async throws {
        try await withCheckedThrowingContinuation { continuations.append($0) }
    }
    func releaseAll() {
        for index in continuations.indices {
            continuations[index]?.resume()
            continuations[index] = nil
        }
    }
}

/// A signed-in phone with a running focus timer whose scene went inactive
/// after a restore, so the foreground gate is set as on a real device.
@MainActor
private struct R55AP02SignedInPhone {
    let scenario = "R55AP02.\(UUID().uuidString)"
    let suiteName = "PomodoroughTests.R55AP02.\(UUID().uuidString)"
    let defaults: UserDefaults
    let directory: URL
    let clock = R55AP02Clock()
    let sleeper = R55AP02Sleeper()
    let roomStore: IrohRoomStore

    init() throws {
        defaults = try #require(UserDefaults(suiteName: suiteName))
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName)
        let clock = clock
        roomStore = IrohRoomStore(
            fileURL: directory.appendingPathComponent("iroh-rooms.json"),
            secretStore: MemoryIrohRoomSecretStore(),
            now: { clock.now }
        )
        R55AP02ServerState.shared.configure(scenario: scenario, mode: .fail)
        R55AP02ServerState.shared.setAnchor(clock.anchor, for: scenario)
    }

    var posts: Int { R55AP02ServerState.shared.postCount(for: scenario) }

    /// Restores with a failing server so the local running timer stays,
    /// then makes the scene inactive and sets the server mode under test.
    func inactivePhone(server mode: R55AP02ServerMode) async throws -> AppModel {
        try seedRunningTimer()
        let model = makeModel()
        model.setSceneActive(true)
        await model.restore()
        model.setSceneActive(false)
        R55AP02ServerState.shared.configure(scenario: scenario, mode: mode)
        try #require(model.testForegroundSyncPending)
        try #require(model.testNeedsForegroundSync)
        try #require(model.canonicalTimer?.status == .running)
        try #require(model.finish() == false, "the gate refuses a plain finish")
        return model
    }

    private func seedRunningTimer() throws {
        var initial = TestFixtures.syncContractState(includesPendingOperations: false)
        initial.history = []
        initial.canonicalTimer = CanonicalTimer(
            id: R55AP02Server.timerID, taskId: nil, phase: .focus,
            status: .running, plannedDurationMs: 60_000,
            elapsedAtAnchorMs: 10_000, anchorAt: clock.anchor, lastIntent: nil
        )
        initial.localTimerOwners[R55AP02Server.timerID] = initial.deviceId
        defaults.set(try JSONEncoder.api.encode(initial), forKey: "timer-state-v2")
    }

    private func makeModel() -> AppModel {
        let clock = clock
        let sleeper = sleeper
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [R55AP02ServerProtocol.self]
        config.httpAdditionalHeaders = [R55AP02ServerProtocol.header: scenario]
        return AppModel(
            api: APIClient(session: URLSession(configuration: config), keychain: StaticTokenStore()),
            defaults: defaults, roomStore: roomStore,
            alarmScheduler: RecordingAlarmScheduler(),
            completionScheduler: TimerCompletionScheduler(sleep: { try await sleeper.sleep($0) }),
            googleIdentityProvider: RecordingGoogleIdentityProvider(),
            now: { clock.now }, uptime: { clock.elapsed }
        )
    }

    func cleanUp() {
        StubScenarioGate.shared.release(scenario: scenario)
        sleeper.releaseAll()
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
    }
}

/// The Finish the Watch sends for the timer in the phone's current snapshot.
@MainActor
func r55ap02WatchFinish(for model: AppModel) -> WatchTimerCommand {
    let snapshot = model.makeWatchSnapshot()
    return WatchTimerCommand(
        timerId: snapshot.timerId,
        expectedTimerRevision: snapshot.timerRevision,
        name: "finish",
        sentAt: .now
    )
}

@Suite("R55-AP02 signed-in Watch Finish under the foreground gate")
struct R55AP02CentralizedWatchFinishTests {
    @Test @MainActor
    func syncedFinishAppliesOnce() async throws {
        let phone = try R55AP02SignedInPhone()
        defer { phone.cleanUp() }
        let model = try await phone.inactivePhone(server: .echoRunning)
        let command = r55ap02WatchFinish(for: model)
        let applied = await model.applyWatchFinish(command)
        #expect(applied)
        #expect(phone.posts >= 1, "the command ran a server sync")
        #expect(model.history.count == 1)
        #expect(model.history.first?.timerId == R55AP02Server.timerID)
        #expect(model.makeWatchSnapshot().timerRevision != command.expectedTimerRevision)
        #expect(model.makeWatchSnapshot().commandRefusal == nil)
        #expect(model.testForegroundSyncPending, "the gate stays set while the scene is inactive")
    }

    @Test @MainActor
    func failedSyncRefusesWithTypedReason() async throws {
        let phone = try R55AP02SignedInPhone()
        defer { phone.cleanUp() }
        let model = try await phone.inactivePhone(server: .fail)
        let command = r55ap02WatchFinish(for: model)
        let applied = await model.applyWatchFinish(command)
        #expect(!applied)
        #expect(phone.posts == 1, "one sync for the command")
        #expect(model.history.isEmpty)
        #expect(model.canonicalTimer?.status == .running)
        #expect(model.makeWatchSnapshot().timerRevision == command.expectedTimerRevision)
        #expect(model.makeWatchSnapshot().commandRefusal == WatchCommandRefusal(
            commandId: command.id, reason: .finishNeedsPhoneSync
        ))
        #expect(model.testForegroundSyncPending)
    }

    @Test @MainActor
    func replacedTimerAfterSyncIsIgnored() async throws {
        let phone = try R55AP02SignedInPhone()
        defer { phone.cleanUp() }
        let model = try await phone.inactivePhone(server: .replaced)
        let command = r55ap02WatchFinish(for: model)
        let applied = await model.applyWatchFinish(command)
        #expect(!applied)
        #expect(phone.posts == 1, "one sync for the command")
        #expect(model.history.isEmpty)
        #expect(model.canonicalTimer?.id == "r55-ap02-other-device-timer")
        #expect(model.canonicalTimer?.status == .running)
        #expect(model.makeWatchSnapshot().commandRefusal == nil, "stale target: ignored, not refused")
    }

    @Test @MainActor
    func secondFinishDuringSyncJoinsIt() async throws {
        let phone = try R55AP02SignedInPhone()
        defer { phone.cleanUp() }
        let model = try await phone.inactivePhone(server: .block)
        let first = r55ap02WatchFinish(for: model)
        let second = r55ap02WatchFinish(for: model)
        let firstTask = Task { await model.applyWatchFinish(first) }
        try await r55ap02Eventually { phone.posts == 1 }
        let secondTask = Task { await model.applyWatchFinish(second) }
        // The main actor runs jobs in order: one yield lets the second
        // Finish run up to its first suspension, where it joins the attempt.
        await Task.yield()
        #expect(phone.posts == 1, "the second Finish starts no second sync")
        #expect(model.history.isEmpty)
        StubScenarioGate.shared.release(scenario: phone.scenario)
        let results = [await firstTask.value, await secondTask.value]
        #expect(results == [true, true])
        #expect(model.history.count == 1)
    }

    /// Every server sync resamples the server offset, which moves the
    /// physical anchor of an unchanged timer by an amount the phone cannot
    /// predict to the millisecond. The target follows the stored trusted
    /// timer instead and rejects any real change.
    @Test
    func targetFollowsTheStoredTimerNotThePhysicalAnchor() {
        let anchor = Date(timeIntervalSince1970: 1_784_620_800)
        let named = WatchTimerRevision(
            timerId: R55AP02Server.timerID, intentId: nil, phase: "focus", status: "running",
            plannedDurationMs: 60_000, elapsedAtAnchorMs: 10_000, anchorAt: anchor
        )
        var stored = named
        stored.anchorAt = anchor.addingTimeInterval(4)
        let target = WatchFinishTarget(named: named, storedBeforeSync: stored)
        var moved = named
        moved.anchorAt = anchor.addingTimeInterval(-2.501)
        #expect(target.isCurrent(shown: moved, stored: stored), "only the physical anchor moved")
        #expect(target.isCurrent(shown: named, stored: stored))
        var restarted = stored
        restarted.anchorAt = stored.anchorAt.addingTimeInterval(30)
        #expect(!target.isCurrent(shown: moved, stored: restarted), "the stored timer changed")
        #expect(!target.isCurrent(shown: moved, stored: nil), "the stored timer went away")
        var paused = moved
        paused.status = "paused"
        #expect(!target.isCurrent(shown: paused, stored: stored), "the shown timer changed")
        var other = moved
        other.timerId = "r55-ap02-other-device-timer"
        #expect(!target.isCurrent(shown: other, stored: stored))
        #expect(!target.isCurrent(shown: nil, stored: stored))
    }
}

/// Polls a main-actor condition for up to two seconds.
@MainActor
func r55ap02Eventually(_ condition: @MainActor () async -> Bool) async throws {
    for _ in 0..<200 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("condition not reached")
    throw CancellationError()
}

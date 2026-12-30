import Foundation
import Testing
@testable import Pomodorough

@Suite(.serialized)
@MainActor
struct BackgroundSyncCoordinatorTests {
    @Test
    func hexEncodingAndSilentWakeRouting() async {
        var synced = 0
        let coordinator = BackgroundSyncCoordinator {
            synced += 1
            return true
        }
        let hex = BackgroundSyncCoordinator.hexEncodedToken(Data([0x0a, 0xbc, 0x00, 0xff]))
        #expect(hex == "0abc00ff")

        let ignored = await coordinator.handleSilentWakeNotification(userInfo: ["sync": ["type": "other"]])
        #expect(!ignored)
        #expect(synced == 0)

        let handled = await coordinator.handleSilentWakeNotification(
            userInfo: ["sync": ["type": "sync_v2_head", "logEpoch": 1, "headSeq": 5]]
        )
        #expect(handled)
        #expect(synced == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func silentWakeReportsFailureAtTheDeadlineAndLetsTheSyncFinish() async {
        let (stalledNetwork, network) = AsyncStream<Void>.makeStream()
        let (lateSyncCancellations, lateSyncs) = AsyncStream<Bool>.makeStream()
        let coordinator = BackgroundSyncCoordinator {
            for await _ in stalledNetwork {}
            lateSyncs.yield(Task.isCancelled)
            return !Task.isCancelled
        }

        let handled = await coordinator.handleSilentWakeNotification(
            userInfo: ["sync": ["type": "sync_v2_head"]],
            deadline: .milliseconds(20)
        )
        #expect(!handled)

        // The late result must not resume the already completed wake again.
        network.finish()
        var iterator = lateSyncCancellations.makeAsyncIterator()
        #expect(await iterator.next() == false, "the deadline must not cancel the sync")
        await Task.yield()
    }

    @Test
    func silentWakeDeadlineLeavesRoomBeforeTheSystemLimit() {
        #expect(BackgroundSyncCoordinator.silentWakeDeadline < .seconds(30))
    }

    @Test
    func shortTokenIsRejectedBeforeNetwork() async {
        let recorder = PushRequestRecorder()
        let session = recorder.makeSession()
        let coordinator = BackgroundSyncCoordinator { true }

        let shortOK = await coordinator.updateAPNsToken(
            Data([0x01, 0x02]),
            baseURL: URL(string: "https://push-test.invalid")!,
            accessToken: "token",
            deviceID: "dev-1",
            sandbox: true,
            session: session
        )
        #expect(!shortOK)
        #expect(recorder.requestCount == 0)

        let validToken = Data(repeating: 0xab, count: 16)
        let validOK = await coordinator.updateAPNsToken(
            validToken,
            baseURL: URL(string: "https://push-test.invalid")!,
            accessToken: "token",
            deviceID: "dev-1",
            sandbox: true,
            session: session
        )
        #expect(validOK)
        #expect(recorder.requestCount == 1)
    }

    @Test
    func deduplicatesRepeatedRegistrationAndRetriesAfterFailure() async {
        let recorder = PushRequestRecorder(statusCodes: [500, 200])
        let session = recorder.makeSession()
        let coordinator = BackgroundSyncCoordinator { true }
        let token = Data(repeating: 0xcd, count: 16)
        let baseURL = URL(string: "https://push-test.invalid")!

        let first = await coordinator.updateAPNsToken(
            token, baseURL: baseURL, accessToken: "t", deviceID: "dev-1", sandbox: true, session: session
        )
        #expect(!first)
        #expect(recorder.requestCount == 1)

        let retry = await coordinator.updateAPNsToken(
            token, baseURL: baseURL, accessToken: "t", deviceID: "dev-1", sandbox: true, session: session
        )
        #expect(retry)
        #expect(recorder.requestCount == 2)

        let duplicate = await coordinator.updateAPNsToken(
            token, baseURL: baseURL, accessToken: "t", deviceID: "dev-1", sandbox: true, session: session
        )
        #expect(duplicate)
        #expect(recorder.requestCount == 2)
    }

    @Test
    func tokenDeliveredWhileSignedOutRegistersAfterSignIn() async throws {
        let recorder = PushRequestRecorder()
        let session = recorder.makeSession()
        let coordinator = BackgroundSyncCoordinator { true }
        let token = Data(repeating: 0xef, count: 16)
        let baseURL = URL(string: "https://push-test.invalid")!

        let beforeSignIn = await coordinator.updateAPNsToken(
            token, baseURL: baseURL, accessToken: nil, deviceID: "dev-1", sandbox: true, session: session
        )
        #expect(!beforeSignIn)
        #expect(recorder.requestCount == 0)

        let afterSignIn = await coordinator.registerCurrentTokenIfNeeded(
            baseURL: baseURL, accessToken: "access-1", accountID: "acct-A", deviceID: "dev-1", sandbox: true, session: session
        )
        #expect(afterSignIn)
        #expect(recorder.requestCount == 1)

        let repeated = await coordinator.registerCurrentTokenIfNeeded(
            baseURL: baseURL, accessToken: "access-1", accountID: "acct-A", deviceID: "dev-1", sandbox: true, session: session
        )
        #expect(repeated)
        #expect(recorder.requestCount == 1)

        let switchedAccount = await coordinator.registerCurrentTokenIfNeeded(
            baseURL: baseURL, accessToken: "access-2", accountID: "acct-B", deviceID: "dev-1", sandbox: true, session: session
        )
        #expect(switchedAccount)
        #expect(recorder.requestCount == 2)

        let sameAccountAfterTokenRefresh = await coordinator.registerCurrentTokenIfNeeded(
            baseURL: baseURL, accessToken: "access-2-refreshed", accountID: "acct-B", deviceID: "dev-1", sandbox: true, session: session
        )
        #expect(sameAccountAfterTokenRefresh)
        #expect(recorder.requestCount == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func overlappingRegistrationsLeaveTheCurrentTokenOnTheServer() async throws {
        let recorder = PushRequestRecorder(holdsFirstResponse: true)
        let session = recorder.makeSession()
        let coordinator = BackgroundSyncCoordinator { true }
        let baseURL = URL(string: "https://push-test.invalid")!
        let register = { @MainActor (byte: UInt8) in
            await coordinator.updateAPNsToken(
                Data(repeating: byte, count: 16), baseURL: baseURL, accessToken: "access-1",
                accountID: "acct-1", deviceID: "dev-1", sandbox: true, session: session
            )
        }

        let old = Task { await register(0xaa) }
        while recorder.requestCount == 0 { try await Task.sleep(for: .milliseconds(1)) }
        let current = Task { await register(0xbb) }
        // Overlapping requests would let the new token commit first here.
        try await Task.sleep(for: .milliseconds(200))
        recorder.releaseHeldResponse()

        #expect(await old.value)
        #expect(await current.value)
        let committed = recorder.committedTokens
        #expect(committed == [String(repeating: "aa", count: 16), String(repeating: "bb", count: 16)])
    }

    @Test(.timeLimit(.minutes(1)))
    func overlappingRegistrationsOfOneTokenSendOneRequest() async throws {
        let recorder = PushRequestRecorder(holdsFirstResponse: true)
        let session = recorder.makeSession()
        let coordinator = BackgroundSyncCoordinator { true }
        let baseURL = URL(string: "https://push-test.invalid")!
        coordinator.storeAPNsToken(Data(repeating: 0xaa, count: 16))
        let register = { @MainActor in
            await coordinator.registerCurrentTokenIfNeeded(
                baseURL: baseURL, accessToken: "access-1", accountID: "acct-1",
                deviceID: "dev-1", sandbox: true, session: session
            )
        }

        let first = Task { await register() }
        while recorder.requestCount == 0 { try await Task.sleep(for: .milliseconds(1)) }
        let second = Task { await register() }
        try await Task.sleep(for: .milliseconds(200))
        recorder.releaseHeldResponse()

        #expect(await first.value)
        #expect(await second.value)
        #expect(recorder.requestCount == 1)
    }

    /// Revoking a device on the server deletes its registration. Signing in
    /// again to the same account, without a restart, must restore it.
    @Test(.mainActorTimeBounded)
    func signInAfterRemoteRevocationRegistersTheSameTokenAgain() async throws {
        let id = UUID().uuidString
        let scenario = "\(StubURLProtocol.staleUnauthorizedSyncPrefix)-push-\(id)"
        let path = "/api/v2/push/register"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("PushRevocation-\(id)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "PushRevocation.\(id)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = try makeSignedInModel(scenario: scenario, defaults: defaults, directory: directory)

        // The first sync is held, then answered with 401 when released.
        let revokedSession = Task { await model.restore() }
        try #require(await TestFixtures.waitForRequest(in: scenario, path: "/api/v1/sync"))
        #expect(await model.handleRemoteNotificationToken(Data(repeating: 0xaa, count: 16)))
        TestFixtures.releaseScenario(scenario)
        await revokedSession.value
        try #require(!model.isSignedIn)
        try #require(TestFixtures.recordedRequests(for: scenario).filter { $0.path == path }.count == 1)

        model.signIn()

        #expect(await TestFixtures.waitForRequest(in: scenario, path: path, count: 2))
        #expect(model.isSignedIn)
    }

    /// iOS gives a silent wake about 30 seconds, as long as a stalled request
    /// takes to time out. The wake must sync while the registration waits.
    @Test(.mainActorTimeBounded)
    func wakeSyncsWhileTheTokenRegistrationIsStalled() async throws {
        let id = UUID().uuidString
        let scenario = "\(StubURLProtocol.heldPushRegistrationPrefix)-\(id)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("PushStall-\(id)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "PushStall.\(id)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defer { TestFixtures.releaseScenario(scenario) }
        let model = try makeSignedInModel(scenario: scenario, defaults: defaults, directory: directory)
        #expect(await !model.handleRemoteNotificationToken(Data(repeating: 0xaa, count: 16)))

        let restore = Task { await model.restore() }
        try #require(await TestFixtures.waitForRequest(in: scenario, path: "/api/v2/push/register"))
        let syncPath = "/api/v1/sync"
        let earlierSyncs = TestFixtures.recordedRequests(for: scenario).filter { $0.path == syncPath }.count
        let wake = Task { await model.performBackgroundSync() }

        #expect(await TestFixtures.waitForRequest(in: scenario, path: syncPath, count: earlierSyncs + 1))
        #expect(await wake.value, "the wake must finish while the registration is still held")
        TestFixtures.releaseScenario(scenario)
        await restore.value
        await model.stopCentralizedReplicationForTesting()
    }

    /// Macs and devices without push permission never receive an APNs token.
    @Test
    func registrationWithoutAnAPNsTokenLeavesExpiredCredentialsAlone() async throws {
        let scenario = "push-credentials-\(UUID().uuidString)"
        let store = RecordingTokenStore(tokens: TokenPair(
            accessToken: "expired-access", accessTokenExpiresAt: .distantPast,
            refreshToken: "push-refresh", refreshTokenExpiresAt: .distantFuture
        ))
        let api = APIClient(
            session: TestFixtures.session(for: scenario), keychain: store, logoutRevocationStore: store
        )
        try #require(try await api.restoreTokens())
        let coordinator = BackgroundSyncCoordinator { true }
        let register = {
            await api.registerPushToken(with: coordinator, accountID: "acct-1", deviceID: "dev-1", sandbox: true)
        }

        #expect(await !register())
        #expect(TestFixtures.recordedRequests(for: scenario).isEmpty)

        coordinator.storeAPNsToken(Data(repeating: 0xaa, count: 16))
        _ = await register()
        #expect(TestFixtures.recordedRequests(for: scenario).first?.path == "/api/v1/auth/refresh")
    }

    private func makeSignedInModel(
        scenario: String, defaults: UserDefaults, directory: URL
    ) throws -> AppModel {
        let stateURL = directory.appendingPathComponent("workspace.json")
        let bytes = try JSONEncoder.api.encode(TestFixtures.syncContractState(includesPendingOperations: false))
        try AtomicDurableFileStore(fileURL: stateURL).write(bytes)
        defaults.set(bytes, forKey: PersistedStateLoader.storageKey)
        defaults.set(ReplicationMode.centralized.rawValue, forKey: "replication-mode-v1")
        let tokens = RecordingTokenStore(tokens: TokenPair(
            accessToken: "push-access", accessTokenExpiresAt: .distantFuture,
            refreshToken: "push-refresh", refreshTokenExpiresAt: .distantFuture
        ))
        return AppModel(
            api: APIClient(
                session: TestFixtures.session(for: scenario), keychain: tokens, logoutRevocationStore: tokens
            ),
            defaults: defaults,
            durableLocalStore: AtomicDurableFileStore(fileURL: stateURL),
            roomStore: TestFixtures.emptyIrohRoomStore(in: directory),
            endpointKeyStore: PreviewEndpointKeyStore(),
            alarmScheduler: RecordingAlarmScheduler(),
            googleIdentityProvider: RecordingGoogleIdentityProvider(),
            now: { TestFixtures.anchor.addingTimeInterval(5) }, uptime: { 100 }
        )
    }

    @Test(.timeLimit(.minutes(1)))
    func registrationQueuedBeforeSignOutIsNotSent() async throws {
        let recorder = PushRequestRecorder(holdsFirstResponse: true)
        let session = recorder.makeSession()
        let coordinator = BackgroundSyncCoordinator { true }
        let baseURL = URL(string: "https://push-test.invalid")!
        coordinator.storeAPNsToken(Data(repeating: 0xaa, count: 16))
        let register = { @MainActor (account: String) in
            await coordinator.registerCurrentTokenIfNeeded(
                baseURL: baseURL, accessToken: account, accountID: account,
                deviceID: "dev-1", sandbox: true, session: session
            )
        }

        let sent = Task { await register("acct-A") }
        while recorder.requestCount == 0 { try await Task.sleep(for: .milliseconds(1)) }
        let queued = Task { await register("acct-A") }
        for _ in 0..<20 { await Task.yield() }
        coordinator.clearRegistrationState()
        let nextAccount = Task { await register("acct-B") }
        for _ in 0..<20 { await Task.yield() }
        recorder.releaseHeldResponse()

        #expect(await sent.value)
        #expect(await !queued.value)
        #expect(await nextAccount.value)
        #expect(recorder.authorizations == ["Bearer acct-A", "Bearer acct-B"])
    }

    @Test func detectsAPNsSandboxFromProvisioningProfileEntitlements() {
        let devProfile = Data(
            "CMS_PREFIX<plist version=\"1.0\"><dict><key>Entitlements</key><dict><key>aps-environment</key><string>development</string></dict></dict></plist>CMS_SUFFIX".utf8
        )
        let prodProfile = Data(
            "CMS_PREFIX<plist version=\"1.0\"><dict><key>Entitlements</key><dict><key>aps-environment</key><string>production</string></dict></dict></plist>CMS_SUFFIX".utf8
        )
        #expect(BackgroundSyncCoordinator.isAPNsSandbox(mobileProvisionData: devProfile, defaultSandbox: false))
        #expect(!BackgroundSyncCoordinator.isAPNsSandbox(mobileProvisionData: prodProfile, defaultSandbox: true))
        #expect(!BackgroundSyncCoordinator.isAPNsSandbox(mobileProvisionData: nil, defaultSandbox: false))
        #expect(BackgroundSyncCoordinator.isAPNsSandbox(mobileProvisionData: nil, defaultSandbox: true))
    }

    @Test func retriesRegistrationAfterTransientServerFailureWithoutNewAPNsCallback() async {
        let recorder = PushRequestRecorder(statusCodes: [500, 200])
        let session = recorder.makeSession()
        let coordinator = BackgroundSyncCoordinator { true }
        let token = Data(repeating: 0xcd, count: 16)
        let baseURL = URL(string: "https://push-test.invalid")!

        let first = await coordinator.updateAPNsToken(
            token, baseURL: baseURL, accessToken: "access-1", accountID: "acct-1",
            deviceID: "dev-1", sandbox: true, session: session
        )
        #expect(!first)
        #expect(recorder.requestCount == 1)

        let retried = await coordinator.registerCurrentTokenIfNeeded(
            baseURL: baseURL, accessToken: "access-1", accountID: "acct-1",
            deviceID: "dev-1", sandbox: true, session: session
        )
        #expect(retried)
        #expect(recorder.requestCount == 2)

        let deduplicated = await coordinator.registerCurrentTokenIfNeeded(
            baseURL: baseURL, accessToken: "access-1", accountID: "acct-1",
            deviceID: "dev-1", sandbox: true, session: session
        )
        #expect(deduplicated)
        #expect(recorder.requestCount == 2)
    }
}

private final class PushRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URLRequest] = []
    private var statusQueue: [Int]
    private var holdsNextResponse: Bool
    private var heldResponse: (@Sendable () -> Void)?
    private var tokens: [String] = []

    init(statusCodes: [Int] = [], holdsFirstResponse: Bool = false) {
        self.statusQueue = statusCodes
        self.holdsNextResponse = holdsFirstResponse
    }

    /// Tokens in the order the server stored them, which is response order.
    var committedTokens: [String] { lock.withLock { tokens } }

    var authorizations: [String] {
        lock.withLock { requests.compactMap { $0.value(forHTTPHeaderField: "Authorization") } }
    }

    func commit(token: String, respond: @escaping @Sendable () -> Void) {
        let finish: @Sendable () -> Void = { [self] in
            lock.withLock { tokens.append(token) }
            respond()
        }
        let held = lock.withLock {
            guard holdsNextResponse else { return false }
            holdsNextResponse = false
            heldResponse = finish
            return true
        }
        if !held { finish() }
    }

    func releaseHeldResponse() {
        let finish = lock.withLock {
            defer { heldResponse = nil }
            return heldResponse
        }
        finish?()
    }

    var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return requests.count
    }

    func record(_ request: URLRequest) -> Int {
        lock.lock()
        defer { lock.unlock() }
        requests.append(request)
        if !statusQueue.isEmpty {
            return statusQueue.removeFirst()
        }
        return 200
    }

    func makeSession() -> URLSession {
        let id = UUID().uuidString
        PushRecordingURLProtocol.register(self, for: id)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PushRecordingURLProtocol.self]
        config.httpAdditionalHeaders = ["X-Push-Test-ID": id]
        return URLSession(configuration: config)
    }
}

private final class PushRecordingURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) private static var recorders: [String: PushRequestRecorder] = [:]
    private static let lock = NSLock()

    static func register(_ recorder: PushRequestRecorder, for id: String) {
        lock.lock()
        recorders[id] = recorder
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let id = request.value(forHTTPHeaderField: "X-Push-Test-ID") ?? ""
        Self.lock.lock()
        let recorder = Self.recorders[id]
        Self.lock.unlock()
        guard let recorder else {
            respond(status: 200)
            return
        }
        let token = Self.registeredToken(in: request)
        let status = recorder.record(request)
        recorder.commit(token: token) { [self] in respond(status: status) }
    }

    private static func registeredToken(in request: URLRequest) -> String {
        guard let stream = request.httpBodyStream else { return "" }
        stream.open()
        defer { stream.close() }
        let body = try? JSONSerialization.jsonObject(with: stream) as? [String: Any]
        return body?["token"] as? String ?? ""
    }

    private func respond(status: Int) {
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://push-test.invalid")!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{\"ok\":true}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

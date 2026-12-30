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
        let (finishedSyncs, syncs) = AsyncStream<Void>.makeStream()
        let coordinator = BackgroundSyncCoordinator {
            for await _ in stalledNetwork {}
            syncs.yield()
            return !Task.isCancelled
        }

        let handled = await coordinator.handleSilentWakeNotification(
            userInfo: ["sync": ["type": "sync_v2_head"]],
            deadline: .milliseconds(20)
        )
        #expect(!handled)

        // The late result must not resume the already completed wake again.
        network.finish()
        var iterator = finishedSyncs.makeAsyncIterator()
        await iterator.next()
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

    init(statusCodes: [Int] = []) {
        self.statusQueue = statusCodes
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

private final class PushRecordingURLProtocol: URLProtocol {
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
        let status = recorder?.record(request) ?? 200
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

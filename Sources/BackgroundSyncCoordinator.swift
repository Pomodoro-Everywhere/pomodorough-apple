import Foundation
import OSLog
#if os(iOS)
import BackgroundTasks
#endif

/// Coordinates background catch-up sync (`BGAppRefreshTask`), silent APNs wake
/// delivery, push token registration (`/api/v2/push/register`), and projection
/// divergence telemetry (`/api/v2/sync/divergence`).
@MainActor
final class BackgroundSyncCoordinator {
    nonisolated static let refreshTaskIdentifier = "me.egigoka.pomodorough.sync-refresh"
    // iOS allows 30 seconds of wall time for a silent push and may terminate an
    // app that has not called the completion handler by then.
    nonisolated static let silentWakeDeadline: Duration = .seconds(25)
    private static let logger = Logger(subsystem: "me.egigoka.pomodorough", category: "BackgroundSync")
    private let syncHandler: @MainActor () async -> Bool
    private var hasRegistered = false
    private var currentTokenHex: String?
    var hasAPNsToken: Bool { currentTokenHex != nil }
    private var lastRegisteredKey: String?
    private var registrationGeneration: UInt64 = 0
    private var lastRegistration: Task<Bool, Never>?

    init(syncHandler: @escaping @MainActor () async -> Bool) {
        self.syncHandler = syncHandler
    }

    static func hexEncodedToken(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    static var defaultBuildSandbox: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    static func isAPNsSandbox(
        mobileProvisionData: Data? = defaultMobileProvisionData(),
        defaultSandbox: Bool = defaultBuildSandbox
    ) -> Bool {
        guard let data = mobileProvisionData,
              let env = parseAPSEnvironment(fromMobileProvision: data) else {
            return defaultSandbox
        }
        return env == "development"
    }

    private static func defaultMobileProvisionData() -> Data? {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") else {
            return nil
        }
        return try? Data(contentsOf: url)
    }

    private static func parseAPSEnvironment(fromMobileProvision data: Data) -> String? {
        let startMarker = Data("<plist".utf8)
        let endMarker = Data("</plist>".utf8)
        guard let start = data.range(of: startMarker)?.lowerBound,
              let end = data.range(of: endMarker, in: start..<data.endIndex)?.upperBound else {
            return nil
        }
        let plistData = data.subdata(in: start..<end)
        guard let plist = try? PropertyListSerialization.propertyList(
            from: plistData,
            options: [],
            format: nil
        ) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any] else {
            return nil
        }
        return entitlements["aps-environment"] as? String
    }

    @discardableResult
    func storeAPNsToken(_ tokenData: Data) -> String? {
        let hex = Self.hexEncodedToken(tokenData)
        guard hex.count >= 32 else { return nil }
        currentTokenHex = hex
        return hex
    }

    func clearRegistrationState() {
        registrationGeneration &+= 1
        lastRegisteredKey = nil
    }

    func updateAPNsToken(
        _ tokenData: Data,
        baseURL: URL?,
        accessToken: String?,
        accountID: String = "",
        deviceID: String,
        sandbox: Bool,
        session: URLSession = .shared
    ) async -> Bool {
        guard storeAPNsToken(tokenData) != nil else { return false }
        guard let baseURL, let accessToken, !accessToken.isEmpty else { return false }
        return await registerCurrentTokenIfNeeded(
            baseURL: baseURL,
            accessToken: accessToken,
            accountID: accountID,
            deviceID: deviceID,
            sandbox: sandbox,
            session: session
        )
    }

    /// Registrations run one at a time, in call order, and each sends the token
    /// that is current when its turn comes. Overlapping requests could reach the
    /// server in any order and leave an obsolete token there.
    func registerCurrentTokenIfNeeded(
        baseURL: URL,
        accessToken: String,
        accountID: String = "",
        deviceID: String,
        sandbox: Bool,
        session: URLSession = .shared
    ) async -> Bool {
        guard currentTokenHex != nil, !accessToken.isEmpty, !deviceID.isEmpty else { return false }
        let generation = registrationGeneration
        let previous = lastRegistration
        let registration = Task {
            _ = await previous?.value
            return await sendCurrentToken(
                baseURL: baseURL,
                accessToken: accessToken,
                accountID: accountID,
                deviceID: deviceID,
                sandbox: sandbox,
                session: session,
                generation: generation
            )
        }
        lastRegistration = registration
        return await registration.value
    }

    private func sendCurrentToken(
        baseURL: URL,
        accessToken: String,
        accountID: String,
        deviceID: String,
        sandbox: Bool,
        session: URLSession,
        generation: UInt64
    ) async -> Bool {
        guard registrationGeneration == generation, let hex = currentTokenHex else { return false }
        let key = "\(baseURL.absoluteString)|\(accountID)|\(deviceID)|\(sandbox)|\(hex)"
        if lastRegisteredKey == key { return true }
        let ok = await Self.registerPushToken(
            baseURL: baseURL,
            accessToken: accessToken,
            deviceID: deviceID,
            apnsTokenHex: hex,
            sandbox: sandbox,
            session: session
        )
        if ok && registrationGeneration == generation {
            lastRegisteredKey = key
        }
        return ok
    }

    @discardableResult
    func registerBackgroundTasks() -> Bool {
        guard !hasRegistered else { return true }
        #if os(iOS)
        let ok = Self.registerRefreshTask(coordinator: self)
        hasRegistered = ok
        return ok
        #else
        hasRegistered = true
        return true
        #endif
    }

    func scheduleNextBackgroundSync(after seconds: TimeInterval = 15 * 60) {
        #if os(iOS)
        let request = BGAppRefreshTaskRequest(identifier: Self.refreshTaskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: max(seconds, 60))
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            Self.logger.debug("BGAppRefreshTask submit deferred: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
        }
        #endif
    }

    /// Reports false when the sync does not finish by `deadline`. The sync itself
    /// keeps running, because a foreground refresh may already share it.
    func handleSilentWakeNotification(
        userInfo: [AnyHashable: Any],
        deadline: Duration = silentWakeDeadline
    ) async -> Bool {
        guard let sync = userInfo["sync"] as? [String: Any],
              (sync["type"] as? String) == "sync_v2_head" else {
            return false
        }
        return await withCheckedContinuation { continuation in
            let completion = SilentWakeCompletion(continuation)
            let expiry = Task {
                try? await Task.sleep(for: deadline)
                completion.finish(false)
            }
            Task {
                let synced = await syncHandler()
                expiry.cancel()
                completion.finish(synced)
            }
        }
    }

    @discardableResult
    static func registerPushToken(
        baseURL: URL,
        accessToken: String,
        deviceID: String,
        apnsTokenHex: String,
        sandbox: Bool,
        session: URLSession = .shared
    ) async -> Bool {
        let payload: [String: Any] = [
            "deviceId": deviceID,
            "platform": "apns",
            "token": apnsTokenHex,
            "sandbox": sandbox,
        ]
        return await postAuthorizedJSON(
            url: baseURL.appendingPathComponent("api/v2/push/register"),
            method: "POST",
            accessToken: accessToken,
            payload: payload,
            session: session
        )
    }

    static func reportDivergence(
        baseURL: URL,
        accessToken: String,
        deviceID: String,
        mismatch: EventLogFingerprintMismatch,
        session: URLSession = .shared
    ) async {
        let payload: [String: Any] = [
            "deviceId": deviceID,
            "logEpoch": mismatch.logEpoch,
            "headSeq": mismatch.headSeq,
            "expectedFingerprint": mismatch.expected,
            "localFingerprint": mismatch.actual,
        ]
        await postAuthorizedJSON(
            url: baseURL.appendingPathComponent("api/v2/sync/divergence"),
            method: "POST",
            accessToken: accessToken,
            payload: payload,
            session: session
        )
    }

    #if os(iOS)
    // Nonisolated so BGTaskScheduler's background-queue launchHandler never trips Swift 6 MainActor checks.
    private nonisolated static func registerRefreshTask(coordinator: BackgroundSyncCoordinator) -> Bool {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: refreshTaskIdentifier, using: nil) { task in
            guard let refresh = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            let completion = BackgroundTaskCompletion(refresh)
            let work = Task { @MainActor in
                coordinator.scheduleNextBackgroundSync()
                let succeeded = await coordinator.syncHandler()
                completion.finish(success: succeeded && !Task.isCancelled)
            }
            refresh.expirationHandler = {
                work.cancel()
                completion.finish(success: false)
            }
        }
    }
    #endif

    @discardableResult
    private static func postAuthorizedJSON(
        url: URL,
        method: String,
        accessToken: String,
        payload: [String: Any],
        session: URLSession
    ) async -> Bool {
        do {
            let body = try JSONSerialization.data(withJSONObject: payload)
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
            let (_, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse {
                if (200..<300).contains(http.statusCode) { return true }
                Self.logger.warning("Background endpoint \(url.path, privacy: .public) returned \(http.statusCode)")
                return false
            }
            return false
        } catch {
            Self.logger.warning("Background endpoint \(url.path, privacy: .public) failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            return false
        }
    }
}

/// Resumes a silent wake once, for whichever of the sync or the deadline ends first.
@MainActor
private final class SilentWakeCompletion {
    private var continuation: CheckedContinuation<Bool, Never>?

    init(_ continuation: CheckedContinuation<Bool, Never>) {
        self.continuation = continuation
    }

    func finish(_ synced: Bool) {
        continuation?.resume(returning: synced)
        continuation = nil
    }
}

#if os(iOS)
private final class BackgroundTaskCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private let task: BGAppRefreshTask

    init(_ task: BGAppRefreshTask) {
        self.task = task
    }

    func finish(success: Bool) {
        lock.lock()
        let shouldFinish = !completed
        completed = true
        lock.unlock()
        if shouldFinish {
            task.setTaskCompleted(success: success)
        }
    }
}
#endif

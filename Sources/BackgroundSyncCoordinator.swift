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
    private static let logger = Logger(subsystem: "me.egigoka.pomodorough", category: "BackgroundSync")
    private let syncHandler: @MainActor () async -> Bool
    private var hasRegistered = false

    init(syncHandler: @escaping @MainActor () async -> Bool) {
        self.syncHandler = syncHandler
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

    func handleSilentWakeNotification(userInfo: [AnyHashable: Any]) async -> Bool {
        guard let sync = userInfo["sync"] as? [String: Any],
              (sync["type"] as? String) == "sync_v2_head" else {
            return false
        }
        return await syncHandler()
    }

    static func registerPushToken(
        baseURL: URL,
        accessToken: String,
        deviceID: String,
        apnsTokenHex: String,
        sandbox: Bool,
        session: URLSession = .shared
    ) async {
        let payload: [String: Any] = [
            "deviceId": deviceID,
            "platform": "apns",
            "token": apnsTokenHex,
            "sandbox": sandbox,
        ]
        await postAuthorizedJSON(
            url: baseURL.appendingPathComponent("api/v2/push/register"),
            method: "POST",
            accessToken: accessToken,
            payload: payload,
            session: session
        )
    }

    static func unregisterPushToken(
        baseURL: URL,
        accessToken: String,
        deviceID: String,
        session: URLSession = .shared
    ) async {
        await postAuthorizedJSON(
            url: baseURL.appendingPathComponent("api/v2/push/register"),
            method: "DELETE",
            accessToken: accessToken,
            payload: ["deviceId": deviceID],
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

    private static func postAuthorizedJSON(
        url: URL,
        method: String,
        accessToken: String,
        payload: [String: Any],
        session: URLSession
    ) async {
        do {
            let body = try JSONSerialization.data(withJSONObject: payload)
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
            let (_, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                Self.logger.warning("Background endpoint \(url.path, privacy: .public) returned \(http.statusCode)")
            }
        } catch {
            Self.logger.warning("Background endpoint \(url.path, privacy: .public) failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
        }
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

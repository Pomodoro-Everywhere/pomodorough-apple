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
    static let refreshTaskIdentifier = "me.egigoka.pomodorough.sync-refresh"
    private static let logger = Logger(subsystem: "me.egigoka.pomodorough", category: "BackgroundSync")
    private let syncHandler: @MainActor () async -> Bool

    init(syncHandler: @escaping @MainActor () async -> Bool) {
        self.syncHandler = syncHandler
    }

    func registerBackgroundTasks() {
        #if os(iOS)
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.refreshTaskIdentifier, using: nil) { task in
            guard let refresh = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in
                await self.handleAppRefresh(refresh)
            }
        }
        #endif
    }

    func scheduleNextBackgroundSync(after seconds: TimeInterval = 15 * 60) {
        #if os(iOS)
        let request = BGAppRefreshTaskRequest(identifier: Self.refreshTaskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: max(seconds, 60))
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            Self.logger.debug("BGAppRefreshTask submit deferred: \(error.localizedDescription, privacy: .public)")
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
    private func handleAppRefresh(_ task: BGAppRefreshTask) async {
        scheduleNextBackgroundSync()
        let syncTask = Task { @MainActor in await self.syncHandler() }
        task.expirationHandler = { syncTask.cancel() }
        let succeeded = await syncTask.value
        task.setTaskCompleted(success: succeeded)
    }
    #endif

    private static func postAuthorizedJSON(
        url: URL,
        method: String,
        accessToken: String,
        payload: [String: Any],
        session: URLSession
    ) async {
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        _ = try? await session.data(for: request)
    }
}

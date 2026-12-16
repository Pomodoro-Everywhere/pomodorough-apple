import Foundation
import OSLog
import WatchConnectivity
#if os(watchOS)
import WidgetKit
#endif

/// watchOS side of the sync. The iPhone is the source of truth: this service
/// publishes the latest snapshot and forwards user intents as commands.
/// The last snapshot is cached so the watch still shows state when the phone
/// is temporarily unreachable.
@MainActor
final class WatchSyncService: NSObject, ObservableObject {
    @Published private(set) var snapshot: WatchTimerSnapshot?
    @Published private(set) var isReachable = false
    @Published var commandError: String?

    private let storeKey = "watch-timer-snapshot"
    private var refusalNotices = WatchRefusalNotices()

    override init() {
        super.init()
        if let data = UserDefaults.standard.data(forKey: storeKey) {
            do {
                self.snapshot = try JSONDecoder().decode(WatchTimerSnapshot.self, from: data)
                updateComplication(data)
            } catch {
                // Corrupt cache: drop silently, log once for dev. No Sentry
                // on watchOS (no Sentry dependency); delivery stays silent.
                Self.logOnce(key: "watch-cache-decode", error: error)
            }
        }
        if WCSession.isSupported() {
            WCSession.default.delegate = self
            WCSession.default.activate()
        }
    }

    /// Pull: ask the phone for a fresh snapshot. Called on appear/activation/reachability.
    func requestSync() {
        let session = WCSession.default
        // Unsupported or not-yet-activated sessions are expected here.
        // Activation failures are logged by the delegate, not by each pull.
        guard WCSession.isSupported(), session.activationState == .activated else { return }
        let payload = [WatchSyncKeys.requestSync: true]
        if session.isReachable {
            session.sendMessage(
                payload,
                replyHandler: { @Sendable [weak self] reply in
                    // WC invokes callbacks off-main. Sendable prevents inherited
                    // MainActor isolation; only the decoded snapshot crosses actors.
                    guard let data = reply[WatchSyncKeys.snapshot] as? Data else {
                        Self.logOnce(key: "watch-reply-missing-snapshot")
                        return
                    }
                    let snapshot: WatchTimerSnapshot
                    do {
                        snapshot = try JSONDecoder().decode(WatchTimerSnapshot.self, from: data)
                    } catch {
                        Self.logOnce(key: "watch-reply-decode", error: error)
                        return
                    }
                    Task { @MainActor in
                        self?.ingest(snapshot)
                    }
                },
                errorHandler: { @Sendable error in
                    // Silent delivery preserved: no retry, no user surface.
                    // Log-only (no Sentry on watchOS), deduped to avoid spam.
                    Self.logOnce(key: "watch-request-send", error: error)
                }
            )
        } else {
            do {
                try session.updateApplicationContext(payload)
            } catch {
                // Log-only (no Sentry on watchOS by design); next
                // appear/activation/reachability retries the pull.
                Self.logOnce(key: "watch-request-queue", error: error)
            }
        }
    }

    func send(_ command: WatchTimerCommand) {
        let session = WCSession.default
        let plan = planWatchCommandSend(
            command,
            snapshot: snapshot,
            isActivated: WCSession.isSupported() && session.activationState == .activated,
            isReachable: session.isReachable
        )
        switch plan {
        case .live(let stamped):
            commandError = nil
            sendLive(stamped)
        case .queued(let stamped):
            commandError = nil
            queue(stamped)
        case .fail(let reason):
            presentSendFailure(reason)
        }
    }

    /// Live send with revision-checked fallback, else ordered offline queue.
    private func sendLive(_ command: WatchTimerCommand) {
        guard let data = encoded(command) else { return }
        WCSession.default.sendMessage(
            [WatchSyncKeys.command: data],
            replyHandler: nil,
            errorHandler: { @Sendable [weak self] error in
                // A fallback can arrive after newer live commands.
                // The phone checks the original revision before applying it.
                Self.logOnce(key: "watch-command-send", error: error)
                Task { @MainActor in
                    self?.handleSendError(error, command: command, data: data)
                }
            }
        )
    }

    private func queue(_ command: WatchTimerCommand) {
        guard let data = encoded(command) else { return }
        commandError = nil
        // One transfer per command: the system holds them ordered until the
        // phone is reachable again. Application context keeps only the last
        // dictionary, so queued commands would overwrite each other (and a
        // sync pull would overwrite a queued Pause). Context stays reserved
        // for replaceable state; the phone re-pushes on reachability.
        _ = WCSession.default.transferUserInfo([WatchSyncKeys.command: data])
    }

    private func encoded(_ command: WatchTimerCommand) -> Data? {
        do {
            return try JSONEncoder().encode(command)
        } catch {
            // Log-only (no Sentry on watchOS by design); command is dropped,
            // the phone remains the source of truth.
            Self.logOnce(key: "watch-command-encode", error: error)
            return nil
        }
    }

    private func handleSendError(_ error: Error, command: WatchTimerCommand, data: Data) {
        switch planWatchCommandSendError(command) {
        case .queued:
            commandError = nil
            _ = WCSession.default.transferUserInfo([WatchSyncKeys.command: data])
        case .fail:
            commandError = String(localized: "Could not confirm Start. Check your iPhone before trying again. Start was not queued.")
            requestSync()
        case .live:
            break
        }
    }

    private func presentSendFailure(_ reason: WatchCommandSendFailure) {
        switch reason {
        case .notActivated:
            commandError = String(localized: "iPhone connection is not ready. Try again shortly.")
        case .startRequiresConnection:
            commandError = String(localized: "Connect to your iPhone to start a timer. Start was not queued.")
        case .ungrounded:
            commandError = String(localized: "This timer changed on your iPhone. Refreshing status.")
            Self.logOnce(key: "watch-command-ungrounded")
            requestSync()
        case .liveStartUnconfirmed:
            commandError = String(localized: "Could not confirm Start. Check your iPhone before trying again. Start was not queued.")
            requestSync()
        }
    }
}

extension WatchSyncService: WCSessionDelegate {
    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        if error != nil {
            // Fixed state keys bound log volume without exposing error payloads.
            switch activationState {
            case .notActivated: Self.logOnce(key: "watch-activation-failed-not-activated")
            case .inactive: Self.logOnce(key: "watch-activation-failed-inactive")
            case .activated: Self.logOnce(key: "watch-activation-failed-activated")
            @unknown default: Self.logOnce(key: "watch-activation-failed-unknown")
            }
        }
        let reachable = session.isReachable
        Task { @MainActor [weak self] in
            self?.isReachable = reachable
            self?.requestSync()
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor [weak self] in
            self?.isReachable = reachable
            self?.requestSync()
        }
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any]
    ) {
        if message[WatchSyncKeys.snapshot] != nil {
            storeSnapshot(from: message)
        }
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveApplicationContext applicationContext: [String: Any]
    ) {
        storeSnapshot(from: applicationContext)
    }

    private nonisolated func storeSnapshot(from dictionary: [String: Any]) {
        guard let data = dictionary[WatchSyncKeys.snapshot] as? Data else { return }
        let snapshot: WatchTimerSnapshot
        do {
            snapshot = try JSONDecoder().decode(WatchTimerSnapshot.self, from: data)
        } catch {
            WatchSyncService.logOnce(key: "watch-snapshot-decode", error: error)
            return
        }
        Task { @MainActor [weak self] in
            self?.ingest(snapshot)
        }
    }

    private nonisolated static func logOnce(key: String, error: Error) {
        guard WatchSyncLogDedupe.shouldLog(key: key) else { return }
        Logger(subsystem: "me.egigoka.pomodorough", category: "WatchSync")
            .error("\(key, privacy: .public): operation failed")
    }

    private nonisolated static func logOnce(key: String) {
        guard WatchSyncLogDedupe.shouldLog(key: key) else { return }
        Logger(subsystem: "me.egigoka.pomodorough", category: "WatchSync")
            .error("\(key, privacy: .public)")
    }

    private func updateComplication(_ encoded: Data) {
        #if os(watchOS)
        guard let store = UserDefaults(suiteName: WatchTimerSnapshot.complicationGroup) else {
            Self.logOnce(key: "watch-complication-unavailable")
            return
        }
        let kind = WatchTimerSnapshot.complicationKind
        store.set(encoded, forKey: kind)
        WidgetCenter.shared.reloadTimelines(ofKind: kind)
        #endif
    }

    private func ingest(_ snapshot: WatchTimerSnapshot) {
        // Delayed refresh replies share this path with application-context
        // pushes: reject snapshots older than the adopted one so a late
        // reply cannot resurrect a stale countdown or controls.
        guard shouldAdoptWatchSnapshot(snapshot, over: self.snapshot) else {
            Self.logOnce(key: "watch-snapshot-stale")
            return
        }
        self.snapshot = snapshot
        presentRefusal(in: snapshot)
        do {
            let data = try JSONEncoder().encode(snapshot.forCache)
            UserDefaults.standard.set(data, forKey: storeKey)
            updateComplication(data)
        } catch {
            // Log-only (no Sentry on watchOS by design); in-memory snapshot
            // is already set, only the disk cache for offline launch is lost.
            Self.logOnce(key: "watch-cache-encode", error: error)
        }
    }

    // R55-AP02: a refusal from the phone replaces the silent unchanged
    // snapshot with a short explanation, shown once per refused command.
    private func presentRefusal(in snapshot: WatchTimerSnapshot) {
        switch refusalNotices.notice(for: snapshot) {
        case .explain(let explanation):
            commandError = explanation
        case .keep:
            break
        case .clear:
            commandError = nil
        }
    }
}

// Watch-side delivery note: commands travel live via sendMessage and queued
// via transferUserInfo (ordered, one transfer per command — application
// context keeps only the last dictionary and must stay reserved for
// replaceable state such as snapshot pulls). No Sentry on watchOS by design —
// the Pomodorough-watchOS target does not link the Sentry package
// (see project.yml: Sentry is a dependency of iOS/macOS targets only), so the
// sendMessage errorHandler above stays a thin logOnce wrapper around the
// shared WatchSyncLogDedupe (covered in the macOS/iOS unit-test bundle).
// Start is live-only and reports failures; other commands can be queued.
// The phone is the source of truth and
// re-pushes its snapshot on reachability change. The iOS-side
// WatchSyncService captures its own encode/send failures via SentryCapture
// and handles didReceiveUserInfo for queued commands.
// WCSession itself cannot be driven without a watchOS test host, which this
// project does not have (Pomodorough-watchOS has no test bundle).

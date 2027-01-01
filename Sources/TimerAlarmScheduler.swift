import Foundation
import OSLog

#if os(iOS)
import AlarmKit
import SwiftUI
#endif

#if os(iOS) || os(macOS)
import UserNotifications
#endif

#if os(macOS)
import AppKit
#endif

@MainActor
protocol TimerAlarmScheduling: AnyObject {
    func requestAuthorization() async throws
    func schedule(timerID: String, phase: TimerPhase, duration: TimeInterval) async throws
    func schedule(timerID: String, phase: TimerPhase, duration: TimeInterval, openEnded: Bool) async throws
    func pause(timerID: String) async throws
    func resume(timerID: String, phase: TimerPhase, duration: TimeInterval) async throws
    func resume(timerID: String, phase: TimerPhase, duration: TimeInterval, openEnded: Bool) async throws
    func cancel(timerID: String) async throws
}

extension TimerAlarmScheduling {
    func schedule(timerID: String, phase: TimerPhase, duration: TimeInterval, openEnded: Bool) async throws {
        try await schedule(timerID: timerID, phase: phase, duration: duration)
    }

    func resume(timerID: String, phase: TimerPhase, duration: TimeInterval, openEnded: Bool) async throws {
        try await resume(timerID: timerID, phase: phase, duration: duration)
    }
}

enum TimerAlarmError: LocalizedError {
    case authorizationDenied

    var errorDescription: String? {
        switch self {
        case .authorizationDenied:
            String(localized: "Allow notifications or alarms in Settings to receive timer alerts when Pomodorough is not open.")
        }
    }
}

enum TimerSystemAlarmAuthorizationState: Equatable {
    case unsupported
    case notDetermined
    case authorized
    case denied
}

@MainActor
protocol TimerNotificationBackend: Sendable {
    var isSupported: Bool { get }
    func requestAuthorization() async throws -> Bool
    func canSchedule() async -> Bool
    func schedule(identifier: String, phase: TimerPhase, duration: TimeInterval) async throws
    func schedule(identifier: String, phase: TimerPhase, duration: TimeInterval, openEnded: Bool) async throws
    func remove(identifier: String)
}

extension TimerNotificationBackend {
    func schedule(identifier: String, phase: TimerPhase, duration: TimeInterval, openEnded: Bool) async throws {
        try await schedule(identifier: identifier, phase: phase, duration: duration)
    }
}

@MainActor
protocol TimerSystemAlarmBackend: Sendable {
    var authorizationState: TimerSystemAlarmAuthorizationState { get }
    func requestAuthorization() async throws -> Bool
    func schedule(id: UUID, timerID: String, phase: TimerPhase, duration: TimeInterval) async throws
    func pause(id: UUID) throws
    func resume(id: UUID) throws -> Bool
    func cancel(id: UUID) throws
}

struct SystemTimerNotificationBackend: TimerNotificationBackend {
    var isSupported: Bool {
#if os(iOS) || os(macOS)
        true
#else
        false
#endif
    }

    func requestAuthorization() async throws -> Bool {
        guard !TestAudioSuppression.isEnabled else { return true }
#if os(iOS) || os(macOS)
#if os(macOS)
        _ = MacTimerNotificationCoordinator.shared
#else
        _ = IOSTimerNotificationCoordinator.shared
#endif
        return try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
#else
        false
#endif
    }

    func canSchedule() async -> Bool {
        guard !TestAudioSuppression.isEnabled else { return true }
#if os(iOS) || os(macOS)
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        if status == .authorized || status == .provisional { return true }
#if os(iOS)
        return status == .ephemeral
#else
        return false
#endif
#else
        false
#endif
    }

    func schedule(identifier: String, phase: TimerPhase, duration: TimeInterval) async throws {
        try await schedule(identifier: identifier, phase: phase, duration: duration, openEnded: false)
    }

    func schedule(identifier: String, phase: TimerPhase, duration: TimeInterval, openEnded: Bool) async throws {
        guard !TestAudioSuppression.isEnabled else { return }
#if os(iOS) || os(macOS)
        let content = UNMutableNotificationContent()
        content.title = openEnded ? FlowModePreference.flowLabel : TimerAlarmScheduler.title(for: phase)
        content.body = openEnded
            ? FlowModePreference.softZeroAlertMessage
            : String(localized: "Your next Pomodorough interval is ready.")
        content.sound = Self.notificationSound()
#if os(macOS)
        content.categoryIdentifier = MacTimerNotificationCoordinator.categoryIdentifier
        let coordinator = MacTimerNotificationCoordinator.shared
        coordinator.prepare(identifier: identifier)
#endif
        let request = UNNotificationRequest(
            identifier: identifier,
            content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: max(1, duration), repeats: false)
        )
        do {
            try await UNUserNotificationCenter.current().add(request)
#if os(macOS)
            coordinator.arm(identifier: identifier, duration: duration, loops: !openEnded)
#endif
        } catch {
#if os(macOS)
            coordinator.stop(identifier: identifier)
#endif
            throw error
        }
#endif
    }

    func remove(identifier: String) {
        guard !TestAudioSuppression.isEnabled else { return }
#if os(iOS) || os(macOS)
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
#if os(macOS)
        MacTimerNotificationCoordinator.shared.stop(identifier: identifier)
#endif
#endif
    }

#if os(iOS) || os(macOS)
    private nonisolated static let hasBundledCompletionChime =
        Bundle.main.url(forResource: "CompletionChime", withExtension: "wav") != nil

    nonisolated static func notificationSound() -> UNNotificationSound? {
        guard !TestAudioSuppression.isEnabled else { return nil }
        if hasBundledCompletionChime {
            return UNNotificationSound(named: UNNotificationSoundName("CompletionChime.wav"))
        }
        return .default
    }

    nonisolated static var foregroundPresentationOptions: UNNotificationPresentationOptions {
        TestAudioSuppression.isEnabled ? [.banner, .list] : [.banner, .list, .sound]
    }
#endif
}

#if os(macOS)
@MainActor
private final class MacTimerNotificationCoordinator: NSObject, UNUserNotificationCenterDelegate {
    static let shared = MacTimerNotificationCoordinator()
    static let categoryIdentifier = "pomodorough.timer.complete"

    private static let dismissActionIdentifier = "pomodorough.timer.dismiss"
    private let center = UNUserNotificationCenter.current()
    private var alarmTasks: [String: Task<Void, Never>] = [:]
    private var activeSoundIdentifier: String?
    private var sound: NSSound?

    override private init() {
        super.init()
        center.delegate = self
        let dismissAction = UNNotificationAction(
            identifier: Self.dismissActionIdentifier,
            title: TimerAlarmScheduler.stopSoundTitle
        )
        center.setNotificationCategories([
            UNNotificationCategory(
                identifier: Self.categoryIdentifier,
                actions: [dismissAction],
                intentIdentifiers: [],
                options: [.customDismissAction]
            )
        ])
    }

    func prepare(identifier: String) {
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
        stop(identifier: identifier)
    }

    func arm(identifier: String, duration: TimeInterval, loops: Bool = true) {
        guard !TestAudioSuppression.isEnabled else { return }
        alarmTasks[identifier]?.cancel()
        alarmTasks[identifier] = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(max(1, duration)))
            } catch {
                return
            }
            guard let self, self.alarmTasks.removeValue(forKey: identifier) != nil else { return }
            self.playSound(identifier: identifier, loops: loops)
        }
    }

    func stop(identifier: String) {
        alarmTasks.removeValue(forKey: identifier)?.cancel()
        if activeSoundIdentifier == identifier { stopSound() }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        await dismiss(identifier: response.notification.request.identifier)
    }

    private func dismiss(identifier: String) {
        stop(identifier: identifier)
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
    }

    private func playSound(identifier: String, loops: Bool = true) {
        guard !TestAudioSuppression.isEnabled else { return }
        stopSound()
        let bundledChime = Bundle.main.url(forResource: "CompletionChime", withExtension: "wav")
            .flatMap { NSSound(contentsOf: $0, byReference: true) }
        let sound = bundledChime ?? NSSound(
            contentsOfFile: "/System/Library/Sounds/Glass.aiff",
            byReference: true
        ) ?? NSSound(named: NSSound.Name("Glass"))
        guard let sound else {
            NSSound.beep()
            return
        }
        sound.loops = loops
        activeSoundIdentifier = identifier
        self.sound = sound
        sound.play()
    }

    private func stopSound() {
        sound?.stop()
        sound = nil
        activeSoundIdentifier = nil
    }
}
#endif

#if os(iOS)
@MainActor
final class IOSTimerNotificationCoordinator: NSObject, UNUserNotificationCenterDelegate {
    static let shared = IOSTimerNotificationCoordinator()

    private let center = UNUserNotificationCenter.current()

    override private init() {
        super.init()
        center.delegate = self
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        SystemTimerNotificationBackend.foregroundPresentationOptions
    }
}
#endif

struct SystemTimerAlarmBackend: TimerSystemAlarmBackend {
    var authorizationState: TimerSystemAlarmAuthorizationState {
        guard !TestAudioSuppression.isEnabled else { return .unsupported }
#if os(iOS)
        if #available(iOS 26.0, *) {
            return switch AlarmManager.shared.authorizationState {
            case .notDetermined: .notDetermined
            case .authorized: .authorized
            case .denied: .denied
            @unknown default: .denied
            }
        }
#endif
        return .unsupported
    }

    func requestAuthorization() async throws -> Bool {
        guard !TestAudioSuppression.isEnabled else { return false }
#if os(iOS)
        if #available(iOS 26.0, *) {
            return try await AlarmManager.shared.requestAuthorization() == .authorized
        }
#endif
        return false
    }

    func schedule(id: UUID, timerID: String, phase: TimerPhase, duration: TimeInterval) async throws {
        guard !TestAudioSuppression.isEnabled else { return }
#if os(iOS)
        if #available(iOS 26.0, *) {
            let attributes = AlarmAttributes(
                presentation: AlarmPresentation(
                    alert: Self.alert(for: phase),
                    countdown: AlarmPresentation.Countdown(title: Self.countdownTitle(for: phase))
                ),
                metadata: TimerAlarmMetadata(timerID: timerID, phase: phase.rawValue),
                tintColor: Color(red: 1, green: 96.0 / 255.0, blue: 79.0 / 255.0)
            )
            let configuration = AlarmManager.AlarmConfiguration<TimerAlarmMetadata>.timer(
                duration: max(1, duration),
                attributes: attributes
            )
            _ = try await AlarmManager.shared.schedule(id: id, configuration: configuration)
        }
#endif
    }

    func pause(id: UUID) throws {
        guard !TestAudioSuppression.isEnabled else { return }
#if os(iOS)
        if #available(iOS 26.0, *) {
            let manager = AlarmManager.shared
            guard try manager.alarms.contains(where: { $0.id == id }) else { return }
            try manager.pause(id: id)
        }
#endif
    }

    func resume(id: UUID) throws -> Bool {
        guard !TestAudioSuppression.isEnabled else { return false }
#if os(iOS)
        if #available(iOS 26.0, *) {
            let manager = AlarmManager.shared
            guard try manager.alarms.contains(where: { $0.id == id }) else { return false }
            try manager.resume(id: id)
            return true
        }
#endif
        return false
    }

    func cancel(id: UUID) throws {
        guard !TestAudioSuppression.isEnabled else { return }
#if os(iOS)
        if #available(iOS 26.0, *) {
            let manager = AlarmManager.shared
            guard try manager.alarms.contains(where: { $0.id == id }) else { return }
            try manager.cancel(id: id)
        }
#endif
    }
}

@MainActor
private final class TimerAlarmOperationCoordinator {
    static let shared = TimerAlarmOperationCoordinator()

    private var tails: [String: Task<Void, Never>] = [:]
    private var tokens: [String: UUID] = [:]

    func perform(
        timerID: String,
        operation: @escaping @MainActor () async throws -> Void
    ) async throws {
        let previous = tails[timerID]
        let token = UUID()
        let task = Task<Void, Error> { @MainActor in
            await previous?.value
            try await operation()
        }
        let tail = Task<Void, Never> { @MainActor in
            _ = await task.result
        }
        tails[timerID] = tail
        tokens[timerID] = token
        defer {
            if tokens[timerID] == token {
                tokens.removeValue(forKey: timerID)
                tails.removeValue(forKey: timerID)
            }
        }
        try await task.value
    }
}

@MainActor
final class TimerAlarmScheduler: TimerAlarmScheduling {
    private static let logger = Logger(
        subsystem: "me.egigoka.pomodorough",
        category: "TimerAlarm"
    )

    private let notifications: any TimerNotificationBackend
    private let alarms: any TimerSystemAlarmBackend

    init(
        notifications: any TimerNotificationBackend = SystemTimerNotificationBackend(),
        alarms: any TimerSystemAlarmBackend = SystemTimerAlarmBackend()
    ) {
        self.notifications = notifications
        self.alarms = alarms
#if os(iOS)
        _ = IOSTimerNotificationCoordinator.shared
#endif
    }

    func requestAuthorization() async throws {
        guard notifications.isSupported || alarms.authorizationState != .unsupported else { return }
        let notificationsAllowed: Bool
        do {
            notificationsAllowed = try await notifications.requestAuthorization()
        } catch {
            Self.logger.error("notification authorization failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.captureOnce(key: "timer-alarm-authorization", error: error)
            notificationsAllowed = false
        }
        let alarmsAllowed: Bool
        switch alarms.authorizationState {
        case .notDetermined:
            do {
                alarmsAllowed = try await alarms.requestAuthorization()
            } catch {
                Self.logger.error("alarm authorization failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
                SentryCapture.captureOnce(key: "timer-alarm-authorization", error: error)
                alarmsAllowed = false
            }
        case .authorized:
            alarmsAllowed = true
        case .unsupported, .denied:
            alarmsAllowed = false
        }
        guard notificationsAllowed || alarmsAllowed else {
            throw TimerAlarmError.authorizationDenied
        }
    }

    func schedule(timerID: String, phase: TimerPhase, duration: TimeInterval) async throws {
        try await schedule(timerID: timerID, phase: phase, duration: duration, openEnded: false)
    }

    func schedule(timerID: String, phase: TimerPhase, duration: TimeInterval, openEnded: Bool) async throws {
        let deadline = Date().addingTimeInterval(duration)
        try await TimerAlarmOperationCoordinator.shared.perform(timerID: timerID) { [notifications, alarms] in
            let duration = deadline.timeIntervalSince(Date()).rounded()
            guard notifications.isSupported || alarms.authorizationState != .unsupported else { return }
            if !openEnded, alarms.authorizationState == .authorized,
               let alarmID = Self.alarmID(for: timerID) {
                do {
                    try await alarms.schedule(id: alarmID, timerID: timerID, phase: phase, duration: duration)
                    notifications.remove(identifier: Self.notificationID(for: timerID))
                    return
                } catch {
                    // AlarmKit can fail at fire time (e.g. quota, transient store error).
                    // Fall through to the notification path so the timer still alerts.
                    Self.logger.error("alarm schedule failed, falling back to notification: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
                    SentryCapture.captureOnce(key: "timer-alarm-schedule-fallback", error: error)
                    try? alarms.cancel(id: alarmID)
                }
            }
            guard await notifications.canSchedule() else { throw TimerAlarmError.authorizationDenied }
            let notificationID = Self.notificationID(for: timerID)
            try await notifications.schedule(identifier: notificationID, phase: phase, duration: duration, openEnded: openEnded)
            if let alarmID = Self.alarmID(for: timerID) {
                do {
                    try alarms.cancel(id: alarmID)
                } catch {
                    // R52-AP04: the notification fallback is confirmed scheduled.
                    // Keep it so the timer still alerts; a stale alarm may
                    // duplicate once and is retried on the next alarm operation.
                    Self.logger.error("alarm cleanup failed, keeping notification fallback: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
                    SentryCapture.captureOnce(key: "timer-alarm-cleanup-fallback", error: error)
                }
            }
        }
    }

    func pause(timerID: String) async throws {
        try await TimerAlarmOperationCoordinator.shared.perform(timerID: timerID) { [notifications, alarms] in
            guard notifications.isSupported || alarms.authorizationState != .unsupported else { return }
            notifications.remove(identifier: Self.notificationID(for: timerID))
            if let alarmID = Self.alarmID(for: timerID) {
                try alarms.pause(id: alarmID)
            }
        }
    }

    func resume(timerID: String, phase: TimerPhase, duration: TimeInterval) async throws {
        try await resume(timerID: timerID, phase: phase, duration: duration, openEnded: false)
    }

    func resume(timerID: String, phase: TimerPhase, duration: TimeInterval, openEnded: Bool) async throws {
        let deadline = Date().addingTimeInterval(duration)
        try await TimerAlarmOperationCoordinator.shared.perform(timerID: timerID) { [notifications, alarms] in
            let duration = deadline.timeIntervalSince(Date()).rounded()
            guard notifications.isSupported || alarms.authorizationState != .unsupported else { return }
            if !openEnded, alarms.authorizationState == .authorized,
               let alarmID = Self.alarmID(for: timerID) {
                // Reconcile canonical remaining: resuming would restore AlarmKit's stored
                // remaining time, so replace the alarm with the canonical deadline instead.
                // If the replacement fails, fall through to notifications so the timer still alerts.
                do {
                    try alarms.cancel(id: alarmID)
                    try await alarms.schedule(id: alarmID, timerID: timerID, phase: phase, duration: duration)
                    notifications.remove(identifier: Self.notificationID(for: timerID))
                    return
                } catch {
                    Self.logger.error("alarm resume failed, falling back to notification: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
                    SentryCapture.captureOnce(key: "timer-alarm-schedule-fallback", error: error)
                    try? alarms.cancel(id: alarmID)
                }
            }
            guard await notifications.canSchedule() else { throw TimerAlarmError.authorizationDenied }
            let notificationID = Self.notificationID(for: timerID)
            try await notifications.schedule(identifier: notificationID, phase: phase, duration: duration, openEnded: openEnded)
            if let alarmID = Self.alarmID(for: timerID) {
                do {
                    try alarms.cancel(id: alarmID)
                } catch {
                    // R52-AP04: same keep-fallback policy as schedule.
                    Self.logger.error("alarm cleanup failed, keeping notification fallback: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
                    SentryCapture.captureOnce(key: "timer-alarm-cleanup-fallback", error: error)
                }
            }
        }
    }

    func cancel(timerID: String) async throws {
        try await TimerAlarmOperationCoordinator.shared.perform(timerID: timerID) { [notifications, alarms] in
            guard notifications.isSupported || alarms.authorizationState != .unsupported else { return }
            notifications.remove(identifier: Self.notificationID(for: timerID))
            if let alarmID = Self.alarmID(for: timerID) {
                try alarms.cancel(id: alarmID)
            }
        }
    }

    nonisolated static func alarmID(for timerID: String) -> UUID? {
        guard timerID.hasPrefix("timer-") else { return nil }
        return UUID(uuidString: String(timerID.dropFirst("timer-".count)))
    }

    nonisolated static func notificationID(for timerID: String) -> String {
        "pomodorough.\(timerID)"
    }

    nonisolated static func title(for phase: TimerPhase) -> String {
        switch phase {
        case .focus: String(localized: "Focus complete")
        case .shortBreak: String(localized: "Short break complete")
        case .longBreak: String(localized: "Long break complete")
        }
    }

    nonisolated static var stopSoundTitle: String { String(localized: "Stop sound") }
}

#if os(iOS)
@available(iOS 26.0, *)
private extension SystemTimerAlarmBackend {
    static func countdownTitle(for phase: TimerPhase) -> LocalizedStringResource {
        switch phase {
        case .focus: "Focus"
        case .shortBreak: "Short break"
        case .longBreak: "Long break"
        }
    }

    static func alert(for phase: TimerPhase) -> AlarmPresentation.Alert {
        let title: LocalizedStringResource = switch phase {
        case .focus: "Focus complete"
        case .shortBreak: "Short break complete"
        case .longBreak: "Long break complete"
        }
        if #available(iOS 26.1, *) {
            return AlarmPresentation.Alert(title: title)
        }
        return legacyAlert(title: title)
    }

    @available(iOS, introduced: 26.0, obsoleted: 26.1)
    static func legacyAlert(title: LocalizedStringResource) -> AlarmPresentation.Alert {
        AlarmPresentation.Alert(
            title: title,
            stopButton: AlarmButton(text: "Stop sound", textColor: .white, systemImageName: "stop.circle.fill")
        )
    }
}

#endif

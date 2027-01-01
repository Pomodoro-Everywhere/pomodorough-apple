#if DEBUG
import Foundation
import OSLog
#if os(iOS) && targetEnvironment(simulator)
import SwiftUI
import UIKit
#endif

/// The DEBUG storage reset that iOS UI tests request with
/// `POMODOROUGH_UI_TEST_RESET=1` in the launch environment.
///
/// A UI-test app process is not a test process (it has no XCTest
/// configuration), so it runs on the default storage. In the iOS simulator
/// that is the simulator's app container. On macOS, which is not sandboxed,
/// and on a device it is the user's real profile and Keychain. The reset
/// therefore runs only in the simulator and refuses everywhere else.
///
/// On macOS every UI-test setting would reach the real profile, so a launch
/// with any of them stops before the app builds a store.
enum UITestStorageReset {
    static let environmentKey = "POMODOROUGH_UI_TEST_RESET"
    static let disableAnimationsKey = "POMODOROUGH_UI_TEST_DISABLE_ANIMATIONS"
    static let seedEnvironmentKey = "POMODOROUGH_UI_TEST_SEED"
    static let skipOnboardingKey = "POMODOROUGH_UI_TEST_SKIP_ONBOARDING"

    enum Decision: Equatable {
        case notRequested
        case reset
        case refused
    }

    /// Fixed at compile time, so no launch setting can turn it on.
    static var runsInSimulator: Bool {
#if targetEnvironment(simulator)
        true
#else
        false
#endif
    }

    static func decision(environment: [String: String], runsInSimulator: Bool) -> Decision {
        guard environment[environmentKey] == "1" else { return .notRequested }
        return runsInSimulator ? .reset : .refused
    }

    /// Every UI-test launch setting starts with this prefix.
    static let uiTestEnvironmentPrefix = "POMODOROUGH_UI_TEST_"

    enum LaunchDecision: Equatable {
        case allowed
        case refused
    }

    /// Fixed at compile time, so no launch setting can turn it off.
    static var runsOnMac: Bool {
#if os(macOS)
        true
#else
        false
#endif
    }

    /// A macOS UI-tested app would run every UI-test setting against the real
    /// profile, for example the room store reading `iroh-rooms-v1.json`.
    /// No macOS UI-test target exists, so any UI-test setting there is refused.
    static func launchDecision(environment: [String: String], runsOnMac: Bool) -> LaunchDecision {
        guard runsOnMac else { return .allowed }
        let requested = environment.keys.contains { $0.hasPrefix(uiTestEnvironmentPrefix) }
        return requested ? .refused : .allowed
    }

    @MainActor
    static func applyIfRequested(environment: [String: String]) {
        if launchDecision(environment: environment, runsOnMac: runsOnMac) == .refused {
            preconditionFailure("UI-test settings on macOS would use the real profile; no macOS UI-test target exists.")
        }
        switch decision(environment: environment, runsInSimulator: runsInSimulator) {
        case .notRequested:
            return
        case .refused:
            Logger(subsystem: "me.egigoka.pomodorough", category: "PomodoroughApp")
                .error("ui-test reset refused: it runs only in the iOS simulator")
        case .reset:
#if targetEnvironment(simulator)
            resetDefaultStorage()
            if environment[skipOnboardingKey] == "1" {
                DefaultStorageLocation.defaults.set(true, forKey: "permission-introduction-completed-v1")
            }
            applySeedIfRequested(environment: environment)
#else
            preconditionFailure("ui-test reset outside the simulator; it would wipe the real profile.")
#endif
        }
#if os(iOS) && targetEnvironment(simulator)
        UIView.setAnimationsEnabled(environment[disableAnimationsKey] != "1")
#endif
    }

#if targetEnvironment(simulator)
    @MainActor
    private static func resetDefaultStorage() {
        DefaultStorageLocation.removeDefaults()
        do {
            try KeychainStore().delete()
        } catch {
            PomodoroughApp.uiTestResetFailed(error, step: "keychain-delete")
        }
        do {
            try IrohRoomStore.resetDefaultStorage()
        } catch {
            PomodoroughApp.uiTestResetFailed(error, step: "room-store-reset")
        }
        AppModel.resetDefaultDurableStorage()
    }

    private struct SeedPayload: Decodable {
        struct SeedHistory: Decodable {
            let taskIndex: Int?
            let durationMinutes: Int?
            let elapsedMinutes: Int?
            let status: String?
            let completedAgoMinutes: Int?
        }

        /// The account that last used this device; the app starts signed out.
        let accountEmail: String?
        let tasks: [String]?
        let selectedTaskIndex: Int?
        let history: [SeedHistory]?
    }

    @MainActor
    private static func applySeedIfRequested(environment: [String: String]) {
        guard let raw = environment[seedEnvironmentKey], let data = raw.data(using: .utf8) else { return }
        do {
            let payload = try JSONDecoder().decode(SeedPayload.self, from: data)
            let state = seededState(from: payload, now: Date())
            try AppModel.seedDefaultDurableStorage(state)
        } catch {
            PomodoroughApp.uiTestResetFailed(error, step: "seed-state")
        }
    }

    private static func seededState(from payload: SeedPayload, now: Date) -> PersistedTimerState {
        var state = PersistedTimerState.fresh()
        state.cachedUser = payload.accountEmail.map {
            User(id: "ui-seed-account", email: $0, name: "UI seed", avatarUrl: "")
        }
        let tasks = (payload.tasks ?? []).compactMap { FocusTask(title: $0) }
        state.tasks = tasks
        state.knownTasks = tasks
        if let index = payload.selectedTaskIndex, tasks.indices.contains(index) {
            state.selectedTaskID = tasks[index].id
            state.canonicalSelectedTask = CanonicalSelectedTask(taskID: tasks[index].id)
        }
        state.history = (payload.history ?? []).enumerated().map { offset, item in
            let taskID = item.taskIndex.flatMap { tasks.indices.contains($0) ? tasks[$0].id.uuidString : nil }
            let plannedMs = Int64((item.durationMinutes ?? 25) * 60_000)
            let elapsedMs = item.elapsedMinutes.map { Int64($0 * 60_000) }
            let agoMinutes = item.completedAgoMinutes ?? ((offset + 1) * 5)
            let completedAt = now.addingTimeInterval(-Double(agoMinutes * 60))
            return HistoryItem(
                id: "ui-seed-history-\(offset)",
                timerId: "ui-seed-timer-\(offset)",
                commandId: nil,
                taskId: taskID,
                phase: .focus,
                status: item.status ?? CanonicalTimerStatus.completed.rawValue,
                plannedDurationMs: plannedMs,
                completedAt: completedAt,
                endedAt: nil,
                elapsedMs: elapsedMs
            )
        }
        return state
    }
#endif

#if os(iOS) && targetEnvironment(simulator)
    struct RuntimeResetRequest: Decodable {
        let environment: [String: String]
        let contentSize: String?
        let resetToken: String?
    }

    static func parseRuntimeResetURL(_ url: URL) -> RuntimeResetRequest? {
        guard url.scheme == "pomodorough", url.host == "ui-test-reset",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let encoded = items.first(where: { $0.name == "payload" })?.value else {
            return nil
        }
        var base64 = encoded.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder != 0 { base64 += String(repeating: "=", count: 4 - remainder) }
        guard let data = Data(base64Encoded: base64) else { return nil }
        return try? JSONDecoder().decode(RuntimeResetRequest.self, from: data)
    }

    @MainActor
    static func applyRuntimeReset(_ request: RuntimeResetRequest) -> DynamicTypeSize? {
        for key in ProcessInfo.processInfo.environment.keys
        where key.hasPrefix(uiTestEnvironmentPrefix) && key != IrohEndpointNetworkDefault.uiTestEnvironmentKey {
            unsetenv(key)
        }
        for (key, value) in request.environment {
            setenv(key, value, 1)
        }
        applyIfRequested(environment: ProcessInfo.processInfo.environment)
        let override = contentSizeOverride(for: request.contentSize)
        UIView.performWithoutAnimation {
            for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
                for window in scene.windows {
                    window.endEditing(true)
                    window.rootViewController?.dismiss(animated: false)
                    if let category = override?.0 {
                        window.traitOverrides.preferredContentSizeCategory = category
                    }
                }
            }
        }
        return override?.1
    }

    @MainActor
    static func publishResetAck(token: String?) {
        guard let token, !token.isEmpty else { return }
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for window in scene.windows {
                window.accessibilityIdentifier = "pomodorough-reset-\(token)"
            }
        }
    }

    private static func contentSizeOverride(for raw: String?) -> (UIContentSizeCategory, DynamicTypeSize)? {
        switch raw {
        case "UICTContentSizeCategoryXS": return (.extraSmall, .xSmall)
        case "UICTContentSizeCategoryS": return (.small, .small)
        case "UICTContentSizeCategoryM": return (.medium, .medium)
        case "UICTContentSizeCategoryL": return (.large, .large)
        case "UICTContentSizeCategoryXL": return (.extraLarge, .xLarge)
        case "UICTContentSizeCategoryXXL": return (.extraExtraLarge, .xxLarge)
        case "UICTContentSizeCategoryXXXL": return (.extraExtraExtraLarge, .xxxLarge)
        case "UICTContentSizeCategoryAccessibilityM": return (.accessibilityMedium, .accessibility1)
        case "UICTContentSizeCategoryAccessibilityL": return (.accessibilityLarge, .accessibility2)
        case "UICTContentSizeCategoryAccessibilityXL": return (.accessibilityExtraLarge, .accessibility3)
        case "UICTContentSizeCategoryAccessibilityXXL": return (.accessibilityExtraExtraLarge, .accessibility4)
        case "UICTContentSizeCategoryAccessibilityXXXL": return (.accessibilityExtraExtraExtraLarge, .accessibility5)
        default: return nil
        }
    }
#endif
}
#endif

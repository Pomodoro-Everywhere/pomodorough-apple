import SwiftUI
import OSLog
#if os(iOS)
import UIKit
#endif

@main
struct PomodoroughApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var model: AppModel
#if DEBUG && os(iOS) && targetEnvironment(simulator)
    @State private var uiTestResetGeneration = 0
    @State private var uiTestDynamicTypeSize: DynamicTypeSize?
    @State private var uiTestPendingResetToken: String?
#endif
#if os(macOS)
    @StateObject private var menuBarClock = MenuBarTimerClock()
    @AppStorage(MenuBarTimerDisplay.defaultsKey, store: DefaultStorageLocation.defaults)
    private var menuBarDisplay = MenuBarTimerDisplay.current
    @State private var sectionRequests = MacOSSectionRequests()
#endif

    init() {
        SentrySetup.startIfConfigured()
#if DEBUG
        UITestStorageReset.applyIfRequested(environment: ProcessInfo.processInfo.environment)
        let roomStore = UITestUnavailableRoomSecretStore.roomStore(environment: ProcessInfo.processInfo.environment)
        let appModel = AppModel(roomStore: roomStore)
        appModel.presentUITestConflictIfRequested(environment: ProcessInfo.processInfo.environment)
#else
        let appModel = AppModel()
#endif
#if os(macOS)
        appModel.observeApplicationTermination()
#endif
        _model = State(initialValue: appModel)
    }

    var body: some Scene {
        WindowGroup(id: "main") {
            rootContent
        }
#if os(macOS)
        .defaultSize(width: 920, height: 760)
        .windowToolbarStyle(.unified)
        .windowResizability(.contentMinSize)
        .commands { MacOSAppCommands(model: model, sectionRequests: sectionRequests) }
#endif
#if os(macOS)
        MenuBarExtra {
            MenuBarTimerMenu(model: model)
        } label: {
            MenuBarTimerLabel(model: model, date: menuBarClock.date, display: menuBarDisplay)
        }
        .menuBarExtraStyle(.menu)
#endif
    }

    private var rootContent: some View {
        RootView(model: model)
#if DEBUG && os(iOS) && targetEnvironment(simulator)
            .id(uiTestResetGeneration)
            .modifier(OptionalDynamicTypeSizeModifier(size: uiTestDynamicTypeSize))
#endif
#if os(iOS)
            .modifier(TimerLiveActivityModifier(model: model))
#else
            .environment(sectionRequests)
#endif
            .task(id: taskResetID) {
                model.setSceneActive(scenePhase == .active)
                await model.restore()
#if DEBUG && os(iOS) && targetEnvironment(simulator)
                UITestStorageReset.publishResetAck(token: uiTestPendingResetToken)
#endif
            }
            .onOpenURL { handleIncomingURL($0) }
            .onChange(of: scenePhase) { _, phase in
                handleScenePhaseChange(phase)
            }
#if os(iOS)
            .onReceive(
                NotificationCenter.default.publisher(
                    for: UIApplication.didReceiveMemoryWarningNotification
                )
            ) { _ in
                // S1 OOM relief: drop cached WasmKit runtimes under
                // pressure; next sync lazily reloads them.
                model.releaseMemoryPressure()
            }
#endif
    }

    private var taskResetID: Int {
#if DEBUG && os(iOS) && targetEnvironment(simulator)
        uiTestResetGeneration
#else
        0
#endif
    }

    @MainActor
    private func handleIncomingURL(_ url: URL) {
#if DEBUG && os(iOS) && targetEnvironment(simulator)
        if let request = UITestStorageReset.parseRuntimeResetURL(url) {
            performUITestRuntimeReset(request)
            return
        }
#endif
        Self.handleGoogleSignInURL(url, model: model)
    }

    @MainActor
    private func handleScenePhaseChange(_ phase: ScenePhase) {
        let isActive = phase == .active
        if phase == .background {
            model.completeTaskDeletionLeavingForeground()
        }
        model.setSceneActive(isActive)
        if isActive {
            Task { await model.refreshAfterForeground() }
        }
    }

    @MainActor
    @discardableResult
    static func handleGoogleSignInURL(_ url: URL, model: AppModel) -> Bool {
        model.handleGoogleSignInURL(url)
    }

    // Test seam: DEBUG UI-test reset keeps its outcome (reset continues) and
    // captures Error-only (Keychain/file error, never tokens or room data).
    static func uiTestResetFailed(_ error: Error, step: String) {
        Logger(subsystem: "me.egigoka.pomodorough", category: "PomodoroughApp")
            .error("ui-test reset \(step, privacy: .public) failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
        SentryCapture.capture(error)
    }

#if DEBUG && os(iOS) && targetEnvironment(simulator)
    @MainActor
    private func performUITestRuntimeReset(_ request: UITestStorageReset.RuntimeResetRequest) {
        uiTestDynamicTypeSize = UITestStorageReset.applyRuntimeReset(request)
        uiTestPendingResetToken = request.resetToken
        let env = ProcessInfo.processInfo.environment
        let roomStore = UITestUnavailableRoomSecretStore.roomStore(environment: env)
        let fresh = AppModel(roomStore: roomStore)
        fresh.presentUITestConflictIfRequested(environment: env)
        model = fresh
        uiTestResetGeneration += 1
    }
#endif
}

#if DEBUG && os(iOS) && targetEnvironment(simulator)
private struct OptionalDynamicTypeSizeModifier: ViewModifier {
    let size: DynamicTypeSize?

    func body(content: Content) -> some View {
        if let size {
            content.environment(\.dynamicTypeSize, size)
        } else {
            content
        }
    }
}
#endif

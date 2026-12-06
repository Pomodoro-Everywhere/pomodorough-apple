import SwiftUI
import OSLog
#if os(iOS)
import UIKit
#endif

@main
struct PomodoroughApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var model: AppModel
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
            RootView(model: model)
#if os(iOS)
                .modifier(TimerLiveActivityModifier(model: model))
#else
                .environment(sectionRequests)
#endif
                .task {
                    model.setSceneActive(scenePhase == .active)
                    await model.restore()
                }
                .onOpenURL { Self.handleGoogleSignInURL($0, model: model) }
                .onChange(of: scenePhase) { _, phase in
                    let isActive = phase == .active
                    if phase == .background {
                        model.completeTaskDeletionLeavingForeground()
                    }
                    model.setSceneActive(isActive)
                    if isActive {
                        Task { await model.refreshAfterForeground() }
                    }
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
}

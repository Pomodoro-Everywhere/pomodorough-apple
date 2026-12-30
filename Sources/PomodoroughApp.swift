import SwiftUI
import OSLog
#if os(iOS)
import UIKit
#endif

#if os(macOS)
@MainActor
private final class MacStartup: ObservableObject {
    @Published private(set) var model: AppModel?

    init() {
        let startup = Task {
            let store = await PomodoroughApp.loadRooms {
#if DEBUG
                UITestUnavailableRoomSecretStore.roomStore(environment: ProcessInfo.processInfo.environment)
#else
                IrohRoomStore()
#endif
            }
            let appModel = AppModel(roomStore: store)
#if DEBUG
            appModel.presentUITestConflictIfRequested(environment: ProcessInfo.processInfo.environment)
#endif
            appModel.observeApplicationTermination()
            appModel.registerStartFocusIntent()
            model = appModel
            return StartFocusAppIntent.execute
        }
        StartFocusAppIntent.execute = { text in
            guard let execute = await startup.value, !Task.isCancelled else {
                return .rejected(String(localized: "Pomodorough is not ready yet."))
            }
            return await execute(text)
        }
    }
}
#endif

#if os(iOS)
@MainActor
final class RemoteNotificationAppDelegate: NSObject, UIApplicationDelegate {
    private weak var model: AppModel?
    private var pendingTokenData: Data?

    func bind(model: AppModel) {
        self.model = model
        if let pending = pendingTokenData {
            pendingTokenData = nil
            Task { @MainActor in
                await model.handleRemoteNotificationToken(pending)
            }
        }
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            application.registerForRemoteNotifications()
        }
        return true
    }

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        guard let model else {
            pendingTokenData = deviceToken
            return
        }
        Task { @MainActor in
            await model.handleRemoteNotificationToken(deviceToken)
        }
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        Logger(subsystem: "me.egigoka.pomodorough", category: "PomodoroughApp")
            .error("APNs registration failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
    }

    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        guard let model else {
            completionHandler(.noData)
            return
        }
        Task { @MainActor in
            let handled = await model.handleSilentWakeNotification(userInfo: userInfo)
            completionHandler(handled ? .newData : .noData)
        }
    }
}
#endif

@main
struct PomodoroughApp: App {
#if os(iOS)
    @UIApplicationDelegateAdaptor(RemoteNotificationAppDelegate.self) private var appDelegate
#endif
    @Environment(\.scenePhase) private var scenePhase
#if os(macOS)
    @StateObject private var startup = MacStartup()

    // A saved room can require a blocking Keychain prompt before any window exists.
    static func loadRooms(_ load: @escaping @Sendable () -> IrohRoomStore) async -> IrohRoomStore {
        await Task.detached(priority: .userInitiated, operation: load).value
    }
#else
    @State private var model: AppModel
#endif
#if DEBUG && os(iOS) && targetEnvironment(simulator)
    @State private var uiTestResetGeneration = 0
    @State private var uiTestDynamicTypeSize: DynamicTypeSize?
    @State private var uiTestPendingResetToken: String?
#endif
#if os(macOS)
    @State private var sectionRequests = MacOSSectionRequests()
#endif

    init() {
        SentrySetup.startIfConfigured()
#if DEBUG
        UITestStorageReset.applyIfRequested(environment: ProcessInfo.processInfo.environment)
#endif
#if os(iOS)
#if DEBUG
        let environment = ProcessInfo.processInfo.environment
        let roomStore = UITestUnavailableRoomSecretStore.roomStore(environment: environment)
        let appModel = UITestSignInStub.model(environment: environment, roomStore: roomStore)
        appModel.presentUITestConflictIfRequested(environment: environment)
#else
        let appModel = AppModel()
#endif
        appModel.registerWidgetActions()
        appModel.registerStartFocusIntent()
        appModel.registerBackgroundSync()
        _model = State(initialValue: appModel)
        appDelegate.bind(model: appModel)
#endif
    }

    var body: some Scene {
        WindowGroup(id: "main") {
#if os(macOS)
            if let model = startup.model {
                rootContent(model)
            } else {
                ProgressView()
            }
#else
            rootContent(model)
#endif
        }
#if os(macOS)
        .defaultSize(width: 920, height: 760)
        .windowToolbarStyle(.unified)
        .windowResizability(.contentMinSize)
        .commands {
            if let model = startup.model {
                MacOSAppCommands(model: model, sectionRequests: sectionRequests)
            }
        }
#endif
#if os(macOS)
        MenuBarExtra {
            if let model = startup.model {
                MenuBarTimerMenu(model: model).fontDesign(.rounded)
            } else {
                ProgressView()
            }
        } label: {
            if let model = startup.model {
                MenuBarTimerLiveLabel(model: model)
            } else {
                Image(systemName: "timer")
            }
        }
        .menuBarExtraStyle(.window)
#endif
    }

    private func rootContent(_ model: AppModel) -> some View {
        RootView(model: model)
            .fontDesign(.rounded)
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
            .onOpenURL { handleIncomingURL($0, model: model) }
            .onChange(of: scenePhase) { _, phase in
                handleScenePhaseChange(phase, model: model)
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
    private func handleIncomingURL(_ url: URL, model: AppModel) {
#if DEBUG && os(iOS) && targetEnvironment(simulator)
        if let request = UITestStorageReset.parseRuntimeResetURL(url) {
            performUITestRuntimeReset(request)
            return
        }
#endif
        Self.handleGoogleSignInURL(url, model: model)
    }

    @MainActor
    private func handleScenePhaseChange(_ phase: ScenePhase, model: AppModel) {
        let isActive = phase == .active
        if phase == .background {
            model.completeTaskDeletionLeavingForeground()
            model.scheduleBackgroundSync()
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
        let fresh = UITestSignInStub.model(environment: env, roomStore: roomStore)
        fresh.presentUITestConflictIfRequested(environment: env)
        fresh.registerWidgetActions()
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

import SwiftUI

extension EnvironmentValues {
    @Entry var mainTabSelection: Binding<MainTab> = .constant(.today)
}

struct IOSNavigationState: Equatable, Sendable {
    var selectedTab: MainTab = .today
    var showingSettings = false

    var activeTab: MainTab {
        showingSettings ? .settings : selectedTab
    }

    mutating func open(_ section: MainTab) {
        if section == .settings {
            showingSettings = true
        } else {
            showingSettings = false
            selectedTab = section
        }
    }

    mutating func dismissSettings() {
        showingSettings = false
    }
}

struct MainContainer: View {
    let model: AppModel
    @State private var focusedTimer = false
    @State private var backToItBreakPhase: TimerPhase?
    @AppStorage(DeviceRole.storageKey, store: DefaultStorageLocation.defaults)
    private var role = DeviceRole.full
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
#if os(iOS)
    @State private var navigation = IOSNavigationState()
#else
    @State private var destinationState = MacOSDestinationState()
#endif

    private var activeTab: MainTab {
#if os(iOS)
        navigation.activeTab
#else
        destinationState.selectedTab
#endif
    }

    var body: some View {
        roleContent
            .environment(\.portraitTimerFocus, $focusedTimer)
            .environment(\.mainTabSelection, tabSelectionBinding)
            .environment(\.openAccount, OpenAccountAction { openSection(.settings) })
            .onOpenURL { url in
                if let route = Self.route(for: url, model: model) {
                    openSection(route)
                }
            }
            .modifier(SessionFeedback(
                model: model,
                selectedTab: activeTab,
                role: role,
                backToItBreakPhase: $backToItBreakPhase
            ))
            .modifier(BreakNightScheme(model: model, backToItBreakPhase: backToItBreakPhase))
            .onChange(of: role) { previous, current in
                if previous != .full, current == .full {
                    let next = Self.tabAfterExitingDeviceRole(currentTab: activeTab)
                    if next != activeTab { openSection(next) }
                }
            }
            .disabled(model.isHistoryResolutionBlocking)
            .confirmationDialog(
                "Switch to \(model.pendingAccountSwitchUser?.email ?? "this account")?",
                isPresented: Binding(
                    get: { model.pendingAccountSwitchUser != nil },
                    set: { _ in }
                )
            ) {
                Button("Switch and remove local data", role: .destructive) {
                    Task { await model.confirmAccountSwitch() }
                }
                Button("Cancel account switch", role: .cancel) {
                    Task { await model.cancelAccountSwitch() }
                }
            } message: {
                Text("Switching removes this device's previous timer, tasks, history, settings, and queued changes. Cancel keeps the previous workspace on this device and signs out of the new account.")
            }
    }

    /// Maps both current and legacy `pomodorough://` routes to Today, Mountains, or Settings.
    @discardableResult
    static func route(for url: URL, model: AppModel) -> MainTab? {
        guard url.scheme == "pomodorough", let host = url.host?.lowercased() else { return nil }
        switch host {
        case "timer":
            _ = handleTimerURL(url, model: model)
            return .today
        case "today", "tasks":
            return .today
        case "history", "mountains":
            return .mountains
        case "settings", "pattern", "sync", "network", "account":
            return .settings
        default:
            return nil
        }
    }

    @discardableResult
    static func handleTimerURL(_ url: URL, model: AppModel) -> Bool {
        guard url.scheme == "pomodorough", url.host == "timer" else { return false }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if items.contains(where: { $0.name == "toggle" }) {
            model.toggleTimer()
        } else if let action = items.first(where: { $0.name == "action" })?.value {
            switch action {
            case "finish": model.finish()
            case "cancel": model.cancel()
            case "skip": model.skipSelectedPhase()
            default: break
            }
        }
        return true
    }

    private var tabSelectionBinding: Binding<MainTab> {
#if os(iOS)
        Binding(
            get: { navigation.activeTab },
            set: { openSection($0) }
        )
#else
        destinationBinding(\.selectedTab)
#endif
    }

    private func openSection(_ section: MainTab) {
#if os(iOS)
        navigation.open(section)
#else
        destinationState.selectedTab = section
#endif
    }

    static func tabAfterExitingDeviceRole(currentTab: MainTab) -> MainTab {
        currentTab == .settings ? .today : currentTab
    }

    private func returnToEverything() {
        let next = Self.tabAfterExitingDeviceRole(currentTab: activeTab)
        if next != activeTab { openSection(next) }
        role = .full
    }

    /// The role only changes what this device shows; it never sends a command.
    @ViewBuilder
    private var roleContent: some View {
        switch role {
        case .full: platformContent
        case .dial: DeviceClockScreen(model: model, leave: returnToEverything)
        case .remote: DeviceRemoteScreen(model: model, leave: returnToEverything)
        }
    }

    @ViewBuilder
    private var platformContent: some View {
#if os(iOS)
        iOSContent
#else
        macOSContent
#endif
    }

#if os(iOS)
    private var iOSContent: some View {
        TabView(selection: $navigation.selectedTab) {
            Tab("Today", systemImage: "timer", value: MainTab.today) {
                NavigationStack {
                    TodayScreen(
                        model: model,
                        openSettings: { openSection(.settings) }
                    )
                    .toolbar(.hidden, for: .navigationBar)
                }
            }
            Tab("Mountains", systemImage: "mountain.2", value: MainTab.mountains) {
                NavigationStack {
                    MountainsScreen(model: model, openToday: { openSection(.today) })
                        .safeAreaInset(edge: .bottom, spacing: 0) { MiniTimer(model: model) }
                }
            }
        }
        .sheet(isPresented: $navigation.showingSettings) {
            NavigationStack {
                ServicePatternScreen(model: model)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { navigation.dismissSettings() }
                        }
                    }
            }
        }
        .onChange(of: navigation.showingSettings) { _, isShowing in
            if isShowing { model.pendingTaskDeletion.flush() }
        }
        .onChange(of: navigation.selectedTab) { _, tab in
            if tab != .today { model.pendingTaskDeletion.flush() }
        }
        .animation(reduceMotion ? nil : .default, value: navigation.selectedTab)
    }
#endif

#if os(macOS)
    private var macOSContent: some View {
        macOSDestination
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if destinationState.selectedTab != .today { MiniTimer(model: model) }
            }
            .animation(reduceMotion ? nil : .default, value: destinationState.selectedTab)
            .navigationTitle(MacOSSectionTitle.title(for: destinationState.selectedTab))
            .focusedSceneValue(\.macOSDestination, destinationState)
            .adoptsRequestedSection(into: destinationState)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    macOSNavigation
                }
            }
    }

    @ViewBuilder
    private var macOSDestination: some View {
        switch destinationState.selectedTab {
        case .today:
            NavigationStack {
                TodayScreen(
                    model: model,
                    openSettings: { destinationState.selectedTab = .settings }
                )
            }
        case .mountains:
            NavigationStack {
                MountainsScreen(model: model, openToday: { destinationState.selectedTab = .today })
            }
        case .settings:
            NavigationStack {
                ServicePatternScreen(model: model)
            }
        }
    }

    private func destinationBinding<Value>(
        _ keyPath: ReferenceWritableKeyPath<MacOSDestinationState, Value>
    ) -> Binding<Value> {
        Binding(
            get: { destinationState[keyPath: keyPath] },
            set: { destinationState[keyPath: keyPath] = $0 }
        )
    }

    private var macOSNavigation: some View {
        Picker("Section", selection: destinationBinding(\.selectedTab)) {
            Text("Today").tag(MainTab.today)
            Text("Mountains").tag(MainTab.mountains)
            Text("Settings").tag(MainTab.settings)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .accessibilityLabel("Section")
        .help("Navigate between Today, Mountains, and Settings")
    }
#endif
}

#if DEBUG
#Preview {
    MainContainer(model: AppModel.preview(.populated))
        .environment(PendingTaskDeletion())
}
#endif

import SwiftUI

struct SyncToolbarBottomPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Leading navigation-bar slot on mobile primary routes. Sync is quiet, so
/// the slot is empty unless the portrait Timer hides its tab bar; then it
/// holds the compact icon-only "Show tabs" button so `.primaryAction` /
/// `.topBarTrailing` keeps only Account and 375pt phones never crowd at
/// large text (R56-AP08).
enum PrimaryRouteLeadingToolbarKind: Equatable, Sendable {
    case empty
    case showTabs
}

/// Where a primary route shows the sync attention banner. The Timer places
/// it inside its own layout so the dial makes room for it.
enum SyncAttentionPlacement: Equatable, Sendable {
    case belowTopBar
    case insideScreen
}

struct PrimaryRouteShowTabsAction: Sendable {
    static let accessibilityIdentifier = "timer.show-tabs"
    static let symbolName = "menubar.dock.rectangle"
    let perform: @MainActor @Sendable () -> Void

    static var accessibilityLabel: String {
        String(localized: "timer.show-tabs", defaultValue: "Show tabs")
    }
}

enum PrimaryRouteToolbarLayout {
    static func leadingItem(hasShowTabsAction: Bool) -> PrimaryRouteLeadingToolbarKind {
        hasShowTabsAction ? .showTabs : .empty
    }

    /// The Account button carries a badge for a sync attention and nothing
    /// else.
    static func accountSymbol(needsAttention: Bool) -> String {
        needsAttention ? "person.crop.circle.badge.exclamationmark" : "person.crop.circle"
    }
}

private struct PrimaryRouteShowTabsActionKey: EnvironmentKey {
    static let defaultValue: PrimaryRouteShowTabsAction? = nil
}

extension EnvironmentValues {
    var primaryRouteShowTabsAction: PrimaryRouteShowTabsAction? {
        get { self[PrimaryRouteShowTabsActionKey.self] }
        set { self[PrimaryRouteShowTabsActionKey.self] = newValue }
    }
}

private struct PrimaryRouteAccountToolbar: ViewModifier {
    let model: AppModel
    let attentionPlacement: SyncAttentionPlacement
    @Environment(\.primaryRouteShowTabsAction) private var showTabsAction
    @State private var showsAccount = false
    @AppStorage(DeviceRole.storageKey, store: DefaultStorageLocation.defaults)
    private var role = DeviceRole.full

    func body(content: Content) -> some View {
#if os(iOS)
        pageWithAttention(content)
            .environment(\.openAccount, OpenAccountAction { showsAccount = true })
            .toolbar {
                if PrimaryRouteToolbarLayout.leadingItem(hasShowTabsAction: showTabsAction != nil) == .showTabs {
                    ToolbarItem(placement: .navigation) {
                        showTabsButton
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    HStack {
                        if DeviceRole.offersClock(role: role, startedElsewhere: model.activeTimerStartedElsewhere) {
                            ShowAsClockButton()
                        }
                        accountButton
                    }
                    .background { bottomMeasurement }
                }
            }
            .sheet(isPresented: $showsAccount) {
                AccountView(model: model)
            }
            .onChange(of: showsAccount) { _, isShown in
                // Account covers the Tasks screen, so the undo window ends.
                if isShown { model.pendingTaskDeletion.flush() }
            }
#else
        pageWithAttention(content)
#endif
    }

    /// The banner sits in the page flow below the top bar, never over the
    /// page's own content.
    private func pageWithAttention(_ content: Content) -> some View {
        VStack(spacing: 0) {
            if attentionPlacement == .belowTopBar, model.syncAttention != nil {
                SyncAttentionBanner(model: model)
                    .padding([.horizontal, .top])
            }
            content
        }
        .animateChange(of: model.syncAttention)
    }

    @ViewBuilder
    private var showTabsButton: some View {
        if let showTabsAction {
            Button {
                showTabsAction.perform()
            } label: {
                Label(
                    PrimaryRouteShowTabsAction.accessibilityLabel,
                    systemImage: PrimaryRouteShowTabsAction.symbolName
                )
                .labelStyle(.iconOnly)
            }
            .accessibilityIdentifier(PrimaryRouteShowTabsAction.accessibilityIdentifier)
        }
    }

    private var bottomMeasurement: some View {
        GeometryReader { geometry in
            // Glass toolbar backgrounds extend four points beyond the button.
            Color.clear.preference(
                key: SyncToolbarBottomPreferenceKey.self,
                value: geometry.frame(in: .global).maxY + toolbarBackgroundInset
            )
        }
    }

    private var accountButton: some View {
        Button(
            "Account",
            systemImage: PrimaryRouteToolbarLayout.accountSymbol(needsAttention: model.syncAttention != nil)
        ) {
            showsAccount = true
        }
        .accessibilityValue("\(model.syncLabel); Iroh \(model.irohStatusLabel)")
        .accessibilityHint("Opens Account. Network controls are inside Account.")
        .accessibilityActions {
            if model.isSignedIn && !model.isSyncing && !model.isHistoryResolutionBlocking {
                Button("Sync now") {
                    Task { await model.sync(force: true) }
                }
            }
        }
    }

    private var toolbarBackgroundInset: CGFloat {
        if #available(iOS 26, *) { return 4 }
        return 0
    }
}

extension View {
    func primaryRouteAccountToolbar(
        model: AppModel,
        attention: SyncAttentionPlacement = .belowTopBar
    ) -> some View {
        modifier(PrimaryRouteAccountToolbar(model: model, attentionPlacement: attention))
    }
}

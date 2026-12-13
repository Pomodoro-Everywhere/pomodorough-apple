import SwiftUI

struct SyncToolbarBottomPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Leading navigation-bar slot on mobile primary routes. While the portrait
/// Timer hides its tab bar, the leading `.navigation` slot swaps to the compact
/// icon-only "Show tabs" button so `.primaryAction` / `.topBarTrailing` keeps
/// only Account and 375pt phones never crowd at large text (R56-AP08).
enum PrimaryRouteLeadingToolbarKind: Equatable, Sendable {
    case syncStatus
    case showTabs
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
        hasShowTabsAction ? .showTabs : .syncStatus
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
    @Environment(\.primaryRouteShowTabsAction) private var showTabsAction
    @State private var showsAccount = false

    func body(content: Content) -> some View {
#if os(iOS)
        content
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    leadingItem
                        .background { bottomMeasurement }
                }
                ToolbarItem(placement: .primaryAction) {
                    accountButton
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
        content
#endif
    }

    @ViewBuilder
    private var leadingItem: some View {
        switch PrimaryRouteToolbarLayout.leadingItem(hasShowTabsAction: showTabsAction != nil) {
        case .showTabs:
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
        case .syncStatus:
            SyncToolbarStatus(model: model)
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
        Button("Account", systemImage: "person.crop.circle") {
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
    func primaryRouteAccountToolbar(model: AppModel) -> some View {
        modifier(PrimaryRouteAccountToolbar(model: model))
    }
}

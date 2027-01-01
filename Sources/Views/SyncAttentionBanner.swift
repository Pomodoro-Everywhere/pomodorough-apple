import SwiftUI

/// Shows the model's one sync attention, if any, in the page flow. A refused
/// change is dismissed in place; every other case opens Account.
struct SyncAttentionBanner: View {
    @Environment(\.openAccount) private var openAccount

    let model: AppModel

    var body: some View {
        if let attention = model.syncAttention {
            banner(for: attention)
                .transition(.opacity)
        }
    }

    @ViewBuilder private func banner(for attention: SyncAttention) -> some View {
        if case .refusedChange(let message) = attention {
            ConflictBanner(message: message, dismiss: model.dismissConflict)
        } else {
            ConflictBanner(
                message: attention.message,
                actionTitle: attention.actionTitle,
                perform: { openAccount?.perform() }
            )
        }
    }
}

/// Opens the Account sheet of the screen that owns it.
struct OpenAccountAction {
    let perform: @MainActor () -> Void
}

private struct OpenAccountActionKey: EnvironmentKey {
    static let defaultValue: OpenAccountAction? = nil
}

extension EnvironmentValues {
    var openAccount: OpenAccountAction? {
        get { self[OpenAccountActionKey.self] }
        set { self[OpenAccountActionKey.self] = newValue }
    }
}

#if DEBUG
#Preview {
    VStack(spacing: 16) {
        ConflictBanner(message: SyncAttention.signInExpired.message, actionTitle: SyncAttention.signInExpired.actionTitle) {}
        ConflictBanner(message: "A synchronized change was rejected.", dismiss: {})
    }
    .padding()
}
#endif

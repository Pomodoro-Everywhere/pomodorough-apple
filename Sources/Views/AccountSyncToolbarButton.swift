#if os(macOS)
import SwiftUI

struct AccountSyncToolbarButton: View {
    let model: AppModel
    @Binding var showsAccount: Bool

    var body: some View {
        Button {
            showsAccount = true
        } label: {
            if !model.isSignedIn {
                Text("Sign in")
            } else {
                // Sync is quiet: the account symbol takes a badge only when
                // the person must act.
                Image(systemName: PrimaryRouteToolbarLayout.accountSymbol(needsAttention: needsAttention))
                    .foregroundStyle(statusColor)
            }
        }
        .help(model.isSignedIn ? model.syncLabel : String(localized: "Sign in"))
        .accessibilityLabel(model.isSignedIn ? String(localized: "Account, \(model.syncLabel)") : String(localized: "Sign in"))
    }

    private var needsAttention: Bool { model.syncAttention != nil }

    var statusColor: Color {
        needsAttention ? PomodoroughTheme.signalText : PomodoroughTheme.syncHealthyStatus
    }
}

#if DEBUG
#Preview {
    AccountSyncToolbarButton(
        model: AppModel.preview(.signedIn),
        showsAccount: .constant(false)
    )
    .padding()
}
#endif
#endif

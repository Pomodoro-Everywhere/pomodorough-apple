import SwiftUI

/// Asks what to do with the previous account's data after a sign-in with a
/// different account. The workspace is read-only until the person answers.
///
/// It belongs on `RootView`, which outlives the sign-in. `MainContainer` is
/// replaced when the session changes, together with the Settings sheet that
/// started the sign-in, and a dialog on it was lost in that change.
struct AccountSwitchPrompt: ViewModifier {
    let model: AppModel
    @State private var isAnswering = false

    func body(content: Content) -> some View {
        content
            .alert("Switch to \(model.pendingAccountSwitchUser?.email ?? "this account")?", isPresented: isPresented) {
                Button("Switch and remove local data", role: .destructive) {
                    answer { await model.confirmAccountSwitch() }
                }
                Button("Cancel account switch", role: .cancel) {
                    answer { await model.cancelAccountSwitch() }
                }
            } message: {
                Text("Switching removes this device's previous timer, tasks, history, settings, and queued changes. Cancel keeps the previous workspace on this device and signs out of the new account.")
            }
    }

    private var isPresented: Binding<Bool> {
        Binding(
            get: {
                Self.isShown(
                    pending: model.pendingAccountSwitchUser != nil,
                    isAnswering: isAnswering,
                    showsError: model.errorMessage != nil
                )
            },
            set: { _ in }
        )
    }

    /// An answer that could not be saved leaves the switch pending. The prompt
    /// then comes back after the person has read why.
    static func isShown(pending: Bool, isAnswering: Bool, showsError: Bool) -> Bool {
        pending && !isAnswering && !showsError
    }

    private func answer(_ action: @escaping @MainActor () async -> Void) {
        isAnswering = true
        Task {
            await action()
            isAnswering = false
        }
    }
}

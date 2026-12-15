import SwiftUI

extension View {
    func focusAssignmentDialog(
        model: AppModel, choice: Binding<FocusAssignment?>, onAssigned: @escaping () -> Void = {}
    ) -> some View {
        confirmationDialog(
            "Assign focus time",
            isPresented: Binding(get: { choice.wrappedValue != nil }, set: { if !$0 { choice.wrappedValue = nil } }),
            titleVisibility: .visible,
            presenting: choice.wrappedValue
        ) { assignment in
            Button("Switch current session") {
                if model.assignFocus(assignment, scope: .current) { onAssigned() }
            }
            Button("Use next session") {
                if model.assignFocus(assignment, scope: .next) { onAssigned() }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Switching moves all elapsed time to the new task. Choosing next keeps this session on its current task.")
        }
    }
}

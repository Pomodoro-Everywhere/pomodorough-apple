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
        } message: { assignment in
            if let timer = model.activeTimer, assignment.timerID == timer.id {
                let elapsed = Duration.seconds(model.elapsedForDisplay(timer)).formatted(.time(pattern: .minuteSecond))
                let current = model.displayTask(for: timer)?.title ?? String(localized: "No task")
                let target = assignment.newTask?.title ?? model.tasks.first { $0.id == assignment.id }?.title
                let next = target ?? String(localized: "No task")
                Text("Switching moves \(elapsed) from “\(current)” to “\(next)”. Use next to keep this time on “\(current)”.")
            }
        }
    }
}

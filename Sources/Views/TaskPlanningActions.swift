import SwiftUI

struct TaskPlanningActions: View {
    let model: AppModel
    let task: FocusTask
    let today: Date
    let select: () -> Void
    let editEstimate: () -> Void

    let rename: (() -> Void)?

    var estimate: Int? { model.taskBoardPlan.estimates[task.id] }

    var body: some View {
        if !model.taskBoardDone.contains(task.id) {
            if model.activeTimer?.phase == .focus {
                Button("Assign focus time", systemImage: "timer", action: select)
            } else {
                Button("Set as focus task", systemImage: "timer", action: select)
                    .disabled(model.selectedTaskID == task.id)
            }
            let pinned = model.taskBoardPlan.isPinned(task.id, on: today)
            Button {
                model.togglePin(task.id, on: today)
            } label: {
                Label(pinned ? String(localized: "Unpin") : String(localized: "Pin for today"),
                      systemImage: pinned ? "pin.slash" : "pin")
            }
        }
        Button("Estimate", systemImage: "scope", action: editEstimate)
        if let rename {
            Button("Rename task…", systemImage: "pencil", action: rename)
        }
    }
}

struct TaskEstimateEditor: View {
    let model: AppModel
    let task: FocusTask
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading) {
            Text(task.title).font(.headline)
            let sessions = Binding(
                get: { model.taskBoardPlan.estimates[task.id] ?? 0 },
                set: { model.setEstimate($0, for: task.id) }
            )
            Stepper(value: sessions, in: 0...99) {
                if sessions.wrappedValue == 0 { Text("No estimate") }
                else { Text("Estimated focus sessions: \(sessions.wrappedValue)") }
            }
            Button("Done") { dismiss() }.buttonStyle(.borderedProminent)
        }
        .padding()
        .presentationDetents([.medium, .large])
    }
}

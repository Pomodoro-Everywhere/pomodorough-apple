import SwiftUI

struct TaskPlanningActions: View {
    let model: AppModel
    let task: FocusTask
    let today: Date
    let totals: CompletedFocusSummary?
    let editEstimate: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack { actions }
            VStack(alignment: .leading) { actions }
        }
        .font(.subheadline)
        .padding(.horizontal)
        .disabled(model.isWorkspaceMutationBlocked)
    }

    @ViewBuilder
    private var actions: some View {
        if !model.taskBoardDone.contains(task.id) {
            let pinned = model.taskBoardPlan.isPinned(task.id, on: today)
            Button {
                model.togglePin(task.id, on: today)
            } label: {
                Label(pinned ? String(localized: "Unpin") : String(localized: "Pin for today"),
                      systemImage: pinned ? "pin.slash" : "pin")
                    .frame(minHeight: 44)
            }
        }
        Button(action: editEstimate) {
            if let estimate = model.taskBoardPlan.estimates[task.id] {
                let count = totals?.completedPomodoros ?? 0
                let time = TaskTimeText.compact(totals?.timeSpentMs ?? 0)
                Text("\(count) of \(estimate) · \(time)").frame(minHeight: 44)
            } else {
                Label("Estimate", systemImage: "scope").frame(minHeight: 44)
            }
        }
        .accessibilityHint("Edit estimated focus sessions")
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

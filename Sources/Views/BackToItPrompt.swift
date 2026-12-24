import SwiftUI

/// Asked when a break ends. It never starts anything by itself and never
/// blocks the rest of the app.
struct BackToItPrompt: View {
    let model: AppModel
    let dismiss: () -> Void
    @State private var choosingTask = false

    static func continueTitle(task: String?) -> String {
        guard let task else { return String(localized: "Continue") }
        return String(localized: "Continue \(task)")
    }

    private var taskTitle: String? {
        model.tasks.first { $0.id == model.selectedTaskID }?.title
    }

    var body: some View {
        VStack(alignment: .leading) {
            Text("Back to it?").font(.headline)
            ViewThatFits(in: .horizontal) {
                HStack { choices }
                VStack(alignment: .leading) { choices }
            }
            .disabled(model.isWorkspaceMutationBlocked)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(.regularMaterial)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("back-to-it")
        .sheet(isPresented: $choosingTask) {
            BackToItTaskChoice(tasks: model.tasks) { task in
                choosingTask = false
                if model.continueFocus(on: task) { dismiss() }
            }
        }
    }

    @ViewBuilder
    private var choices: some View {
        Button(Self.continueTitle(task: taskTitle)) {
            if model.continueFocus(on: model.selectedTaskID) { dismiss() }
        }
        .buttonStyle(.borderedProminent)
        .lineLimit(2)
        Button("Switch task") { choosingTask = true }
            .buttonStyle(.bordered)
        Button("Stop for now", action: dismiss)
            .buttonStyle(.bordered)
    }
}

private struct BackToItTaskChoice: View {
    let tasks: [FocusTask]
    let choose: (UUID) -> Void
    @Environment(\.dismiss) private var close

    var body: some View {
        NavigationStack {
            List(tasks) { task in
                Button(task.title) { choose(task.id) }
            }
            .navigationTitle("Choose a task")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { close() }
                }
            }
        }
    }
}

#if DEBUG
#Preview {
    BackToItPrompt(model: AppModel.preview()) {}
}
#endif

import SwiftUI

/// Asked when a break ends. It never starts anything by itself and never
/// blocks the rest of the app.
struct BackToItPrompt: View {
    let model: AppModel
    let offer: BackToItOffer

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
    }

    @ViewBuilder
    private var choices: some View {
        Button(BackToItOffer.continueTitle(task: BackToItOffer.selectedTaskTitle(in: model))) {
            offer.accept(task: model.selectedTaskID, model: model)
        }
        .buttonStyle(.borderedProminent)
        .lineLimit(2)
        Button("Switch task", action: offer.chooseTask)
            .buttonStyle(.bordered)
        Button("Stop for now", action: offer.dismiss)
            .buttonStyle(.bordered)
    }
}

struct BackToItTaskChoice: View {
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
    BackToItPrompt(model: AppModel.preview(), offer: BackToItOffer(historyID: "preview", dismiss: {}, chooseTask: {}))
}
#endif

#if os(macOS)
import SwiftUI

struct MenuBarTaskSearch: View {
    let model: AppModel
    @State private var search = ""
    @State private var choice: FocusAssignment?

    var body: some View {
        VStack(alignment: .leading) {
            if let title = model.selectedTaskTitle() {
                Text("Next focus: \(title)").font(.headline).lineLimit(2)
            }
            TextField("Search tasks", text: $search).textFieldStyle(.roundedBorder)
            let results = matches
            ForEach(results.prefix(6)) { task in
                Button { select(task.id) } label: {
                    HStack {
                        Text(verbatim: task.title).lineLimit(2)
                        if task.id == model.selectedTaskID { Image(systemName: "checkmark") }
                    }
                }
                .accessibilityAddTraits(task.id == model.selectedTaskID ? .isSelected : [])
            }
            if results.count > 6 {
                Menu("More tasks") {
                    ForEach(results.dropFirst(6)) { task in
                        Button(task.title) { select(task.id) }
                    }
                }
            } else if results.isEmpty, !search.isEmpty {
                Text("No matching tasks")
            }
            Button("No task") { select(nil) }
        }
        .disabled(!model.acceptsTimerMenuCommands)
        .focusAssignmentDialog(model: model, choice: $choice)
    }

    private var matches: [FocusTask] {
        model.tasks.filter { task in
            !model.taskBoardDone.contains(task.id) && task.id != model.pendingTaskDeletion.entry?.id
                && (search.isEmpty || task.title.localizedStandardContains(search))
        }
    }

    private func select(_ id: UUID?) {
        if let timer = model.activeTimer, timer.phase == .focus {
            choice = FocusAssignment(id: id, timerID: timer.id, surface: .timerControls)
        } else {
            model.selectFocusTask(id, from: .timerControls)
        }
    }
}
#endif

#if os(iOS)
import SwiftUI

@available(iOS 18, *)
struct ModernTabs: View {
    let model: AppModel
    @Binding var selection: MainTab
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TabView(selection: $selection) {
            Tab("Timer", systemImage: "timer", value: MainTab.timer) {
                NavigationStack { TimerScreen(model: model) }
            }
            Tab("Tasks", systemImage: "checklist", value: MainTab.tasks) {
                NavigationStack { TasksScreen(model: model) }
                    .safeAreaInset(edge: .bottom, spacing: 0) { MiniTimer(model: model) }
            }
            Tab("Pattern", systemImage: "slider.horizontal.3", value: MainTab.pattern) {
                NavigationStack { ServicePatternScreen(model: model) }
                    .safeAreaInset(edge: .bottom, spacing: 0) { MiniTimer(model: model) }
            }
            Tab("Arrivals", systemImage: "clock.arrow.trianglehead.counterclockwise.rotate.90", value: MainTab.history) {
                NavigationStack { HistoryScreen(model: model) }
                    .safeAreaInset(edge: .bottom, spacing: 0) { MiniTimer(model: model) }
            }
        }
        .animation(reduceMotion ? nil : .default, value: selection)
    }
}

#if DEBUG
@available(iOS 18, *)
#Preview {
    ModernTabs(model: AppModel.preview(.populated), selection: .constant(.timer))
        .environment(PendingTaskDeletion())
}
#endif
#endif

#if os(iOS)
import SwiftUI

struct LegacyTabs: View {
    let model: AppModel
    @Binding var selection: MainTab
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TabView(selection: $selection) {
            NavigationStack { TimerScreen(model: model) }
                .tabItem { Label("Timer", systemImage: "timer") }
                .tag(MainTab.timer)
            NavigationStack { TasksScreen(model: model) }
                .safeAreaInset(edge: .bottom, spacing: 0) { MiniTimer(model: model) }
                .tabItem { Label("Tasks", systemImage: "checklist") }
                .tag(MainTab.tasks)
            NavigationStack { ServicePatternScreen(model: model) }
                .safeAreaInset(edge: .bottom, spacing: 0) { MiniTimer(model: model) }
                .tabItem { Label("Pattern", systemImage: "slider.horizontal.3") }
                .tag(MainTab.pattern)
            NavigationStack { HistoryScreen(model: model) }
                .safeAreaInset(edge: .bottom, spacing: 0) { MiniTimer(model: model) }
                .tabItem { Label("Arrivals", systemImage: "clock.arrow.circlepath") }
                .tag(MainTab.history)
        }
        .animation(reduceMotion ? nil : .default, value: selection)
    }
}

#if DEBUG
#Preview {
    LegacyTabs(model: AppModel.preview(.populated), selection: .constant(.timer))
        .environment(PendingTaskDeletion())
}
#endif
#endif

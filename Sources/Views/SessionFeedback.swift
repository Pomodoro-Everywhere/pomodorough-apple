import SwiftUI

struct SessionFeedback: ViewModifier {
    let model: AppModel
    let selectedTab: MainTab
    var role: DeviceRole = .full
    var backToItBreakPhase: Binding<TimerPhase?>? = nil
    @Environment(\.scenePhase) private var scene
    @AppStorage(FocusRain.storageKey, store: DefaultStorageLocation.defaults) private var rain = false
    @State private var audio: FocusRain?
    @State private var completedID: String?
    @State private var choosingTask = false

    func body(content: Content) -> some View {
        let play = FocusRain.shouldPlay(enabled: rain, foreground: scene == .active, timer: model.activeTimer)
        content
            .onChange(of: play, initial: true) { _, enabled in
                if enabled && audio == nil { audio = FocusRain() }
                audio?.setPlaying(enabled)
            }
            .onDisappear { audio?.setPlaying(false) }
            .onChange(of: model.activeTimer?.id) { previous, _ in
                completedID = Self.completion(for: previous, in: model.history, on: selectedTab)?.id
            }
            .onChange(of: selectedTab) { _, tab in
                if Self.visibleSummary(for: completedID, in: model.history, on: tab) == nil { completedID = nil }
            }
            .onChange(of: currentBackToItBreakPhase, initial: true) { _, phase in
                backToItBreakPhase?.wrappedValue = phase
            }
            .environment(\.backToItOffer, offer(at: .timerControls))
            // An inset, not an overlay: the page content moves down under it.
            .safeAreaInset(edge: .top) {
                if let item = visibleItem, Self.placement(for: item, on: selectedTab, role: role) == .pageTop {
                    if let offer = offer(at: .pageTop) {
                        BackToItPrompt(model: model, offer: offer)
                    } else {
                        SessionSummary(model: model, item: item) { self.completedID = nil }
                    }
                }
            }
            .sheet(isPresented: $choosingTask) {
                BackToItTaskChoice(tasks: model.tasks) { task in
                    choosingTask = false
                    offer(at: Self.placement(for: visibleItem, on: selectedTab, role: role))?.accept(task: task, model: model)
                }
            }
    }

    private var visibleItem: HistoryItem? {
        Self.visibleSummary(for: completedID, in: model.history, on: selectedTab)
    }

    private var currentBackToItBreakPhase: TimerPhase? {
        guard let item = visibleItem, item.phase.isBreak, !model.isTimerActive else { return nil }
        return item.phase
    }

    /// The finished break's question, when it shows at `placement`.
    private func offer(at placement: SessionFeedbackPlacement?) -> BackToItOffer? {
        guard let item = visibleItem, item.phase.isBreak,
              Self.placement(for: item, on: selectedTab, role: role) == placement else { return nil }
        return BackToItOffer(
            historyID: item.id,
            dismiss: {
                model.stopSound()
                completedID = nil
            },
            chooseTask: { choosingTask = true }
        )
    }

    /// A finished break asks on the Timer tab in place of its controls when
    /// showing the full app; every other feedback sits above the page.
    static func placement(
        for item: HistoryItem?,
        on tab: MainTab,
        role: DeviceRole = .full
    ) -> SessionFeedbackPlacement? {
        guard let item, shows(item, on: tab) else { return nil }
        return (role == .full && tab == .today) ? .timerControls : .pageTop
    }

    /// Suppress the top summary banner on Today, where the main
    /// controls are already visible. A finished break asks "Back to it?"
    /// on every tab instead of offering "Start next".
    static func completion(
        for previous: String?,
        in history: [HistoryItem],
        on tab: MainTab
    ) -> HistoryItem? {
        guard let previous,
              let item = history.first(where: {
                  $0.timerId == previous && $0.status == CanonicalTimer.Status.completed.rawValue
              }) else { return nil }
        return shows(item, on: tab) ? item : nil
    }

    static func visibleSummary(
        for completedID: String?,
        in history: [HistoryItem],
        on tab: MainTab
    ) -> HistoryItem? {
        guard let completedID, let item = history.first(where: { $0.id == completedID }) else { return nil }
        return shows(item, on: tab) ? item : nil
    }

    private static func shows(_ item: HistoryItem, on tab: MainTab) -> Bool {
        tab != .today || item.phase.isBreak
    }

    @MainActor
    static func taskEstimate(for id: UUID, in model: AppModel) -> Int? {
        model.dayPlanState.estimate(for: id)
    }
}

private struct SessionSummary: View {
    let model: AppModel
    let item: HistoryItem
    let dismiss: () -> Void
#if os(iOS)
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var heightClass
#endif

    private var compact: Bool {
#if os(iOS)
        typeSize.isAccessibilitySize || heightClass == .compact
#else
        false
#endif
    }

    private var time: String {
        Duration.milliseconds(item.recordedElapsedMs).formatted(.time(pattern: .minuteSecond))
    }

    private var title: Text {
        Text("\(item.phase.title) · \(item.statusText) · \(time)")
    }

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                if compact {
                    compactSummary
                } else {
                    title.font(.headline)
                }
                Spacer()
                Button(action: dismiss) {
                    Label("Dismiss summary", systemImage: "xmark")
                        .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
                }
            }
            if !compact {
                VStack(alignment: .leading) { handoff }
                    .padding(.bottom)
            }
        }
        .padding(.horizontal)
        .background(.regularMaterial)
    }

    // Leave the screen scrollable even when a full summary would fill the screen.
    private var compactSummary: some View {
        Menu {
            title
            handoff
        } label: {
            HStack {
                Image(systemName: "checkmark.circle.fill")
                Text(verbatim: time).monospacedDigit()
                Image(systemName: "chevron.down").font(.caption)
            }
            .frame(minHeight: 44)
        }
        .accessibilityLabel(title)
    }

    @ViewBuilder
    private var handoff: some View {
        if item.phase == .focus { taskProgress }
        if let timer = model.activeTimer {
            Text("Now: \(timer.phase.title)")
        } else {
            Button("Start next: \(model.selectedPhase.title)") {
                if model.start() { dismiss() }
            }
            .primaryActionButtonStyle()
            .disabled(model.isWorkspaceMutationBlocked)
        }
    }

    @ViewBuilder
    private var taskProgress: some View {
        if let id = item.taskId.flatMap(UUID.init(uuidString:)),
           let total = model.completedFocusSummaries().first(where: { UUID(uuidString: $0.id) == id }) {
            let title = model.taskContext(for: item)
            if let estimate = SessionFeedback.taskEstimate(for: id, in: model) {
                Text("\(title) · \(total.completedPomodoros) of \(estimate)").lineLimit(2)
            } else {
                Text("\(title) · \(total.completedPomodoros) sessions").lineLimit(2)
            }
        } else {
            Text(model.taskContext(for: item)).lineLimit(2)
        }
    }
}

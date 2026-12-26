import SwiftUI

struct HistoryScreen: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.breakNight) private var breakNight

    let model: AppModel
    private let showCompletedFocusBreakdown: (() -> Void)?

    init(
        model: AppModel,
        showCompletedFocusBreakdown: (() -> Void)? = nil
    ) {
        self.model = model
        self.showCompletedFocusBreakdown = showCompletedFocusBreakdown
    }

    var body: some View {
        Group {
            if model.history.isEmpty {
                GeometryReader { proxy in
                    emptyHistory(
                        topPadding: Self.emptyTopPadding(forHeight: proxy.size.height),
                        bottomInset: Self.emptyBottomInset(
                            safeBottom: proxy.safeAreaInsets.bottom,
                            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize
                        )
                    )
                }
                .accessibilityIdentifier("history.empty-scroll")
            } else {
                List {
                    HistoryTimetableView(model: model)
                        .listRowBackground(Rectangle().fill(.background))
                        .listRowSeparator(.hidden)
                    Section {
                        ForEach(model.history) { item in
                            VStack(alignment: .leading) {
                                HistoryRow(item: item, taskContext: model.taskContext(for: item))
                                RepeatFocusButton(model: model, item: item)
                            }
                            .listRowBackground(Rectangle().fill(.background))
                        }
                    } header: {
                        historyHeader
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .refreshable { await model.refreshForPull() }
            }
        }
        .avoidsDisplayDivisions()
        .animateChange(of: model.history)
        .dimmedDuringBreak(breakNight)
        .background(TimerBackdrop())
        .navigationTitle("History")
        .inlineNavigationTitleIfSupported()
        .primaryRouteAccountToolbar(model: model)
    }

    // IOS27-14, IOS18-05: the breakdown control used to be a second
    // primary toolbar item. Next to the sync chip and Account it did not
    // fit a 375 pt bar or the largest text sizes, so the system folded it
    // or Account into "More" and pushed the title off centre. It now sits
    // with the arrivals count above the list, where it can wrap.
    private var historyHeader: some View {
        let completed = completedRunCount
        let total = model.history.count
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(total) sessions")
                    .foregroundStyle(PomodoroughTheme.secondaryText)
                Spacer(minLength: 8)
                completedFocusBreakdownControl(completed: completed, total: total)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("\(total) sessions")
                    .foregroundStyle(PomodoroughTheme.secondaryText)
                completedFocusBreakdownControl(completed: completed, total: total)
            }
        }
    }

    /// Empty-state top offset follows the visible height — 12% of the
    /// container, floored for short landscape and capped for tall iPad —
    /// instead of a fixed 80pt that crowds short screens and strands
    /// tall ones.
    static func emptyTopPadding(forHeight height: CGFloat) -> CGFloat {
        guard height > 0 else { return 24 }
        return min(max(height * 0.12, 24), 120)
    }

    static func emptyBottomInset(safeBottom: CGFloat, isAccessibilitySize: Bool) -> CGFloat {
        TabBarScrollInset.bottom(safeBottom: safeBottom, isAccessibilitySize: isAccessibilitySize)
    }

    private func emptyHistory(topPadding: CGFloat, bottomInset: CGFloat) -> some View {
        ScrollView {
            ContentUnavailableView(
                "No sessions yet",
                systemImage: "clock.badge.questionmark"
            )
            .frame(maxWidth: .infinity)
            .padding(.top, topPadding)
            .padding(.bottom, bottomInset)
            .accessibilityElement(children: .combine)
        }
        .refreshable { await model.refreshForPull() }
        .accessibilityAction(named: Text("Refresh sessions")) {
            Task { await model.refreshForPull() }
        }
    }

    private func completedFocusBreakdownControl(completed: Int, total: Int) -> some View {
        Group {
            if let showCompletedFocusBreakdown {
                Button(action: showCompletedFocusBreakdown) {
                    completedFocusBreakdownTarget(completed: completed)
                }
            } else {
                NavigationLink {
                    CompletedFocusBreakdownScreen(model: model)
                } label: {
                    completedFocusBreakdownTarget(completed: completed)
                }
            }
        }
        .textCase(nil)
        .accessibilityLabel("View focus breakdown")
        .accessibilityValue(Self.breakdownAccessibilityValue(completed: completed, runs: total))
        .accessibilityHint("Shows completed focus time by task")
    }

    /// Composed from single-count strings so each count pluralizes on its own
    /// ("1 completed of 1 run", "2 completed of 3 runs").
    static func breakdownAccessibilityValue(completed: Int, runs: Int) -> String {
        let completedText = String(localized: "\(completed) completed")
        let runsText = String(localized: "\(runs) runs")
        return String(localized: "\(completedText) of \(runsText)")
    }

    /// R52-U01 style chain pin: the breakdown label foreground. Tests resolve
    /// this exact Color in both appearances and walk the label for it, so a
    /// revert to hierarchical `.secondary` breaks them.
    static var completedFocusBreakdownForeground: Color { PomodoroughTheme.signalText }

    private var completedRunCount: Int {
        model.completedFocusCount
    }

    /// The label padded to the minimum touch target, now that it is no
    /// longer a toolbar item that the bar sizes.
    private func completedFocusBreakdownTarget(completed: Int) -> some View {
        completedFocusBreakdownLabel(completed: completed)
            .multilineTextAlignment(.leading)
            .frame(minHeight: 44)
            .contentShape(.rect)
    }

    var completedFocusBreakdownLabel: some View {
        completedFocusBreakdownLabel(completed: completedRunCount)
    }

    private func completedFocusBreakdownLabel(completed: Int) -> some View {
        Text("Completed focus: \(completed)")
            .font(.caption.weight(.medium).monospacedDigit())
            // R52-U01: opaque fill-derived foreground. `.secondary` is
            // hierarchical and renders the inherited signal tint at
            // secondary opacity (~1.76:1 on white); signalText keeps
            // darkened signal in light and vivid signal in dark.
            .foregroundStyle(Self.completedFocusBreakdownForeground)
            .padding(.horizontal, 8)
            .contentTransition(.numericText())
    }
}

#if DEBUG
#Preview {
    NavigationStack {
        HistoryScreen(model: AppModel.preview(.populated))
    }
}
#endif

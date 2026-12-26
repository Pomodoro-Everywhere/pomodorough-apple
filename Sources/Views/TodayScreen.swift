import SwiftUI

struct TodayScreen: View {
    @Bindable var model: AppModel
    let openMountains: () -> Void
    let openSettings: () -> Void

    @Environment(\.breakNight) private var breakNight
    @Environment(PendingTaskDeletion.self) private var pendingDeletion
    @AppStorage(DeviceRole.storageKey, store: DefaultStorageLocation.defaults)
    private var role = DeviceRole.full

    @State private var today: Date
    @State private var typedText = ""
    @State private var selectedTaskID: UUID?
    @State private var renameDraft: TaskRenameDraft?
    @State private var estimateTask: FocusTask?
    @FocusState private var typedFieldFocused: Bool

    init(
        model: AppModel,
        openMountains: @escaping () -> Void,
        openSettings: @escaping () -> Void
    ) {
        self.model = model
        self.openMountains = openMountains
        self.openSettings = openSettings
        _today = State(initialValue: model.currentLocalDate)
    }

    static let wideLayoutThreshold: CGFloat = 840

    static var showsInlineHeader: Bool {
#if os(macOS)
        false
#else
        true
#endif
    }

    static func isWideLayout(for width: CGFloat) -> Bool {
        width >= wideLayoutThreshold
    }

    static func nowLineDate(
        now: Date,
        history: [HistoryItem],
        calendar: Calendar = .autoupdatingCurrent
    ) -> Date {
        let latest = TodayFinishedSessions.items(from: history, on: now, calendar: calendar)
            .compactMap { $0.knownStartedAt ?? $0.date }
            .max()
        return latest.map { max(now, $0) } ?? now
    }

    static func stripHeight(for size: CGSize, wide: Bool) -> CGFloat {
        guard size.height > 0 else { return 44 }
        if wide {
            return max(64, min(112, size.height * 0.13))
        }
        return max(44, min(60, size.height * 0.062))
    }

    var body: some View {
        layoutBody
            .avoidsDisplayDivisions()
            .background {
                DialSkyTransition(phase: model.activeTimer?.phase ?? model.selectedPhase) { sky in
                    TimerBackdrop(sky: sky)
                }
            }
            .taskDeletionUndoWindow()
            .sheet(item: $estimateTask) { task in TodayEstimateSheet(model: model, task: task) }
            .taskRenameDialog(draft: $renameDraft, rename: commitRename)
            .modifier(TaskBoardDayRefresh(today: $today, now: { model.currentLocalDate }))
            .onAppear { refreshTodayClock(); model.adoptLegacyDayPlanIfNeeded(on: today) }
            .onChange(of: model.tasks) { model.adoptLegacyDayPlanIfNeeded(on: today) }
            .onChange(of: model.history.count) { refreshTodayClock() }
            .onChange(of: model.history.first?.id) { refreshTodayClock() }
            .onChange(of: model.activeTimer?.id) { refreshTodayClock() }
#if os(macOS)
            .navigationSubtitle(today.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()))
            .toolbar { macOSToolbar }
#endif
    }

    private var layoutBody: some View {
        GeometryReader { proxy in
            let wide = Self.isWideLayout(for: proxy.size.width)
            VStack(spacing: 0) {
                if Self.showsInlineHeader { topBar }
                TodayMountainsStrip(
                    model: model,
                    today: today,
                    height: Self.stripHeight(for: proxy.size, wide: wide),
                    openMountains: openMountains
                )
                if model.syncAttention != nil {
                    SyncAttentionBanner(model: model)
                        .padding(.horizontal)
                        .padding(.top, 8)
                }
                if wide {
                    wideBody(size: proxy.size)
                } else {
                    phoneBody
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }

    private func refreshTodayClock() {
        today = model.currentLocalDate
    }

#if os(macOS)
    @ToolbarContentBuilder
    private var macOSToolbar: some ToolbarContent {
        if DeviceRole.offersClock(role: role, startedElsewhere: model.activeTimerStartedElsewhere) {
            ToolbarItem(placement: .automatic) {
                ShowAsClockButton()
            }
        }
    }
#endif

    private var topBar: some View {
        HStack(alignment: .center, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("Today").font(.title2.weight(.bold)).accessibilityAddTraits(.isHeader)
                    Text(today, format: .dateTime.weekday(.abbreviated).month(.abbreviated).day())
                        .font(.subheadline)
                        .foregroundStyle(PomodoroughTheme.secondaryText)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Today").font(.title2.weight(.bold)).accessibilityAddTraits(.isHeader)
                    Text(today, format: .dateTime.weekday(.abbreviated).month(.abbreviated).day())
                        .font(.subheadline)
                        .foregroundStyle(PomodoroughTheme.secondaryText)
                }
            }
            Spacer(minLength: 8)
            if DeviceRole.offersClock(role: role, startedElsewhere: model.activeTimerStartedElsewhere) {
                ShowAsClockButton()
            }
            settingsButton
        }
        .padding(.horizontal)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }

    private var settingsButton: some View {
        Button(action: openSettings) {
            Image(systemName: Self.settingsSymbol(needsAttention: model.syncAttention != nil))
                .font(.title3)
                .foregroundStyle(model.syncAttention != nil ? PomodoroughTheme.signalText : .primary)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(model.syncAttention != nil ? String(localized: "Settings, needs attention") : String(localized: "Settings"))
        .accessibilityIdentifier("today.settings-button")
    }

    static func settingsSymbol(needsAttention: Bool) -> String {
        needsAttention ? "gearshape.fill" : "gearshape"
    }

    private var phoneBody: some View {
        ScrollView {
            VStack(spacing: 12) {
                TodayFinishedSection(model: model, today: today)
                dialColumn
                TypedStartField(model: model, text: $typedText, focus: $typedFieldFocused)
                planLists(wide: false)
            }
            .padding(.horizontal)
            .padding(.top, 6)
            .padding(.bottom, 24)
        }
        .refreshable { await model.refreshForPull() }
    }

    private func wideBody(size: CGSize) -> some View {
        HStack(alignment: .top, spacing: 24) {
            ScrollView {
                VStack(spacing: 14) {
                    dialColumn
                    TypedStartField(model: model, text: $typedText, focus: $typedFieldFocused)
                }
                .padding(.vertical, 12)
            }
            .frame(maxWidth: size.width * 0.44)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    TodayFinishedSection(model: model, today: today)
                    nowLine
                    planLists(wide: true)
                }
                .padding(.vertical, 12)
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 20)
    }

    private var dialColumn: some View {
        VStack(spacing: 10) {
            TimerDial(
                timer: model.activeTimer,
                model: model,
                layout: .portrait,
                completedFocusCount: model.completedFocusCountToday
            )
            .frame(maxWidth: .infinity)
            activeCaption
            TimerControls(model: model, layout: .portrait, compact: true)
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var activeCaption: some View {
        if let suggestion = BreakSuggestion.current(for: model.activeTimer) {
            BreakSuggestionText(suggestion: suggestion)
        } else if let title = model.roleTaskTitle {
            Text(title)
                .font(.headline)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("today.active-task")
        }
    }

    private var nowLine: some View {
        TimelineView(.everyMinute) { _ in
            let current = Self.nowLineDate(now: max(today, model.currentLocalDate), history: model.history)
            HStack(spacing: 8) {
                Text(current, format: .dateTime.hour().minute())
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(PomodoroughTheme.signalText)
                Rectangle()
                    .fill(PomodoroughTheme.signalText.opacity(0.45))
                    .frame(height: 1.5)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Now")
        }
    }

    private func planLists(wide: Bool) -> some View {
        TodayTaskListSection(
            model: model,
            today: today,
            isWideLayout: wide,
            selectedTaskID: $selectedTaskID,
            onRename: { task in renameDraft = TaskRenameDraft(id: task.id, title: task.title) },
            onEstimate: { task in estimateTask = task }
        )
        .dimmedDuringBreak(breakNight)
    }

    private func commitRename(id: UUID, title: String) {
        pendingDeletion.flush()
        Task { await model.renameTask(id: id, title: title) }
    }
}

struct TodayMountainsStrip: View {
    let model: AppModel
    let today: Date
    let height: CGFloat
    let openMountains: () -> Void

    var body: some View {
        let spans = MountainsSpans.build(range: .day, anchor: today)
        let landscape = model.landscape(for: spans)
        return Button(action: openMountains) {
            Group {
                if let landscape {
                    MountainsRidgeView(
                        landscape: landscape,
                        nowFraction: MountainsSpans.nowFraction(in: landscape.window, now: today),
                        interactive: false
                    )
                } else {
                    Rectangle().fill(DialSpec.focus.peaks.color.opacity(0.18))
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44, maxHeight: height)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Today's mountains")
        .accessibilityHint("Opens Mountains")
        .accessibilityIdentifier("today.mountains-strip")
    }
}

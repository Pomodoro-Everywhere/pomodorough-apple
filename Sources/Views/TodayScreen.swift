import SwiftUI

struct TypedStartDisclosure: Equatable, Sendable {
    var isExpanded = false
    var text = ""

    mutating func expand() {
        isExpanded = true
    }

    mutating func collapse() {
        isExpanded = false
        text = ""
    }

    mutating func handleExecuted(_ output: CoreStartParseOutput?) {
        guard output != nil else { return }
        collapse()
    }
}

struct TodayScreen: View {
    @Bindable var model: AppModel
    let openSettings: () -> Void

    @Environment(\.breakNight) private var breakNight
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(PendingTaskDeletion.self) private var pendingDeletion
    @AppStorage(DeviceRole.storageKey, store: DefaultStorageLocation.defaults)
    private var role = DeviceRole.full

    @State private var today: Date
    @State private var typedStart = TypedStartDisclosure()
    @State private var selectedTaskID: UUID?
    @State private var renameDraft: TaskRenameDraft?
    @State private var estimateTask: FocusTask?
    @FocusState private var typedFieldFocused: Bool

    init(
        model: AppModel,
        openSettings: @escaping () -> Void
    ) {
        self.model = model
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

    static func usesSideControls(for size: CGSize, isAccessibilitySize: Bool = false) -> Bool {
        !isAccessibilitySize && size.width > size.height
    }

    static func sideDialMaxWidth(for containerSize: CGSize, wide: Bool) -> CGFloat {
        guard containerSize.width > 0, containerSize.height > 0 else { return 0 }
        let columnWidth = wide ? containerSize.width * 0.50 : containerSize.width
        return min(columnWidth * 0.68, containerSize.height * (wide ? 0.74 : 0.62))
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
#if !os(macOS)
            let wide = Self.isWideLayout(for: proxy.size.width)
            let sideControls = Self.usesSideControls(
                for: proxy.size,
                isAccessibilitySize: dynamicTypeSize.isAccessibilitySize
            )
#endif
            VStack(spacing: 0) {
                if Self.showsInlineHeader { topBar }
                if model.syncAttention != nil {
                    SyncAttentionBanner(model: model)
                        .padding(.horizontal)
                        .padding(.top, 8)
                }
#if os(macOS)
                GeometryReader { available in
                    macToday(size: available.size)
                }
#else
                if wide {
                    wideBody(size: proxy.size, sideControls: sideControls)
                } else {
                    phoneBody(size: proxy.size, sideControls: sideControls)
                }
#endif
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }

    private func refreshTodayClock() {
        today = model.currentLocalDate
    }

#if os(macOS)
    static func macDialWidth(for size: CGSize, hasTask: Bool = false) -> CGFloat {
        // Reserve space for stacked actions, then let the column scroll in very short windows.
        let remaining = size.height - NSFont.systemFontSize * 16
        let preferred = min(size.height * 0.55, max(size.height * 0.39, remaining))
        // The task label needs its own band below the progress marks.
        let minimum = NSFont.systemFontSize * (hasTask ? 16 : 10)
        return min(size.width * 0.41, max(minimum, preferred))
    }

    private func macToday(size: CGSize) -> some View {
        HStack(spacing: 0) {
            ScrollView {
                VStack {
                    timerDial.frame(maxWidth: Self.macDialWidth(for: size, hasTask: model.roleTaskTitle != nil))
                    controlsStack(sideBySide: false)
                    if typedStart.isExpanded { expandedTypedStart }
                }
                .frame(maxWidth: size.width * 0.41)
                .padding()
                .frame(maxWidth: .infinity, minHeight: size.height)
            }
            .frame(width: size.width * 0.47)
            Divider()
            ScrollView {
                VStack(alignment: .leading) {
                    TodayFinishedSection(model: model, today: today)
                    nowLine
                    planLists(wide: true)
                }
                .padding()
                .padding(.horizontal, size.width * 0.015)
            }
            .refreshable { await model.refreshForPull() }
            .background(.regularMaterial)
        }
    }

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

    private func phoneBody(size: CGSize, sideControls: Bool) -> some View {
        ScrollView {
            VStack(spacing: 12) {
                TodayFinishedSection(model: model, today: today)
                dialSection(size: size, wide: false, sideControls: sideControls)
                planLists(wide: false)
            }
            .padding(.horizontal)
            .padding(.top, 6)
            .padding(.bottom, 24)
        }
        .refreshable { await model.refreshForPull() }
    }

    private func wideBody(size: CGSize, sideControls: Bool) -> some View {
        HStack(alignment: .top, spacing: 24) {
            ScrollView {
                dialSection(size: size, wide: true, sideControls: sideControls)
                    .padding(.vertical, 12)
            }
            .frame(maxWidth: size.width * 0.48)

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

    private func dialSection(size: CGSize, wide: Bool, sideControls: Bool) -> some View {
        VStack(spacing: 10) {
            if sideControls {
                let dialMaxWidth = Self.sideDialMaxWidth(for: size, wide: wide)
                HStack(alignment: .center, spacing: 14) {
                    timerDial
                        .frame(maxWidth: dialMaxWidth > 0 ? dialMaxWidth : nil)
                        .layoutPriority(1)
                    controlsStack(sideBySide: true)
                        .frame(maxWidth: .infinity)
                }
            } else {
                timerDial
                    .frame(maxWidth: .infinity)
                controlsStack(sideBySide: false)
            }
            if typedStart.isExpanded {
                expandedTypedStart
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var timerDial: some View {
        TimerDial(
            timer: model.activeTimer,
            model: model,
            layout: .portrait,
            completedFocusCount: model.completedFocusCountToday,
            taskTitle: model.roleTaskTitle
        )
    }

    private func controlsStack(sideBySide: Bool) -> some View {
        VStack(spacing: 10) {
            if let suggestion = BreakSuggestion.current(for: model.activeTimer) {
                BreakSuggestionText(suggestion: suggestion)
            }
            TimerControls(
                model: model,
                layout: .portrait,
                compact: true,
                preferVerticalStack: sideBySide
            )
            if !typedStart.isExpanded {
                typedStartTriggerButton
            }
        }
    }

    private var typedStartTriggerButton: some View {
        Button(action: openTypedStart) {
            Label(String(localized: "Type to start"), systemImage: "keyboard")
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .accessibilityIdentifier("today.typed-start-button")
    }

    private var expandedTypedStart: some View {
        TypedStartField(
            model: model,
            text: $typedStart.text,
            focus: $typedFieldFocused,
            onExecuted: { output in
                typedStart.handleExecuted(output)
                typedFieldFocused = false
            },
            onClose: closeTypedStart
        )
        .onAppear { typedFieldFocused = true }
    }

    private func openTypedStart() {
        typedStart.expand()
        typedFieldFocused = true
    }

    private func closeTypedStart() {
        typedStart.collapse()
        typedFieldFocused = false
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

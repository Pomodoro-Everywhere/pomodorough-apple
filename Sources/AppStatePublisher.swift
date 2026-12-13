import Foundation

struct AppStatePublisher: Sendable {
    struct Snapshot: Sendable {
        let canonicalTimer: CanonicalTimer?
        let history: [HistoryItem]
        let tasks: [FocusTask]
        let state: PersistedTimerState
    }

    enum Effect: Equatable, Sendable {
        case cancelAlarm(timerID: String)
    }

    struct Publication: Equatable, Sendable {
        let state: PersistedTimerState
        let canonicalTimer: CanonicalTimer?
        let history: [HistoryItem]
        let tasks: [FocusTask]
        let autoStartBreaks: Bool
        let selectedTaskID: UUID?
        let completionAlertTimerID: String?
        let completionQueuedFor: String?
        let effects: [Effect]
    }

    struct CompletionPresentation: Equatable, Sendable {
        let alertTimerID: String?
        let effects: [Effect]
    }

    func publication(
        output: CoreProjectionOutput,
        state: PersistedTimerState,
        completionAlertTimerID: String?,
        completionQueuedFor: String?
    ) -> Publication {
        var publishedState = state
        // R48-AP02 repair: local projection never owns display durations.
        // Output uses canonical base when suppressed; overwriting settings
        // would discard optimistic or migrated display values. Authoritative
        // display updates arrive via successful reconcile only.
        publishedState.mergeKnownTasks(output.tasks)
        let completion = completionPresentation(
            alertTimerID: completionAlertTimerID,
            currentTimer: output.canonicalTimer
        )
        return Publication(
            state: publishedState,
            canonicalTimer: output.canonicalTimer,
            history: output.history,
            tasks: output.tasks,
            autoStartBreaks: output.autoStartBreaks,
            selectedTaskID: output.selectedTaskId.flatMap(UUID.init(uuidString:)),
            completionAlertTimerID: completion.alertTimerID,
            completionQueuedFor: output.canonicalTimer?.status == .running
                ? completionQueuedFor
                : nil,
            effects: completion.effects
        )
    }

    func completionPresentation(
        alertTimerID: String?,
        currentTimer: CanonicalTimer?
    ) -> CompletionPresentation {
        guard let alertTimerID,
              let currentTimer,
              currentTimer.id != alertTimerID,
              currentTimer.status == .running || currentTimer.status == .paused else {
            return CompletionPresentation(alertTimerID: alertTimerID, effects: [])
        }
        return CompletionPresentation(
            alertTimerID: nil,
            effects: [.cancelAlarm(timerID: alertTimerID)]
        )
    }

    func fallbackPublication(from state: PersistedTimerState) -> Publication {
        let timer = (try? state.physicalCanonicalTimer(state.canonicalTimer))
            ?? state.canonicalTimer
        let tasks = state.tasks
        return Publication(
            state: state,
            canonicalTimer: timer,
            history: state.history,
            tasks: tasks,
            autoStartBreaks: state.autoStartBreaks,
            selectedTaskID: state.canonicalSelectedTaskID.flatMap { selected in
                tasks.contains(where: { $0.id == selected }) ? selected : nil
            },
            completionAlertTimerID: nil,
            completionQueuedFor: nil,
            effects: []
        )
    }

    func task(
        forTimerID timerID: String,
        snapshot: Snapshot
    ) -> FocusTask? {
        // Attribution follows the canonical timer and history. Pending
        // retargets converge through Core projection, never through a
        // client-side overlay (Core immutable-delivery rule 5).
        let taskID = snapshot.canonicalTimer.flatMap { $0.id == timerID ? $0.taskId : nil }
            ?? snapshot.history.first(where: { $0.timerId == timerID })?.taskId
            ?? snapshot.state.pendingCommands.first(where: {
                $0.timerId == timerID && $0.type == .start
            })?.taskId
        guard let uuid = taskID.flatMap(UUID.init(uuidString:)) else { return nil }
        return snapshot.tasks.first(where: { $0.id == uuid })
            ?? snapshot.state.knownTasks.first(where: { $0.id == uuid })
    }

    func displayTask(for timer: CanonicalTimer, snapshot: Snapshot) -> FocusTask? {
        guard !timer.phase.isBreak else { return nil }
        return task(forTimerID: timer.id, snapshot: snapshot)
    }

    func taskSummaries(
        for date: Date,
        calendar: Calendar,
        snapshot: Snapshot
    ) -> [TaskDailySummary] {
        taskSummaries(
            for: date,
            calendar: calendar,
            history: snapshot.history,
            tasks: snapshot.tasks
        )
    }

    func dayFocusTotals(
        for date: Date,
        calendar: Calendar,
        snapshot: Snapshot
    ) -> (finishedPomodoros: Int, timeSpentMs: Int64) {
        dayFocusTotals(
            for: date,
            calendar: calendar,
            history: snapshot.history
        )
    }

    func completedFocusSummaries(
        snapshot: Snapshot
    ) -> [CompletedFocusSummary] {
        completedFocusSummaries(
            history: snapshot.history,
            taskByID: taskLookup(knownTasks: snapshot.state.knownTasks, tasks: snapshot.tasks)
        )
    }

    func completedFocusSummaries(
        history: [HistoryItem],
        taskByID: [UUID: FocusTask]
    ) -> [CompletedFocusSummary] {
        HistoryAnalytics.completedFocusSummaries(
            from: history,
            taskIDForItem: { item in item.taskId },
            taskForItem: { item in
                item.taskId.flatMap(UUID.init(uuidString:)).flatMap { taskByID[$0] }
            }
        )
    }

    func taskContext(
        for item: HistoryItem,
        snapshot: Snapshot
    ) -> String {
        guard item.taskId != nil else { return String(localized: "Unassigned") }
        return taskContext(
            for: item,
            taskByID: taskLookup(knownTasks: snapshot.state.knownTasks, tasks: snapshot.tasks)
        )
    }

    func taskContext(
        for item: HistoryItem,
        taskByID: [UUID: FocusTask]
    ) -> String {
        guard item.taskId != nil else { return String(localized: "Unassigned") }
        let taskID = item.taskId.flatMap(UUID.init(uuidString:))
        return HistoryAnalytics.taskContext(for: item) { _ in
            taskID.flatMap { taskByID[$0] }
        }
    }

    func taskLookup(knownTasks: [FocusTask], tasks: [FocusTask]) -> [UUID: FocusTask] {
        var lookup: [UUID: FocusTask] = [:]
        lookup.reserveCapacity(knownTasks.count + tasks.count)
        for task in knownTasks { lookup[task.id] = task }
        for task in tasks { lookup[task.id] = task }
        return lookup
    }

    func taskSummaries(
        for date: Date,
        calendar: Calendar,
        history: [HistoryItem],
        tasks: [FocusTask]
    ) -> [TaskDailySummary] {
        var totals: [UUID: (finished: Int, timeMs: Int64)] = [:]
        for item in history {
            guard item.phase == .focus,
                  item.status == "completed",
                  let completedAt = item.completedAt,
                  calendar.isDate(completedAt, inSameDayAs: date),
                  let uuid = item.taskId.flatMap(UUID.init(uuidString:)) else { continue }
            let current = totals[uuid] ?? (0, 0)
            totals[uuid] = (
                current.finished + 1,
                current.timeMs + item.recordedElapsedMs
            )
        }
        return tasks.map { task in
            let total = totals[task.id] ?? (0, 0)
            return TaskDailySummary(
                task: task,
                finishedPomodoros: total.finished,
                timeSpentMs: total.timeMs
            )
        }
    }

    func dayFocusTotals(
        for date: Date,
        calendar: Calendar,
        history: [HistoryItem]
    ) -> (finishedPomodoros: Int, timeSpentMs: Int64) {
        var finished = 0
        var timeMs: Int64 = 0
        for item in history {
            guard item.phase == .focus,
                  item.status == "completed",
                  let completedAt = item.completedAt,
                  calendar.isDate(completedAt, inSameDayAs: date) else { continue }
            finished += 1
            timeMs += item.recordedElapsedMs
        }
        return (finished, timeMs)
    }
}

/// Memoizes O(H) / O(T) view derivations across renders and periodic timer ticks.
/// Every entry is keyed by explicit state versions and calendar day identity.
@MainActor
struct AppStateDerivedCache {
    struct DayKey: Equatable {
        let dayStart: Date
        let calendarIdentifier: Calendar.Identifier
        let timeZoneSeconds: Int
        let historyVersion: Int
    }

    private var taskLookupVersion = -1
    private var cachedTaskLookup: [UUID: FocusTask] = [:]

    private var completedFocusHistoryVersion = -1
    private var cachedCompletedFocusCount = 0

    private var breakdownVersions: (history: Int, lookup: Int) = (-1, -1)
    private var cachedBreakdown: [CompletedFocusSummary] = []

    private var dayTotalsKey: DayKey?
    private var cachedDayTotals: (finishedPomodoros: Int, timeSpentMs: Int64) = (0, 0)

    private var dayCompletedKey: DayKey?
    private var cachedDayCompletedCount = 0

    private var daySummariesKey: (day: DayKey, tasksVersion: Int)?
    private var cachedDaySummaries: [TaskDailySummary] = []

    mutating func taskLookup(
        version: Int,
        knownTasks: [FocusTask],
        tasks: [FocusTask],
        publisher: AppStatePublisher
    ) -> [UUID: FocusTask] {
        if taskLookupVersion != version {
            cachedTaskLookup = publisher.taskLookup(knownTasks: knownTasks, tasks: tasks)
            taskLookupVersion = version
        }
        return cachedTaskLookup
    }

    mutating func completedFocusCount(historyVersion: Int, history: [HistoryItem]) -> Int {
        if completedFocusHistoryVersion != historyVersion {
            cachedCompletedFocusCount = history.count { $0.status == "completed" && $0.phase == .focus }
            completedFocusHistoryVersion = historyVersion
        }
        return cachedCompletedFocusCount
    }

    mutating func completedFocusSummaries(
        historyVersion: Int,
        lookupVersion: Int,
        history: [HistoryItem],
        knownTasks: [FocusTask],
        tasks: [FocusTask],
        publisher: AppStatePublisher
    ) -> [CompletedFocusSummary] {
        if breakdownVersions != (historyVersion, lookupVersion) {
            let lookup = taskLookup(version: lookupVersion, knownTasks: knownTasks, tasks: tasks, publisher: publisher)
            cachedBreakdown = publisher.completedFocusSummaries(history: history, taskByID: lookup)
            breakdownVersions = (historyVersion, lookupVersion)
        }
        return cachedBreakdown
    }

    mutating func dayFocusTotals(
        for date: Date,
        calendar: Calendar,
        historyVersion: Int,
        history: [HistoryItem],
        publisher: AppStatePublisher
    ) -> (finishedPomodoros: Int, timeSpentMs: Int64) {
        let key = dayKey(for: date, calendar: calendar, historyVersion: historyVersion)
        if dayTotalsKey != key {
            cachedDayTotals = publisher.dayFocusTotals(for: date, calendar: calendar, history: history)
            dayTotalsKey = key
        }
        return cachedDayTotals
    }

    mutating func completedFocusCount(
        on date: Date,
        calendar: Calendar,
        historyVersion: Int,
        history: [HistoryItem]
    ) -> Int {
        let key = dayKey(for: date, calendar: calendar, historyVersion: historyVersion)
        if dayCompletedKey != key {
            cachedDayCompletedCount = TimerSessionController.displayCompletedFocusCount(
                in: history,
                on: date,
                calendar: calendar
            )
            dayCompletedKey = key
        }
        return cachedDayCompletedCount
    }

    mutating func taskSummaries(
        for date: Date,
        calendar: Calendar,
        historyVersion: Int,
        tasksVersion: Int,
        history: [HistoryItem],
        tasks: [FocusTask],
        publisher: AppStatePublisher
    ) -> [TaskDailySummary] {
        let key = dayKey(for: date, calendar: calendar, historyVersion: historyVersion)
        if daySummariesKey?.day != key || daySummariesKey?.tasksVersion != tasksVersion {
            cachedDaySummaries = publisher.taskSummaries(
                for: date,
                calendar: calendar,
                history: history,
                tasks: tasks
            )
            daySummariesKey = (key, tasksVersion)
        }
        return cachedDaySummaries
    }

    private func dayKey(for date: Date, calendar: Calendar, historyVersion: Int) -> DayKey {
        let start = calendar.startOfDay(for: date)
        return DayKey(
            dayStart: start,
            calendarIdentifier: calendar.identifier,
            timeZoneSeconds: calendar.timeZone.secondsFromGMT(for: start),
            historyVersion: historyVersion
        )
    }
}

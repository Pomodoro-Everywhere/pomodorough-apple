import SwiftUI

struct HistoryTimetableView: View {
    let model: AppModel
    @Environment(\.calendar) private var calendar
    @State private var date = Date.now
    @State private var currentDay = Date.now

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            dayOverview
            if let week = calendar.dateInterval(of: .weekOfYear, for: date) {
                Divider()
                weekOverview(week, summary: model.focusWeek(week, calendar: calendar))
            }
        }
        .padding(.vertical, 8)
        .animateChange(of: date)
        .modifier(TaskBoardDayRefresh(today: $currentDay))
        .onChange(of: currentDay) { previousToday, newToday in
            date = Self.refreshedDate(
                selected: date,
                previousToday: previousToday,
                newToday: newToday,
                calendar: calendar
            )
        }
    }

    /// Advances the selected day when the user was viewing today and local
    /// midnight passes, while leaving explicitly chosen past dates alone.
    static func refreshedDate(
        selected: Date,
        previousToday: Date,
        newToday: Date,
        calendar: Calendar = .current
    ) -> Date {
        calendar.isDate(selected, inSameDayAs: previousToday) ? newToday : selected
    }

    @ViewBuilder
    private var dayOverview: some View {
        VStack(alignment: .leading, spacing: 10) {
            DatePicker("Day", selection: $date, displayedComponents: .date)
                .font(.headline)
            if let day = calendar.dateInterval(of: .day, for: date) {
                let totals = model.dayFocusTotals(for: date, calendar: calendar)
                let blocks = model.history.compactMap {
                    HistoryBlock(item: $0, day: day, observedStart: model.historyStarts[$0.timerId])
                }
                summaryLine(timeSpentMs: totals.timeSpentMs, sessions: totals.finishedPomodoros)
                if !blocks.isEmpty {
                    dayTimeline(blocks, day: day)
                }
            }
        }
    }

    @ViewBuilder
    private func summaryLine(timeSpentMs: Int64, sessions: Int) -> some View {
        if sessions == 0 {
            Text("No completed focus")
                .font(.subheadline)
                .foregroundStyle(PomodoroughTheme.secondaryText)
        } else {
            let time = TaskTimeText.compact(timeSpentMs)
            Text("\(time) · \(sessions) sessions")
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func dayTimeline(_ blocks: [HistoryBlock], day: DateInterval) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: " ")
                .font(.caption)
                .hidden()
                .frame(maxWidth: .infinity)
                .overlay {
                    GeometryReader { geometry in
                        let scale = day.duration > 0 ? geometry.size.width / day.duration : 0
                        ZStack(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 4)
                                .fill(.secondary.opacity(0.16))
                            ForEach(blocks) { block in
                                let rawWidth = block.visibleEnd.timeIntervalSince(block.visibleStart) * scale
                                let width = max(3, min(rawWidth, geometry.size.width))
                                let rawX = block.visibleStart.timeIntervalSince(day.start) * scale
                                let x = min(max(0, rawX), max(0, geometry.size.width - width))
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(PomodoroughTheme.signal)
                                    .frame(width: width)
                                    .offset(x: x)
                            }
                        }
                        .clipShape(.rect(cornerRadius: 4))
                    }
                }
            ViewThatFits(in: .horizontal) {
                dayTicks(on: day, divisions: 4)
                dayTicks(on: day, divisions: 2)
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(PomodoroughTheme.secondaryText)
        }
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityHidden(true)
    }

    private func dayTicks(on day: DateInterval, divisions: Int) -> some View {
        HStack {
            ForEach(0...divisions, id: \.self) { tick in
                if tick > 0 { Spacer() }
                let instant = day.start.addingTimeInterval(day.duration * Double(tick) / Double(divisions))
                Text(instant, format: .dateTime.hour())
            }
        }
    }

    private func weekOverview(_ week: DateInterval, summary: FocusWeek) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Week in review").font(.headline)
            summaryLine(timeSpentMs: summary.milliseconds, sessions: summary.sessions)
            weeklyTrend(week, summary: summary)
            if !summary.mostWorked.isEmpty {
                topTasks(summary.mostWorked)
            }
        }
    }

    private func topTasks(_ tasks: [CompletedFocusSummary]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Most time spent")
                .font(.subheadline.weight(.semibold))
            ForEach(tasks) { task in
                LabeledContent(task.taskTitle, value: TaskTimeText.compact(task.timeSpentMs))
                    .font(.subheadline.monospacedDigit())
            }
        }
    }

    private func weeklyTrend(_ week: DateInterval, summary: FocusWeek) -> some View {
        let days = (0..<7).compactMap { calendar.date(byAdding: .day, value: $0, to: week.start) }
        let totals = days.map { summary.dailyTimeMs[calendar.startOfDay(for: $0), default: 0] }
        let maximum = max(1, totals.max() ?? 0)
        return Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 6) {
            ForEach(days, id: \.self) { day in
                let total = summary.dailyTimeMs[calendar.startOfDay(for: day), default: 0]
                GridRow {
                    Text(day, format: .dateTime.weekday(.abbreviated))
                        .foregroundStyle(PomodoroughTheme.secondaryText)
                    ProgressView(value: Double(total), total: Double(maximum))
                        .tint(PomodoroughTheme.signal)
                        .accessibilityHidden(true)
                    Text(TaskTimeText.compact(total))
                        .gridColumnAlignment(.trailing)
                }
                .font(.caption.monospacedDigit())
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(day.formatted(.dateTime.weekday(.wide).month().day()))
                .accessibilityValue(TaskTimeText.spoken(total))
            }
        }
    }
}

struct RepeatFocusButton: View {
    let model: AppModel
    let item: HistoryItem
    @Environment(\.mainTabSelection) private var mainTabSelection
    @Environment(\.portraitTimerFocus) private var focusedTimer

    var body: some View {
        if item.phase == .focus {
            if !model.canRepeatTask(of: item) {
                Text("Task unavailable").font(.caption).foregroundStyle(PomodoroughTheme.secondaryText)
            } else {
                Button("Repeat focus", systemImage: "repeat") {
                    if model.repeatFocus(item) {
                        focusedTimer.wrappedValue = true
                        mainTabSelection.wrappedValue = .timer
                    }
                }
                .buttonStyle(.borderless)
                .disabled(model.activeTimer != nil || model.isWorkspaceMutationBlocked)
            }
        }
    }
}

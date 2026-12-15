import SwiftUI

struct HistoryTimetableView: View {
    let model: AppModel
    @Environment(\.calendar) private var calendar
    @State private var date = Date.now
    @State private var selection: String?

    var body: some View {
        VStack(alignment: .leading) {
            DatePicker("Timetable", selection: $date, displayedComponents: .date)
                .font(.headline)
                .onChange(of: date) { selection = nil }
            if let day = calendar.dateInterval(of: .day, for: date) {
                let blocks = model.history.compactMap {
                    HistoryBlock(item: $0, day: day, observedStart: model.historyStarts[$0.timerId])
                }
                if blocks.isEmpty {
                    Text("No sessions on this day.").foregroundStyle(.secondary)
                } else {
                    dayStrip(blocks, day: day)
                    sessionChooser(blocks)
                }
            }
            Divider()
            if let week = calendar.dateInterval(of: .weekOfYear, for: date) {
                weeklySummary(model.focusWeek(week))
            }
        }
        .padding(.vertical)
    }

    private func dayStrip(_ blocks: [HistoryBlock], day: DateInterval) -> some View {
        VStack {
            GeometryReader { geometry in
                let scale = geometry.size.width / day.duration
                ZStack(alignment: .topLeading) {
                    Rectangle().fill(.secondary.opacity(0.12))
                    ForEach(blocks) { block in
                        let x = block.visibleStart.timeIntervalSince(day.start) * scale
                        let width = max(1, block.visibleEnd.timeIntervalSince(block.visibleStart) * scale)
                        Rectangle()
                            .fill(PomodoroughTheme.accent(for: block.item.phase))
                            .overlay {
                                if block.interrupted {
                                    Rectangle().strokeBorder(.primary, style: StrokeStyle(lineWidth: 2, dash: [3]))
                                }
                            }
                            .overlay { if selection == block.id { Rectangle().strokeBorder(.primary, lineWidth: 2) } }
                            .frame(width: width)
                            .offset(x: x)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { point in
                    guard scale > 0 else { return }
                    let instant = day.start.addingTimeInterval(point.x / scale)
                    let nearest = blocks.min { $0.distance(to: instant) < $1.distance(to: instant) }
                    if let nearest, nearest.distance(to: instant) * scale <= 22 {
                        selection = nearest.id
                    }
                }
            }
            .frame(minHeight: 44)
            .accessibilityHidden(true)
            ViewThatFits(in: .horizontal) {
                ticks(on: day, divisions: 4)
                ticks(on: day, divisions: 2)
                ticks(on: day, divisions: 1)
            }
            .font(.caption2)
            .accessibilityHidden(true)
            Text("Dashes mark interruptions. When start time is missing, bars show counted time only.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .environment(\.layoutDirection, .leftToRight)
    }

    private func ticks(on day: DateInterval, divisions: Int) -> some View {
        HStack {
            ForEach(0...divisions, id: \.self) { tick in
                if tick > 0 { Spacer() }
                Text(day.start.addingTimeInterval(day.duration * Double(tick) / Double(divisions)), style: .time)
            }
        }
    }

    @ViewBuilder
    private func sessionChooser(_ blocks: [HistoryBlock]) -> some View {
        let selected = blocks.first { $0.id == selection } ?? blocks.first
        if let selected {
            Picker("Session", selection: Binding(get: { selected.id }, set: { selection = $0 })) {
                ForEach(blocks) { block in
                    let time = block.end.formatted(date: .omitted, time: .shortened)
                    Text("\(time) · \(block.item.phase.title) · \(model.taskContext(for: block.item))").tag(block.id)
                }
            }
            .pickerStyle(.menu)
            VStack(alignment: .leading) {
                Text(model.taskContext(for: selected.item)).font(.headline)
                Text("\(selected.item.phase.title) · \(selected.item.statusText) · \(selected.item.durationText)")
                if let start = selected.start {
                    Text("Started \(start.formatted(date: .abbreviated, time: .shortened))")
                } else {
                    Text("Start time unavailable")
                }
                Text("Ended \(selected.end.formatted(date: .abbreviated, time: .shortened))")
            }
            .font(.subheadline)
            .accessibilityElement(children: .combine)
        }
    }

    private func weeklySummary(_ week: FocusWeek) -> some View {
        VStack(alignment: .leading) {
            Text("Week in review").font(.headline)
            let duration = Duration.milliseconds(week.milliseconds)
            let time = duration.formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
            Text("Focused \(time) · Completed sessions: \(week.sessions)")
            if !week.mostWorked.isEmpty {
                Text("Most time spent").font(.subheadline.bold())
                ForEach(week.mostWorked) { task in
                    LabeledContent(task.taskTitle, value: TaskTimeText.compact(task.timeSpentMs))
                }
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
                Text("Task unavailable").font(.caption).foregroundStyle(.secondary)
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

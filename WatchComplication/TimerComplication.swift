import OSLog
import SwiftUI
import WidgetKit

private struct TimerEntry: TimelineEntry {
    let date: Date
    var snapshot: WatchTimerSnapshot?

    var remaining: TimeInterval { snapshot?.remaining(at: date) ?? 0 }
}

private struct TimerProvider: TimelineProvider {
    func placeholder(in context: Context) -> TimerEntry { TimerEntry(date: .now) }

    func getSnapshot(in context: Context, completion: @escaping (TimerEntry) -> Void) {
        completion(currentEntry())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<TimerEntry>) -> Void) {
        let current = currentEntry()
        var entries = [current]
        if let snapshot = current.snapshot, snapshot.isRunning, current.remaining > 0 {
            entries.append(TimerEntry(date: current.date.addingTimeInterval(current.remaining), snapshot: snapshot))
        }
        completion(Timeline(entries: entries, policy: .never))
    }

    private func currentEntry() -> TimerEntry {
        var entry = TimerEntry(date: .now)
        let store = UserDefaults(suiteName: WatchTimerSnapshot.complicationGroup)
        guard let encoded = store?.data(forKey: WatchTimerSnapshot.complicationKind) else { return entry }
        do {
            entry.snapshot = try JSONDecoder().decode(WatchTimerSnapshot.self, from: encoded)
        } catch {
            Logger(subsystem: "me.egigoka.pomodorough.watch", category: "Complication")
                .error("Unable to decode the watch timer snapshot")
        }
        return entry
    }
}

private struct TimerFace: View {
    @Environment(\.widgetFamily) private var family
    let entry: TimerEntry

    var body: some View {
        VStack {
            if let timer = entry.snapshot {
                countdown(timer).monospacedDigit()
                if family == .accessoryRectangular {
                    if timer.upcomingBreak == "long_break" {
                        Text("Long break next")
                    } else if timer.upcomingBreak == "short_break" {
                        Text("Short break next")
                    } else if timer.isPaused {
                        Text("Paused")
                    } else {
                        Text("Pomodorough")
                    }
                }
            } else {
                Label("Pomodorough", systemImage: "timer")
            }
        }
        .containerBackground(for: .widget) { Color.clear }
    }

    @ViewBuilder
    private func countdown(_ timer: WatchTimerSnapshot) -> some View {
        let end = entry.date.addingTimeInterval(entry.remaining)
        if timer.isRunning, entry.remaining > 0 {
            Text(timerInterval: entry.date...end, countsDown: true)
        } else {
            Text(Duration.seconds(entry.remaining.rounded(.up)), format: .time(pattern: .minuteSecond))
        }
    }
}

@main
struct TimerComplication: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WatchTimerSnapshot.complicationKind, provider: TimerProvider()) { entry in
            TimerFace(entry: entry)
                .fontDesign(.rounded)
        }
        .configurationDisplayName("Pomodorough")
        .description("See time remaining and the next break.")
        .supportedFamilies([.accessoryCircular, .accessoryRectangular])
    }
}

#if os(macOS)
import AppKit
import Combine
import SwiftUI

enum MenuBarTimerDisplay: String, CaseIterable, Identifiable {
    case current, total, both

    static let defaultsKey = "menuBarTimerDisplay"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .current: String(localized: "Current timer")
        case .total: String(localized: "Total Pomodoro time")
        case .both: String(localized: "Both")
        }
    }

    func text(current: String, total: String) -> String {
        switch self {
        case .current: current
        case .total: String(localized: "Σ \(total)")
        case .both: String(localized: "\(current) · Σ \(total)")
        }
    }

    func text(for status: MenuBarTimerStatus) -> String {
        switch self {
        case .current: status.currentText
        case .total: String(localized: "Σ \(status.totalText)")
        case .both: String(localized: "\(status.currentText) · Σ \(status.totalText)")
        }
    }
}

struct MenuBarTimerStatus {
    let phase: TimerPhase
    let status: CanonicalTimer.Status?
    let remaining: TimeInterval
    let total: TimeInterval
    var flowOvertime: TimeInterval? = nil

    var symbol: String {
        if status == .paused { return "pause.circle" }
        if status == .completed { return "checkmark.circle" }
        return phase == .focus ? "timer" : "cup.and.saucer"
    }

    var currentText: String {
        if let flowOvertime {
            return FlowModePreference.overtimeText(flowOvertime)
        }
        return Self.clock(remaining, roundingUp: true)
    }
    var totalText: String { Self.clock(total, roundingUp: false) }

    static func clock(_ interval: TimeInterval, roundingUp: Bool) -> String {
        let seconds = Int(max(0, interval).rounded(roundingUp ? .up : .down))
        let pattern: Duration.TimeFormatStyle.Pattern = seconds >= 3600 ? .hourMinuteSecond : .minuteSecond
        return Duration.seconds(seconds).formatted(.time(pattern: pattern))
    }
}

@MainActor
final class MenuBarTimerClock: ObservableObject {
    @Published private(set) var date: Date
    private var tickSubscription: AnyCancellable?
    private var dayChangeSubscription: AnyCancellable?
    private var isTicking = false
    private let now: () -> Date

    init(
        notificationCenter: NotificationCenter = .default,
        now: @escaping () -> Date = { .now }
    ) {
        self.now = now
        date = now()
        dayChangeSubscription = notificationCenter
            .publisher(for: .NSCalendarDayChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.date = self.now()
            }
    }

    func setTicking(_ active: Bool) {
        guard isTicking != active else { return }
        isTicking = active
        if active {
            date = now()
            tickSubscription = Timer.publish(every: 1, on: .main, in: .common)
                .autoconnect()
                .sink { [weak self] in self?.date = $0 }
        } else {
            tickSubscription?.cancel()
            tickSubscription = nil
        }
    }
}

struct MenuBarTimerLiveLabel: View {
    let model: AppModel
    @StateObject private var clock = MenuBarTimerClock()
    @AppStorage(MenuBarTimerDisplay.defaultsKey, store: DefaultStorageLocation.defaults)
    private var display = MenuBarTimerDisplay.current

    private var isRunning: Bool {
        model.activeTimer?.status == .running
    }

    var body: some View {
        MenuBarTimerLabel(model: model, date: clock.date, display: display)
            .onAppear { clock.setTicking(isRunning) }
            .onChange(of: isRunning) { _, running in clock.setTicking(running) }
            .onDisappear { clock.setTicking(false) }
    }
}

struct MenuBarTimerLabel: View {
    let model: AppModel
    let date: Date
    let display: MenuBarTimerDisplay

    var body: some View {
        let timer = model.activeTimer
        let remaining: TimeInterval = display == .total
            ? 0
            : timer.map(model.remainingForDisplay)
                ?? Double(model.durationMinutes(for: model.selectedPhase) * 60)
        let total: TimeInterval = display == .current
            ? 0
            : Double(model.dayFocusTotals(for: date).timeSpentMs) / 1000
                + (timer?.phase == .focus ? timer.map(model.elapsedForDisplay) ?? 0 : 0)
        let flowOvertime: TimeInterval? = timer.flatMap {
            model.isInFlowOvertime($0) ? model.overtimeForDisplay($0) : nil
        }
        let status = MenuBarTimerStatus(
            phase: timer?.phase ?? model.selectedPhase,
            status: timer?.status,
            remaining: remaining,
            total: total,
            flowOvertime: flowOvertime
        )
        HStack {
            Image(systemName: status.symbol)
            Text(display.text(for: status))
                .monospacedDigit()
        }
    }
}

struct MenuBarTimerPicker: View {
    @AppStorage(MenuBarTimerDisplay.defaultsKey, store: DefaultStorageLocation.defaults)
    private var display = MenuBarTimerDisplay.current

    var body: some View {
        Picker("Menu bar display", selection: $display) {
            ForEach(MenuBarTimerDisplay.allCases) { option in
                Text(option.title).tag(option)
            }
        }
    }
}

struct MenuBarTimerMenu: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                MenuBarTimerLiveLabel(model: model)
                    .font(.largeTitle.weight(.semibold))
                    .foregroundStyle(PomodoroughTheme.signalText)
                Spacer()
                primaryAction
                    .primaryActionButtonStyle()
                    .disabled(!model.acceptsTimerMenuCommands)
            }
            controls
        }
        .padding()
        .animateChange(of: model.activeTimer?.status)
        .animateChange(of: model.selectedPhase)
    }

    @ViewBuilder
    private var controls: some View {
        if let timer = model.activeTimer {
            HStack {
                Text(timer.phase.title)
                Spacer()
                if model.isTimerActive { finishButton }
            }
        } else {
            Picker("Phase", selection: Binding(
                get: { model.selectedPhase },
                set: { model.selectPhase($0, from: .timerControls) }
            )) {
                ForEach(TimerPhase.allCases) { phase in Text(phase.title).tag(phase) }
            }
            .disabled(!model.acceptsTimerMenuCommands)
            .pickerStyle(.segmented)
            .labelsHidden()
        }
        if let timer = model.activeTimer,
           let task = model.displayTask(for: timer) {
            Text(verbatim: task.title)
        }
        if model.hasActiveCompletionAlert {
            Button("Stop sound", systemImage: "speaker.slash", action: model.stopSound)
                .disabled(!model.acceptsTimerMenuCommands)
        }
        Divider()
        MenuBarTaskSearch(model: model)
        Divider()
        MenuBarTimerPicker()
        HStack {
            Button("Open Pomodorough") {
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            }
            Spacer()
            Button("Quit Pomodorough") { NSApp.terminate(nil) }
                .keyboardShortcut("q")
        }
        .buttonStyle(.link)
    }

    private var finishButton: some View {
        Button("Finish timer", systemImage: "flag.fill") { model.finish() }
            .keyboardShortcut(TimerMenuAction.finish.shortcut)
            .disabled(!model.acceptsTimerMenuCommands)
    }

    @ViewBuilder
    private var primaryAction: some View {
        if model.canonicalTimer?.status == .running {
            Button("Pause timer", systemImage: "pause.fill") { model.pause() }
                .keyboardShortcut(TimerMenuAction.pause.shortcut)
        } else if model.canonicalTimer?.status == .paused {
            Button("Resume timer", systemImage: "play.fill") { model.resume() }
                .keyboardShortcut(TimerMenuAction.resume.shortcut)
        } else {
            Button("Start \(model.selectedPhase.title.lowercased())", systemImage: "play.fill") { _ = model.start() }
                .keyboardShortcut(TimerMenuAction.start.shortcut)
        }
    }
}
#endif

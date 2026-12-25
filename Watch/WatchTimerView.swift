import SwiftUI
import WatchKit

/// The phone owns timer transitions; the watch only displays and controls them.
struct WatchTimerView: View {
    @EnvironmentObject private var sync: WatchSyncService
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingActions = false
    @State private var showingTasks = false
    @State private var crownIndex: Double = 0

    private let timerYellow = DialSpec.brandTicket.color

    private var animation: Animation? {
        reduceMotion || isLuminanceReduced ? nil : .smooth(duration: 0.22)
    }

    var body: some View {
        Group {
            if let snapshot = sync.snapshot {
                timer(snapshot)
            } else {
                phoneUnavailable.padding(.horizontal)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black)
        .animation(animation, value: sync.snapshot?.status)
        .animation(animation, value: sync.snapshot?.phase)
        .animation(animation, value: sync.snapshot?.activeTaskTitle)
        .animation(animation, value: sync.snapshot?.selectedTaskId)
        .animation(animation, value: sync.isReachable)
        .onAppear { sync.requestSync() }
        .onChange(of: sync.snapshot) { previous, current in
            guard scenePhase == .active, sync.isReachable,
                  let cue = current?.phaseCue(after: previous, at: .now) else { return }
            switch cue {
            case .focus: WKInterfaceDevice.current().play(.start)
            case .shortBreak: WKInterfaceDevice.current().play(.click)
            case .longBreak: WKInterfaceDevice.current().play(.directionDown)
            }
        }
        .alert("Timer control", isPresented: Binding(
            get: { sync.commandError != nil },
            set: { if !$0 { sync.commandError = nil } }
        )) {
            Button("OK") { sync.commandError = nil }
        } message: {
            Text(sync.commandError ?? "")
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { sync.requestSync() }
        }
    }

    private func timer(_ snapshot: WatchTimerSnapshot) -> some View {
        let canFinish = (snapshot.isRunning || snapshot.isPaused) && !isLuminanceReduced
        let hasTasks = !snapshot.tasks.isEmpty && !isLuminanceReduced
        return GeometryReader { geometry in
            let inset = geometry.size.width * 0.055
            liveDial(snapshot, canFinish: canFinish, hasTasks: hasTasks, inset: inset)
                .overlay(alignment: .topLeading) { connectionOverlay(inset: inset) }
                .overlay(alignment: .bottomLeading) {
                    if hasTasks { taskListButton.padding(inset) }
                }
        }
        .ignoresSafeArea()
        .modifier(WatchCrownTaskSwitcher(snapshot: snapshot, isEnabled: hasTasks, crownIndex: $crownIndex) { taskId in
            selectTask(taskId, from: snapshot)
        })
        .sheet(isPresented: $showingActions) { actions(snapshot) }
        .sheet(isPresented: $showingTasks) { taskListSheet(snapshot) }
        .onChange(of: canFinish) { showingActions = false }
        .onChange(of: snapshot.timerRevision) { showingActions = false }
        .onChange(of: snapshot.timerId) { showingActions = false }
    }

    private func connectionOverlay(inset: CGFloat) -> some View {
        Group {
            if !sync.isReachable { WatchConnectionNotice() }
        }
        .font(.caption.bold())
        .dynamicTypeSize(...DynamicTypeSize.large)
        .padding(.leading, inset * 1.35)
        .padding(.top, inset * 0.72)
    }

    private var taskListButton: some View {
        Button { showingTasks = true } label: {
            Label("Switch task", systemImage: "list.bullet")
                .labelStyle(.iconOnly)
                .font(.title3.weight(.semibold))
                .dynamicTypeSize(...DynamicTypeSize.large)
        }
        .buttonStyle(WatchControlButtonStyle(shape: Circle(), fill: .white.opacity(0.18)))
        .foregroundStyle(.white)
    }

    private func taskListSheet(_ snapshot: WatchTimerSnapshot) -> some View {
        WatchTaskListView(tasks: snapshot.tasks, selectedTaskId: snapshot.selectedTaskId) { taskId in
            selectTask(taskId, from: snapshot)
        }
    }

    private func selectTask(_ taskId: String?, from snapshot: WatchTimerSnapshot) {
        guard let command = WatchTaskSelection.commandForSelection(
            targetTaskId: taskId,
            currentTaskId: snapshot.selectedTaskId
        ) else { return }
        sync.send(command)
    }

    private func actions(_ snapshot: WatchTimerSnapshot) -> some View {
        ScrollView {
            if let title = snapshot.activeTaskTitle, !isLuminanceReduced {
                Text(verbatim: title).font(.caption).privacySensitive()
            }
            if !snapshot.tasks.isEmpty, !isLuminanceReduced {
                Button {
                    showingActions = false
                    showingTasks = true
                } label: {
                    Text("Switch task").frame(maxWidth: .infinity)
                }
            }
            if snapshot.isRunning || snapshot.isPaused {
                Text("Finish this timer?")
                Button {
                    showingActions = false
                    sync.send(.finish(timerId: snapshot.timerId))
                } label: {
                    Text("Finish timer").frame(maxWidth: .infinity)
                }
            }
            Button(role: .cancel) { showingActions = false } label: {
                Text("Cancel").frame(maxWidth: .infinity)
            }
        }
        .buttonStyle(WatchControlButtonStyle(shape: Capsule(), fill: .white.opacity(0.15)))
    }

    /// Scrolls, so the button can always be reached: at the largest text
    /// sizes the text and buttons can be taller than the screen.
    private var phoneUnavailable: some View {
        ScrollView {
            VStack(spacing: 12) {
                Image(systemName: "iphone")
                    .font(.title2)
                    .foregroundStyle(timerYellow)
                    .accessibilityHidden(true)
                WatchPhoneUnavailableMessage()
                Button("Try again") { sync.requestSync() }
                    .buttonStyle(.bordered)
            }
            .padding()
        }
    }

    private func liveDial(
        _ snapshot: WatchTimerSnapshot,
        canFinish: Bool,
        hasTasks: Bool,
        inset: CGFloat
    ) -> some View {
        let phase = TimerPhase(rawValue: snapshot.status == "idle" ? snapshot.selectedPhase : snapshot.phase) ?? .focus
        return DialSkyTransition(phase: phase, isDimmed: isLuminanceReduced) { sky in
            if !snapshot.isRunning || isLuminanceReduced {
                TimelineView(.everyMinute) { context in
                    dialWithPrimaryControl(
                        snapshot, phase: phase, sky: sky,
                        canFinish: canFinish, hasTasks: hasTasks, inset: inset, at: context.date
                    )
                }
            } else {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    dialWithPrimaryControl(
                        snapshot, phase: phase, sky: sky,
                        canFinish: canFinish, hasTasks: hasTasks, inset: inset, at: context.date
                    )
                }
            }
        }
    }

    private func dialWithPrimaryControl(
        _ snapshot: WatchTimerSnapshot,
        phase: TimerPhase,
        sky: DialSkyFrame,
        canFinish: Bool,
        hasTasks: Bool,
        inset: CGFloat,
        at date: Date
    ) -> some View {
        dial(snapshot, phase: phase, sky: sky, at: date)
            .contentShape(Rectangle())
            .onLongPressGesture { showingActions = canFinish }
            .accessibilityActions {
                if canFinish { Button("Timer control") { showingActions = true } }
                if hasTasks { Button("Switch task") { showingTasks = true } }
            }
            .overlay(alignment: .bottomTrailing) {
                if !isLuminanceReduced { primaryControl(snapshot, at: date).padding(inset) }
            }
    }

    private func dial(_ snapshot: WatchTimerSnapshot, phase: TimerPhase, sky: DialSkyFrame, at date: Date) -> some View {
        let isFlowOvertime = snapshot.isInFlowOvertime(at: date)
        let activeSky = isFlowOvertime ? DialSkyFrame.dusk : sky
        let metrics = dialMetrics(for: snapshot, at: date, isFlowOvertime: isFlowOvertime)
        let digits = isLuminanceReduced ? timerYellow : activeSky.digitInk
        let completed = snapshot.focusProgress(at: date)
        let status = statusCaption(for: snapshot, at: date)
        let spoken = snapshot.isRunning && !status.isEmpty ? status : spokenStatus(for: snapshot)
        let baseHeader = WatchTaskSelection.headerTitle(
            for: snapshot,
            phase: phase,
            isLuminanceReduced: isLuminanceReduced
        )
        let header = isFlowOvertime ? (title: String(localized: "Flow"), isTaskTitle: false) : baseHeader
        return dialBody(
            snapshot: snapshot,
            phase: phase,
            sky: activeSky,
            header: header,
            displayText: metrics.displayText,
            spokenText: metrics.spokenText,
            progress: metrics.progress,
            digits: digits,
            completed: completed,
            status: status,
            spoken: spoken,
            isFlowOvertime: isFlowOvertime
        )
    }

    private func dialMetrics(
        for snapshot: WatchTimerSnapshot,
        at date: Date,
        isFlowOvertime: Bool
    ) -> (displayText: String, spokenText: String, progress: Double) {
        let duration = Double(snapshot.plannedDurationMs) / 1_000
        if isFlowOvertime {
            let extra = snapshot.overtime(at: date)
            let seconds = max(0, Int64(floor(extra)))
            let formatted = String(format: "+%02lld:%02lld", seconds / 60, seconds % 60)
            let lap = duration > 0 ? (extra / duration).truncatingRemainder(dividingBy: 1) : 0
            return (formatted, formatted, extra > 0 && lap == 0 ? 1 : lap)
        }
        let remaining = snapshot.remaining(at: date)
        let readout = WatchTimerFormatting.readout(
            remaining: remaining,
            isRunning: snapshot.isRunning,
            isLuminanceReduced: isLuminanceReduced
        )
        let progress = duration > 0 ? min(1, max(0, 1 - remaining / duration)) : 0
        return (readout.displayText, readout.accessibilityValue, progress)
    }

    private func dialBody(
        snapshot: WatchTimerSnapshot,
        phase: TimerPhase,
        sky: DialSkyFrame,
        header: (title: String, isTaskTitle: Bool),
        displayText: String,
        spokenText: String,
        progress: Double,
        digits: Color,
        completed: Int?,
        status: String,
        spoken: String,
        isFlowOvertime: Bool
    ) -> some View {
        GeometryReader { geometry in
            let layout = WatchDialLayout(available: geometry.size)
            ZStack {
                ring(progress: progress, sky: sky)
                VStack(spacing: 0) {
                    dialCaption(header.title, sky: sky, snapshot: snapshot, font: .caption.weight(.medium), in: layout.caption)
                        .privacySensitive(header.isTaskTitle)
                    countdownDigits(displayText, color: digits, in: layout.countdown)
                    focusDots(completed, fallback: status, in: layout.caption)
                }
                .foregroundStyle(isLuminanceReduced ? Color.white : sky.labelInk)
            }
            .frame(width: layout.diameter, height: layout.diameter)
            .background {
                if !isLuminanceReduced { sky.background.clipShape(Circle()) }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            isFlowOvertime
                ? String(localized: "Flow, \(spoken)")
                : String(localized: "\(phase.title), \(spoken)")
        )
        .accessibilityValue(dialValue(spokenText, completed: completed))
    }

    private func countdownDigits(_ text: String, color: Color, in size: CGSize) -> some View {
        Text(text)
            // The ring bounds the digits at every text size, so their size
            // comes from the ring, not from Dynamic Type. Long countdowns shrink to stay whole.
            .font(.system(size: size.height, weight: .bold, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(color)
            // WCH-03: an unreachable phone dims the cached countdown.
            .opacity(sync.isReachable ? 1 : 0.75)
            .lineLimit(1)
            .minimumScaleFactor(0.2)
            .frame(width: size.width, height: size.height)
    }

    private func dialValue(_ countdown: String, completed count: Int?) -> String {
        guard let count else { return countdown }
        let label = String(localized: "Pomodoro progress")
        return "\(countdown), \(label): \(count)/4"
    }

    private func statusCaption(for snapshot: WatchTimerSnapshot, at date: Date) -> String {
        if snapshot.isPaused { return String(localized: "Paused") }
        if snapshot.isRunning {
            guard sync.isReachable, snapshot.remaining(at: date) > 0 else { return "" }
            let end = snapshot.anchorAt.addingTimeInterval(snapshot.remaining(at: snapshot.anchorAt))
            return String(localized: "Ends at \(end.formatted(date: .omitted, time: .shortened))")
        }
        return String(localized: "Ready")
    }

    private func spokenStatus(for snapshot: WatchTimerSnapshot) -> String {
        if snapshot.isPaused { return String(localized: "Paused") }
        if snapshot.isRunning { return String(localized: "Running") }
        return String(localized: "Ready")
    }

    /// Both strokes sit inside the dial's frame, so WatchDialLayout's inner
    /// diameter is the space the text may use.
    private func ring(progress: Double, sky: DialSkyFrame) -> some View {
        ZStack {
            Circle()
                .inset(by: WatchDialLayout.ringLineWidth / 2)
                .stroke(sky.track, lineWidth: WatchDialLayout.ringLineWidth)
            Circle()
                .inset(by: WatchDialLayout.ringLineWidth / 2)
                .trim(from: 0, to: progress)
                .stroke(sky.ringAccent,
                        style: StrokeStyle(lineWidth: WatchDialLayout.ringLineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
    }

    private func dialCaption(_ text: String, sky: DialSkyFrame? = nil, snapshot: WatchTimerSnapshot? = nil, font: Font, in size: CGSize) -> some View {
        HStack {
            if let sky { DialSkySymbol(frame: sky) }
            Text(text)
            if let snapshot, snapshot.isRunning || snapshot.isPaused {
                Image(systemName: snapshot.isRunning ? "play.fill" : "pause.fill")
                    .accessibilityHidden(true)
            }
        }
        .font(font)
        .lineLimit(1)
        .minimumScaleFactor(0.4)
        .frame(width: size.width, height: size.height)
    }

    @ViewBuilder
    private func focusDots(_ completed: Int?, fallback: String, in size: CGSize) -> some View {
        if let completed {
            HStack(spacing: size.width * 0.055) {
                ForEach(0..<4) { index in
                    Circle()
                        .fill(.foreground.opacity(index < completed ? 1 : 0))
                        .overlay { Circle().stroke() }
                        .frame(width: size.height * 0.42, height: size.height * 0.42)
                }
            }
            .frame(width: size.width, height: size.height)
        } else {
            dialCaption(fallback, font: .caption2, in: size)
        }
    }

    private func primaryControl(_ snapshot: WatchTimerSnapshot, at date: Date) -> some View {
        let isFlowOvertime = snapshot.isInFlowOvertime(at: date)
        return Button {
            if isFlowOvertime {
                sync.send(.finish(timerId: snapshot.timerId))
            } else if snapshot.isRunning {
                sync.send(.pause(timerId: snapshot.timerId))
            } else if snapshot.isPaused {
                sync.send(.resume(timerId: snapshot.timerId))
            } else {
                sync.send(.start())
            }
        } label: {
            Label(primaryActionTitle(for: snapshot, isFlowOvertime: isFlowOvertime),
                  systemImage: isFlowOvertime ? "flag.fill" : (snapshot.isRunning ? "pause.fill" : "play.fill"))
                .labelStyle(.iconOnly)
                .font(.title3.bold())
                .dynamicTypeSize(...DynamicTypeSize.large)
        }
        .buttonStyle(WatchControlButtonStyle(shape: Circle(), fill: PrimaryActionStyle.fill))
        .foregroundStyle(PrimaryActionStyle.label)
        .overlay { Circle().strokeBorder(PrimaryActionStyle.label, lineWidth: 2).allowsHitTesting(false) }
    }

    private func primaryActionTitle(for snapshot: WatchTimerSnapshot, isFlowOvertime: Bool) -> String {
        if isFlowOvertime { return String(localized: "Finish") }
        if snapshot.isRunning { return String(localized: "Pause") }
        if snapshot.isPaused { return String(localized: "Resume") }
        return String(localized: "Start")
    }
}

/// Digital Crown stepping over the phone's task list on watchOS.
private struct WatchCrownTaskSwitcher: ViewModifier {
    let snapshot: WatchTimerSnapshot
    let isEnabled: Bool
    @Binding var crownIndex: Double
    let onSelect: (String?) -> Void

    private var syncedIndex: Int {
        WatchTaskSelection.index(for: snapshot.selectedTaskId, in: snapshot.tasks)
    }

    func body(content: Content) -> some View {
        content
            .focusable(isEnabled)
            .digitalCrownRotation(
                $crownIndex,
                from: 0,
                through: Double(max(0, snapshot.tasks.count)),
                by: 1,
                sensitivity: .low,
                isContinuous: false,
                isHapticFeedbackEnabled: true
            )
            .onAppear { crownIndex = Double(syncedIndex) }
            .onChange(of: syncedIndex) { _, updated in
                if Int(crownIndex.rounded()) != updated {
                    crownIndex = Double(updated)
                }
            }
            .onChange(of: Int(crownIndex.rounded())) { _, step in
                guard isEnabled, step != syncedIndex else { return }
                onSelect(WatchTaskSelection.taskId(atCrownValue: Double(step), in: snapshot.tasks))
            }
    }
}

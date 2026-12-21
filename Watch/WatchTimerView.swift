import SwiftUI
import WatchKit

/// The phone owns timer transitions; the watch only displays and controls them.
struct WatchTimerView: View {
    @EnvironmentObject private var sync: WatchSyncService
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingActions = false

    private let timerYellow = Color(red: 245 / 255, green: 208 / 255, blue: 91 / 255)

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
        GeometryReader { geometry in
            let inset = geometry.size.width * 0.055
            liveDial(snapshot)
                .contentShape(Rectangle())
                .onLongPressGesture { showingActions = !isLuminanceReduced }
                .accessibilityAction(named: Text("Timer control")) { showingActions = !isLuminanceReduced }
                .overlay(alignment: .topLeading) {
                    HStack {
                        if snapshot.isRunning || snapshot.isPaused {
                            Image(systemName: snapshot.isRunning ? "play.fill" : "pause.fill")
                                .accessibilityHidden(true)
                        }
                        if !sync.isReachable { WatchConnectionNotice() }
                    }
                    .font(.caption.bold())
                    .dynamicTypeSize(...DynamicTypeSize.large)
                    .padding(.leading, inset * 1.35)
                    .padding(.top, inset * 0.72)
                }
                .overlay(alignment: .bottomTrailing) {
                    if !isLuminanceReduced {
                        primaryControl(snapshot).padding(inset)
                    }
                }
        }
        .ignoresSafeArea()
        .sheet(isPresented: $showingActions) { actions(snapshot) }
        .onChange(of: snapshot.timerRevision) { showingActions = false }
        .onChange(of: snapshot.timerId) { showingActions = false }
    }

    private func actions(_ snapshot: WatchTimerSnapshot) -> some View {
        ScrollView {
            if let title = snapshot.activeTaskTitle, !isLuminanceReduced {
                Text(verbatim: title).font(.caption).privacySensitive()
            }
            if snapshot.isRunning || snapshot.isPaused {
                Text("Finish this timer?")
                Button {
                    showingActions = false
                    sync.send(.finish(timerId: snapshot.timerId))
                } label: {
                    Text("Finish timer").frame(maxWidth: .infinity)
                }
            } else {
                ForEach(TimerPhase.allCases) { phase in
                    Button {
                        showingActions = false
                        sync.send(.selectPhase(phase.rawValue))
                    } label: {
                        Text(phase.title).frame(maxWidth: .infinity)
                    }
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

    private func liveDial(_ snapshot: WatchTimerSnapshot) -> some View {
        let phase = TimerPhase(rawValue: snapshot.status == "idle" ? snapshot.selectedPhase : snapshot.phase) ?? .focus
        return DialSkyTransition(phase: phase, isDimmed: isLuminanceReduced) { sky in
            if !snapshot.isRunning {
                dial(snapshot, phase: phase, sky: sky, at: snapshot.updatedAt)
            } else if isLuminanceReduced {
                TimelineView(.everyMinute) { context in
                    dial(snapshot, phase: phase, sky: sky, at: context.date)
                }
            } else {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    dial(snapshot, phase: phase, sky: sky, at: context.date)
                }
            }
        }
    }

    private func dial(_ snapshot: WatchTimerSnapshot, phase: TimerPhase, sky: DialSkyFrame, at date: Date) -> some View {
        let remaining = snapshot.remaining(at: date)
        let readout = WatchTimerFormatting.readout(
            remaining: remaining,
            isRunning: snapshot.isRunning,
            isLuminanceReduced: isLuminanceReduced
        )
        let duration = Double(snapshot.plannedDurationMs) / 1_000
        let progress = duration > 0 ? min(1, max(0, 1 - remaining / duration)) : 0
        let digits = isLuminanceReduced ? timerYellow : sky.ink(day: .black, night: timerYellow)
        let status = statusCaption(for: snapshot, at: date)
        let spoken = snapshot.isRunning && !status.isEmpty ? status : spokenStatus(for: snapshot)

        return GeometryReader { geometry in
            let layout = WatchDialLayout(available: geometry.size)
            ZStack {
                ring(progress: progress, sky: sky)
                VStack(spacing: 0) {
                    dialCaption(phase.title, sky: sky, font: .caption.weight(.medium), in: layout.caption)
                    Text(readout.displayText)
                        // The ring bounds the digits at every text size, so
                        // their size comes from the ring, not from Dynamic
                        // Type. Long countdowns shrink to stay whole.
                        .font(.system(size: layout.countdown.height, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(digits)
                        // WCH-03: an unreachable phone dims the cached countdown.
                        .opacity(sync.isReachable ? 1 : 0.75)
                        .lineLimit(1)
                        .minimumScaleFactor(0.2)
                        .frame(width: layout.countdown.width, height: layout.countdown.height)
                    focusDots(snapshot, fallback: status, in: layout.caption)
                }
                .foregroundStyle(isLuminanceReduced ? Color.white : sky.ink(day: .black, night: .white))
            }
            .frame(width: layout.diameter, height: layout.diameter)
            .background {
                if !isLuminanceReduced { sky.background.clipShape(Circle()) }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(localized: "\(phase.title), \(spoken)"))
        .accessibilityValue(readout.accessibilityValue)
        .accessibilityHint(dialHint(snapshot))
    }

    private func dialHint(_ snapshot: WatchTimerSnapshot) -> Text {
        guard let count = snapshot.longBreakProgress, (0...4).contains(count) else { return Text("") }
        let label = String(localized: "Pomodoro progress")
        return Text(verbatim: "\(label): \(count)/4")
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
        let accent = sky.tint(
            day: Color(red: 0.88, green: 0.29, blue: 0.24),
            shortBreak: Color(red: 0.66, green: 0.85, blue: 0.80),
            longBreak: timerYellow, via: timerYellow
        )
        return ZStack {
            Circle()
                .inset(by: WatchDialLayout.ringLineWidth / 2)
                .stroke(accent.opacity(0.20), lineWidth: 4)
            Circle()
                .inset(by: WatchDialLayout.ringLineWidth / 2)
                .trim(from: 0, to: progress)
                .stroke(accent.opacity(0.8),
                        style: StrokeStyle(lineWidth: WatchDialLayout.ringLineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
    }

    private func dialCaption(_ text: String, sky: DialSkyFrame? = nil, font: Font, in size: CGSize) -> some View {
        HStack {
            if let sky { DialSkySymbol(frame: sky) }
            Text(text)
        }
        .font(font)
        .lineLimit(1)
        .minimumScaleFactor(0.4)
        .frame(width: size.width, height: size.height)
    }

    @ViewBuilder
    private func focusDots(_ snapshot: WatchTimerSnapshot, fallback: String, in size: CGSize) -> some View {
        if let completed = snapshot.longBreakProgress, (0...4).contains(completed) {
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

    private func primaryControl(_ snapshot: WatchTimerSnapshot) -> some View {
        Button {
            if snapshot.isRunning {
                sync.send(.pause(timerId: snapshot.timerId))
            } else if snapshot.isPaused {
                sync.send(.resume(timerId: snapshot.timerId))
            } else {
                sync.send(.start())
            }
        } label: {
            Label(primaryActionTitle(for: snapshot),
                  systemImage: snapshot.isRunning ? "pause.fill" : "play.fill")
                .labelStyle(.iconOnly)
                .font(.title3.bold())
                .dynamicTypeSize(...DynamicTypeSize.large)
        }
        .buttonStyle(WatchControlButtonStyle(shape: Circle(), fill: timerYellow))
        .foregroundStyle(.black)
        .overlay { Circle().strokeBorder(.black, lineWidth: 2).allowsHitTesting(false) }
    }

    private func primaryActionTitle(for snapshot: WatchTimerSnapshot) -> String {
        if snapshot.isRunning { return String(localized: "Pause") }
        if snapshot.isPaused { return String(localized: "Resume") }
        return String(localized: "Start")
    }
}

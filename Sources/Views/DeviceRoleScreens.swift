import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// "A clock": the dial and the task name fill the screen. A tap shows the
/// timer controls for a few seconds; Escape or the corner button leaves.
struct DeviceClockScreen: View {
    let model: AppModel
    let leave: () -> Void
    @State private var controlsShownAt: Date?

    var body: some View {
        VStack {
            TimerDial(timer: model.activeTimer, model: model, layout: .portrait,
                      completedFocusCount: model.completedFocusCountToday)
            if let task = model.roleTaskTitle {
                Text(task).font(.title.weight(.semibold)).lineLimit(2)
            }
            if controlsShownAt != nil {
                DeviceRolePrimaryButton(model: model).transition(.opacity)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(.rect)
        .onTapGesture { withAnimation { controlsShownAt = .now } }
        .task(id: controlsShownAt) {
            guard controlsShownAt != nil else { return }
            do { try await Task.sleep(for: .seconds(ClockControls.visibleSeconds)) }
            catch { return } // A newer tap restarted the countdown.
            withAnimation { controlsShownAt = nil }
        }
        .overlay(alignment: .topTrailing) {
            BackToEverythingButton(leave: leave).padding()
        }
        .background(TimerBackdrop())
        .modifier(ClockScreenAwake(model: model))
    }
}

/// "A remote": large controls in the lower, thumb-reachable half of the
/// screen, without the dial.
struct DeviceRemoteScreen: View {
    let model: AppModel
    let leave: () -> Void

    var body: some View {
        GeometryReader { geometry in
            let layout = DeviceRemoteLayout(containerSize: geometry.size)
            ScrollView {
                VStack {
                    // The way back owns its own row so long phase titles never run under it.
                    BackToEverythingButton(leave: leave)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    Spacer(minLength: 0)
                    remoteControls(layout: layout)
                        .frame(maxWidth: layout.contentMaxWidth)
                }
                .padding()
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
        }
        .background(TimerBackdrop())
    }

    private func remoteControls(layout: DeviceRemoteLayout) -> some View {
        VStack(spacing: 16) {
            Text((model.activeTimer?.phase ?? model.selectedPhase).title)
                .font(.largeTitle.weight(.bold))
                .multilineTextAlignment(.center)
            TimerTaskPicker(model: model, layout: .portrait)
            DeviceRolePrimaryButton(model: model, minHeight: layout.primaryMinHeight)
            DeviceRemoteSecondaryButtons(model: model, minHeight: layout.secondaryMinHeight)
        }
    }
}

/// Start, pause or resume: the one large control both roles share.
private struct DeviceRolePrimaryButton: View {
    let model: AppModel
    var minHeight: CGFloat = DeviceRemoteLayout.minimumTouchTarget

    private var title: String {
        switch model.activeTimer?.status {
        case .running: String(localized: "Pause")
        case .paused: String(localized: "Resume")
        default: String(localized: "Start")
        }
    }

    private var symbol: String {
        model.activeTimer?.status == .running ? "pause.fill" : "play.fill"
    }

    var body: some View {
        Button(action: model.toggleTimer) {
            Label(title, systemImage: symbol)
                .font(.title.weight(.bold))
                .frame(maxWidth: .infinity, minHeight: minHeight)
        }
        .primaryActionButtonStyle()
        .buttonBorderShape(.capsule)
        .disabled(model.isWorkspaceMutationBlocked)
        .accessibilityIdentifier("device-role.primary")
    }
}

/// Next and stop map to the app's Finish and Cancel; Skip when idle.
private struct DeviceRemoteSecondaryButtons: View {
    let model: AppModel
    let minHeight: CGFloat

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack { buttons }
            VStack { buttons }
        }
        .font(.title3.weight(.semibold))
        .neutralGlassButtonStyle()
        .disabled(model.isWorkspaceMutationBlocked)
    }

    @ViewBuilder
    private var buttons: some View {
        if model.isTimerActive {
            secondaryButton("Finish", systemImage: "flag.fill") { model.finish() }
            secondaryButton("Cancel", systemImage: "xmark") { model.cancel() }
        } else {
            secondaryButton("Skip", systemImage: "forward.fill") { model.skipSelectedPhase() }
        }
    }

    private func secondaryButton(
        _ title: LocalizedStringKey,
        systemImage: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: minHeight)
        }
    }
}

/// Keeps the clock awake only while its timer runs; full screen on Mac.
private struct ClockScreenAwake: ViewModifier {
    let model: AppModel
#if os(macOS)
    @State private var sleepAssertion: NSObjectProtocol?
#endif

    func body(content: Content) -> some View {
        let awake = DeviceRole.keepsScreenAwake(role: .dial, timer: model.activeTimer)
        content
#if os(iOS)
            .onChange(of: awake, initial: true) { _, keep in
                UIApplication.shared.isIdleTimerDisabled = keep
            }
            .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
#elseif os(macOS)
            .onAppear { Self.setFullScreen(true) }
            .onChange(of: awake, initial: true) { _, keep in
                updateSleepAssertion(keep)
            }
            .onDisappear {
                updateSleepAssertion(false)
                Self.setFullScreen(false)
            }
#endif
    }

#if os(macOS)
    private func updateSleepAssertion(_ keep: Bool) {
        if keep, sleepAssertion == nil {
            sleepAssertion = ProcessInfo.processInfo.beginActivity(
                options: .idleDisplaySleepDisabled,
                reason: "Pomodorough clock"
            )
        } else if !keep, let token = sleepAssertion {
            ProcessInfo.processInfo.endActivity(token)
            sleepAssertion = nil
        }
    }

    private static func setFullScreen(_ wanted: Bool) {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow,
              window.styleMask.contains(.fullScreen) != wanted else { return }
        window.toggleFullScreen(nil)
    }
#endif
}

extension AppModel {
    /// The task the clock and the remote name: the timer's, else the selection.
    var roleTaskTitle: String? {
        let id = activeTimer.map { $0.taskId.flatMap(UUID.init(uuidString:)) } ?? selectedTaskID
        return tasks.first { $0.id == id }?.title
    }
}

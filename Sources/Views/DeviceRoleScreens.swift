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

/// "A remote": large controls and the task picker, without the dial.
struct DeviceRemoteScreen: View {
    let model: AppModel
    let leave: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                // The way back owns its own row so long phase titles never run under it.
                BackToEverythingButton(leave: leave)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                Text((model.activeTimer?.phase ?? model.selectedPhase).title)
                    .font(.largeTitle.weight(.bold))
                TimerTaskPicker(model: model, layout: .portrait)
                DeviceRolePrimaryButton(model: model)
                DeviceRemoteSecondaryButtons(model: model)
            }
            .padding()
            .frame(maxWidth: .infinity)
        }
        .background(TimerBackdrop())
    }
}

/// Start, pause or resume: the one large control both roles share.
private struct DeviceRolePrimaryButton: View {
    let model: AppModel

    private var title: String {
        switch model.activeTimer?.status {
        case .running: String(localized: "Pause")
        case .paused: String(localized: "Resume")
        default: String(localized: "Start")
        }
    }

    var body: some View {
        Button(action: model.toggleTimer) {
            Text(title).font(.title.weight(.bold)).frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.extraLarge)
        .disabled(model.isWorkspaceMutationBlocked)
        .accessibilityIdentifier("device-role.primary")
    }
}

/// Next and stop map to the app's Finish and Cancel; Skip when idle.
private struct DeviceRemoteSecondaryButtons: View {
    let model: AppModel

    var body: some View {
        HStack {
            if model.isTimerActive {
                Button("Finish") { model.finish() }
                Button("Cancel") { model.cancel() }
            } else {
                Button("Skip") { model.skipSelectedPhase() }
            }
        }
        .font(.title2.weight(.semibold))
        .buttonStyle(.bordered)
        .controlSize(.large)
        .disabled(model.isWorkspaceMutationBlocked)
    }
}

/// Keeps the clock awake only while its timer runs; full screen on Mac.
private struct ClockScreenAwake: ViewModifier {
    let model: AppModel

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
            .onDisappear { Self.setFullScreen(false) }
#endif
    }

#if os(macOS)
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

#if os(iOS) || os(macOS)
import SwiftUI

struct PermissionIntroductionView: View {
    let model: AppModel
    @State private var isRequesting = false

    var body: some View {
        ZStack {
            RailwayBackdrop()
            ScrollView {
                VStack(spacing: 24) {
                    if !model.isSignedIn && !model.isTimerActive && !model.isWorkspaceMutationBlocked {
                        Button("Start focus", systemImage: "play.fill") {
                            guard model.selectedPhase == .focus || model.selectPhase(.focus, from: .timerControls),
                                  model.start() else { return }
                            model.skipTimerAlertPermissions()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(isRequesting)
                        Text("Start on this device. Set up alerts and sync later in Account.")
                            .multilineTextAlignment(.center)
                            .foregroundStyle(PomodoroughTheme.sky)
                    }
                    introduction
                    permissionCards
                    actions
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 32)
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity)
            }
        }
        // R56-AP04: this view always draws the navy railway backdrop, so
        // system controls and scroll chrome use the dark scheme in both
        // appearances.
        .environment(\.colorScheme, .dark)
    }

    private var introduction: some View {
        VStack(spacing: 14) {
            RouteClockMark()
            Text("BEFORE DEPARTURE")
                .font(.caption.monospaced().bold())
                .tracking(2)
                .foregroundStyle(PomodoroughTheme.ticket)
            Text("Hear when time is up")
                .font(.largeTitle.bold())
                .multilineTextAlignment(.center)
                .foregroundStyle(PomodoroughTheme.porcelain)
            Text(TimerAlertCopy.current.introductionSummary)
                .font(.body)
                .multilineTextAlignment(.center)
                .foregroundStyle(PomodoroughTheme.sky)
        }
        .accessibilityRepresentation {
            Text("Hear when time is up")
                .accessibilityValue(TimerAlertCopy.current.introductionSummary)
        }
    }

    @ViewBuilder
    private var permissionCards: some View {
        VStack(spacing: 12) {
            PermissionIntroductionCard(
                icon: "bell.badge.fill",
                title: "Notifications",
                detail: TimerAlertCopy.current.notificationDetail,
                color: PomodoroughTheme.sky
            )
#if os(iOS)
            if #available(iOS 26.0, *) {
                PermissionIntroductionCard(
                    icon: "alarm.fill",
                    title: "Alarms",
                    detail: "Requests a system timer alarm at the end, including while Pomodorough is not open. Delivery is controlled by iOS.",
                    color: PomodoroughTheme.signal
                )
            }
#endif
        }
    }

    private var actions: some View {
        VStack(spacing: 12) {
            Button {
                isRequesting = true
                Task {
                    await model.allowTimerAlerts()
                    isRequesting = false
                }
            } label: {
                HStack(spacing: 10) {
                    if isRequesting { ProgressView().tint(PomodoroughTheme.platform) }
                    Text("Allow timer alerts").font(.headline)
                }
                .frame(maxWidth: .infinity, minHeight: 52)
                // R55-AU03: a plain button hit-tests only drawn content, so
                // the label's shape must cover the whole yellow bar drawn
                // behind it; it also sizes the accessibility frame.
                .contentShape(.rect(cornerRadius: 14))
            }
            .buttonStyle(.plain)
            .foregroundStyle(PomodoroughTheme.platform)
            .background(PomodoroughTheme.ticket, in: .rect(cornerRadius: 14))
            .disabled(isRequesting)
            skipButton
            Text("Permissions are optional. The timer still works while Pomodorough is open.")
                .font(.footnote)
                .multilineTextAlignment(.center)
                .foregroundStyle(PomodoroughTheme.steel)
                .accessibilityHidden(true)
        }
    }

    private var skipButton: some View {
        Button(action: model.skipTimerAlertPermissions) {
            Text("Not now")
#if os(iOS)
                // R55-AU09: the touch-target minimum belongs on the label.
                // Outside it, it only pads the layout, and the button keeps
                // the 20 pt text as its frame. The shape keeps the whole slot
                // as the target under any button style: a plain style
                // hit-tests only the drawn text.
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.rect)
#endif
        }
        .font(.headline)
        .foregroundStyle(PomodoroughTheme.porcelain)
#if os(macOS)
        .frame(minHeight: 44)
#endif
        .disabled(isRequesting)
        .accessibilityHint("Continues without timer alerts. The timer still works while Pomodorough is open.")
    }
}

#if DEBUG
#Preview {
    PermissionIntroductionView(model: AppModel.preview(.local))
}
#endif
#endif

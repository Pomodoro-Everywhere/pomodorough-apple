import SwiftUI

struct MiniTimer: View {
    let model: AppModel
    @Environment(\.mainTabSelection) private var selection

    var body: some View {
        Group { bar }
            .animateChange(of: model.activeTimer?.status)
            .animateChange(of: model.activeTimer?.phase)
    }

    @ViewBuilder
    private var bar: some View {
        if let timer = model.activeTimer, timer.status == .running || timer.status == .paused {
            HStack {
                clock(timer)
                Spacer(minLength: 0)
                Button {
                    guard model.activeTimer == timer else { return }
                    if timer.status == .running { model.pause() } else { model.resume() }
                } label: {
                    Text(timer.status == .running ? String(localized: "Pause") : String(localized: "Resume"))
                }
                .primaryActionButtonStyle()
                .controlSize(.large)
                .layoutPriority(1)
                .disabled(model.isWorkspaceMutationBlocked)
                .accessibilityIdentifier("miniTimer.toggle")
            }
            .padding(.horizontal)
            .padding(.vertical)
            .background(.bar)
        }
    }

    private func clock(_ timer: CanonicalTimer) -> some View {
        let title = model.displayTask(for: timer)?.title ?? timer.phase.title
        return Button {
            selection.wrappedValue = .today
        } label: {
            VStack(alignment: .leading) {
                TimelineView(.animation(minimumInterval: 1, paused: timer.status == .paused)) { _ in
                    let clockText = model.isInFlowOvertime(timer)
                        ? FlowModePreference.overtimeText(model.overtimeForDisplay(timer))
                        : TimerDial.timeText(model.remainingForDisplay(timer))
                    Text(clockText)
                        .font(.headline.monospacedDigit())
                }
                Text(title).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    .animateChange(of: title)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("miniTimer.clock")
        .accessibilityHint("Timer")
    }
}

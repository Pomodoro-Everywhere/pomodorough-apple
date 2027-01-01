import ActivityKit
import Foundation

struct TimerActivityAttributes: ActivityAttributes {
    let timerID: String

    struct ContentState: Codable, Hashable {
        let phase: String
        let taskTitle: String?
        let startedAt: Date
        let endsAt: Date
        let remaining: TimeInterval
        let isPaused: Bool
        var openEnded: Bool? = nil
        var pausedElapsed: TimeInterval? = nil

        static let maxOpenEndedDuration: TimeInterval = 14_400

        var isOpenEndedFocus: Bool { openEnded == true && phase == "focus" }
        var plannedDuration: TimeInterval { max(0, endsAt.timeIntervalSince(startedAt)) }
        var flowLimit: Date { startedAt.addingTimeInterval(Self.maxOpenEndedDuration) }

        var isPausedInFlowOvertime: Bool {
            guard isPaused, isOpenEndedFocus else { return false }
            if let pausedElapsed { return pausedElapsed >= plannedDuration }
            return remaining <= 0
        }

        var frozenFlowOvertime: TimeInterval {
            guard isPausedInFlowOvertime else { return 0 }
            let elapsed = pausedElapsed ?? plannedDuration
            return max(0, elapsed - plannedDuration)
        }

        func liveActivityTiming(stale: Bool, at now: Date) -> LiveActivityTiming {
            let duration = plannedDuration
            if isPaused {
                if isPausedInFlowOvertime {
                    let extra = frozenFlowOvertime
                    let lap = duration > 0 ? (extra / duration).truncatingRemainder(dividingBy: 1) : 0
                    return LiveActivityTiming(
                        interval: nil, countsDown: true, remaining: extra,
                        progress: extra > 0 && lap == 0 ? 1 : lap, complete: false, isFlowOvertime: true
                    )
                }
                let progress = duration > 0 ? min(1, max(0, remaining / duration)) : 0
                return LiveActivityTiming(
                    interval: nil, countsDown: true, remaining: remaining,
                    progress: progress, complete: false, isFlowOvertime: false
                )
            }
            return runningLiveActivityTiming(stale: stale, at: now, duration: duration)
        }

        private func runningLiveActivityTiming(
            stale: Bool,
            at now: Date,
            duration: TimeInterval
        ) -> LiveActivityTiming {
            let complete = isOpenEndedFocus ? now >= flowLimit : stale
            if complete {
                return LiveActivityTiming(
                    interval: nil, countsDown: true, remaining: 0,
                    progress: 0, complete: true, isFlowOvertime: false
                )
            }
            if isOpenEndedFocus && (stale || now >= endsAt) && now < flowLimit {
                let extra = max(0, now.timeIntervalSince(endsAt))
                return LiveActivityTiming(
                    interval: endsAt...flowLimit, countsDown: false, remaining: extra,
                    progress: 0, complete: false, isFlowOvertime: true
                )
            }
            let progress = duration > 0 ? min(1, max(0, remaining / duration)) : 0
            return LiveActivityTiming(
                interval: min(startedAt, endsAt)...endsAt, countsDown: true, remaining: remaining,
                progress: progress, complete: false, isFlowOvertime: false
            )
        }
    }
}

struct LiveActivityTiming: Equatable, Sendable {
    let interval: ClosedRange<Date>?
    let countsDown: Bool
    let remaining: TimeInterval
    let progress: Double
    let complete: Bool
    let isFlowOvertime: Bool
}

#if os(iOS)
import AlarmKit

@available(iOS 26.0, *)
struct TimerAlarmMetadata: AlarmMetadata {
    let timerID: String
    let phase: String
}
#endif

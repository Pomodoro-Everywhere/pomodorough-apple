import Foundation
import Testing
@testable import Pomodorough

@Suite("Flow mode, break length, and Iroh v2", .sentryCaptureScope)
struct FlowModeAndIrohV2Tests {
    @Test func flowPreferenceIsDeviceLocalAndOffByDefault() {
        let suite = "flow-pref-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(FlowModePreference.isEnabled(in: defaults) == false)
        FlowModePreference.setEnabled(true, in: defaults)
        #expect(FlowModePreference.isEnabled(in: defaults) == true)
    }

    @Test func timerCommandEncodesOpenEndedOnlyOnFocusStart() throws {
        let anchor = Date(timeIntervalSince1970: 1_700_000_000)
        let openFocus = TimerCommand(
            id: "command-open-focus-1",
            deviceSequence: 1,
            timerId: "timer-open-focus-1",
            taskId: nil,
            type: .start,
            phase: .focus,
            plannedDurationMs: 1_500_000,
            occurredAt: anchor,
            hlcWallMs: 1_700_000_000_000,
            hlcCounter: 0,
            observedElapsedMs: 0,
            openEnded: true
        )
        let focusJSON = try JSONSerialization.jsonObject(with: JSONEncoder.api.encode(openFocus)) as? [String: Any]
        #expect(focusJSON?["openEnded"] as? Bool == true)

        let ordinaryFocus = TimerCommand(
            id: "command-ordinary-1",
            deviceSequence: 2,
            timerId: "timer-ordinary-1",
            taskId: nil,
            type: .start,
            phase: .focus,
            plannedDurationMs: 1_500_000,
            occurredAt: anchor,
            hlcWallMs: 1_700_000_000_000,
            hlcCounter: 1,
            observedElapsedMs: 0,
            openEnded: false
        )
        let ordinaryJSON = try JSONSerialization.jsonObject(with: JSONEncoder.api.encode(ordinaryFocus)) as? [String: Any]
        #expect(ordinaryJSON?["openEnded"] == nil)

        let breakStart = TimerCommand(
            id: "command-break-1",
            deviceSequence: 3,
            timerId: "timer-break-1",
            taskId: nil,
            type: .start,
            phase: .shortBreak,
            plannedDurationMs: 300_000,
            occurredAt: anchor,
            hlcWallMs: 1_700_000_000_000,
            hlcCounter: 2,
            observedElapsedMs: 0,
            openEnded: true
        )
        #expect(breakStart.isValid == false)
        let breakJSON = try JSONSerialization.jsonObject(with: JSONEncoder.api.encode(breakStart)) as? [String: Any]
        #expect(breakJSON?["openEnded"] == nil)
    }

    @Test func openEndedElapsedExceedsPlanOnlyWhenOpenEnded() {
        let anchor = Date(timeIntervalSince1970: 1_700_000_000)
        let openTimer = CanonicalTimer(
            id: "timer-flow-1",
            taskId: nil,
            phase: .focus,
            status: .running,
            plannedDurationMs: 1_500_000,
            elapsedAtAnchorMs: 0,
            anchorAt: anchor,
            lastIntent: nil,
            openEnded: true,
            startedAt: anchor
        )
        let atOvertime = anchor.addingTimeInterval(1_500 + 440)
        #expect(openTimer.elapsed(at: atOvertime) == 1_940)
        #expect(openTimer.remaining(at: atOvertime) == 0)
        #expect(openTimer.overtime(at: atOvertime) == 440)
        #expect(openTimer.isInFlowOvertime(at: atOvertime) == true)
        #expect(openTimer.autoCompletionRemaining(at: atOvertime) == 14_400 - 1_940)
        #expect(FlowModePreference.overtimeText(openTimer.overtime(at: atOvertime)) == "+07:20")
        #expect(openTimer.elapsed(at: anchor.addingTimeInterval(20_000)) == 14_400)
        #expect(openTimer.autoCompletionRemaining(at: anchor.addingTimeInterval(14_400)) == 0)

        let regularHistory = HistoryItem(
            id: "h-regular",
            timerId: "t-regular",
            commandId: "c-regular",
            taskId: nil,
            phase: .focus,
            status: "completed",
            plannedDurationMs: 1_500_000,
            completedAt: atOvertime,
            endedAt: atOvertime,
            elapsedMs: 1_940_000,
            openEnded: nil
        )
        #expect(regularHistory.isValid == false)

        let flowHistory = HistoryItem(
            id: "h-flow",
            timerId: "t-flow",
            commandId: "c-flow",
            taskId: nil,
            phase: .focus,
            status: "completed",
            plannedDurationMs: 1_500_000,
            completedAt: atOvertime,
            endedAt: atOvertime,
            elapsedMs: 1_940_000,
            openEnded: true,
            startedAt: anchor,
            startEstimated: true
        )
        #expect(flowHistory.isValid == true)
        #expect(flowHistory.knownStartedAt == nil)
    }

    @Test func openEndedWidgetAndWatchDoNotFinishAtZero() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let plannedEnd = start.addingTimeInterval(1_500)
        let overtime = plannedEnd.addingTimeInterval(440)
#if os(iOS)
        let snapshot = TimerWidgetSnapshot(timer: TimerActivityAttributes.ContentState(
            phase: "focus",
            taskTitle: "Taxes",
            startedAt: start,
            endsAt: plannedEnd,
            remaining: 1_500,
            isPaused: false,
            openEnded: true
        ))
        #expect(snapshot.isComplete(at: overtime) == false)
        #expect(snapshot.isComplete(at: start.addingTimeInterval(14_400)) == true)
#endif

        let watch = WatchTimerSnapshot(
            phase: "focus",
            status: "running",
            plannedDurationMs: 1_500_000,
            elapsedAtAnchorMs: 0,
            anchorAt: start,
            selectedPhase: "focus",
            focusDurationMs: 1_500_000,
            shortBreakDurationMs: 300_000,
            longBreakDurationMs: 900_000,
            updatedAt: start,
            openEnded: true
        )
        #expect(watch.isInFlowOvertime(at: overtime) == true)
        #expect(watch.overtime(at: overtime) == 440)
        #expect(watch.isInFlowOvertime(at: start.addingTimeInterval(1_499)) == false)
    }

    @Test func timerControlsFlowVoiceOverLabelsAndZeroBoundaryTick() {
        let anchor = Date(timeIntervalSince1970: 1_700_000_000)
        let runningFlow = CanonicalTimer(
            id: "t-flow", taskId: nil, phase: .focus, status: .running,
            plannedDurationMs: 1_500_000, elapsedAtAnchorMs: 0, anchorAt: anchor,
            lastIntent: nil, openEnded: true, startedAt: anchor
        )
        let pausedFlow = CanonicalTimer(
            id: "t-flow", taskId: nil, phase: .focus, status: .paused,
            plannedDurationMs: 1_500_000, elapsedAtAnchorMs: 1_940_000, anchorAt: anchor,
            lastIntent: nil, openEnded: true, startedAt: anchor
        )
        #expect(TimerControls.accessibilityTitle(
            for: .finish, title: "Pause", primaryTitle: "Finish", isFlowOvertime: true, timerStatus: .running
        ) == String(localized: "Pause timer"))
        #expect(TimerControls.accessibilityTitle(
            for: .finish, title: "Resume", primaryTitle: "Finish", isFlowOvertime: true, timerStatus: .paused
        ) == String(localized: "Resume timer"))
        #expect(TimerControls.accessibilityTitle(
            for: .finish, title: "Finish", primaryTitle: "Pause", isFlowOvertime: false, timerStatus: .running
        ) == String(localized: "Finish timer"))
        #expect(TimerControls.needsFlowZeroTick(for: runningFlow, isFlowOvertime: false) == true)
        #expect(TimerControls.needsFlowZeroTick(for: runningFlow, isFlowOvertime: true) == false)
        #expect(TimerControls.needsFlowZeroTick(for: pausedFlow, isFlowOvertime: false) == false)
    }

#if os(iOS)
    @Test func liveActivityAndWidgetFreezePausedFlowOvertimeAndTransitionAtZero() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let plannedEnd = start.addingTimeInterval(1_500)
        let pausedTimer = CanonicalTimer(
            id: "t-paused-flow", taskId: nil, phase: .focus, status: .paused,
            plannedDurationMs: 1_500_000, elapsedAtAnchorMs: 1_940_000,
            anchorAt: start.addingTimeInterval(1_940), lastIntent: nil, openEnded: true, startedAt: start
        )
        let pausedState = TimerActivityAttributes.ContentState(timer: pausedTimer, taskTitle: "Taxes")
        #expect(pausedState.pausedElapsed == 1_940)
        #expect(pausedState.isPausedInFlowOvertime == true)
        #expect(pausedState.frozenFlowOvertime == 440)
        let pausedTiming = pausedState.liveActivityTiming(stale: false, at: start.addingTimeInterval(5_000))
        #expect(pausedTiming.isFlowOvertime == true)
        #expect(pausedTiming.interval == nil)
        #expect(pausedTiming.remaining == 440)

        let runningState = TimerActivityAttributes.ContentState(
            phase: "focus", taskTitle: "Taxes", startedAt: start, endsAt: plannedEnd,
            remaining: 1_500, isPaused: false, openEnded: true
        )
        #expect(TimerLiveActivityCoordinator.staleDate(for: runningState, at: start.addingTimeInterval(600)) == plannedEnd)
        #expect(TimerLiveActivityCoordinator.staleDate(for: runningState, at: plannedEnd) == runningState.flowLimit)
        let zeroStaleTiming = runningState.liveActivityTiming(stale: true, at: plannedEnd.addingTimeInterval(-1))
        #expect(zeroStaleTiming.isFlowOvertime == true)
        #expect(zeroStaleTiming.complete == false)
        #expect(zeroStaleTiming.countsDown == false)
        #expect(zeroStaleTiming.interval == plannedEnd...runningState.flowLimit)
    }
#endif

    @Test @MainActor func openEndedFocusDoesNotAutoFinishAtZeroAndScalesBreak() throws {
        let anchor = Date(timeIntervalSince1970: 1_700_000_000)
        var currentTime = anchor
        let suite = "flow-model-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        FlowModePreference.setEnabled(true, in: defaults)

        let model = AppModel(
            defaults: defaults,
            now: { currentTime },
            uptime: { currentTime.timeIntervalSince(anchor) + 100 }
        )
        #expect(model.start() == true)
        let started = try #require(model.activeTimer)
        #expect(started.isOpenEnded == true)

        currentTime = anchor.addingTimeInterval(1_500 + 1_500) // 50 min on 25 min plan
        model.completeIfNeeded(timerID: started.id, at: currentTime)
        #expect(model.activeTimer?.id == started.id)
        #expect(model.activeTimer?.status == .running)
        #expect(model.isInFlowOvertime(started) == true)

        #expect(model.finish(at: currentTime) == true)
        let scaledBreakMs = model.nextBreakDurationMs(for: .shortBreak)
        #expect(scaledBreakMs == 600_000) // 5 min * 50/25 = 10 min
    }

    @Test func irohV2RejectsV1InviteWithPlainLanguageUpdateMessage() throws {
        let secret = Data(0...31)
        let roomID = try IrohProtocolV1.roomID(for: secret)
        let v1JSON = Data("""
        {"endpointTicket":"endpoint","roomId":"\(roomID)","roomSecret":"\(Base64URL.encode(secret))","v":1}
        """.utf8)
        let v1Invite = IrohProtocolV1.invitePrefix + Base64URL.encode(v1JSON)

        do {
            _ = try IrohRoomInvite.decode(v1Invite)
            Issue.record("Expected outdatedInvite for v1 invite")
        } catch IrohProtocolError.outdatedInvite {
            let text = IrohProtocolError.outdatedInvite.localizedDescription.lowercased()
            #expect(text.contains("update"))
        }
    }

    @Test func irohV2RPCValidationAcceptsOpenEndedFocusAndStartedAt() throws {
        let roomID = try IrohProtocolV1.roomID(for: Data(0...31))
        let requestID = try IrohProtocolV1.makeRequestID(at: Date(timeIntervalSince1970: 1_000))
        let openStart: [String: Any] = [
            "id": "command-open-1",
            "deviceSequence": 1,
            "timerId": "timer-open-1",
            "type": "start",
            "phase": "focus",
            "plannedDurationMs": 1_500_000,
            "occurredAt": "2026-12-23T09:00:00Z",
            "hlcWallMs": 1_700_000_000_000,
            "hlcCounter": 0,
            "observedElapsedMs": 0,
            "openEnded": true
        ]
        try IrohRPCMessageValidation.validateTimerOperation(openStart)

        var badBreak = openStart
        badBreak["phase"] = "short_break"
        #expect(throws: IrohProtocolError.self) {
            try IrohRPCMessageValidation.validateTimerOperation(badBreak)
        }

        let validHello: [String: Any] = [
            "protocolVersion": 2,
            "roomId": roomID,
            "requestId": requestID,
            "kind": "hello"
        ]
        try IrohRPCMessageValidation.validateEnvelope(validHello)
    }
}

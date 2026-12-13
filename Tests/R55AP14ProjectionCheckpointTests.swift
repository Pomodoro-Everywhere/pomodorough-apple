import Foundation
import Sentry
import Testing
@testable import Pomodorough

@Suite("R55-AP14 signed-out projection checkpointing", .serialized, .sentryCaptureScope)
struct R55AP14ProjectionCheckpointTests {
    private let baseEpoch: TimeInterval = 1_710_000_000

    @MainActor
    private func makeController() -> TimerSessionController {
        TimerSessionController { try SharedCore.bundled() }
    }

    private func appendCycle(
        index: Int,
        taskID: String?,
        state: inout PersistedTimerState,
        clockMs: inout Int64
    ) {
        let timerID = String(format: "timer-ap14-%04d", index)
        let focusMs: Int64 = 1_500_000
        let specs: [(CommandType, Int64, Int64)] = [
            (.start, 0, 0),
            (.finish, focusMs, focusMs),
            (.clear, 1_000, focusMs),
        ]
        for (step, (kind, deltaMs, elapsedMs)) in specs.enumerated() {
            clockMs += max(1_000, deltaMs)
            let date = Date(timeIntervalSince1970: Double(clockMs) / 1_000.0)
            let seq = state.nextSequence
            state.nextSequence += 1
            let id = String(format: "cmd-ap14-%04d-%d", index, step)
            let command = TimerCommand(
                id: id,
                deviceSequence: seq,
                timerId: timerID,
                taskId: kind == .start ? taskID : nil,
                type: kind,
                phase: .focus,
                plannedDurationMs: focusMs,
                occurredAt: date,
                hlcWallMs: clockMs,
                hlcCounter: 0,
                observedElapsedMs: elapsedMs
            )
            state.pendingCommands.append(command)
            state.recordNeverSentCommand(id: id)
            state.hlcWallMs = clockMs
        }
    }

    private func appendTaskUpsert(
        id: String,
        taskID: String,
        title: String,
        state: inout PersistedTimerState,
        clockMs: inout Int64
    ) {
        clockMs += 1_000
        let date = Date(timeIntervalSince1970: Double(clockMs) / 1_000.0)
        let op = TaskOperation(
            id: id,
            taskId: taskID,
            type: .upsert,
            title: title,
            occurredAt: date,
            hlcWallMs: clockMs,
            hlcCounter: 0
        )
        state.pendingTaskOperations.append(op)
        state.recordNeverSentTaskOperation(id: id)
        state.hlcWallMs = clockMs
    }

    private func appendTaskRename(
        id: String,
        taskID: String,
        title: String,
        state: inout PersistedTimerState,
        clockMs: inout Int64
    ) {
        clockMs += 1_000
        let date = Date(timeIntervalSince1970: Double(clockMs) / 1_000.0)
        let op = TaskOperation(
            id: id,
            taskId: taskID,
            type: .rename,
            title: title,
            occurredAt: date,
            hlcWallMs: clockMs,
            hlcCounter: 0
        )
        state.pendingTaskOperations.append(op)
        state.recordNeverSentTaskOperation(id: id)
        state.hlcWallMs = clockMs
    }

    private func assertSnapshotParity(
        _ checkpointed: CoreProjectionOutput,
        _ full: CoreProjectionOutput
    ) {
        #expect(checkpointed.canonicalTimer == full.canonicalTimer)
        #expect(checkpointed.history == full.history)
        #expect(checkpointed.tasks == full.tasks)
        #expect(checkpointed.durationsMs == full.durationsMs)
        #expect(checkpointed.autoStartBreaks == full.autoStartBreaks)
        #expect(checkpointed.selectedTaskId == full.selectedTaskId)
    }

    @MainActor
    private func buildSignedOutStateWith55Cycles(
        controller: TimerSessionController
    ) -> (state: PersistedTimerState, taskID: String, now: Date, foldCount: Int, foldDuration: Duration) {
        var state = PersistedTimerState.fresh()
        var clockMs = Int64(baseEpoch * 1_000)
        let taskID = FocusTask(title: "Deep Work")!.id.uuidString.lowercased()
        appendTaskUpsert(id: "task-op-0", taskID: taskID, title: "Deep Work", state: &state, clockMs: &clockMs)
        var foldCount = 0
        let clock = ContinuousClock()
        var totalFoldDuration = Duration.zero
        for index in 0..<55 {
            appendCycle(index: index, taskID: taskID, state: &state, clockMs: &clockMs)
            let now = Date(timeIntervalSince1970: Double(clockMs) / 1_000.0)
            let elapsed = clock.measure {
                if controller.foldCheckpointIfNeeded(in: &state, replicationMode: .centralized, physicalNow: now) {
                    foldCount += 1
                }
            }
            totalFoldDuration += elapsed
        }
        let now = Date(timeIntervalSince1970: Double(clockMs) / 1_000.0)
        return (state, taskID, now, foldCount, totalFoldDuration)
    }

    @Test @MainActor
    func parityAcross165SignedOutCommandsAndBoundedFoldRuntime() throws {
        let controller = makeController()
        let built = buildSignedOutStateWith55Cycles(controller: controller)
        let state = built.state
        let checkpoint = try #require(state.projectionCheckpoint)
        #expect(built.foldCount >= 4)
        #expect(state.pendingCommands.count == 165)
        #expect(state.pendingTaskOperations.count == 1)
        #expect(checkpoint.foldedIDs.commands.count >= 120)
        #expect(state.pendingCommands.count - checkpoint.foldedIDs.commands.count <= 36)

        var uncheckpointed = state
        uncheckpointed.projectionCheckpoint = nil
        let clock = ContinuousClock()
        var checkpointedOutput: CoreProjectionOutput?
        var fullOutput: CoreProjectionOutput?
        let checkpointedDuration = try clock.measure {
            checkpointedOutput = try controller.project(state, replicationMode: .centralized, physicalNow: built.now)
        }
        let fullDuration = try clock.measure {
            fullOutput = try controller.project(uncheckpointed, replicationMode: .centralized, physicalNow: built.now)
        }
        let cpOut = try #require(checkpointedOutput)
        let fullOut = try #require(fullOutput)
        assertSnapshotParity(cpOut, fullOut)
        #expect(cpOut.history.count == 55)
        #expect(built.foldDuration < .seconds(15))
        #expect(checkpointedDuration < .seconds(5))
        #expect(fullDuration >= .zero)
        print("AP14_TIMING folds=\(built.foldCount) foldedCmds=\(checkpoint.foldedIDs.commands.count)/\(state.pendingCommands.count) foldTotal=\(built.foldDuration) checkpointedProject=\(checkpointedDuration) fullProject=\(fullDuration)")
    }

    @Test @MainActor
    func premisePInvalidatesCheckpointOnOutOfOrderClockAndEarlierOccurredAt() throws {
        let controller = makeController()
        let built = buildSignedOutStateWith55Cycles(controller: controller)
        let checkpoint = try #require(built.state.projectionCheckpoint)

        // Out-of-order HLC <= newest folded command invalidates premise P.
        var badClockState = built.state
        let oldCmd = TimerCommand(
            id: "cmd-out-of-order-hlc",
            deviceSequence: badClockState.nextSequence,
            timerId: "timer-out-of-order-hlc",
            taskId: nil,
            type: .start,
            phase: .focus,
            plannedDurationMs: 1_500_000,
            occurredAt: built.now.addingTimeInterval(60),
            hlcWallMs: Int64(baseEpoch * 1_000) + 500,
            hlcCounter: 0,
            observedElapsedMs: 0
        )
        badClockState.nextSequence += 1
        badClockState.pendingCommands.append(oldCmd)
        badClockState.recordNeverSentCommand(id: oldCmd.id)
        let pendingBadClock = badClockState.safeProjectionPending()
        #expect(checkpoint.reduce(current: checkpoint.source, pending: pendingBadClock) == nil)
        let cpOut1 = try controller.project(badClockState, replicationMode: .centralized, physicalNow: built.now)
        var full1 = badClockState
        full1.projectionCheckpoint = nil
        assertSnapshotParity(cpOut1, try controller.project(full1, replicationMode: .centralized, physicalNow: built.now))

        // Earlier occurredAt on a timed command invalidates premise P.
        var earlyTimeState = built.state
        let earlyCmd = TimerCommand(
            id: "cmd-early-occurred-at",
            deviceSequence: earlyTimeState.nextSequence,
            timerId: "timer-early-occurred-at",
            taskId: nil,
            type: .start,
            phase: .focus,
            plannedDurationMs: 1_500_000,
            occurredAt: Date(timeIntervalSince1970: baseEpoch + 10),
            hlcWallMs: earlyTimeState.hlcWallMs + 10_000,
            hlcCounter: 0,
            observedElapsedMs: 0
        )
        earlyTimeState.nextSequence += 1
        earlyTimeState.pendingCommands.append(earlyCmd)
        earlyTimeState.recordNeverSentCommand(id: earlyCmd.id)
        #expect(checkpoint.reduce(current: checkpoint.source, pending: earlyTimeState.safeProjectionPending()) == nil)
    }

    @Test @MainActor
    func premiseP2InvalidatesCheckpointWhenLaterCommandRevivesFoldedTimer() throws {
        let controller = makeController()
        let built = buildSignedOutStateWith55Cycles(controller: controller)
        let checkpoint = try #require(built.state.projectionCheckpoint)
        let foldedTimerID = try #require(built.state.pendingCommands.first?.timerId)

        var revivedState = built.state
        let reviveMs = revivedState.hlcWallMs + 5_000
        let reviveCmd = TimerCommand(
            id: "cmd-revive-folded",
            deviceSequence: revivedState.nextSequence,
            timerId: foldedTimerID,
            taskId: nil,
            type: .resume,
            phase: .focus,
            plannedDurationMs: 1_500_000,
            occurredAt: Date(timeIntervalSince1970: Double(reviveMs) / 1_000.0),
            hlcWallMs: reviveMs,
            hlcCounter: 0,
            observedElapsedMs: 0
        )
        revivedState.nextSequence += 1
        revivedState.pendingCommands.append(reviveCmd)
        revivedState.recordNeverSentCommand(id: reviveCmd.id)
        #expect(checkpoint.reduce(current: checkpoint.source, pending: revivedState.safeProjectionPending()) == nil)

        var fullState = revivedState
        fullState.projectionCheckpoint = nil
        let cpOut = try controller.project(revivedState, replicationMode: .centralized, physicalNow: built.now)
        let fullOut = try controller.project(fullState, replicationMode: .centralized, physicalNow: built.now)
        assertSnapshotParity(cpOut, fullOut)
    }

    @Test @MainActor
    func pendingTaskRenameFallsBackToFullCheckpointAndApplyWithExactParity() throws {
        let controller = makeController()
        let built = buildSignedOutStateWith55Cycles(controller: controller)
        var state = built.state
        var clockMs = state.hlcWallMs
        let draftTaskID = FocusTask(title: "Draft Title")!.id.uuidString.lowercased()
        let finalTaskID = FocusTask(title: "Final Title")!.id.uuidString.lowercased()
        appendTaskUpsert(id: "task-op-rename-src", taskID: draftTaskID, title: "Draft Title", state: &state, clockMs: &clockMs)
        appendCycle(index: 56, taskID: draftTaskID, state: &state, clockMs: &clockMs)
        appendTaskUpsert(id: "task-op-rename-dst", taskID: finalTaskID, title: "Final Title", state: &state, clockMs: &clockMs)
        appendTaskRename(id: "task-op-rename-edge", taskID: draftTaskID, title: "Final Title", state: &state, clockMs: &clockMs)
        let now = Date(timeIntervalSince1970: Double(clockMs) / 1_000.0)
        #expect(CoreHistoryDelta.hasPendingRename(in: state.safeProjectionPending()))

        let cpOut = try controller.project(state, replicationMode: .centralized, physicalNow: now)
        var fullState = state
        fullState.projectionCheckpoint = nil
        let fullOut = try controller.project(fullState, replicationMode: .centralized, physicalNow: now)
        assertSnapshotParity(cpOut, fullOut)
        #expect(cpOut.tasks.contains { $0.title == "Final Title" })
    }

    @Test @MainActor
    func checkpointClearedOnSignInAccountSwitchIrohMigrationAndCorruptDecode() throws {
        let controller = makeController()
        let built = buildSignedOutStateWith55Cycles(controller: controller)
        #expect(built.state.projectionCheckpoint != nil)

        // Sign-in / prepare(for:) clears checkpoint.
        var signedIn = built.state
        let user = User(id: "user-1", email: "a@example.com", name: "A", avatarUrl: "")
        signedIn.prepare(for: user)
        #expect(signedIn.projectionCheckpoint == nil)
        #expect(!PersistedProjectionCheckpoint.isEligible(state: signedIn, replicationMode: .centralized))

        // Account switch staging clears checkpoint.
        var switchState = built.state
        switchState.cachedUser = user
        switchState.projectionCheckpoint = built.state.projectionCheckpoint
        let other = User(id: "user-2", email: "b@example.com", name: "B", avatarUrl: "")
        let lifecycle = AccountLifecycleController(
            api: APIClient(),
            googleIdentityProvider: RecordingGoogleIdentityProvider()
        )
        let switched = try #require(lifecycle.stageAccountSwitch(to: other, state: switchState))
        #expect(switched.state.projectionCheckpoint == nil)

        // Ineligible Iroh mode clears checkpoint when folding.
        var irohState = built.state
        #expect(!controller.foldCheckpointIfNeeded(in: &irohState, replicationMode: .iroh, physicalNow: built.now))
        #expect(irohState.projectionCheckpoint == nil)

        // Legacy migration clears checkpoint.
        var migrated = built.state
        _ = PersistedLegacyMigration.migrateDurationSettings(state: &migrated)
        #expect(migrated.projectionCheckpoint == nil)

        // Corrupt JSON checkpoint drops lossily to nil without failing PersistedTimerState decode.
        let encoded = try JSONEncoder.api.encode(built.state)
        var object = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object["projectionCheckpoint"] = ["broken": "Buy medical pills"]
        let tampered = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder.api.decode(PersistedTimerState.self, from: tampered)
        #expect(decoded.projectionCheckpoint == nil)
        #expect(decoded.pendingCommands.count == 165)
    }

    @Test @MainActor
    func staleCheckpointRejectedByCoreFallsBackWithoutLeakingTaskTitles() throws {
        let controller = makeController()
        let built = buildSignedOutStateWith55Cycles(controller: controller)
        let valid = try #require(built.state.projectionCheckpoint)
        let bogusSelectedBase = CoreProjectionBase(
            canonicalTimer: valid.base.canonicalTimer,
            history: valid.base.history,
            tasks: valid.base.tasks,
            durationsMs: valid.base.durationsMs,
            autoStartBreaks: valid.base.autoStartBreaks,
            selectedTaskId: UUID().uuidString.lowercased()
        )
        var state = built.state
        state.projectionCheckpoint = PersistedProjectionCheckpoint(
            source: valid.source,
            base: bogusSelectedBase,
            foldedIDs: valid.foldedIDs,
            keptIDs: valid.keptIDs,
            itemsSHA256: valid.itemsSHA256
        )
        let captured = LockedTestValue<[NSError]>([])
        SentryCapture.setTestBackend { error in
            var current = captured.value
            current.append(error as NSError)
            captured.value = current
        }
        defer { SentryCapture.resetForTesting() }

        let cpOut = try controller.project(state, replicationMode: .centralized, physicalNow: built.now)
        var fullState = state
        fullState.projectionCheckpoint = nil
        assertSnapshotParity(cpOut, try controller.project(fullState, replicationMode: .centralized, physicalNow: built.now))
        try #require(captured.value.count == 1)
        let diagnostic = captured.value[0]
        #expect(!String(describing: diagnostic).contains("Deep Work"))
        #expect(diagnostic.userInfo["identity"] as? String == "ProjectionCheckpointError.staleCheckpoint")
        #expect(diagnostic.localizedDescription == "projection-checkpoint-stale")
        let clean = try #require(DiagnosticPrivacy.scrub(Event(error: diagnostic)))
        #expect(clean.tags?["operation"] == "timer.failure")
        #expect(clean.tags?["error_identity"] == "ProjectionCheckpointError.staleCheckpoint")
        #expect(clean.exceptions?.first?.type == "ProjectionCheckpointError.staleCheckpoint")
        #expect(clean.exceptions?.first?.value == "projection-checkpoint-stale")
        #expect(clean.message?.formatted == "timer.failure: ProjectionCheckpointError.staleCheckpoint: projection-checkpoint-stale")
        #expect(!ProjectionCheckpointError.staleCheckpoint.description.contains("Deep Work"))
        #expect(!ProjectionCheckpointError.foldFailed.description.contains("Deep Work"))
    }
}

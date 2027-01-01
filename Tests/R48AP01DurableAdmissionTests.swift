import Foundation
import Testing
@testable import Pomodorough

@Suite("R48-AP01 durable queued admission")
struct R48AP01DurableAdmissionTests {
    @Test @MainActor
    func durationInFlightQueuedPreservesOldProof() throws {
        let controller = makeController()
        var state = PersistedTimerState.fresh()
        state = try seedDuration(state: state, controller: controller, minutes: 30)
        let claimed = try claim(state: state)
        let before = claimed.retired
        let edited = try #require(try controller.plan(
            .setDurationMinutes(35, for: .focus),
            from: snapshot(before)
        ))
        #expect(edited.state.pendingDurationOperations.count == 2)
        #expect(edited.state.pendingDurationOperations[0] == before.pendingDurationOperations[0])
        #expect(edited.state.neverSentDurationOperationIDs.contains(edited.state.pendingDurationOperations[1].id))
        #expect(!edited.state.neverSentDurationOperationIDs.contains(before.pendingDurationOperations[0].id))
        #expect(edited.effects[0] == .persistAtomically(previous: before, rebuildsOnRollback: true))
        #expect(edited.effects[1] == .launchSync)
        #expect(edited.state.settings.focusMinutes == 35)
    }

    @Test @MainActor
    func durationLostReopenQueued() throws {
        let controller = makeController()
        var state = PersistedTimerState.fresh()
        state = try seedDuration(state: state, controller: controller, minutes: 30)
        let claimed = try claim(state: state)
        let reopened = try reopen(claimed.retired)
        #expect(reopened == claimed.retired)
        let edited = try #require(try controller.plan(
            .setDurationMinutes(35, for: .focus),
            from: snapshot(reopened)
        ))
        #expect(edited.state.pendingDurationOperations.count == 2)
        #expect(edited.state.pendingDurationOperations[0].id == reopened.pendingDurationOperations[0].id)
    }

    @Test @MainActor
    func taskUpsertInFlightQueued() throws {
        let controller = makeController()
        let task = try #require(FocusTask(title: "Queued upsert"))
        var state = PersistedTimerState.fresh()
        state = try seedUpsert(state: state, controller: controller, task: task)
        let claimed = try claim(state: state)
        let before = claimed.retired
        let second = try #require(FocusTask(title: "Second upsert"))
        let edited = try #require(try controller.plan(.task(.upsert, second), from: snapshot(before)))
        #expect(edited.state.pendingTaskOperations.count == 2)
        #expect(edited.state.pendingTaskOperations[0] == before.pendingTaskOperations[0])
        #expect(edited.effects[0] == .persistAtomically(previous: before, rebuildsOnRollback: true))
    }

    @Test @MainActor
    func autoStartInFlightQueued() throws {
        let controller = makeController()
        var state = PersistedTimerState.fresh()
        let first = try #require(try controller.plan(.setAutoStartBreaks(true), from: snapshot(state)))
        state = first.state
        let claimed = try claim(state: state)
        let before = claimed.retired
        let toggled = try #require(try controller.plan(.setAutoStartBreaks(false), from: snapshot(before)))
        #expect(toggled.state.pendingAutoStartOperations.count == 2)
        #expect(toggled.state.pendingAutoStartOperations[0].id == before.pendingAutoStartOperations[0].id)
    }

    @Test @MainActor
    func selectTaskInFlightQueued() throws {
        let controller = makeController()
        let task = try #require(FocusTask(title: "Select queued"))
        var state = PersistedTimerState.fresh()
        state.tasks = [task]
        state.knownTasks = [task]
        let first = try #require(try controller.plan(.selectTask(task.id), from: snapshot(state)))
        state = first.state
        let claimed = try claim(state: state)
        let before = claimed.retired
        let other = try #require(FocusTask(title: "Other task"))
        var withOther = before
        withOther.tasks.append(other)
        withOther.knownTasks.append(other)
        let edited = try #require(try controller.plan(.selectTask(other.id), from: snapshot(withOther)))
        #expect(edited.state.pendingSelectedTaskOperations.count == 2)
        #expect(edited.state.selectedTaskID == other.id)
    }

    @Test @MainActor
    func pauseBehindSentStartIsStaleIneligible() throws {
        let controller = makeController(timerID: "timer-R48AP01-pause")
        var state = PersistedTimerState.fresh()
        let started = try #require(try controller.plan(.startTimer, from: snapshot(state)))
        state = started.state
        let claimed = try claim(state: state)
        let before = claimed.retired
        let running = try #require(started.projection?.canonicalTimer)
        do {
            _ = try controller.plan(
                .pauseTimer(at: running.anchorAt.addingTimeInterval(10)),
                from: snapshot(before, timer: running, dateOffset: 10)
            )
            Issue.record("stale Pause must not commit")
        } catch let admission as WorkspaceIntentAdmissionError {
            let diagnostics: WorkspaceMutationDiagnostics
            switch admission {
            case .coreRejected(let value):
                diagnostics = value
            case .invalidCoreResponse(let value):
                diagnostics = value
            case .ignoredRetarget(let value):
                diagnostics = value
            }
            #expect(diagnostics.category == .timerPause)
            #expect(diagnostics.provenance == WorkspaceIntentProvenance.current())
            #expect(diagnostics.provenance != "unknown")
            #expect(!diagnostics.publicMessage().contains("timer-R48AP01-pause"))
        }
    }

    @Test @MainActor
    func selectPlusRetargetMixedQueued() throws {
        let controller = makeController(timerID: "timer-R48AP01-retarget")
        let first = try #require(FocusTask(title: "First retarget"))
        let second = try #require(FocusTask(title: "Second retarget"))
        var state = PersistedTimerState.fresh()
        state.tasks = [first, second]
        state.knownTasks = [first, second]
        let started = try #require(try controller.plan(.startTimer, from: snapshot(state)))
        state = started.state
        let running = try #require(started.projection?.canonicalTimer)
        let selected = try #require(try controller.plan(.selectTask(first.id), from: snapshot(state, timer: running)))
        state = selected.state
        let claimed = try claimSelectedOnly(state: state)
        let before = claimed.retired
        let runningBefore = try #require(try controller.plan(.selectTask(second.id), from: snapshot(before, timer: running)))
        #expect(runningBefore.state.pendingSelectedTaskOperations.count == 2)
        #expect(runningBefore.state.pendingCommands.count == 2)
    }

    @Test @MainActor
    func staleNullHeadQueued() throws {
        let controller = makeController()
        var state = PersistedTimerState.fresh()
        state = try seedDuration(state: state, controller: controller, minutes: 30)
        let claimed = try claim(state: state)
        var before = claimed.retired
        before.canonicalHeadWallMs = nil
        before.canonicalHeadCounter = nil
        let edited = try #require(try controller.plan(.setDurationMinutes(35, for: .focus), from: snapshot(before)))
        #expect(edited.state.pendingDurationOperations.count == 2)
    }

    @Test @MainActor
    func rollbackOnSameDurationNoOp() throws {
        let controller = makeController()
        var state = PersistedTimerState.fresh()
        state = try seedDuration(state: state, controller: controller, minutes: 30)
        let before = state
        let result = try controller.plan(.setDurationMinutes(30, for: .focus), from: snapshot(state))
        #expect(result == nil)
        #expect(state == before)
    }

    @Test @MainActor
    func diagnosticsArePrivacySafe() throws {
        let diagnostics = WorkspaceMutationDiagnostics(
            category: .setDuration,
            coreReason: "workspace group failed retained-ledger admission",
            pendingCommands: 1,
            pendingTasks: 0,
            pendingDurations: 1,
            pendingAutoStart: 0,
            pendingSelected: 0,
            queued: 0,
            applied: 0,
            isIgnoredRetarget: false,
            provenance: WorkspaceIntentProvenance.current()
        )
        let message = diagnostics.publicMessage()
        #expect(message.contains("setDuration"))
        #expect(!message.contains("Queued upsert"))
        #expect(message.contains("core="))
    }
}

@Suite("In-flight timer control deferral")
struct InFlightTimerControlDeferralTests {
    @Test @MainActor
    func wakesDuringASyncShareOneLaterSync() async throws {
        let fixture = try InFlightControlFixture()
        defer { fixture.cleanUp() }
        let model = try await fixture.signedInModel(initialStatus: .running)
        InFlightControlProtocol.holdNextPull(fixture.scenario)
        let pull = Task { await model.sync(force: true) }
        let stale = try await fixture.waitForSync(index: 0)
        InFlightControlProtocol.holdNextPull(fixture.scenario)
        let wakes = (0..<2).map { _ in Task { await model.performBackgroundSync() } }
        for _ in 0..<20 { await Task.yield() }
        try stale.respond(canonicalStatus: .running, elapsedMs: 10_000)
        let fresh = try await fixture.waitForSync(index: 1)
        try fresh.respond(canonicalStatus: .paused, elapsedMs: 20_000)
        #expect(await pull.value)
        for wake in wakes { #expect(await wake.value) }
        // A third pull would answer with the initial running status.
        #expect(model.canonicalTimer?.status == .paused)
        #expect(fixture.syncCount == 2)
        await model.stopCentralizedReplicationForTesting()
    }

    @Test @MainActor
    func rejectedClaimRevokesPauseEvenIfRenameRollsBack() async throws {
        let fixture = try InFlightControlFixture()
        defer { fixture.cleanUp() }
        let model = try await fixture.signedInModel(initialStatus: .paused)
        try #require(model.resume())
        let first = try await fixture.waitForSync(index: 0)
        try #require(model.pause())
        let original = try #require(try fixture.store.read())
        fixture.writeFault.value = true
        try first.respond(canonicalStatus: .running, elapsedMs: 10_000, reject: true)
        let deadline = ContinuousClock.now + .seconds(5)
        while model.isSyncing, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(model.snapshotLoadFailure != nil)
        await model.stopCentralizedReplicationForTesting()
        fixture.writeFault.value = false
        try fixture.store.write(original)
        fixture.defaults.removeObject(forKey: "discardedDeferredTimerTap")
        let restored = fixture.makeModel()
        let recovery = Task { await restored.restore() }
        let retry = try await fixture.waitForSync(index: 1)
        let saved = try #require(try fixture.store.read())
        let state = try JSONDecoder.api.decode(PersistedTimerState.self, from: saved)
        #expect(state.outgoingSyncClaim != nil)
        retry.loseResponse()
        await recovery.value
        #expect(!FileManager.default.fileExists(atPath: fixture.store.fileURL.appendingPathExtension("tap-permit").path))
        await restored.stopCentralizedReplicationForTesting()
    }

    @Test @MainActor
    func unconfirmedReplacementDoesNotReplayAfterRelaunch() async throws {
        let fixture = try InFlightControlFixture(autoReplyToPause: true)
        defer { fixture.cleanUp() }
        let model = try await fixture.signedInModel(initialStatus: .paused)
        try #require(model.resume())
        let first = try await fixture.waitForSync(index: 0)
        try #require(model.pause())
        fixture.writeFault.value = true
        try first.respond(canonicalStatus: .running, elapsedMs: 10_000)
        let deadline = ContinuousClock.now + .seconds(5)
        while model.isSyncing, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(model.snapshotLoadFailure != nil)
        await model.stopCentralizedReplicationForTesting()
        fixture.writeFault.value = false
        fixture.defaults.removeObject(forKey: "discardedDeferredTimerTap")
        InFlightControlProtocol.setInitialStatus(.running, for: fixture.scenario)
        let restored = fixture.makeModel()
        await restored.restore()
        try await fixture.waitUntilIdle(restored)
        #expect(restored.canonicalTimer?.status == .running)
        #expect(fixture.syncCount == 1)
        await restored.stopCentralizedReplicationForTesting()
    }

    @Test(arguments: ["completed", "cancelled"]) @MainActor
    func interveningCycleInvalidatesStart(status: String) async throws {
        let fixture = try InFlightControlFixture()
        defer { fixture.cleanUp() }
        let model = try await fixture.signedInModel(initialStatus: .running)
        model.cancel()
        let first = try await fixture.waitForSync(index: 0)
        try #require(model.start())
        fixture.clock.advance(by: 5)
        let item = HistoryItem(
            id: "history-other-001", timerId: "timer-other-001", commandId: "command-other-finish",
            taskId: nil, phase: .focus, status: status, plannedDurationMs: 60_000,
            completedAt: status == "completed" ? fixture.clock.now : nil,
            endedAt: fixture.clock.now, elapsedMs: 5_000
        )
        try first.respond(canonicalStatus: nil, elapsedMs: 0, serverTime: fixture.clock.now, history: [item])
        try await fixture.waitUntilIdle(model)
        #expect(model.history.contains { $0.timerId == item.timerId })
        #expect(model.canonicalTimer == nil)
        #expect(fixture.syncCount == 1)
        await model.stopCentralizedReplicationForTesting()
    }

    @Test(arguments: [0, -600, 600]) @MainActor
    func validPauseReplacesInvalidTapDuringClaimRetry(skew: Int) async throws {
        let fixture = try InFlightControlFixture(autoReplyToPause: true)
        defer { fixture.cleanUp() }
        let model = try await fixture.signedInModel(initialStatus: .paused)
        try #require(model.resume())
        _ = try await fixture.waitForSync(index: 0)
        try #require(model.pause())
        let bytes = try #require(try fixture.store.read())
        let running = try #require(model.canonicalTimer)
        try #require(running.status == .running)
        await model.stopCentralizedReplicationForTesting()
        var state = try JSONDecoder.api.decode(PersistedTimerState.self, from: bytes)
        // The server accepted Resume before the reply was lost.
        state.canonicalTimer = running
        let tap = try #require(state.deferredTimerControl)
        state.deferredTimerControl = AppModel.TimerTap(
            control: tap.control, localDate: skew == 0 ? .distantPast : fixture.clock.now.addingTimeInterval(Double(skew)),
            uptime: tap.uptime
        )
        try fixture.store.write(JSONEncoder.api.encode(state))
        let restored = fixture.makeModel()
        let recovery = Task { await restored.restore() }
        let retry = try await fixture.waitForSync(index: 1)
        retry.loseResponse()
        await recovery.value
        try #require(restored.isOffline)
        try #require(restored.canonicalTimer?.status == .running)
        let next = Task { await restored.sync(force: true) }
        let replay = try await fixture.waitForSync(index: 2)
        try #require(restored.pause())
        let saved = try #require(try fixture.store.read())
        let updated = try JSONDecoder.api.decode(PersistedTimerState.self, from: saved)
        #expect(updated.deferredTimerControl?.localDate == fixture.clock.now)
        try replay.respond(canonicalStatus: .running, elapsedMs: 10_000)
        #expect(await next.value)
        try await fixture.waitUntilIdle(restored)
        #expect(restored.canonicalTimer?.status == .paused)
        await restored.stopCentralizedReplicationForTesting()
    }

    @Test(arguments: [false, true]) @MainActor
    func resumeRetriesAfterStorageRecovers(overlapPull: Bool) async throws {
        let fixture = try InFlightControlFixture()
        defer { fixture.cleanUp() }
        fixture.retryDelay = .milliseconds(250)
        let model = try await fixture.signedInModel(initialStatus: .running)
        try #require(model.pause())
        let first = try await fixture.waitForSync(index: 0)
        try #require(model.resume())
        let id = UUID()
        let file = fixture.store.fileURL
        let saved = file.appendingPathExtension("saved")
        let files = FileManager.default
        model.pendingTaskDeletion.request(
            id: id, title: "Draft", workspace: .init(owner: "local", generation: UUID())
        ) { _ in
            do {
                try files.moveItem(at: file, to: saved)
                try files.createDirectory(at: file, withIntermediateDirectories: false)
                return true
            } catch {
                Issue.record(error)
                return false
            }
        }
        try first.respond(canonicalStatus: .paused, elapsedMs: 10_000, taskID: id)
        let deadline = ContinuousClock.now + .seconds(5)
        while model.isSyncing, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try files.removeItem(at: file)
        try files.moveItem(at: saved, to: file)
        if overlapPull {
            try await verifyRetryAfterFailedPull(model, fixture)
        } else {
            let retry = try await fixture.waitForSync(index: 1)
            #expect(retry.commands.map(\.type) == [.resume])
        }
        await model.stopCentralizedReplicationForTesting()
    }

    @MainActor
    private func verifyRetryAfterFailedPull(_ model: AppModel, _ fixture: InFlightControlFixture) async throws {
        InFlightControlProtocol.holdNextPull(fixture.scenario)
        let pull = Task { await model.sync(force: true) }
        let request = try await fixture.waitForSync(index: 1)
        try #require(request.commands.isEmpty)
        try await Task.sleep(for: .milliseconds(400))
        InFlightControlProtocol.holdNextPull(fixture.scenario)
        request.loseResponse()
        await pull.value
        let deadline = ContinuousClock.now + .seconds(3)
        while model.canonicalTimer?.status == .paused, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.canonicalTimer?.status == .running)
    }

    @Test @MainActor
    func resumeRemainsSavedDuringDeletionFlush() async throws {
        let fixture = try InFlightControlFixture()
        defer { fixture.cleanUp() }
        let model = try await fixture.signedInModel(initialStatus: .running)
        try #require(model.pause())
        let first = try await fixture.waitForSync(index: 0)
        try #require(model.resume())
        let id = UUID()
        var savedDuringFlush: Data?
        model.pendingTaskDeletion.request(
            id: id, title: "Draft", workspace: .init(owner: "local", generation: UUID())
        ) { _ in
            guard model.setDurationMinutes(8, for: .shortBreak) else { return false }
            savedDuringFlush = try? fixture.store.read()
            return true
        }
        try first.respond(canonicalStatus: .paused, elapsedMs: 10_000, taskID: id)
        let second = try await fixture.waitForSync(index: 1)
        #expect(second.commands.map(\.type) == [.resume])
        let data = try #require(savedDuringFlush)
        let state = try JSONDecoder.api.decode(PersistedTimerState.self, from: data)
        #expect(state.deferredTimerControl != nil)
        await model.stopCentralizedReplicationForTesting()
    }

    @Test(arguments: [false, true]) @MainActor
    func failedDiscardDoesNotReplayAfterRelaunch(blockMarker: Bool) async throws {
        let fixture = try InFlightControlFixture(autoReplyToPause: true)
        defer { fixture.cleanUp() }
        let model = try await fixture.signedInModel(initialStatus: .paused)
        try #require(model.resume())
        let first = try await fixture.waitForSync(index: 0)
        try #require(model.pause())
        let file = fixture.store.fileURL
        let saved = file.appendingPathExtension("saved")
        let files = FileManager.default
        try files.moveItem(at: file, to: saved)
        try files.createDirectory(at: file, withIntermediateDirectories: false)
        let marker = file.appendingPathExtension("discarded-tap")
        if blockMarker { try files.createDirectory(at: marker, withIntermediateDirectories: false) }
        try first.respond(canonicalStatus: .running, elapsedMs: 10_000, omitAck: true)
        let deadline = ContinuousClock.now + .seconds(5)
        while model.isSyncing, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(!model.isSyncing)
        await model.stopCentralizedReplicationForTesting()
        try files.removeItem(at: file)
        try files.moveItem(at: saved, to: file)
        if blockMarker { try files.removeItem(at: marker) }
        // Simulate termination before asynchronous defaults reached disk.
        fixture.defaults.removeObject(forKey: "discardedDeferredTimerTap")
        let restored = fixture.makeModel()
        let recovery = Task { await restored.restore() }
        let retry = try await fixture.waitForSync(index: 1)
        #expect(retry.commands.map(\.id) == first.commands.map(\.id))
        try retry.respond(canonicalStatus: .running, elapsedMs: 10_000)
        await recovery.value
        try await fixture.waitUntilIdle(restored)
        #expect(restored.canonicalTimer?.status == .running)
        #expect(fixture.syncCount == 2)
        await restored.stopCentralizedReplicationForTesting()
    }

    @Test(arguments: [false, true]) @MainActor
    func relaunchAfterAcknowledgementDrainsSavedPause(invalidClock: Bool) async throws {
        let fixture = try InFlightControlFixture(autoReplyToPause: true)
        defer { fixture.cleanUp() }
        let model = try await fixture.signedInModel(initialStatus: .running)
        await model.stopCentralizedReplicationForTesting()
        let bytes = try #require(try fixture.store.read())
        var state = try JSONDecoder.api.decode(PersistedTimerState.self, from: bytes)
        let date = fixture.clock.now
        state.deferredTimerControl = AppModel.TimerTap(
            control: .pause(timerID: "timer-inflight-1", at: date),
            localDate: invalidClock ? .distantPast : date, uptime: fixture.clock.uptime
        )
        try #require(state.outgoingSyncClaim == nil)
        try fixture.store.write(JSONEncoder.api.encode(state))
        let restored = fixture.makeModel()
        await restored.restore()
        try await fixture.waitUntilIdle(restored)
        if invalidClock {
            let saved = try #require(try fixture.store.read())
            let pending = try JSONDecoder.api.decode(PersistedTimerState.self, from: saved)
            #expect(pending.deferredTimerControl != nil)
            #expect(restored.canonicalTimer?.status == .running)
            try #require(restored.pause())
            let replacement = try #require(try fixture.store.read())
            let updated = try JSONDecoder.api.decode(PersistedTimerState.self, from: replacement)
            #expect(updated.deferredTimerControl == nil)
        } else {
            #expect(restored.canonicalTimer?.status == .paused)
            #expect(fixture.syncCount == 1)
        }
        await restored.stopCentralizedReplicationForTesting()
    }

    @Test @MainActor
    func unauthorizedSyncDiscardsPersistedControl() async throws {
        let fixture = try InFlightControlFixture()
        defer { fixture.cleanUp() }
        let model = try await fixture.signedInModel(initialStatus: .paused)
        try #require(model.resume())
        let first = try await fixture.waitForSync(index: 0)
        try #require(model.pause())
        first.deliver(Data("{}".utf8), status: 401)
        let deadline = ContinuousClock.now + .seconds(5)
        while !model.signInExpired, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.signInExpired)
        #expect(model.pendingChangeCount > 0)
        let bytes = try #require(try fixture.store.read())
        let state = try JSONDecoder.api.decode(PersistedTimerState.self, from: bytes)
        #expect(state.deferredTimerControl == nil)
        await model.stopCentralizedReplicationForTesting()
    }

    @Test(arguments: ["discarded-tap", "tap-permit"]) @MainActor
    func corruptReplayMetadataPreservesWorkspace(suffix: String) async throws {
        let fixture = try InFlightControlFixture()
        defer { fixture.cleanUp() }
        let model = try await fixture.signedInModel(initialStatus: .paused)
        try #require(model.resume())
        let original = try await fixture.waitForSync(index: 0)
        try #require(model.pause())
        await model.stopCentralizedReplicationForTesting()
        try Data("broken".utf8).write(to: fixture.store.fileURL.appendingPathExtension(suffix))
        let restored = fixture.makeModel()
        try #require(!restored.isWorkspaceMutationBlocked)
        let restore = Task { await restored.restore() }
        let retry = try await fixture.waitForSync(index: 1)
        #expect(retry.commands.map(\.id) == original.commands.map(\.id))
        try retry.respond(canonicalStatus: .running, elapsedMs: 10_000)
        await restore.value
        try await fixture.waitUntilIdle(restored)
        #expect(restored.canonicalTimer?.status == .running)
        #expect(fixture.syncCount == 2)
        await restored.stopCentralizedReplicationForTesting()
    }

    @Test(arguments: ["same", "reboot", "otherProcess"]) @MainActor
    func relaunchReplaysClaimBeforeDeferredPause(scenario: String) async throws {
        let fixture = try InFlightControlFixture()
        defer { fixture.cleanUp() }
        let model = try await fixture.signedInModel(initialStatus: .paused)
        try #require(model.resume())
        let original = try await fixture.waitForSync(index: 0)
        fixture.clock.advance(by: 2)
        let date = fixture.clock.now
        try #require(model.pause(at: date))
        let bytes = try #require(try fixture.store.read())
        await model.stopCentralizedReplicationForTesting()
        var snapshot = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        if scenario == "otherProcess" {
            var tap = try #require(snapshot["deferredTimerControl"] as? [String: Any])
            tap["capturedIn"] = UUID().uuidString
            tap["uptime"] = 1
            snapshot["deferredTimerControl"] = tap
        }
        try fixture.store.write(JSONSerialization.data(withJSONObject: snapshot))
        fixture.clock.advance(by: 3)
        if scenario == "reboot" { fixture.clock.reboot() }
        let restored = fixture.makeModel()
        let restore = Task { await restored.restore() }
        let retry = try await fixture.waitForSync(index: 1)
        #expect(retry.commands.map(\.id) == original.commands.map(\.id))
        try retry.respond(canonicalStatus: .running, elapsedMs: 10_000, serverTime: fixture.clock.now)
        let pause = try await fixture.waitForSync(index: 2)
        #expect(pause.commands.map(\.type) == [.pause])
        #expect(pause.commands.first?.occurredAt == date)
        #expect(pause.commands.first?.observedElapsedMs == 12_000)
        try pause.respond(canonicalStatus: .paused, elapsedMs: 12_000)
        await restore.value
        try await fixture.waitUntilIdle(restored)
        #expect(restored.canonicalTimer?.status == .paused)
        await restored.stopCentralizedReplicationForTesting()
    }

    @Test @MainActor
    func pauseDuringInFlightResumeSyncDefersAndAppliesWithTapTime() async throws {
        let fixture = try InFlightControlFixture()
        defer { fixture.cleanUp() }
        let model = try await fixture.signedInModel(initialStatus: .paused)
        let timerID = try #require(model.canonicalTimer?.id)
        #expect(model.resume())
        let round1 = try await fixture.waitForSync(index: 0)
        #expect(round1.commands.map(\.type) == [.resume])

        fixture.clock.advance(by: 4)
        let tapDate = fixture.clock.now
        #expect(model.pause(at: tapDate))
        #expect(model.errorMessage == nil)
        let saved = try #require(try fixture.store.read())
        let snapshot = try #require(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        #expect(snapshot["deferredTimerControl"] != nil)

        fixture.clock.advance(by: 3)
        #expect(model.pause()) // A repeated tap must keep the first timestamp.
        // The server samples time halfway through this seven-second request.
        try round1.respond(canonicalStatus: .running, elapsedMs: 10_000, serverTime: tapDate.addingTimeInterval(-0.5))
        let round2 = try await fixture.waitForSync(index: 1)
        #expect(round2.commands.map(\.type) == [.pause])
        #expect(round2.commands[0].timerId == timerID)
        #expect(round2.commands[0].observedElapsedMs == 14_000)
        #expect(round2.commands[0].occurredAt == tapDate)

        try round2.respond(canonicalStatus: .paused, elapsedMs: 14_000)
        try await fixture.waitUntilIdle(model)
        #expect(model.canonicalTimer?.status == .paused)
        #expect(model.errorMessage == nil)
        let drained = try #require(try fixture.store.read())
        let finalSnapshot = try #require(JSONSerialization.jsonObject(with: drained) as? [String: Any])
        #expect(finalSnapshot["deferredTimerControl"] == nil)
    }

    @Test @MainActor
    func startDuringCancelKeepsFirstTap() async throws {
        let fixture = try InFlightControlFixture()
        defer { fixture.cleanUp() }
        let model = try await fixture.signedInModel(initialStatus: .running)
        model.cancel()
        let first = try await fixture.waitForSync(index: 0)
        fixture.clock.advance(by: 2)
        let tap = fixture.clock.now
        try #require(model.start())
        fixture.clock.advance(by: 5)
        try #require(model.start())
        try first.respond(canonicalStatus: nil, elapsedMs: 0, serverTime: tap.addingTimeInterval(1.5))
        let second = try await fixture.waitForSync(index: 1)
        let start = try #require(second.commands.first)
        #expect(start.type == .start)
        #expect(start.occurredAt == tap)
        #expect(model.canonicalTimer?.anchorAt == tap)
        try second.respond(timerID: start.timerId, canonicalStatus: .running, elapsedMs: 0)
        try await fixture.waitUntilIdle(model)
    }

    @Test @MainActor
    func changingPhaseInvalidatesDeferredStart() async throws {
        let fixture = try InFlightControlFixture()
        defer { fixture.cleanUp() }
        let model = try await fixture.signedInModel(initialStatus: .running)
        model.cancel()
        let first = try await fixture.waitForSync(index: 0)
        try #require(model.start())
        try #require(model.selectPhase(.shortBreak, from: .timerControls))
        try first.respond(canonicalStatus: nil, elapsedMs: 0)
        try await fixture.waitUntilIdle(model)
        #expect(model.canonicalTimer == nil)
        #expect(fixture.syncCount == 1)
    }

    @Test @MainActor
    func resumeDuringInFlightPauseSyncDefersAndAppliesCleanly() async throws {
        let fixture = try InFlightControlFixture()
        defer { fixture.cleanUp() }
        let model = try await fixture.signedInModel(initialStatus: .running)
        #expect(model.pause())
        let round1 = try await fixture.waitForSync(index: 0)
        #expect(round1.commands.map(\.type) == [.pause])

        fixture.clock.advance(by: 2)
        #expect(model.resume())
        #expect(model.errorMessage == nil)

        let tap = fixture.clock.now
        fixture.clock.advance(by: 5)
        #expect(model.resume())
        try round1.respond(canonicalStatus: .paused, elapsedMs: 12_000,
                           serverTime: tap.addingTimeInterval(1.5))
        let round2 = try await fixture.waitForSync(index: 1)
        #expect(round2.commands.map(\.type) == [.resume])
        #expect(round2.commands[0].occurredAt == tap)
        #expect(model.canonicalTimer?.anchorAt == tap)
        try round2.respond(canonicalStatus: .running, elapsedMs: 12_000)
        try await fixture.waitUntilIdle(model)
        #expect(model.canonicalTimer?.status == .running)
        #expect(model.errorMessage == nil)
    }

    @Test @MainActor
    func finishDuringInFlightStartSyncDefersAndAppliesCleanly() async throws {
        let fixture = try InFlightControlFixture()
        defer { fixture.cleanUp() }
        let model = try await fixture.signedInModel(initialStatus: nil)
        #expect(model.start())
        let round1 = try await fixture.waitForSync(index: 0)
        #expect(round1.commands.map(\.type) == [.start])
        let startedID = round1.commands[0].timerId

        fixture.clock.advance(by: 5)
        #expect(model.finish())
        #expect(model.errorMessage == nil)

        let tap = fixture.clock.now
        fixture.clock.advance(by: 5)
        #expect(model.finish())
        try round1.respond(timerID: startedID, canonicalStatus: .running, elapsedMs: 0,
                           serverTime: tap.addingTimeInterval(0))
        let round2 = try await fixture.waitForSync(index: 1)
        #expect(round2.commands.map(\.type) == [.finish])
        #expect(round2.commands[0].occurredAt == tap)
        #expect(round2.commands[0].timerId == startedID)
        try round2.respond(timerID: startedID, canonicalStatus: nil, elapsedMs: 5_000)
        try await fixture.waitUntilIdle(model)
        #expect(model.errorMessage == nil)
    }

    @Test(arguments: [true, false]) @MainActor
    func pauseWaitsForRetryAfterLostResumeResponse(tapBeforeFailure: Bool) async throws {
        let fixture = try InFlightControlFixture()
        defer { fixture.cleanUp() }
        let model = try await fixture.signedInModel(initialStatus: .paused)
        try #require(model.resume())
        let first = try await fixture.waitForSync(index: 0)
        if tapBeforeFailure { try #require(model.pause()) }
        first.loseResponse()
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !model.isOffline, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        try #require(model.isOffline)
        if !tapBeforeFailure { try #require(model.pause()) }
        #expect(model.errorMessage == nil)
        let retry = Task { await model.sync(force: true) }
        let replay = try await fixture.waitForSync(index: 1)
        #expect(replay.commands.map(\.id) == first.commands.map(\.id))
        try replay.respond(canonicalStatus: .running, elapsedMs: 10_000)
        let pause = try await fixture.waitForSync(index: 2)
        #expect(pause.commands.map(\.type) == [.pause])
        try pause.respond(canonicalStatus: .paused, elapsedMs: 10_000)
        #expect(await retry.value)
        #expect(model.canonicalTimer?.status == .paused)
    }

    @Test(arguments: [true, false]) @MainActor
    func stoppedSyncDropsDeferredPause(storageFailure: Bool) async throws {
        let fixture = try InFlightControlFixture(autoReplyToPause: true)
        defer { fixture.cleanUp() }
        let model = try await fixture.signedInModel(initialStatus: .paused)
        try #require(model.resume())
        let first = try await fixture.waitForSync(index: 0)
        try #require(model.pause())
        fixture.writeFault.value = storageFailure
        try first.respond(canonicalStatus: .running, elapsedMs: 10_000, omitAck: !storageFailure)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while model.isSyncing, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        try #require(!model.isSyncing)
        if !storageFailure {
            let data = try #require(try fixture.store.read())
            let saved = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(saved["deferredTimerControl"] == nil)
        }
        if storageFailure {
            try #require(model.snapshotLoadFailure != nil)
            fixture.writeFault.value = false
            InFlightControlProtocol.setInitialStatus(.running, for: fixture.scenario)
            await model.retrySnapshotLoad()
            let bytes = try #require(try fixture.store.read())
            let recovered = try JSONDecoder.api.decode(PersistedTimerState.self, from: bytes)
            #expect(recovered.deferredTimerControl == nil)
        } else {
            try #require(model.errorMessage != nil && !model.isOffline)
            let retry = Task { await model.sync(force: true) }
            let replay = try await fixture.waitForSync(index: 1)
            try replay.respond(canonicalStatus: .running, elapsedMs: 10_000)
            _ = await retry.value
        }
        #expect(model.canonicalTimer?.status == .running)
        #expect(fixture.syncCount == (storageFailure ? 1 : 2))
        await model.stopCentralizedReplicationForTesting()
    }

    @Test @MainActor
    func rejectedResumeDropsPauseEvenWhenRemoteIsRunning() async throws {
        let fixture = try InFlightControlFixture(autoReplyToPause: true)
        defer { fixture.cleanUp() }
        let model = try await fixture.signedInModel(initialStatus: .paused)
        try #require(model.resume())
        let first = try await fixture.waitForSync(index: 0)
        try #require(model.pause())
        try first.respond(canonicalStatus: .running, elapsedMs: 10_000, reject: true)
        try await fixture.waitUntilIdle(model)
        #expect(model.conflictMessage != nil)
        #expect(model.canonicalTimer?.status == .running)
        #expect(fixture.syncCount == 1)
    }

    @Test @MainActor
    func staleDeferredPauseIsDroppedWhenRemoteClearsTimer() async throws {
        let fixture = try InFlightControlFixture()
        defer { fixture.cleanUp() }
        let model = try await fixture.signedInModel(initialStatus: .paused)
        #expect(model.resume())
        let round1 = try await fixture.waitForSync(index: 0)

        fixture.clock.advance(by: 2)
        #expect(model.pause())
        #expect(model.errorMessage == nil)

        try round1.respond(canonicalStatus: nil, elapsedMs: 10_000)
        try await fixture.waitUntilIdle(model)
        #expect(model.canonicalTimer == nil)
        #expect(model.errorMessage == nil)
        #expect(fixture.syncCount == 1)
    }
}

private final class InFlightControlClock: Sendable {
    private let seconds = LockedTestValue<TimeInterval>(0)
    var now: Date { Date(timeIntervalSince1970: 1_784_620_800 + seconds.value) }
    private let boot = LockedTestValue<TimeInterval>(-1_000)
    var uptime: TimeInterval { seconds.value - boot.value }
    func reboot() { boot.value = seconds.value - 1 }
    func advance(by seconds: TimeInterval) {
        self.seconds.value += seconds
    }
}

@MainActor
private final class InFlightControlFixture {
    let scenario = "inflight-\(UUID().uuidString)"
    let directory: URL
    let suite: String
    let defaults: UserDefaults
    let store: AtomicDurableFileStore
    let session: URLSession
    let clock = InFlightControlClock()
    let writeFault = LockedTestValue(false)
    var retryDelay: Duration = .seconds(3600)

    init(autoReplyToPause: Bool = false) throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("InFlightControl-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        suite = "PomodoroughTests.InFlightControl.\(UUID().uuidString)"
        defaults = try #require(UserDefaults(suiteName: suite))
        store = AtomicDurableFileStore(fileURL: directory.appendingPathComponent("workspace.json"),
            afterReplacement: { [writeFault] in if writeFault.value { throw POSIXError(.EIO) } })
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [InFlightControlProtocol.self]
        configuration.httpAdditionalHeaders = ["X-InFlightControl": scenario, "X-Auto-Pause": String(autoReplyToPause)]
        session = URLSession(configuration: configuration)
    }

    var syncCount: Int { InFlightControlProtocol.syncs(for: scenario).count }

    func signedInModel(initialStatus: CanonicalTimer.Status?) async throws -> AppModel {
        var state = PersistedTimerState.fresh()
        state.cachedUser = TestFixtures.user
        state.hlcWallMs = 1_784_620_800_000
        state.hlcCounter = 4
        state.storeCanonicalHead(wallMs: 1_784_620_800_000, counter: 4)
        if let initialStatus {
            state.canonicalTimer = CanonicalTimer(
                id: "timer-inflight-1",
                taskId: nil,
                phase: .focus,
                status: initialStatus,
                plannedDurationMs: 60_000,
                elapsedAtAnchorMs: 10_000,
                anchorAt: clock.now,
                startedByDeviceId: state.deviceId,
                lastIntent: nil
            )
        }
        InFlightControlProtocol.setInitialStatus(initialStatus, for: scenario)
        try store.write(JSONEncoder.api.encode(state))
        let model = makeModel()
        await model.restore()
        #expect(model.isSignedIn)
        return model
    }

    func makeModel() -> AppModel {
        AppModel(
            api: APIClient(session: session, keychain: StaticTokenStore(),
                           wallNow: { [clock] in clock.now }, uptime: { [clock] in clock.uptime }),
            defaults: defaults,
            durableLocalStore: store,
            roomStore: TestFixtures.emptyIrohRoomStore(in: directory),
            alarmScheduler: RecordingAlarmScheduler(),
            retryDelay: retryDelay,
            now: { [clock] in clock.now },
            uptime: { [clock] in clock.uptime }
        )
    }

    func waitForSync(index: Int) async throws -> InFlightControlProtocol {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while InFlightControlProtocol.syncs(for: scenario).count <= index, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        let all = InFlightControlProtocol.syncs(for: scenario)
        try #require(all.count > index)
        return all[index]
    }

    func waitUntilIdle(_ model: AppModel) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while (model.isSyncing || model.pendingChangeCount > 0), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(!model.isSyncing)
        #expect(model.pendingChangeCount == 0)
    }

    func cleanUp() {
        session.invalidateAndCancel()
        InFlightControlProtocol.clear(scenario)
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }
}

private final class InFlightControlProtocol: URLProtocol, @unchecked Sendable {
    private static let registryLock = NSLock()
    nonisolated(unsafe) private static var registry: [String: [InFlightControlProtocol]] = [:]
    nonisolated(unsafe) private static var initialStatuses: [String: CanonicalTimer.Status?] = [:]
    nonisolated(unsafe) private static var heldPulls = Set<String>()

    static func holdNextPull(_ scenario: String) {
        _ = registryLock.withLock { heldPulls.insert(scenario) }
    }
    private let lock = NSRecursiveLock()
    private var stopped = false
    private var decodedRequest: SyncRequest?

    var commands: [TimerCommand] { lock.withLock { decodedRequest?.commands ?? [] } }

    override class func canInit(with request: URLRequest) -> Bool {
        request.value(forHTTPHeaderField: "X-InFlightControl") != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { lock.withLock { stopped = true } }

    override func startLoading() {
        if request.url?.path == "/api/v1/me" {
            deliver(R48AP04StubProtocol.meBody)
            return
        }
        guard request.url?.path == "/api/v1/sync",
              let scenario = request.value(forHTTPHeaderField: "X-InFlightControl"),
              let body = Self.readBody(request),
              let sync = try? JSONDecoder.api.decode(SyncRequest.self, from: body) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        lock.withLock { decodedRequest = sync }
        if sync.commands.isEmpty, Self.registryLock.withLock({ Self.heldPulls.remove(scenario) == nil }) {
            let status = Self.registryLock.withLock { Self.initialStatuses[scenario] ?? nil }
            try? respond(canonicalStatus: status, elapsedMs: 10_000)
            return
        }
        Self.registryLock.withLock { Self.registry[scenario, default: []].append(self) }
        if request.value(forHTTPHeaderField: "X-Auto-Pause") == "true", sync.commands.first?.type == .pause {
            try? respond(canonicalStatus: .paused, elapsedMs: 10_000)
        }
    }

    func loseResponse() {
        client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
    }

    func respond(
        timerID: String = "timer-inflight-1",
        canonicalStatus: CanonicalTimer.Status?,
        elapsedMs: Int64,
        serverTime: Date? = nil,
        omitAck: Bool = false,
        reject: Bool = false,
        taskID: UUID? = nil,
        history: [HistoryItem] = []
    ) throws {
        let sync = try #require(lock.withLock { decodedRequest })
        let anchor = sync.commands.last?.occurredAt ?? Date(timeIntervalSince1970: 1_784_620_800)
        let anchorText = APIDateCodec.string(from: anchor) ?? "2026-07-21T08:00:00.000Z"
        let maxWall = max(1_784_620_800_000, sync.commands.map(\.hlcWallMs).max() ?? 0)
        let maxCounter = (sync.commands.map(\.hlcCounter).max() ?? 4) + 1
        var payload = Self.syncPayload(
            sync: sync, timerID: timerID, canonicalStatus: canonicalStatus,
            elapsedMs: elapsedMs, anchorText: anchorText, wall: maxWall, counter: maxCounter
        )
        if let taskID, var timer = payload["canonicalTimer"] as? [String: Any] {
            timer["taskId"] = taskID.uuidString.lowercased()
            payload["canonicalTimer"] = timer
        }
        payload["history"] = try JSONSerialization.jsonObject(with: JSONEncoder.api.encode(history))
        if reject {
            payload["acknowledgements"] = sync.commands.map {
                ["commandId": $0.id, "outcome": "rejected", "reason": "lost race"]
            }
        }
        if omitAck { payload["acknowledgements"] = [] }
        if let serverTime {
            payload["serverTime"] = APIDateCodec.string(from: serverTime)
            payload["serverHlcWallMs"] = Int64(serverTime.timeIntervalSince1970 * 1_000)
        }
        deliver(try JSONSerialization.data(withJSONObject: payload))
    }

    private static func syncPayload(
        sync: SyncRequest,
        timerID: String,
        canonicalStatus: CanonicalTimer.Status?,
        elapsedMs: Int64,
        anchorText: String,
        wall: Int64,
        counter: Int64
    ) -> [String: Any] {
        let timerJSON: Any = canonicalStatus.map { status in
            [
                "id": timerID, "taskId": NSNull(), "phase": "focus", "status": status.rawValue,
                "plannedDurationMs": 60_000, "elapsedAtAnchorMs": elapsedMs,
                "anchorAt": anchorText, "lastIntent": NSNull()
            ] as [String: Any]
        } ?? NSNull()
        return [
            "acknowledgements": sync.commands.map { ["commandId": $0.id, "outcome": "applied", "reason": ""] },
            "taskAcknowledgements": [], "durationAcknowledgements": [],
            "autoStartAcknowledgements": [], "selectedTaskAcknowledgements": [],
            "durationsMs": ["focus": 1_500_000, "short_break": 300_000, "long_break": 900_000],
            "autoStartBreaks": false, "selectedTaskId": NSNull(),
            "revision": sync.lastRevision + 1, "canonicalTimer": timerJSON,
            "history": [], "tasks": [], "serverTime": anchorText,
            "serverHlcWallMs": wall, "serverHlcCounter": counter
        ]
    }

    func deliver(_ data: Data, status: Int = 200) {
        lock.withLock {
            guard !stopped else { return }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    static func setInitialStatus(_ status: CanonicalTimer.Status?, for scenario: String) {
        registryLock.withLock { initialStatuses[scenario] = status }
    }

    static func syncs(for scenario: String) -> [InFlightControlProtocol] {
        registryLock.withLock { registry[scenario] ?? [] }
    }

    static func clear(_ scenario: String) {
        registryLock.withLock {
            _ = registry.removeValue(forKey: scenario)
            _ = initialStatuses.removeValue(forKey: scenario)
            _ = heldPulls.remove(scenario)
        }
    }

    private static func readBody(_ request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { return data }
            data.append(buffer, count: count)
        }
    }
}

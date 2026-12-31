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

    @Test(arguments: [1, 2]) func inviteFromAnOlderAppVersionAsksForAnUpdate(version: Int) throws {
        let secret = Data(0...31)
        let roomID = try IrohProtocolV1.roomID(for: secret)
        let oldJSON = Data("""
        {"endpointTicket":"endpoint","roomId":"\(roomID)","roomSecret":"\(Base64URL.encode(secret))","v":\(version)}
        """.utf8)
        let oldInvite = "pomodorough1." + Base64URL.encode(oldJSON)

        do {
            _ = try IrohRoomInvite.decode(oldInvite)
            Issue.record("Expected outdatedInvite for a version \(version) invite")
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

    @Test func helloCapabilitiesInteroperateAcrossFamiliesAndIgnoreUnknownNames() throws {
        #expect(IrohCapabilities.advertised == ["retarget-v1", "task-plans-v1", "peer-gossip-v1"])
        let roomID = try IrohProtocolV1.roomID(for: Data(0...31))
        let requestID = try IrohProtocolV1.makeRequestID(at: Date(timeIntervalSince1970: 1_000))

        let desktopData = try JSONSerialization.data(withJSONObject: [
            "protocolVersion": 2, "roomId": roomID, "requestId": requestID, "kind": "hello",
            "deviceId": "device-desktop01", "endpointTicket": "ticket", "platform": "linux",
            "capabilities": ["retarget-v1", "future-cap-v9"]
        ])
        guard case .hello(let desktopHello) = try IrohRPCMessageCodec.decode(desktopData) else {
            Issue.record("Expected hello")
            return
        }
        #expect(desktopHello.supportsRetarget == true)
        #expect(desktopHello.supportsTaskPlans == false)
        #expect(desktopHello.capabilities == ["retarget-v1", "future-cap-v9"])

        let androidData = try JSONSerialization.data(withJSONObject: [
            "protocolVersion": 2, "roomId": roomID, "requestId": requestID, "kind": "hello",
            "deviceId": "device-android01", "endpointTicket": "ticket", "platform": "android",
            "capabilities": ["timer-retarget-v1", "task-plans-v1"]
        ])
        guard case .hello(let androidHello) = try IrohRPCMessageCodec.decode(androidData) else {
            Issue.record("Expected hello")
            return
        }
        #expect(androidHello.supportsRetarget == true)
        #expect(androidHello.supportsTaskPlans == true)

        for invalidCaps in [
            ["retarget-v1", "retarget-v1"],
            [""],
            [String(repeating: "a", count: 65)],
            ["café"],
            (0..<17).map { "cap-\($0)" }
        ] as [Any] {
            let bad = try JSONSerialization.data(withJSONObject: [
                "protocolVersion": 2, "roomId": roomID, "requestId": requestID, "kind": "hello",
                "deviceId": "device-bad00001", "endpointTicket": "ticket", "platform": "ios",
                "capabilities": invalidCaps
            ])
            #expect(throws: IrohProtocolError.self) { _ = try IrohRPCMessageCodec.decode(bad) }
        }
    }

    @Test func irohTaskPlanRecordsSyncWithWireCompatGateAndMergeIntoDayPlan() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("iroh-tp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = IrohRoomStore(
            fileURL: dir.appendingPathComponent("rooms.json"),
            secretStore: MemoryIrohRoomSecretStore()
        )
        let secret = Data(0...31)
        let roomID = try IrohProtocolV1.roomID(for: secret)
        let task = try #require(FocusTask(title: "Plan taxes"))
        var state = PersistedTimerState.fresh()
        state.tasks = [task]
        state.knownTasks = [task]
        _ = try store.createRecordRoom(
            roomID: roomID, roomSecret: secret, name: "Sync Room", returnState: state,
            genesis: IrohGenesis(
                canonicalTimer: nil, history: [], tasks: [task], durationsMs: .defaults,
                autoStartBreaks: false, selectedTaskId: nil, hlcWallMs: 0, hlcCounter: 0
            )
        )
        let plan = TaskPlan(
            taskId: task.id.uuidString.lowercased(), day: "2026-12-26", rank: 1024, estimate: 3,
            editId: "01a0219e-0800-4101-8000-000000000001", updatedAtMs: 1_800_000_000_001
        )
        try store.captureTaskPlanEdits([plan], deviceID: state.deviceId)

        let legacyInventory = try store.inventory(roomID: roomID, after: nil, limit: 100, includeTaskPlans: false)
        #expect(!legacyInventory.entries.contains { $0.domain == .taskPlan })
        let modernInventory = try store.inventory(roomID: roomID, after: nil, limit: 100, includeTaskPlans: true)
        let planEntry = try #require(modernInventory.entries.first { $0.domain == .taskPlan })
        #expect(throws: IrohProtocolError.self) {
            _ = try store.operations(roomID: roomID, references: [planEntry.reference], includeTaskPlans: false)
        }
        let fetched = try store.operations(roomID: roomID, references: [planEntry.reference], includeTaskPlans: true)
        #expect(fetched.count == 1)
        #expect(store.taskPlanOperations(roomID: roomID).map(\.taskPlan) == [plan])

        let remoteEdit = IrohOperationRecord(
            domain: .taskPlan,
            deviceId: "device-peer0001",
            payload: .taskPlan(IrohTaskPlanOperation(
                id: "01a0219e-0800-4101-8000-000000000002",
                taskId: task.id.uuidString.lowercased(),
                day: "2026-12-26",
                rank: 2048,
                estimate: 5,
                updatedAtMs: 1_800_000_000_010
            ))
        )
        let encodedRemote = try remoteEdit.canonicalBytes()
        let decodedRemote = try JSONDecoder.api.decode(IrohOperationRecord.self, from: encodedRemote)
        #expect(decodedRemote == remoteEdit)
        _ = try store.insertRemoteRecords([remoteEdit], roomID: roomID)

        var merged = DayPlanState()
        try merged.mergeIrohPlans(
            store.taskPlanOperations(roomID: roomID).map(\.taskPlan),
            liveTaskIDs: [task.id.uuidString.lowercased()],
            nowMs: 1_800_000_000_020,
            core: try SharedCore.bundled()
        )
        #expect(merged.plans.first?.estimate == 5)
        #expect(merged.plans.first?.rank == 2048)
    }

    @Test func onlineWaitRespectsBoundedTimeoutAndImmediateResolution() async {
        let immediate = await IrohReplicationService.awaitOnline(
            hasRelayURL: { true },
            online: { try? await Task.sleep(for: .seconds(10)) },
            timeout: .milliseconds(50)
        )
        #expect(immediate == true)

        let timedOut = await IrohReplicationService.awaitOnline(
            hasRelayURL: { false },
            online: { try? await Task.sleep(for: .seconds(10)) },
            timeout: .milliseconds(40)
        )
        #expect(timedOut == false)
    }

    @Test @MainActor func cloudSyncOmitsOpenEndedAgainstLegacyServerWithoutMutatingLocalState() async throws {
        let suite = "open-ended-gating-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        FlowModePreference.setEnabled(true, in: defaults)

        var seeded = PersistedTimerState.fresh()
        seeded.cachedUser = TestFixtures.user
        defaults.set(try JSONEncoder.api.encode(seeded), forKey: PersistedStateLoader.storageKey)

        LegacyOpenEndedStub.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LegacyOpenEndedStub.self]
        let session = URLSession(configuration: config)
        defer { session.cancelRequestsKeepingSessionValid() }
        let anchor = Date(timeIntervalSince1970: 1_800_000_000)
        let api = APIClient(
            baseURL: try #require(URL(string: "https://legacy-openended.invalid")),
            session: session,
            keychain: StaticTokenStore(),
            wallNow: { anchor },
            uptime: { 100 }
        )
        let model = AppModel(
            api: api,
            defaults: defaults,
            alarmScheduler: RecordingAlarmScheduler(),
            now: { anchor },
            uptime: { 100 }
        )
        await model.restore()
        #expect(model.start() == true)
        let startedID = try #require(model.activeTimer?.id)
        #expect(model.activeTimer?.isOpenEnded == true)
        #expect(await model.sync(force: true) == true)
        await model.stopCentralizedReplicationForTesting()

        let payloads = LegacyOpenEndedStub.recordedSyncCommands()
        #expect(!payloads.isEmpty)
        let lastBatch = try #require(payloads.last)
        let startCommand = try #require(lastBatch.first { ($0["type"] as? String) == "start" })
        #expect(startCommand["openEnded"] == nil)
        #expect(model.activeTimer?.id == startedID)
        #expect(model.activeTimer?.status == .running)
        #expect(model.activeTimer?.isOpenEnded == true)
    }

    @Test func legacyOpenEndedRetryRejectsCrossAccountTokenGenerationSwitch() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TokenSwitchOpenEndedStub.self]
        let session = URLSession(configuration: config)
        defer { session.cancelRequestsKeepingSessionValid() }
        let anchor = Date(timeIntervalSince1970: 1_800_000_000)
        let api = APIClient(
            baseURL: try #require(URL(string: "https://token-switch.invalid")),
            session: session,
            keychain: StaticTokenStore(),
            wallNow: { anchor },
            uptime: { 100 }
        )
        _ = try await api.restoreTokens()
        TokenSwitchOpenEndedStub.reset {
            Task { try? await api.clearTokens() }
        }
        let openStart = TimerCommand(
            id: "cmd-open-switch-1",
            deviceSequence: 1,
            timerId: "timer-open-switch-1",
            taskId: nil,
            type: .start,
            phase: .focus,
            plannedDurationMs: 1_500_000,
            occurredAt: anchor,
            hlcWallMs: 1_800_000_000_000,
            hlcCounter: 0,
            observedElapsedMs: 0,
            openEnded: true
        )
        let request = SyncRequest(
            deviceId: "device-switch-1",
            lastRevision: 0,
            commands: [openStart],
            taskOperations: [],
            durationOperations: [],
            autoStartOperations: [],
            selectedTaskOperations: []
        )
        do {
            _ = try await api.sync(request)
            Issue.record("Expected unauthorized when tokenGeneration changed before legacy retry")
        } catch AppError.unauthorized {
            #expect(TokenSwitchOpenEndedStub.requestCount() == 1)
        }
    }

    @Test func uncapturedIrohDayPlanEditsSurviveMergeUntilCaptureSucceeds() throws {
        let core = try SharedCore.bundled()
        let taskA = try #require(FocusTask(title: "Alpha"))
        let taskB = try #require(FocusTask(title: "Beta"))
        let idA = taskA.id.uuidString.lowercased()
        let idB = taskB.id.uuidString.lowercased()

        let localEdit = TaskPlan(
            taskId: idA, day: "2026-12-26", rank: 0, estimate: 4,
            editId: "01a0219e-0800-4101-8000-000000000011", updatedAtMs: 1_800_000_000_010
        )
        let remoteEdit = TaskPlan(
            taskId: idB, day: "2026-12-26", rank: 1024, estimate: 2,
            editId: "01a0219e-0800-4101-8000-000000000012", updatedAtMs: 1_800_000_000_012
        )
        var state = DayPlanState(plans: [localEdit], pendingEdits: [idA: localEdit])
        try state.mergeIrohPlans([remoteEdit], liveTaskIDs: [idA, idB], nowMs: 1_800_000_000_020, core: core)
        #expect(state.pendingEdits[idA] == localEdit)
        #expect(state.plans.first { $0.taskId == idA }?.estimate == 4)
        #expect(state.plans.first { $0.taskId == idB }?.estimate == 2)

        state.markIrohEditsCaptured([localEdit])
        #expect(state.pendingEdits.isEmpty)
    }

    @Test @MainActor func irohHelloFallbackRelayPublishAndCreateRoomTicketRetention() async throws {
        let roomID = try IrohProtocolV1.roomID(for: Data(0...31))
        let requestID = try IrohProtocolV1.makeRequestID(at: Date(timeIntervalSince1970: 1_000))
        let legacyHello = IrohHello(
            protocolVersion: 2, roomId: roomID, requestId: requestID, kind: "hello",
            deviceId: "device-old00001", endpointTicket: "ticket", platform: "ios", displayName: nil
        )
        let modernHello = IrohHello(
            protocolVersion: 2, roomId: roomID, requestId: requestID, kind: "hello",
            deviceId: "device-new00001", endpointTicket: "ticket", platform: "ios",
            displayName: nil, capabilities: ["retarget-v1"]
        )
        #expect(IrohReplicationService.shouldAdvertiseCapabilitiesInReply(to: legacyHello) == false)
        #expect(IrohReplicationService.shouldAdvertiseCapabilitiesInReply(to: modernHello) == true)
        #expect(IrohReplicationService.shouldRetryLegacyHello(after: IrohProtocolError.invalidMessage("unknown")) == true)
        #expect(IrohReplicationService.shouldRetryLegacyHello(after: IrohProtocolError.authenticationFailed) == false)
        #expect(IrohReplicationService.shouldRetryLegacyHello(after: CancellationError()) == false)
        #expect(IrohReplicationService.shouldPublishRelayTicket("ticket-with-relay", lastPublished: "ticket-initial") == true)
        #expect(IrohReplicationService.shouldPublishRelayTicket("ticket-with-relay", lastPublished: "ticket-with-relay") == false)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrl-ticket-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = IrohRoomStore(
            fileURL: dir.appendingPathComponent("rooms.json"),
            secretStore: MemoryIrohRoomSecretStore()
        )
        let controller = RoomReplicationController(
            mode: .offline,
            dependencies: RoomReplicationController.Dependencies(
                roomStore: store,
                retryDelay: .seconds(1),
                centralizedState: {
                    RoomReplicationCentralizedState(
                        sessionGeneration: 0, isSignedIn: false, isWorkspaceMutationBlocked: false,
                        isSessionVerified: false, localRevision: 0, isSyncing: false,
                        isTimerActive: false, isHistoryResolutionBlocking: false
                    )
                },
                workspaceSnapshot: {
                    let s = PersistedTimerState.fresh()
                    return RoomReplicationWorkspaceSnapshot(
                        state: s,
                        genesis: IrohGenesis(
                            canonicalTimer: nil, history: [], tasks: [], durationsMs: .defaults,
                            autoStartBreaks: false, selectedTaskId: nil, hlcWallMs: 0, hlcCounter: 0
                        )
                    )
                },
                revisionEvents: { AsyncThrowingStream { $0.finish() } },
                sleep: { _ in },
                secureRandomBytes: { count in Data(repeating: 7, count: count) },
                encodeInvite: { _, _, ticket, _ in "invite:\(ticket)" },
                makeService: { handlers in EarlyRelayTicketRoomService(ticketUpdated: handlers.ticketUpdated) }
            ),
            eventHandler: { _ in },
            operationHandler: { _ in }
        )
        let transition = await controller.createRoom(
            name: "Relay Room",
            environment: RoomReplicationEnvironment(deviceID: "device-test0001", displayName: nil, platform: "macos")
        )
        guard case .roomCreated(_, let invite, _) = transition else {
            Issue.record("Expected roomCreated, got \(transition)")
            return
        }
        #expect(invite == "invite:ticket-with-relay")
    }

    @Test(.exclusiveScenarios("unauthorized"))
    @MainActor func expiredCloudSessionDoesNotLockOutFinishOrShowDuplicateModalAlert() async throws {
        let suite = "expired-finish-unlock-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let anchor = Date(timeIntervalSince1970: 1_784_620_800)
        var current = anchor

        var seeded = TestFixtures.syncContractState(includesPendingOperations: false)
        seeded.history = []
        seeded.canonicalTimer = CanonicalTimer(
            id: "expired-session-timer", taskId: nil, phase: .focus,
            status: .running, plannedDurationMs: 60_000,
            elapsedAtAnchorMs: 10_000, anchorAt: anchor, lastIntent: nil
        )
        seeded.localTimerOwners["expired-session-timer"] = seeded.deviceId
        defaults.set(try JSONEncoder.api.encode(seeded), forKey: PersistedStateLoader.storageKey)
        defaults.set(ReplicationMode.centralized.rawValue, forKey: "replication-mode-v1")

        let session = TestFixtures.session(for: "unauthorized", resetsRecorder: false)
        let model = AppModel(
            api: APIClient(session: session, keychain: StaticTokenStore()),
            defaults: defaults,
            alarmScheduler: RecordingAlarmScheduler(),
            now: { current },
            uptime: { current.timeIntervalSince(anchor) + 100 }
        )
        model.setSceneActive(false)
        current = anchor.addingTimeInterval(20)
        model.setSceneActive(true)
        await model.restore()

        #expect(!model.isSignedIn)
        #expect(model.syncAttention == .signInExpired)
        #expect(model.errorMessage == nil, "Red banner already communicates expired session; avoid blocking modal alert")
        #expect(model.testNeedsForegroundSync == false)
        #expect(model.testForegroundSyncPending == false)
        #expect(model.finish(at: current) == true)
        #expect(model.completedFocusCount == 1)
    }

    @Test func settingsSyncAndPrivacyCopyAvoidStaleV1AndDuplicateIrohRows() throws {
        let room = IrohRoomSnapshot(roomID: "room", roomName: "Desk", peerCount: 1, operationCount: 3, conflict: nil)
        #expect(SettingsSyncCard.showsActiveRoomRow(mode: .iroh, activeRoom: room) == true)
        #expect(SettingsSyncCard.showsSavedIrohRow(mode: .iroh, preferredRoom: room) == false)
        #expect(SettingsSyncCard.showsSavedIrohRow(mode: .centralized, preferredRoom: room) == true)
        #expect(SettingsSyncCard.showsSavedIrohRow(mode: .centralized, preferredRoom: nil) == false)

        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let networkSource = try String(contentsOf: root.appendingPathComponent("Sources/Views/NetworkSectionView.swift"), encoding: .utf8)
        #expect(!networkSource.contains("v1 has no member revocation"))
        #expect(networkSource.contains("rooms have no member revocation"))

        let settingsSource = try String(contentsOf: root.appendingPathComponent("Sources/Views/SettingsSyncSection.swift"), encoding: .utf8)
        #expect(settingsSource.contains(".labelsHidden()"))
    }
}

private final class LegacyOpenEndedStub: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var syncCommandBatches: [[[String: Any]]] = []

    static func reset() {
        lock.withLock { syncCommandBatches = [] }
    }

    static func recordedSyncCommands() -> [[[String: Any]]] {
        lock.withLock { syncCommandBatches }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        if url.path == "/api/v1/me" {
            let body = Data("""
            {"user":{"id":"\(TestFixtures.user.id)","email":"\(TestFixtures.user.email)","name":"\(TestFixtures.user.name)","avatarUrl":"\(TestFixtures.user.avatarUrl)"},"csrfToken":"csrf"}
            """.utf8)
            respond(url: url, status: 200, headers: [:], body: body)
            return
        }
        if url.path == "/api/v1/sync" {
            let commands = decodedCommands()
            Self.lock.withLock { Self.syncCommandBatches.append(commands) }
            if commands.contains(where: { $0["openEnded"] != nil }) {
                respond(url: url, status: 400, headers: [:], body: Data(#"{"error":"unknown field openEnded"}"#.utf8))
                return
            }
            let acks: [[String: Any]] = commands.compactMap { cmd in
                guard let id = cmd["id"] as? String else { return nil }
                return ["commandId": id, "outcome": "applied", "reason": "applied"]
            }
            let canonicalTimer: Any
            if let start = commands.last(where: { ($0["type"] as? String) == "start" }),
               let timerID = start["timerId"] as? String,
               let commandID = start["id"] as? String,
               let occurredAt = start["occurredAt"] as? String {
                canonicalTimer = [
                    "id": timerID,
                    "taskId": NSNull(),
                    "phase": "focus",
                    "status": "running",
                    "plannedDurationMs": start["plannedDurationMs"] ?? 1_500_000,
                    "elapsedAtAnchorMs": 0,
                    "anchorAt": occurredAt,
                    "lastIntent": [
                        "type": "start",
                        "commandId": commandID,
                        "occurredAt": occurredAt
                    ]
                ] as [String: Any]
            } else {
                canonicalTimer = NSNull()
            }
            let body = try! JSONSerialization.data(withJSONObject: [
                "serverTime": "2027-01-15T08:00:00.000Z",
                "serverHlcWallMs": 1_800_000_000_000,
                "serverHlcCounter": 1,
                "canonicalHlcWallMs": 1_800_000_000_000,
                "canonicalHlcCounter": 1,
                "revision": commands.isEmpty ? 1 : 2,
                "canonicalTimer": canonicalTimer,
                "tasks": [],
                "history": [],
                "durationsMs": ["focus": 1_500_000, "short_break": 300_000, "long_break": 900_000],
                "autoStartBreaks": false,
                "selectedTaskId": NSNull(),
                "acknowledgements": acks,
                "taskAcknowledgements": [],
                "durationAcknowledgements": [],
                "autoStartAcknowledgements": [],
                "selectedTaskAcknowledgements": []
            ])
            respond(url: url, status: 200, headers: [:], body: body)
            return
        }
        respond(url: url, status: 200, headers: [:], body: Data("{}".utf8))
    }

    override func stopLoading() {}

    private func decodedCommands() -> [[String: Any]] {
        let data: Data?
        if let body = request.httpBody {
            data = body
        } else if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4_096)
            var result = Data()
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                result.append(contentsOf: buffer.prefix(count))
            }
            data = result
        } else {
            data = nil
        }
        guard let data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let commands = json["commands"] as? [[String: Any]] else { return [] }
        return commands
    }

    private func respond(url: URL, status: Int, headers: [String: String], body: Data) {
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class TokenSwitchOpenEndedStub: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var count = 0
    private nonisolated(unsafe) static var onFirstRequest: (@Sendable () -> Void)?

    static func reset(onFirstRequest: @escaping @Sendable () -> Void) {
        lock.withLock {
            count = 0
            self.onFirstRequest = onFirstRequest
        }
    }

    static func requestCount() -> Int {
        lock.withLock { count }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let hook: (@Sendable () -> Void)? = Self.lock.withLock {
            Self.count += 1
            let current = Self.count == 1 ? Self.onFirstRequest : nil
            if Self.count == 1 { Self.onFirstRequest = nil }
            return current
        }
        if let hook {
            let group = DispatchGroup()
            group.enter()
            Task {
                hook()
                try? await Task.sleep(for: .milliseconds(30))
                group.leave()
            }
            group.wait()
        }
        guard let response = HTTPURLResponse(url: url, statusCode: 400, httpVersion: nil, headerFields: [:]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"error":"unknown field openEnded"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private actor EarlyRelayTicketRoomService: RoomReplicationServing {
    let ticketUpdated: IrohReplicationService.TicketHandler

    init(ticketUpdated: @escaping IrohReplicationService.TicketHandler) {
        self.ticketUpdated = ticketUpdated
    }

    func start(_ context: IrohServiceContext) async throws -> String {
        await ticketUpdated(context.roomID, "ticket-with-relay")
        return "ticket-without-relay"
    }

    func stop() async {}
    func currentEndpointTicket() async throws -> String { "ticket-with-relay" }
    func syncNow() async {}
    func markConflict(roomID: String?) async {}
    func join(invite: IrohRoomInvite) async throws {}
}

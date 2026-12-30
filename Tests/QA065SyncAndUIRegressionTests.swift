import Foundation
import IrohLib
import SwiftUI
import Testing
#if os(macOS)
import AppKit
#endif
@testable import Pomodorough

@Suite("QA v0.65.0 sync and UI regressions", .sentryCaptureScope)
struct QA065SyncAndUIRegressionTests {
    // MARK: - S3: Capability-gated Iroh peer gossip wire & store

    @Test func peerGossipCapabilityAndWireCodecRoundTripAndRejectMalformed() throws {
        #expect(IrohCapabilities.advertised.contains(IrohCapabilities.peerGossipV1))
        #expect(IrohCapabilities.supportsPeerGossip(["peer-gossip-v1"]))
        #expect(!IrohCapabilities.supportsPeerGossip(["retarget-v1", "task-plans-v1"]))
        #expect(!IrohCapabilities.supportsPeerGossip(nil))

        let roomID = try IrohProtocolV1.roomID(for: Data(0...31))
        let reqID = try IrohProtocolV1.makeRequestID(at: Date(timeIntervalSince1970: 1_000))
        let request = IrohRPCMessage.peers(.init(
            protocolVersion: IrohProtocolV1.version,
            roomId: roomID,
            requestId: reqID,
            kind: "peers"
        ))
        #expect(try IrohRPCMessageCodec.decode(try request.encoded()) == request)

        let peer = IrohPeerDescriptor(
            endpointId: "endpoint-abc",
            endpointTicket: "ticket-abc",
            deviceId: "device-peer0001",
            displayName: "Android"
        )
        let unnamed = IrohPeerDescriptor(
            endpointId: "endpoint-def",
            endpointTicket: "ticket-def",
            deviceId: "device-peer0002",
            displayName: nil
        )
        let result = IrohRPCMessage.peersResult(.init(
            protocolVersion: IrohProtocolV1.version,
            roomId: roomID,
            requestId: reqID,
            kind: "peersResult",
            peers: [peer, unnamed]
        ))
        #expect(try IrohRPCMessageCodec.decode(try result.encoded()) == result)

        let extraKeyReq = try JSONSerialization.data(withJSONObject: [
            "protocolVersion": 2, "roomId": roomID, "requestId": reqID,
            "kind": "peers", "extra": true
        ])
        #expect(throws: IrohProtocolError.self) { _ = try IrohRPCMessageCodec.decode(extraKeyReq) }

        try assertInvalidPeersResultsRejected(roomID: roomID, requestID: reqID)
    }

    private func assertInvalidPeersResultsRejected(roomID: String, requestID: String) throws {
        let tooMany = (0...IrohProtocolV1.maxPeers).map { index in
            [
                "endpointId": "ep-\(index)",
                "endpointTicket": "ticket-\(index)",
                "deviceId": String(format: "device-%08d", index)
            ]
        }
        let invalidPayloads: [Any] = [
            tooMany,
            [["endpointId": "", "endpointTicket": "t", "deviceId": "device-valid001"]],
            [["endpointId": "ep1", "endpointTicket": "t", "deviceId": "bad"]],
            [["endpointId": "ep1", "endpointTicket": "t", "deviceId": "device-valid001", "displayName": 42]],
            [["endpointId": "ep1", "endpointTicket": "t", "deviceId": "device-valid001", "extra": "no"]]
        ]
        for peers in invalidPayloads {
            let data = try JSONSerialization.data(withJSONObject: [
                "protocolVersion": 2, "roomId": roomID, "requestId": requestID,
                "kind": "peersResult", "peers": peers
            ])
            #expect(throws: IrohProtocolError.self) { _ = try IrohRPCMessageCodec.decode(data) }
        }
    }

    @Test func gossipValidationFiltersSelfAndMismatchedTicketsAndPreservesFresherPeers() throws {
        let (localID, localTicket) = try makeTicket(seed: 1)
        let (peerAID, peerATicket) = try makeTicket(seed: 2)
        let (peerBID, peerBTicket) = try makeTicket(seed: 3)

        let validated = IrohReplicationService.validatedGossipPeers([
            .init(endpointId: localID, endpointTicket: localTicket, deviceId: "device-local001"),
            .init(endpointId: peerAID, endpointTicket: peerBTicket, deviceId: "device-spoof001"),
            .init(endpointId: peerAID, endpointTicket: "not-a-ticket", deviceId: "device-bad00001"),
            .init(endpointId: peerAID, endpointTicket: peerATicket, deviceId: "device-peera001", displayName: "Peer A"),
            .init(endpointId: peerBID, endpointTicket: peerBTicket, deviceId: "device-peerb001", displayName: "Peer B")
        ], localEndpointID: localID)

        #expect(validated.map(\.endpointID) == [peerAID, peerBID])

        let (store, roomID, cleanup) = try makeRoomStore(genesis: emptyGenesis())
        defer { cleanup() }
        let directSeen = Date(timeIntervalSince1970: 1_780_000_000)
        try store.upsertPeer(
            IrohPeer(
                endpointID: peerAID,
                endpointTicket: "fresher-direct-ticket",
                deviceID: "device-direct01",
                displayName: "Direct A",
                lastSeenAt: directSeen,
                capabilities: IrohCapabilities.advertised
            ),
            roomID: roomID
        )
        try store.upsertGossipPeers(validated, roomID: roomID)

        let saved = try store.peers(roomID: roomID)
        let savedA = try #require(saved.first { $0.endpointID == peerAID })
        #expect(savedA.endpointTicket == "fresher-direct-ticket")
        #expect(savedA.displayName == "Direct A")
        #expect(savedA.lastSeenAt == directSeen)

        let savedB = try #require(saved.first { $0.endpointID == peerBID })
        #expect(savedB.endpointTicket == peerBTicket)
        #expect(savedB.deviceID == "device-peerb001")
        #expect(savedB.lastSeenAt == nil)
    }

    // MARK: - S1 & S3: Live inbound bidirectional pull, gossip gating, and concurrent peer sync

    @Test func inboundAuthenticatedPeerTriggersBidirectionalPullAndCapabilityGatedGossip() async throws {
        let secret = Data(0...31)
        let roomID = try IrohProtocolV1.roomID(for: secret)
        let (storeA, _, cleanupA) = try makeRoomStore(secret: secret, genesis: emptyGenesis())
        defer { cleanupA() }
        let (storeB, _, cleanupB) = try makeRoomStore(secret: secret, genesis: emptyGenesis())
        defer { cleanupB() }

        let task = try #require(FocusTask(title: "Inbound NAT write"))
        var stateB = try #require(storeB.activeRoomState)
        stateB.pendingTaskOperations = [TaskOperation(
            id: "task-op-inbound01", taskId: task.id.uuidString.lowercased(), type: .upsert, title: task.title,
            occurredAt: Date(timeIntervalSince1970: 1_780_000_100), hlcWallMs: 1_780_000_100_000, hlcCounter: 1
        )]
        _ = try storeB.captureLocalOperations(from: stateB)

        let (gossipID, gossipTicket) = try makeTicket(seed: 99)
        try storeB.upsertPeer(
            IrohPeer(endpointID: gossipID, endpointTicket: gossipTicket, deviceID: "device-gossip01", displayName: "Peer C", lastSeenAt: .now),
            roomID: roomID
        )

        let projected = LockedTestValue<[String]>([])
        let serviceA = IrohReplicationService(
            store: storeA,
            keyStore: StaticTestEndpointKeyStore(secret: Data(repeating: 11, count: 32)),
            network: .directOnly,
            statusHandler: { _ in },
            projectionHandler: { _, state in projected.value = state.tasks.map(\.title) }
        )
        let serviceB = IrohReplicationService(
            store: storeB,
            keyStore: StaticTestEndpointKeyStore(secret: Data(repeating: 12, count: 32)),
            network: .directOnly,
            statusHandler: { _ in },
            projectionHandler: { _, _ in }
        )
        defer { Task { await serviceA.stop(); await serviceB.stop() } }

        let ticketA = try await serviceA.start(serviceContext(roomID: roomID, secret: secret, deviceID: "device-apple-a01"))
        let addrA = try EndpointTicket.fromString(str: ticketA).endpointAddr().localTestPeer()
        let localTicketA = try EndpointTicket.fromAddr(addr: addrA).description
        try storeB.upsertPeer(
            IrohPeer(endpointID: addrA.id().description, endpointTicket: localTicketA, deviceID: "device-apple-a01", displayName: "A", lastSeenAt: nil),
            roomID: roomID
        )
        _ = try await serviceB.start(serviceContext(roomID: roomID, secret: secret, deviceID: "device-peer-b001"))

        _ = await serviceB.foregroundSync()
        await waitUntil(timeout: .seconds(5)) {
            projected.value.contains("Inbound NAT write")
                && ((try? storeA.peers(roomID: roomID).contains { $0.endpointID == gossipID }) == true)
        }
        #expect(projected.value.contains("Inbound NAT write"))
        #expect(try storeA.peers(roomID: roomID).contains { $0.endpointID == gossipID })
        await serviceA.stop()
        await serviceB.stop()
    }

    @Test func legacyPeerWithoutPeerGossipCapabilityNeverReceivesPeersRequest() async throws {
        let secret = Data(1...32)
        let roomID = try IrohProtocolV1.roomID(for: secret)
        let (store, _, cleanup) = try makeRoomStore(secret: secret, genesis: emptyGenesis())
        defer { cleanup() }

        let peer = try await Endpoint.bind(options: EndpointOptions(
            preset: presetMinimal(), alpns: [IrohProtocolV1.alpn], relayMode: RelayMode.disabled()
        ))
        let service = IrohReplicationService(
            store: store,
            keyStore: StaticTestEndpointKeyStore(secret: Data(repeating: 21, count: 32)),
            network: .directOnly,
            statusHandler: { _ in },
            projectionHandler: { _, _ in }
        )
        defer { Task { await service.stop(); try? await peer.close() } }

        let peerTicket = try EndpointTicket.fromAddr(addr: peer.addr().localTestPeer()).description
        let invite = try IrohRoomInvite(roomID: roomID, roomName: nil, endpointTicket: peerTicket, roomSecret: secret)
        _ = try await service.start(serviceContext(roomID: roomID, secret: secret, deviceID: "device-apple-c01"))

        let sawPeersRequest = LockedTestValue(false)
        let peerTask = Task {
            guard let incoming = await peer.acceptNext(),
                  let conn = try? await incoming.accept().connect() else { return }
            defer { try? conn.close(errorCode: 0, reason: Data("done".utf8)) }
            try? await serveLegacyPeerWithoutGossip(conn, invite: invite, sawPeersRequest: sawPeersRequest)
        }

        try await service.join(invite: invite)
        await peerTask.value
        #expect(!sawPeersRequest.value)
        await service.stop()
        try? await peer.close()
    }

    @Test func unreachablePeerDoesNotBlockConcurrentSyncWithHealthyPeer() async throws {
        let secret = Data(2...33)
        let roomID = try IrohProtocolV1.roomID(for: secret)
        let (storeA, _, cleanupA) = try makeRoomStore(secret: secret, genesis: emptyGenesis())
        defer { cleanupA() }
        let (storeHealthy, _, cleanupH) = try makeRoomStore(secret: secret, genesis: emptyGenesis())
        defer { cleanupH() }

        let task = try #require(FocusTask(title: "Healthy peer write"))
        var stateH = try #require(storeHealthy.activeRoomState)
        stateH.pendingTaskOperations = [TaskOperation(
            id: "task-op-healthy01", taskId: task.id.uuidString.lowercased(), type: .upsert, title: task.title,
            occurredAt: Date(timeIntervalSince1970: 1_780_000_200), hlcWallMs: 1_780_000_200_000, hlcCounter: 1
        )]
        _ = try storeHealthy.captureLocalOperations(from: stateH)

        let (deadID, deadTicket) = try makeUnreachableTicket(seed: 77)
        try storeA.upsertPeer(
            IrohPeer(endpointID: deadID, endpointTicket: deadTicket, deviceID: "device-dead0001", displayName: "Dead", lastSeenAt: nil),
            roomID: roomID
        )

        let projected = LockedTestValue<[String]>([])
        let serviceA = IrohReplicationService(
            store: storeA,
            keyStore: StaticTestEndpointKeyStore(secret: Data(repeating: 31, count: 32)),
            network: .directOnly,
            statusHandler: { _ in },
            projectionHandler: { _, state in projected.value = state.tasks.map(\.title) }
        )
        let serviceHealthy = IrohReplicationService(
            store: storeHealthy,
            keyStore: StaticTestEndpointKeyStore(secret: Data(repeating: 32, count: 32)),
            network: .directOnly,
            statusHandler: { _ in },
            projectionHandler: { _, _ in }
        )
        defer { Task { await serviceA.stop(); await serviceHealthy.stop() } }

        let healthyTicket = try await serviceHealthy.start(serviceContext(roomID: roomID, secret: secret, deviceID: "device-healthy1"))
        let healthyAddr = try EndpointTicket.fromString(str: healthyTicket).endpointAddr().localTestPeer()
        try storeA.upsertPeer(
            IrohPeer(
                endpointID: healthyAddr.id().description,
                endpointTicket: try EndpointTicket.fromAddr(addr: healthyAddr).description,
                deviceID: "device-healthy1",
                displayName: "Healthy",
                lastSeenAt: nil
            ),
            roomID: roomID
        )
        _ = try await serviceA.start(serviceContext(roomID: roomID, secret: secret, deviceID: "device-client01"))

        let syncTask = Task { _ = await serviceA.foregroundSync() }
        await waitUntil(timeout: .seconds(5)) { projected.value.contains("Healthy peer write") }
        #expect(projected.value.contains("Healthy peer write"))
        syncTask.cancel()
        await serviceA.stop()
        await serviceHealthy.stop()
    }

    @Test func slowInventoryPeerDoesNotHitTwoSecondIdleCloseDuringOutboundPull() async throws {
        let secret = Data(4...35)
        let roomID = try IrohProtocolV1.roomID(for: secret)
        let (store, _, cleanup) = try makeRoomStore(secret: secret, genesis: emptyGenesis())
        defer { cleanup() }

        let peer = try await Endpoint.bind(options: EndpointOptions(
            preset: presetMinimal(), alpns: [IrohProtocolV1.alpn], relayMode: RelayMode.disabled()
        ))
        let service = IrohReplicationService(
            store: store,
            keyStore: StaticTestEndpointKeyStore(secret: Data(repeating: 41, count: 32)),
            network: .directOnly,
            statusHandler: { _ in },
            projectionHandler: { _, _ in }
        )
        defer { Task { await service.stop(); try? await peer.close() } }

        let peerAddr = try peer.addr().localTestPeer()
        let peerTicket = try EndpointTicket.fromAddr(addr: peerAddr).description
        try store.upsertPeer(
            IrohPeer(endpointID: peerAddr.id().description, endpointTicket: peerTicket, deviceID: "device-slow0001", displayName: "Slow", lastSeenAt: nil),
            roomID: roomID
        )
        _ = try await service.start(serviceContext(roomID: roomID, secret: secret, deviceID: "device-apple-s01"))

        let inventoryAnswered = LockedTestValue(false)
        let reverseOpsElapsedMs = LockedTestValue<Int?>(nil)
        let peerTask = Task {
            guard let incoming = await peer.acceptNext(),
                  let conn = try? await incoming.accept().connect() else { return }
            defer { try? conn.close(errorCode: 0, reason: Data("done".utf8)) }
            try? await serveSlowInventoryPeer(
                conn,
                roomID: roomID,
                secret: secret,
                peerTicket: peerTicket,
                inventoryAnswered: inventoryAnswered,
                reverseOpsElapsedMs: reverseOpsElapsedMs
            )
        }

        let outcome = await service.foregroundSync()
        await peerTask.value
        #expect(outcome == .synchronizedWithPeer)
        #expect(inventoryAnswered.value)
        let elapsed = try #require(reverseOpsElapsedMs.value)
        #expect(elapsed < 1500, "Second reverse request blocked on outbound pull: \(elapsed)ms")
        await service.stop()
        try? await peer.close()
    }

    // MARK: - S4: Reset selectedPhase from joined room genesis/projection

    @Test @MainActor func joiningRoomWithCompletedShortBreakGenesisResetsStalePreJoinPhaseToFocus() throws {
        let secret = Data(3...34)
        let roomID = try IrohProtocolV1.roomID(for: secret)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("qa065-s4-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = IrohRoomStore(fileURL: dir.appendingPathComponent("rooms.json"), secretStore: MemoryIrohRoomSecretStore())

        var preJoin = PersistedTimerState.fresh()
        preJoin.settings.selectedPhase = .shortBreak
        preJoin.hasExplicitPhaseSelection = true
        let (peerID, peerTicket) = try makeTicket(seed: 55)
        _ = try store.prepareJoinedRoom(
            roomID: roomID,
            roomSecret: secret,
            name: "Android Genesis",
            returnState: preJoin,
            initialPeer: IrohPeer(endpointID: peerID, endpointTicket: peerTicket, deviceID: nil, displayName: nil, lastSeenAt: nil)
        )

        let completedBreak = CanonicalTimer(
            id: "timer-android-break",
            taskId: nil,
            phase: .shortBreak,
            status: .completed,
            plannedDurationMs: 300_000,
            elapsedAtAnchorMs: 300_000,
            anchorAt: Date(timeIntervalSince1970: 1_780_000_000),
            startedByDeviceId: "device-android01",
            lastIntent: nil
        )
        let focusHistory = HistoryItem(
            id: "hist-earlier-focus",
            timerId: "timer-earlier-focus",
            commandId: "cmd-earlier-focus",
            taskId: nil,
            phase: .focus,
            status: "completed",
            plannedDurationMs: 1_500_000,
            completedAt: Date(timeIntervalSince1970: 1_779_999_000),
            endedAt: Date(timeIntervalSince1970: 1_779_999_000)
        )
        let genesis = IrohGenesis(
            canonicalTimer: completedBreak,
            history: [focusHistory],
            tasks: [],
            durationsMs: .defaults,
            autoStartBreaks: false,
            hlcWallMs: 1_780_000_000_000,
            hlcCounter: 1
        )
        _ = try store.insertRemoteRecords(
            [IrohOperationRecord(domain: .genesis, deviceId: "device-android01", payload: .genesis(genesis))],
            roomID: roomID
        )

        let joined = try store.activateJoinedRoom(roomID: roomID, returnState: preJoin)
        #expect(joined.settings.selectedPhase == .focus)
        #expect(!joined.hasExplicitPhaseSelection)

        let bootstrapped = RoomReplicationController.bootstrapRoomState(
            mode: .iroh,
            localState: preJoin,
            roomStore: store
        )
        #expect(bootstrapped.state.settings.selectedPhase == .focus)
    }

    @Test func joinedSelectedPhaseCoversBreakFocusActiveAndEmptyCases() {
        var empty = PersistedTimerState.fresh()
        empty.settings.selectedPhase = .longBreak
        #expect(IrohRoomStore.joinedSelectedPhase(for: empty) == .focus)

        var completedFocus = PersistedTimerState.fresh()
        completedFocus.canonicalTimer = TestFixtures.terminalTimer(status: .completed, elapsed: 60_000)
        #expect(IrohRoomStore.joinedSelectedPhase(for: completedFocus) == .shortBreak)

        var completedLongBreak = PersistedTimerState.fresh()
        completedLongBreak.canonicalTimer = CanonicalTimer(
            id: "timer-lb", taskId: nil, phase: .longBreak, status: .completed,
            plannedDurationMs: 900_000, elapsedAtAnchorMs: 900_000, anchorAt: TestFixtures.anchor, lastIntent: nil
        )
        #expect(IrohRoomStore.joinedSelectedPhase(for: completedLongBreak) == .focus)

        var runningBreak = PersistedTimerState.fresh()
        runningBreak.canonicalTimer = CanonicalTimer(
            id: "timer-sb-run", taskId: nil, phase: .shortBreak, status: .running,
            plannedDurationMs: 300_000, elapsedAtAnchorMs: 0, anchorAt: TestFixtures.anchor, lastIntent: nil
        )
        #expect(IrohRoomStore.joinedSelectedPhase(for: runningBreak) == .shortBreak)
    }

    // MARK: - U1: TypedStartField keyboard resignation seam

    @Test @MainActor func typedStartResignPlatformKeyboardInvokesHookAndCollapses() {
        var resignCount = 0
        let previous = TypedStartField.resignKeyboardAction
        TypedStartField.resignKeyboardAction = { resignCount += 1 }
        defer { TypedStartField.resignKeyboardAction = previous }

        var disclosure = TypedStartDisclosure()
        disclosure.expand()
        disclosure.text = "HubOffline iOS"
        TypedStartField.resignPlatformKeyboard()
        disclosure.collapse()

        #expect(resignCount == 1)
        #expect(!disclosure.isExpanded)
        #expect(disclosure.text.isEmpty)
    }

    // MARK: - U2: Completion chime auto-clear and stale cold-launch suppression

    @Test @MainActor func completionChimeControllerNotifiesOnFinishAndFailureButNotExplicitStop() {
        final class FakeSession: CompletionChimeSession, @unchecked Sendable {
            func activate() throws {}
            func deactivate() {}
        }
        final class FakeSound: CompletionChimeSound, @unchecked Sendable {
            var onFinish: (@MainActor () -> Void)?
            var playResult = true
            func play() -> Bool { playResult }
            func stop() {}
        }

        let sound = FakeSound()
        let controller = CompletionChimeController(
            resourceURL: { URL(fileURLWithPath: "/tmp/chime.wav") },
            makeSession: { FakeSession() },
            makePlayer: { _ in sound },
            report: { _ in }
        )

        var finishes = 0
        controller.play { finishes += 1 }
        #expect(controller.isPlaying)
        sound.onFinish?()
        #expect(!controller.isPlaying)
        #expect(finishes == 1)

        controller.play { finishes += 1 }
        controller.stop()
        #expect(finishes == 1)

        sound.playResult = false
        controller.play { finishes += 1 }
        #expect(finishes == 1)
        #expect(!controller.isPlaying)
    }

    @Test @MainActor func staleColdLaunchCompletionDoesNotStickStopSoundAndClearMatchesTimerID() async throws {
        let suite = "PomodoroughTests.QA065U2.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var state = PersistedTimerState.fresh()
        let staleFocus = TestFixtures.timer(status: .running, elapsed: 0, timerID: "timer-stale-0729")
        state.canonicalTimer = staleFocus
        state.localTimerOwners[staleFocus.id] = state.deviceId
        defaults.set(try JSONEncoder.api.encode(state), forKey: "timer-state-v2")
        let scheduler = RecordingAlarmScheduler()
        let model = AppModel(defaults: defaults, alarmScheduler: scheduler)

        let threeHoursLater = staleFocus.anchorAt.addingTimeInterval(staleFocus.plannedDuration + 3 * 3600)
        model.completeIfNeeded(timerID: staleFocus.id, at: threeHoursLater)
        await model.waitForAlarmOperations()

        #expect(model.canonicalTimer?.status == .completed)
        #expect(!model.hasActiveCompletionAlert)
        #expect(scheduler.operations.contains(.cancel(timerID: staleFocus.id)))

        var freshState = PersistedTimerState.fresh()
        let freshFocus = TestFixtures.timer(status: .running, elapsed: 0, timerID: "timer-fresh-1121")
        freshState.canonicalTimer = freshFocus
        freshState.localTimerOwners[freshFocus.id] = freshState.deviceId
        let freshSuite = "PomodoroughTests.QA065U2Fresh.\(UUID().uuidString)"
        let freshDefaults = try #require(UserDefaults(suiteName: freshSuite))
        defer { freshDefaults.removePersistentDomain(forName: freshSuite) }
        freshDefaults.set(try JSONEncoder.api.encode(freshState), forKey: "timer-state-v2")
        let freshModel = AppModel(defaults: freshDefaults, alarmScheduler: RecordingAlarmScheduler())

        freshModel.completeIfNeeded(timerID: freshFocus.id, at: freshFocus.anchorAt.addingTimeInterval(freshFocus.plannedDuration))
        #expect(freshModel.completionAlertTimerID == freshFocus.id)
        freshModel.clearCompletionAlert(for: "timer-unrelated")
        #expect(freshModel.completionAlertTimerID == freshFocus.id)
        freshModel.clearCompletionAlert(for: freshFocus.id)
        #expect(!freshModel.hasActiveCompletionAlert)
    }

    // MARK: - U4: Join another room disabled while active in room

    @Test @MainActor func joinAnotherRoomDisabledWhileInRoomAndEnabledAfterLeaving() {
        #expect(!RoomMembershipActions.canJoinAnotherRoom(canLeave: true))
        #expect(RoomMembershipActions.canJoinAnotherRoom(canLeave: false))
        #expect(RoomMembershipActions.leaveBeforeJoiningGuidance == "Leave the current room before joining another room.")
        #expect(RoomMembershipActions.joinAccessibilityHint(canLeave: false, hasConflict: false).isEmpty)
        #expect(
            RoomMembershipActions.joinAccessibilityHint(canLeave: true, hasConflict: false)
                == RoomMembershipActions.leaveBeforeJoiningGuidance
        )
        #expect(
            RoomMembershipActions.joinAccessibilityHint(canLeave: true, hasConflict: true)
                == RoomMembershipActions.joinDisabledGuidance(hasConflict: true)
        )
        #expect(
            RoomMembershipActions.joinDisabledGuidance(hasConflict: true)
                != RoomMembershipActions.leaveBeforeJoiningGuidance
        )
    }

    // MARK: - U5: macOS Resume primary button never truncates

    @Test @MainActor func primaryButtonPreservesFullLabelWidthAndWideDialLeavesControlsRoom() {
        #expect(TimerControls.preservesFullLabelWidth(prominent: true, hasBackToItOffer: false, isAccessibilitySize: false))
        #expect(!TimerControls.preservesFullLabelWidth(prominent: false, hasBackToItOffer: false, isAccessibilitySize: false))
        #expect(!TimerControls.preservesFullLabelWidth(prominent: true, hasBackToItOffer: true, isAccessibilitySize: false))
        #expect(!TimerControls.preservesFullLabelWidth(prominent: true, hasBackToItOffer: false, isAccessibilitySize: true))

        let window = CGSize(width: 900, height: 650)
        let dialMax = TodayScreen.sideDialMaxWidth(for: window, wide: true)
        let leftColumn = window.width * 0.48
        #expect(leftColumn - dialMax - 14 >= 150)

#if os(macOS)
        let model = AppModel.preview(.running)
        _ = model.pause()
        let view = TimerControls(model: model, layout: .portrait, compact: true, preferVerticalStack: true)
            .environment(\.dynamicTypeSize, .large)
        let hosting = NSHostingView(rootView: view)
        let fitting = hosting.fittingSize
        #expect(fitting.width >= 95, "Paused Resume control fitting width too narrow: \(fitting)")
#endif
    }

    // MARK: - Helpers

    private func emptyGenesis() -> IrohGenesis {
        IrohGenesis(
            canonicalTimer: nil, history: [], tasks: [], durationsMs: .defaults,
            autoStartBreaks: false, hlcWallMs: 0, hlcCounter: 0
        )
    }

    private func serviceContext(roomID: String, secret: Data, deviceID: String) -> IrohServiceContext {
        IrohServiceContext(roomID: roomID, roomSecret: secret, deviceID: deviceID, displayName: deviceID, platform: "macos")
    }

    private func makeRoomStore(
        secret: Data = Data(0...31),
        genesis: IrohGenesis
    ) throws -> (IrohRoomStore, String, () -> Void) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("qa065-\(UUID().uuidString)")
        let store = IrohRoomStore(fileURL: dir.appendingPathComponent("rooms.json"), secretStore: MemoryIrohRoomSecretStore())
        let roomID = try IrohProtocolV1.roomID(for: secret)
        var returnState = PersistedTimerState.fresh()
        returnState.deviceId = "device-genesis01"
        _ = try store.createRoom(roomID: roomID, roomSecret: secret, name: "QA Room", returnState: returnState, genesis: genesis)
        return (store, roomID, { try? FileManager.default.removeItem(at: dir) })
    }

    private func makeTicket(seed: UInt8) throws -> (String, String) {
        let key = try SecretKey.fromBytes(bytes: Data(repeating: seed, count: 32))
        let addr = EndpointAddr(id: key.public(), relayUrl: nil, addresses: [])
        return (key.public().description, try EndpointTicket.fromAddr(addr: addr).description)
    }

    private func makeUnreachableTicket(seed: UInt8) throws -> (String, String) {
        let key = try SecretKey.fromBytes(bytes: Data(repeating: seed, count: 32))
        let addr = EndpointAddr(id: key.public(), relayUrl: nil, addresses: ["192.0.2.1:9"])
        return (key.public().description, try EndpointTicket.fromAddr(addr: addr).description)
    }

    private func serveLegacyPeerWithoutGossip(
        _ connection: Connection,
        invite: IrohRoomInvite,
        sawPeersRequest: LockedTestValue<Bool>
    ) async throws {
        let helloStream = try await connection.acceptBi()
        let helloMsg = try await readMessage(from: helloStream.recv(), secret: invite.roomSecret)
        guard case .hello(let hello) = helloMsg else { return }
        try await writeMessage(
            .hello(IrohHello(
                protocolVersion: IrohProtocolV1.version, roomId: invite.roomID, requestId: hello.requestId,
                kind: "hello", deviceId: "device-legacy01", endpointTicket: invite.endpointTicket,
                platform: "linux", displayName: nil, capabilities: ["retarget-v1", "task-plans-v1"]
            )),
            to: helloStream.send(),
            secret: invite.roomSecret
        )
        while connection.closeReason() == nil {
            guard let stream = try? await connection.acceptBi(),
                  let msg = try? await readMessage(from: stream.recv(), secret: invite.roomSecret) else { break }
            switch msg {
            case .inventory(let req):
                try? await writeMessage(
                    .inventoryResult(.init(
                        protocolVersion: IrohProtocolV1.version, roomId: invite.roomID,
                        requestId: req.requestId, kind: "inventoryResult", entries: [], next: nil
                    )),
                    to: stream.send(), secret: invite.roomSecret
                )
            case .peers:
                sawPeersRequest.value = true
                return
            default:
                return
            }
        }
    }

    private func serveSlowInventoryPeer(
        _ connection: Connection,
        roomID: String,
        secret: Data,
        peerTicket: String,
        inventoryAnswered: LockedTestValue<Bool>,
        reverseOpsElapsedMs: LockedTestValue<Int?>
    ) async throws {
        let helloStream = try await connection.acceptBi()
        let helloMsg = try await readMessage(from: helloStream.recv(), secret: secret)
        guard case .hello(let hello) = helloMsg else { return }
        try await writeMessage(
            .hello(IrohHello(
                protocolVersion: IrohProtocolV1.version, roomId: roomID, requestId: hello.requestId,
                kind: "hello", deviceId: "device-slow0001", endpointTicket: peerTicket,
                platform: "linux", displayName: nil, capabilities: ["retarget-v1", "task-plans-v1"]
            )),
            to: helloStream.send(),
            secret: secret
        )
        let invStream = try await connection.acceptBi()
        let invMsg = try await readMessage(from: invStream.recv(), secret: secret)
        guard case .inventory(let req) = invMsg else { return }

        // While holding the initiator's outbound inventory open for 2.5s, send two
        // consecutive reverse requests to verify serving never blocks between them.
        let started = ContinuousClock.now
        let revInv = try await connection.openBi()
        try await writeMessage(
            .inventory(.init(protocolVersion: IrohProtocolV1.version, roomId: roomID, requestId: try IrohProtocolV1.makeRequestID(at: .now), kind: "inventory", after: nil, limit: 100)),
            to: revInv.send(), secret: secret
        )
        guard case .inventoryResult(let revInvResult) = try await readMessage(from: revInv.recv(), secret: secret) else { return }
        let refs = revInvResult.entries.map { IrohInventoryReference(domain: $0.domain, id: $0.id) }
        let revOps = try await connection.openBi()
        try await writeMessage(
            .operations(.init(protocolVersion: IrohProtocolV1.version, roomId: roomID, requestId: try IrohProtocolV1.makeRequestID(at: .now), kind: "operations", refs: refs)),
            to: revOps.send(), secret: secret
        )
        guard case .operationsResult = try await readMessage(from: revOps.recv(), secret: secret) else { return }
        let elapsed = ContinuousClock.now - started
        reverseOpsElapsedMs.value = Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)

        try await Task.sleep(for: .milliseconds(2500))
        try await writeMessage(
            .inventoryResult(.init(
                protocolVersion: IrohProtocolV1.version, roomId: roomID,
                requestId: req.requestId, kind: "inventoryResult", entries: [], next: nil
            )),
            to: invStream.send(),
            secret: secret
        )
        inventoryAnswered.value = true
        // Closing now could discard the answer before the initiator reads it,
        // so let the initiator end the connection.
        _ = await connection.closed()
    }

    private func readMessage(from stream: RecvStream, secret: Data) async throws -> IrohRPCMessage {
        let header = try await stream.readExact(size: 36)
        let length = header.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let body = try await stream.readExact(size: length)
        var frame = header
        frame.append(body)
        return try IrohMessageCodec.decode(IrohFrameCodec.decode(frame, roomSecret: secret))
    }

    private func writeMessage(_ message: IrohRPCMessage, to stream: SendStream, secret: Data) async throws {
        try await stream.writeAll(buf: IrohFrameCodec.encode(body: try message.encoded(), roomSecret: secret))
        try await stream.finish()
    }

    private func waitUntil(timeout: Duration, condition: @Sendable () -> Bool) async {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }
}

private struct StaticTestEndpointKeyStore: IrohEndpointKeyStoring {
    let secret: Data
    func load() throws -> Data? { secret }
    func save(_ secret: Data) throws {}
}

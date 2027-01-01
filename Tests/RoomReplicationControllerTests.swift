import Foundation
import IrohLib
import Testing
@testable import Pomodorough

@Suite("Room replication controller", .sentryCaptureScope)
struct RoomReplicationControllerTests {
    @Test @MainActor
    func createRoomReturnsTypedTransitionAndKeepsSecretBytes() async throws {
        let fixture = makeFixture(mode: .offline)
        let secret = Data(0..<32)
        fixture.randomBytes.value = secret
        var local = PersistedTimerState.fresh()
        local.deviceId = "device-controller"
        fixture.workspace.value = workspace(from: local)

        let transition = await fixture.controller.createRoom(
            name: "  Focus room  ",
            environment: environment(for: local)
        )

        guard case .roomCreated(let state, let invite, let status) = transition else {
            Issue.record("Expected roomCreated, got \(transition)")
            return
        }
        #expect(invite == "encoded-invite")
        #expect(status == .listening(endpointMark: "ticket"))
        #expect(state.deviceId == local.deviceId)
        #expect(fixture.store.activeRoomSecret == secret)
        #expect(fixture.store.activeSnapshot?.roomName == "Focus room")
        let contexts = await fixture.service.startedContexts
        #expect(contexts.count == 1)
        #expect(contexts.first?.roomSecret == secret)
        #expect(contexts.first?.roomID == fixture.store.activeRoomID)
    }

    @Test @MainActor
    func createRoomReadsWorkspaceAfterEndpointStartup() async {
        let fixture = makeFixture(mode: .offline)
        var initial = PersistedTimerState.fresh()
        initial.deviceId = "before-start"
        var latest = initial
        latest.deviceId = "after-start"
        latest.settings.durationsMs.focus = 42 * 60_000
        fixture.workspace.value = workspace(from: initial)
        let workspace = fixture.workspace
        let refreshed = self.workspace(from: latest)
        await fixture.service.setStartHook { workspace.value = refreshed }

        let transition = await fixture.controller.createRoom(
            name: "Reentrant room",
            environment: environment(for: initial)
        )

        guard case .roomCreated(let state, _, _) = transition else {
            Issue.record("Expected roomCreated, got \(transition)")
            return
        }
        #expect(state.deviceId == "after-start")
        #expect(state.settings.durationsMs.focus == 42 * 60_000)
    }

    @Test @MainActor
    func modeRoundTripPreservesWorkspaceAndReturnState() async throws {
        let local = PersistedTimerState.fresh()
        let fixture = makeFixture(mode: .iroh)
        let roomState = try makeActiveRoom(in: fixture.store, returnState: local)
        let original = fixture.store.activeSnapshot
        fixture.workspace.value = workspace(from: roomState)

        let offline = await fixture.controller.changeMode(
            to: .offline,
            environment: environment(for: roomState)
        )
        guard case .modeChanged(.offline, let returned) = offline else {
            Issue.record("Expected offline mode transition, got \(offline)")
            return
        }
        #expect(returned == local)
        #expect(fixture.store.activeRoomID == nil)
        fixture.workspace.value = workspace(from: returned)

        let resumed = await fixture.controller.changeMode(
            to: .iroh,
            environment: environment(for: returned)
        )
        guard case .modeChanged(.iroh, let restored) = resumed else {
            Issue.record("Expected Iroh mode transition, got \(resumed)")
            return
        }
        #expect(restored == roomState)
        #expect(fixture.store.activeSnapshot == original)
    }

    @Test @MainActor
    func overlongRoomNameKeepsExactErrorAndDoesNotStartEndpoint() async {
        let fixture = makeFixture(mode: .offline)
        let local = PersistedTimerState.fresh()
        let name = String(repeating: "x", count: 65)

        let transition = await fixture.controller.createRoom(
            name: name,
            environment: environment(for: local)
        )

        #expect(transition == .failed(String(localized: "Room name must be 64 characters or fewer.")))
        #expect(await fixture.service.startedContexts.isEmpty)
        #expect(fixture.store.activeRoomID == nil)
    }

    @Test @MainActor
    func revisionStreamOrdersHintsAndReconnectsAfterOneSecond() async {
        let fixture = makeFixture(mode: .centralized, revision: 10)
        fixture.controller.setSceneActive(true, environment: environment())
        fixture.controller.startRevisionStream()

        await waitUntil {
            fixture.operations.value.contains(.synchronize(force: true, showsActivity: true))
                && fixture.sleeps.value == [.seconds(1)]
        }

        #expect(fixture.operations.value.filter {
            $0 == .synchronize(force: true, showsActivity: true)
        }.count == 1)
        #expect(fixture.revisionRequests.value == 1)
        #expect(fixture.sleeps.value == [.seconds(1)])
    }

    @Test @MainActor
    func newerRevisionCoalescesWhileSyncing() async {
        let fixture = makeFixture(mode: .centralized, revision: 10, isSyncing: true)

        await fixture.controller.receiveRevisionHint(12)
        await fixture.controller.receiveRevisionHint(11)
        #expect(fixture.operations.value.isEmpty)

        fixture.centralizedState.value.localRevision = 11
        fixture.centralizedState.value.isSyncing = false
        #expect(fixture.controller.consumeRevisionFollowUp())
        #expect(!fixture.controller.consumeRevisionFollowUp())
    }

    @Test @MainActor
    func centralizedOwnershipIsInvalidatedByModeTransition() async {
        let fixture = makeFixture(mode: .centralized)
        let owner = fixture.controller.ownership(sessionGeneration: 7)

        _ = await fixture.controller.changeMode(
            to: .offline,
            environment: environment()
        )

        #expect(!fixture.controller.owns(owner, sessionGeneration: 7))
        #expect(fixture.controller.modeGeneration == owner.modeGeneration + 1)
    }

    @Test @MainActor
    func accountDeletionQuiescenceWaitsForQueuedIrohStartupBeforeStoppingService() async throws {
        let fixture = makeFixture(mode: .iroh)
        fixture.controller.setSceneActive(true, environment: environment())
        await Task.yield()
        let roomState = try makeActiveRoom(in: fixture.store, returnState: .fresh())
        fixture.workspace.value = workspace(from: roomState)
        await fixture.service.setStartSuspended(true)
        let startCountBefore = await fixture.service.startedContexts.count
        let completionCountBefore = await fixture.service.startCompletionCount
        fixture.controller.scheduleIrohStartup(environment: environment(for: roomState))
        await waitUntil { await fixture.service.startedContexts.count == startCountBefore + 1 }
        let stopCountBeforeQuiescence = await fixture.service.stopCount

        let quiescence = Task { await fixture.controller.quiesceForAccountDeletion() }
        await Task.yield()

        #expect(await fixture.service.stopCount == stopCountBeforeQuiescence)
        await fixture.service.releaseStart()
        await quiescence.value

        #expect(await fixture.service.startCompletionCount == completionCountBefore + 1)
        #expect(await fixture.service.stopCount == stopCountBeforeQuiescence + 1)
        #expect(Array(await fixture.service.lifecycleEvents.suffix(3)) == [
            .startEntered, .startCompleted, .stop
        ])
    }

    @Test(.exclusiveScenarios("apple-api-coverage-account-delete-success")) @MainActor
    func accountDeletionWaitsForExactRevisionTaskTerminationBeforeDeleteStarts() async throws {
        let scenario = "apple-api-coverage-account-delete-success"
        let session = TestFixtures.session(for: scenario)
        defer { session.cancelRequestsKeepingSessionValid() }
        let api = APIClient(session: session, keychain: StaticTokenStore())
        #expect(try await api.restoreTokens())
        let lifecycle = LockedTestValue<[String]>([])
        let probe = RevisionStreamCancellationProbe(lifecycle: lifecycle)
        let fixture = makeFixture(
            mode: .centralized,
            revisionEvents: { try await probe.events() }
        )
        fixture.controller.setSceneActive(true, environment: environment())
        fixture.controller.startRevisionStream()
        await waitUntil { fixture.revisionRequests.value == 1 }

        let deletion = Task {
            await fixture.controller.quiesceForAccountDeletion()
            let outcome = await api.deleteAccount(confirmation: "DELETE")
            lifecycle.value.append("DELETE completed")
            return outcome
        }
        await waitUntil { lifecycle.value.contains("revision cancellation requested") }

        #expect(lifecycle.value == ["revision cancellation requested"])
        #expect(TestFixtures.recordedRequests(for: scenario).allSatisfy {
            $0.path != "/api/v1/account"
        })
        probe.releaseTermination()
        #expect(await deletion.value == .committed)
        #expect(TestFixtures.recordedRequests(for: scenario).filter {
            $0.path == "/api/v1/account"
        }.count == 1)
        #expect(lifecycle.value == [
            "revision cancellation requested",
            "revision terminated",
            "DELETE completed",
        ])
    }

    @Test @MainActor
    func completedDeletionAllowsNewRoomForegroundStartup() async throws {
        let fixture = makeFixture(mode: .iroh)
        let state = try makeActiveRoom(in: fixture.store, returnState: .fresh())
        fixture.workspace.value = workspace(from: state)
        await fixture.controller.quiesceForAccountDeletion()
        try fixture.store.purgeAccountData(retainedRoomIDs: fixture.store.roomIDs, roomSecretAccounts: [])
        fixture.controller.completeAccountDeletion()
        guard case .unchanged = await fixture.controller.changeMode(
            to: .offline, environment: environment(for: state)
        ) else { Issue.record("Deletion must finalize Offline mode"); return }
        let newState = try makeActiveRoom(in: fixture.store, returnState: .fresh())
        fixture.workspace.value = workspace(from: newState)
        _ = await fixture.controller.changeMode(to: .iroh, environment: environment(for: newState))
        fixture.controller.setSceneActive(true, environment: environment(for: newState))
        await waitUntil { await fixture.service.startedContexts.count > 0 }
        #expect(await fixture.service.startedContexts.count > 0)
        await fixture.controller.quiesceForAccountDeletion()
    }

    @Test @MainActor
    func accountDeletionRollbackRestartsIrohEndpoint() async throws {
        let fixture = makeFixture(mode: .iroh)
        let roomState = try makeActiveRoom(in: fixture.store, returnState: .fresh())
        fixture.workspace.value = workspace(from: roomState)
        fixture.controller.setSceneActive(true, environment: environment(for: roomState))
        await waitUntil { await fixture.service.startedContexts.count == 1 }
        await fixture.controller.quiesceForAccountDeletion()
        let startCountBeforeRollback = await fixture.service.startedContexts.count
        let syncCountBeforeRollback = await fixture.service.syncCount

        _ = await fixture.controller.rollbackAccountDeletion(
            environment: environment(for: roomState)
        )

        #expect(await fixture.service.startedContexts.count == startCountBeforeRollback + 1)
        #expect(await fixture.service.syncCount == syncCountBeforeRollback + 1)
    }

    @Test @MainActor
    func joiningActiveRoomReportsFeedbackWithoutChangingRoomOrTransport() async throws {
        let fixture = makeFixture(mode: .iroh)
        let local = PersistedTimerState.fresh()
        let roomState = try makeActiveRoom(in: fixture.store, returnState: local)
        fixture.workspace.value = workspace(from: roomState)
        let original = try #require(fixture.store.activeSnapshot)
        let secret = try #require(fixture.store.activeRoomSecret)
        let identity = try SecretKey.fromBytes(bytes: Data(repeating: 41, count: 32))
        let address = EndpointAddr(id: identity.public(), relayUrl: nil, addresses: [])
        let ticket = try EndpointTicket.fromAddr(addr: address).description
        let invite = try IrohRoomInvite(
            roomID: original.roomID,
            roomName: original.roomName,
            endpointTicket: ticket,
            roomSecret: secret
        ).encoded()

        let transition = await fixture.controller.joinRoom(
            inviteText: invite,
            environment: environment(for: roomState)
        )

        #expect(transition == .failed(String(localized: "You're already in this room.")))
        #expect(fixture.store.activeSnapshot == original)
        #expect(fixture.store.activeRoomState == roomState)
        #expect(fixture.store.activeReturnState == local)
        #expect(fixture.store.activeRoomSecret == secret)
        #expect(await fixture.service.startedContexts.isEmpty)
        #expect(await fixture.service.joinCount == 0)
        #expect(await fixture.service.stopCount == 0)
        #expect(fixture.events.value.isEmpty)
        #expect(fixture.operations.value.isEmpty)
    }

    @Test @MainActor
    func joiningActiveRoomInCentralizedModeReportsFeedbackAndResumesSync() async throws {
        let fixture = makeFixture(mode: .centralized)
        let local = PersistedTimerState.fresh()
        let roomState = try makeActiveRoom(in: fixture.store, returnState: local)
        fixture.workspace.value = workspace(from: roomState)
        let original = try #require(fixture.store.activeSnapshot)
        let secret = try #require(fixture.store.activeRoomSecret)
        let identity = try SecretKey.fromBytes(bytes: Data(repeating: 41, count: 32))
        let address = EndpointAddr(id: identity.public(), relayUrl: nil, addresses: [])
        let ticket = try EndpointTicket.fromAddr(addr: address).description
        let invite = try IrohRoomInvite(
            roomID: original.roomID,
            roomName: original.roomName,
            endpointTicket: ticket,
            roomSecret: secret
        ).encoded()

        let transition = await fixture.controller.joinRoom(
            inviteText: invite,
            environment: environment(for: roomState)
        )

        #expect(transition == .failed(String(localized: "You're already in this room.")))
        #expect(fixture.store.activeSnapshot == original)
        #expect(await fixture.service.startedContexts.isEmpty)
        #expect(await fixture.service.joinCount == 0)
        #expect(fixture.events.value.contains(.centralizedQuiesced))
        await waitUntil {
            fixture.operations.value.contains(.synchronize(force: true, showsActivity: true))
        }
    }

    @Test @MainActor
    func invalidJoinFailsClosedThenResumesCentralizedSynchronization() async {
        let fixture = makeFixture(mode: .centralized)

        let transition = await fixture.controller.joinRoom(
            inviteText: "not-an-iroh-invite",
            environment: environment()
        )

        guard case .failed = transition else {
            Issue.record("Expected invalid invite failure, got \(transition)")
            return
        }
        #expect(fixture.store.activeRoomID == nil)
        #expect(await fixture.service.stopCount == 1)
        #expect(fixture.events.value.contains(.centralizedQuiesced))
        await waitUntil {
            fixture.operations.value.contains(.synchronize(force: true, showsActivity: true))
        }
    }

    @Test @MainActor
    func foregroundRefreshUsesModeSpecificSynchronizationContract() async throws {
        let centralized = makeFixture(mode: .centralized)
        let centralAction = await centralized.controller.refreshAfterForeground(
            environment: environment()
        )
        #expect(centralAction == .synchronize)

        let offline = makeFixture(mode: .offline)
        #expect(await offline.controller.refreshAfterForeground(
            environment: environment()
        ) == .none)

        let iroh = makeFixture(mode: .iroh)
        let roomState = try makeActiveRoom(in: iroh.store, returnState: .fresh())
        iroh.workspace.value = workspace(from: roomState)
        iroh.controller.setSceneActive(true, environment: environment(for: roomState))
        let irohAction = await iroh.controller.refreshAfterForeground(
            environment: environment(for: roomState)
        )
        let irohRoomID = try #require(iroh.store.activeRoomID)
        #expect(irohAction == .irohRefreshed(roomID: irohRoomID, modeGeneration: 0))
        #expect(await iroh.service.startedContexts.count >= 1)
        #expect(await iroh.service.syncCount == 1)
    }

    @Test @MainActor
    func selectingIrohWithoutRoomFailsAndResumesCentralizedSync() async {
        let fixture = makeFixture(mode: .centralized)

        let transition = await fixture.controller.changeMode(
            to: .iroh,
            environment: environment()
        )

        #expect(transition == .failed(String(localized: "Create or join an Iroh room before selecting Iroh mode.")))
        #expect(fixture.events.value.contains(.centralizedQuiesced))
        await waitUntil {
            fixture.operations.value.contains(.synchronize(force: true, showsActivity: true))
        }
    }

    @Test @MainActor
    func createRoomStartupFailureLeavesNoRoomAndResumesCentralizedSync() async {
        let fixture = makeFixture(mode: .centralized)
        await fixture.service.setStartError(.endpointUnavailable)

        let transition = await fixture.controller.createRoom(
            name: "Unavailable room",
            environment: environment()
        )

        // IOS27-18: the person reads an authored sentence, not the error text.
        #expect(transition == .failed("The room was not created. Try again."))
        #expect(fixture.store.activeRoomID == nil)
        #expect(await fixture.service.stopCount == 1)
        await waitUntil {
            fixture.operations.value.contains(.synchronize(force: true, showsActivity: true))
        }
    }

    @Test @MainActor
    func unauthorizedRevisionStreamInvalidatesOnlyOwningSession() async {
        let fixture = makeFixture(mode: .centralized, revisionStreamUnauthorized: true)
        fixture.controller.setSceneActive(true, environment: environment())
        fixture.controller.startRevisionStream()

        await waitUntil {
            fixture.operations.value.contains(.unauthorized(sessionGeneration: 7))
        }

        #expect(fixture.operations.value == [.unauthorized(sessionGeneration: 7)])
        #expect(fixture.sleeps.value.isEmpty)
    }

    // AP76: generic revision-stream failure reconnects and captures once.
    @Test @MainActor
    func revisionStreamFailureReconnectsAndCapturesOnce() async {
        // Failing-stream tests elsewhere run without a backend; clear their once-key.
        SentryCapture.resetForTesting()
        let captured = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var c = captured.value; c.append(error.localizedDescription); captured.value = c
        }
        defer { SentryCapture.resetForTesting() }
        let fixture = makeFixture(mode: .centralized, revisionEvents: {
            AsyncThrowingStream { $0.finish(throwing: URLError(.timedOut)) }
        })
        fixture.controller.setSceneActive(true, environment: environment())
        fixture.controller.startRevisionStream()
        await waitUntil { fixture.sleeps.value == [.seconds(1)] }
        #expect(fixture.sleeps.value == [.seconds(1)])
        #expect(fixture.revisionRequests.value == 1)
        #expect(captured.value.count == 1)
    }

    @Test(arguments: [false, true]) @MainActor
    func rateLimitedStreamWaitsForRetryAfter(eventLogActive: Bool) async {
        let limited = RevisionStreamRateLimitError(retryAfterSeconds: 30)
        let fixture = makeFixture(
            mode: .centralized,
            revisionEvents: { AsyncThrowingStream { $0.finish(throwing: limited) } },
            eventLogHeadEvents: { AsyncThrowingStream { $0.finish(throwing: limited) } }
        )
        fixture.centralizedState.value.eventLogActive = eventLogActive
        fixture.controller.setSceneActive(true, environment: environment())
        fixture.controller.startRevisionStream()
        await waitUntil { fixture.sleeps.value == [.seconds(30)] }
        #expect(fixture.sleeps.value == [.seconds(30)])
        #expect(fixture.revisionRequests.value == (eventLogActive ? 0 : 1))
    }

    @Test @MainActor
    func lateRateLimitOfTheOldSessionKeepsTheNewSessionsRetryAfter() async {
        let limited = RevisionStreamRateLimitError(retryAfterSeconds: 30)
        let clock = LockedTestValue(ContinuousClock.now)
        let opened = LockedTestValue(0)
        let pendingAnswer = LockedTestValue<CheckedContinuation<Void, Never>?>(nil)
        let fixture = makeFixture(
            mode: .centralized,
            revisionEvents: {
                opened.value += 1
                if opened.value == 1 {
                    await withCheckedContinuation { pendingAnswer.value = $0 }
                }
                throw limited
            },
            now: { clock.value }
        )
        func returnToForeground() {
            fixture.controller.setSceneActive(false, environment: environment())
            fixture.controller.setSceneActive(true, environment: environment())
            fixture.controller.startRevisionStream()
        }
        returnToForeground()
        await waitUntil { pendingAnswer.value != nil }

        fixture.centralizedState.value = signedInState(sessionGeneration: 8, eventLogActive: false)
        returnToForeground()
        await waitUntil { fixture.sleeps.value == [.seconds(30)] }
        clock.value = clock.value.advanced(by: .seconds(10))
        pendingAnswer.value?.resume()
        for _ in 0..<50 { await Task.yield() }

        returnToForeground()
        await waitUntil { fixture.sleeps.value.count == 2 }
        #expect(fixture.sleeps.value == [.seconds(30), .seconds(20)])
        #expect(opened.value == 2)
    }

    @Test @MainActor
    func lateShorterRetryAfterDoesNotShortenTheActiveOne() async {
        let now = ContinuousClock.now
        let opened = LockedTestValue(0)
        let pendingAnswer = LockedTestValue<CheckedContinuation<Void, Never>?>(nil)
        let fixture = makeFixture(
            mode: .centralized,
            revisionEvents: {
                opened.value += 1
                guard opened.value == 1 else { throw RevisionStreamRateLimitError(retryAfterSeconds: 60) }
                await withCheckedContinuation { pendingAnswer.value = $0 }
                throw RevisionStreamRateLimitError(retryAfterSeconds: 30)
            },
            now: { now }
        )
        func returnToForeground() {
            fixture.controller.setSceneActive(false, environment: environment())
            fixture.controller.setSceneActive(true, environment: environment())
            fixture.controller.startRevisionStream()
        }
        returnToForeground()
        await waitUntil { pendingAnswer.value != nil }
        returnToForeground()
        await waitUntil { fixture.sleeps.value == [.seconds(60)] }
        pendingAnswer.value?.resume()
        for _ in 0..<50 { await Task.yield() }

        returnToForeground()
        await waitUntil { fixture.sleeps.value.count == 2 }
        #expect(fixture.sleeps.value == [.seconds(60), .seconds(60)])
        #expect(opened.value == 2)
    }

    @Test @MainActor
    func rateLimitDuringTheCooldownWaitExtendsThatWait() async {
        let clock = LockedTestValue(ContinuousClock.now)
        let opened = LockedTestValue(0)
        let sleeps = LockedTestValue<[Duration]>([])
        let pendingAnswer = LockedTestValue<CheckedContinuation<Void, Never>?>(nil)
        let pendingWait = LockedTestValue<CheckedContinuation<Void, Never>?>(nil)
        let fixture = makeFixture(
            mode: .centralized,
            revisionEvents: {
                opened.value += 1
                guard opened.value == 1 else { throw RevisionStreamRateLimitError(retryAfterSeconds: 10) }
                await withCheckedContinuation { pendingAnswer.value = $0 }
                throw RevisionStreamRateLimitError(retryAfterSeconds: 60)
            },
            now: { clock.value },
            sleep: { duration in
                sleeps.value.append(duration)
                guard sleeps.value.count == 2 else { throw CancellationError() }
                await withCheckedContinuation { pendingWait.value = $0 }
            }
        )
        func returnToForeground() {
            fixture.controller.setSceneActive(false, environment: environment())
            fixture.controller.setSceneActive(true, environment: environment())
            fixture.controller.startRevisionStream()
        }
        returnToForeground()
        await waitUntil { pendingAnswer.value != nil }
        returnToForeground()
        await waitUntil { sleeps.value.count == 1 }
        returnToForeground()
        await waitUntil { pendingWait.value != nil }
        pendingAnswer.value?.resume()
        for _ in 0..<50 { await Task.yield() }
        clock.value = clock.value.advanced(by: .seconds(10))
        pendingWait.value?.resume()

        await waitUntil { sleeps.value.count == 3 }
        #expect(sleeps.value == [.seconds(10), .seconds(10), .seconds(50)])
        #expect(opened.value == 2)
    }

    @Test @MainActor
    func lateEndOfAReplacedStreamKeepsSlowPolling() async {
        let opened = LockedTestValue(0)
        let pendingAnswer = LockedTestValue<CheckedContinuation<Void, Never>?>(nil)
        let liveStream = LockedTestValue<AsyncThrowingStream<Int64, Error>.Continuation?>(nil)
        let fixture = makeFixture(
            mode: .centralized,
            revisionEvents: {
                opened.value += 1
                if opened.value == 1 {
                    await withCheckedContinuation { pendingAnswer.value = $0 }
                    throw CancellationError()
                }
                return AsyncThrowingStream { continuation in
                    liveStream.value = continuation
                    continuation.yield(12)
                }
            }
        )
        fixture.controller.setSceneActive(true, environment: environment())
        fixture.controller.startRevisionStream()
        await waitUntil { pendingAnswer.value != nil }

        fixture.controller.setSceneActive(false, environment: environment())
        fixture.controller.setSceneActive(true, environment: environment())
        fixture.controller.startRevisionStream()
        await waitUntil { !fixture.operations.value.isEmpty }
        pendingAnswer.value?.resume()
        for _ in 0..<50 { await Task.yield() }

        fixture.controller.startRemotePolling()
        await waitUntil { !fixture.sleeps.value.isEmpty }
        #expect(fixture.sleeps.value == [.seconds(15)])
        #expect(opened.value == 2)
        liveStream.value?.finish()
    }

    @Test @MainActor
    func lateRateLimitOfAReplacedStreamDelaysTheNextReconnect() async {
        let limited = RevisionStreamRateLimitError(retryAfterSeconds: 30)
        let now = ContinuousClock.now
        let opened = LockedTestValue(0)
        let sleeps = LockedTestValue<[Duration]>([])
        let pendingAnswer = LockedTestValue<CheckedContinuation<Void, Never>?>(nil)
        let pendingReconnect = LockedTestValue<CheckedContinuation<Void, Never>?>(nil)
        let fixture = makeFixture(
            mode: .centralized,
            revisionEvents: {
                opened.value += 1
                guard opened.value == 1 else { return AsyncThrowingStream { $0.finish() } }
                await withCheckedContinuation { pendingAnswer.value = $0 }
                throw limited
            },
            now: { now },
            sleep: { duration in
                sleeps.value.append(duration)
                guard sleeps.value.count == 1 else { throw CancellationError() }
                await withCheckedContinuation { pendingReconnect.value = $0 }
            }
        )
        fixture.controller.setSceneActive(true, environment: environment())
        fixture.controller.startRevisionStream()
        await waitUntil { pendingAnswer.value != nil }

        fixture.controller.setSceneActive(false, environment: environment())
        fixture.controller.setSceneActive(true, environment: environment())
        fixture.controller.startRevisionStream()
        await waitUntil { pendingReconnect.value != nil }
        pendingAnswer.value?.resume()
        for _ in 0..<50 { await Task.yield() }
        pendingReconnect.value?.resume()

        await waitUntil { sleeps.value.count == 2 }
        #expect(sleeps.value == [.seconds(1), .seconds(30)])
        #expect(opened.value == 2)
    }

    @Test(arguments: [false, true]) @MainActor
    func sceneChangeKeepsTheServerRetryAfter(eventLogActive: Bool) async {
        let limited = RevisionStreamRateLimitError(retryAfterSeconds: 30)
        let clock = LockedTestValue(ContinuousClock.now)
        let opened = LockedTestValue(0)
        let fixture = makeFixture(
            mode: .centralized,
            revisionEvents: {
                opened.value += 1
                return AsyncThrowingStream { $0.finish(throwing: limited) }
            },
            eventLogHeadEvents: {
                opened.value += 1
                return AsyncThrowingStream { $0.finish(throwing: limited) }
            },
            now: { clock.value }
        )
        fixture.centralizedState.value.eventLogActive = eventLogActive
        fixture.controller.setSceneActive(true, environment: environment())
        fixture.controller.startRevisionStream()
        await waitUntil { fixture.sleeps.value == [.seconds(30)] }

        func returnToForeground() {
            fixture.controller.setSceneActive(false, environment: environment())
            fixture.controller.setSceneActive(true, environment: environment())
            fixture.controller.startRevisionStream()
        }
        clock.value = clock.value.advanced(by: .seconds(10))
        returnToForeground()
        await waitUntil { fixture.sleeps.value.count == 2 }
        #expect(fixture.sleeps.value == [.seconds(30), .seconds(20)])
        #expect(opened.value == 1)

        // Another account is not limited by this one.
        fixture.centralizedState.value = signedInState(sessionGeneration: 8, eventLogActive: eventLogActive)
        returnToForeground()
        await waitUntil { opened.value == 2 }
        #expect(opened.value == 2)

        // The elapsed cooldown lets the stream open at once.
        await waitUntil { fixture.sleeps.value.count == 3 }
        clock.value = clock.value.advanced(by: .seconds(30))
        returnToForeground()
        await waitUntil { opened.value == 3 }
        #expect(opened.value == 3)
    }

    @Test @MainActor
    func retryCoalescesAndUsesLatestHistoryResolutionState() async {
        let fixture = makeFixture(
            mode: .centralized,
            cancelsSleep: false,
            isHistoryResolutionBlocking: true
        )

        fixture.controller.scheduleRetry()
        fixture.controller.scheduleRetry()

        await waitUntil {
            fixture.operations.value.contains(.retry(sessionGeneration: 7, resolvesHistory: true))
        }
        #expect(fixture.sleeps.value == [.seconds(5)])
        #expect(fixture.operations.value == [.retry(sessionGeneration: 7, resolvesHistory: true)])
    }

    @Test @MainActor
    func activeRoomInviteRefreshUsesCurrentEndpointAndPreservesSecret() async throws {
        let fixture = makeFixture(mode: .iroh)
        let roomState = try makeActiveRoom(in: fixture.store, returnState: .fresh())
        let secret = try #require(fixture.store.activeRoomSecret)
        fixture.workspace.value = workspace(from: roomState)
        fixture.controller.setSceneActive(true, environment: environment(for: roomState))

        let transition = await fixture.controller.refreshInvite(
            environment: environment(for: roomState)
        )

        #expect(transition == .inviteRefreshed("encoded-invite"))
        #expect(fixture.store.activeRoomSecret == secret)
        #expect(await fixture.service.ticketRequestCount == 1)
    }

    @Test @MainActor
    func currentIrohModeIsIdempotentAndRestartsEndpoint() async throws {
        let fixture = makeFixture(mode: .iroh)
        let roomState = try makeActiveRoom(in: fixture.store, returnState: .fresh())
        fixture.workspace.value = workspace(from: roomState)
        fixture.controller.setSceneActive(true, environment: environment(for: roomState))

        let transition = await fixture.controller.changeMode(
            to: .iroh,
            environment: environment(for: roomState)
        )

        #expect(transition == .unchanged)
        await waitUntil { await fixture.service.startedContexts.count >= 1 }
        #expect(await fixture.service.startedContexts.last?.roomID == fixture.store.activeRoomID)
    }

    @Test @MainActor
    func inviteRefreshWithoutRoomIsNoOpAndTicketFailureIsReported() async throws {
        let fixture = makeFixture(mode: .iroh)
        #expect(await fixture.controller.refreshInvite(environment: environment()) == .unchanged)

        let roomState = try makeActiveRoom(in: fixture.store, returnState: .fresh())
        fixture.workspace.value = workspace(from: roomState)
        fixture.controller.setSceneActive(true, environment: environment(for: roomState))
        await fixture.service.setTicketError(.endpointUnavailable)

        let failed = await fixture.controller.refreshInvite(environment: environment(for: roomState))
        #expect(failed == .failed("The invite was not created. Try again."))
    }

    @Test @MainActor
    func leavingRoomReturnsLocalStateThenBecomesIdempotent() async throws {
        let local = PersistedTimerState.fresh()
        let fixture = makeFixture(mode: .iroh)
        let roomState = try makeActiveRoom(in: fixture.store, returnState: local)
        fixture.workspace.value = workspace(from: roomState)

        let left = await fixture.controller.leaveRoom(environment: environment(for: roomState))
        #expect(left == .roomLeft(local))
        #expect(fixture.store.activeRoomID == nil)
        #expect(await fixture.service.stopCount == 1)
        #expect(await fixture.controller.leaveRoom(environment: environment()) == .unchanged)
    }

    @Test @MainActor
    func completedRoomProjectionAdvancesDefaultPhaseAndPersistsDerivedSelection() throws {
        let fixture = makeFixture(mode: .iroh)
        var completed = PersistedTimerState.fresh()
        completed.canonicalTimer = TestFixtures.terminalTimer(status: .completed, elapsed: 60_000)
        completed.history = [TestFixtures.history(
            id: completed.canonicalTimer!.id,
            durationMs: 60_000,
            date: TestFixtures.anchor
        )]
        completed.settings.selectedPhase = .focus
        let projectedRoom = try makeActiveRoom(in: fixture.store, returnState: completed)
        let roomID = try #require(fixture.store.activeRoomID)

        let transition = fixture.controller.projectionTransition(for: .init(
            roomID: roomID,
            state: projectedRoom
        ))

        guard case .projectionApplied(let state, let error) = transition else {
            Issue.record("Expected projectionApplied, got \(transition)")
            return
        }
        #expect(error == nil)
        #expect(state.settings.selectedPhase == .shortBreak)
        #expect(fixture.store.activeRoomState?.settings.selectedPhase == .shortBreak)
        #expect(fixture.controller.projectionTransition(for: .init(
            roomID: "other-room",
            state: projectedRoom
        )) == .unchanged)
    }

    @Test @MainActor
    func projectionTransitionReportsCaptureFailureAndKeepsAdvancedPhase() throws {
        let failWrites = LockedTestValue(false)
        let url = temporaryURL()
        let store = IrohRoomStore(
            fileURL: url,
            secretStore: MemoryIrohRoomSecretStore(),
            durableStore: AtomicDurableFileStore(fileURL: url) {
                if failWrites.value { throw TestRoomServiceError.endpointUnavailable }
            }
        )
        var completed = PersistedTimerState.fresh()
        completed.canonicalTimer = TestFixtures.terminalTimer(status: .completed, elapsed: 60_000)
        completed.history = [TestFixtures.history(
            id: completed.canonicalTimer!.id,
            durationMs: 60_000,
            date: TestFixtures.anchor
        )]
        completed.settings.selectedPhase = .focus
        _ = try makeActiveRoom(in: store, returnState: completed)
        let fixture = makeFixture(mode: .iroh, store: store)
        failWrites.value = true

        let captured = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var current = captured.value
            current.append(error.localizedDescription)
            captured.value = current
        }
        defer { SentryCapture.resetForTesting() }

        let roomID = try #require(store.activeRoomID)
        let roomState = try #require(store.activeRoomState)
        let transition = fixture.controller.projectionTransition(for: .init(
            roomID: roomID,
            state: roomState
        ))

        guard case .projectionApplied(let state, let errorMessage) = transition else {
            Issue.record("Expected projectionApplied, got \(transition)")
            return
        }
        #expect(state.settings.selectedPhase == .shortBreak)
        #expect(errorMessage != nil)
        #expect(captured.value.count == 1)
        #expect(store.activeRoomState?.settings.selectedPhase == .focus)
    }

    @Test @MainActor
    func captureLocalStateReportsDurableWriteFailureAndKeepsStore() throws {
        let failWrites = LockedTestValue(false)
        let url = temporaryURL()
        let store = IrohRoomStore(
            fileURL: url,
            secretStore: MemoryIrohRoomSecretStore(),
            durableStore: AtomicDurableFileStore(fileURL: url) {
                if failWrites.value { throw TestRoomServiceError.endpointUnavailable }
            }
        )
        let roomState = try makeActiveRoom(in: store, returnState: .fresh())
        let fixture = makeFixture(mode: .iroh, store: store)
        let durableBefore = try #require(store.activeRoomState)
        failWrites.value = true

        let captured = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var current = captured.value
            current.append(error.localizedDescription)
            captured.value = current
        }
        defer { SentryCapture.resetForTesting() }

        var mutated = roomState
        mutated.settings.durationsMs.focus = 99 * 60_000
        let transition = fixture.controller.captureLocalState(mutated)

        guard case .captureFailed(let restored, let message) = transition else {
            Issue.record("Expected captureFailed, got \(transition)")
            return
        }
        #expect(restored == durableBefore)
        #expect(!message.isEmpty)
        #expect(captured.value.count == 1)
        #expect(store.activeRoomState == durableBefore)
    }

    @Test @MainActor
    func scheduleIrohStartupFailureLogsCapturesAndReportsUnavailable() async throws {
        let fixture = makeFixture(mode: .iroh)
        let roomState = try makeActiveRoom(in: fixture.store, returnState: .fresh())
        fixture.workspace.value = workspace(from: roomState)
        // iOS nil-guards scheduleIrohStartup while the scene is inactive
        // (activeContext), so activate first. Settle the activation's
        // successful start before arming the failure: its Task is unstaged,
        // and must complete before setStartError to keep the capture count exact.
        fixture.controller.setSceneActive(true, environment: environment(for: roomState))
        await waitUntil { await fixture.service.startCompletionCount == 1 }
        await fixture.service.setStartError(.endpointUnavailable)

        let captured = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var current = captured.value
            current.append(error.localizedDescription)
            captured.value = current
        }
        defer { SentryCapture.resetForTesting() }

        fixture.controller.scheduleIrohStartup(environment: environment(for: roomState))
        let expected = RoomReplicationEvent.statusChanged(
            .unavailable(TestRoomServiceError.endpointUnavailable.localizedDescription)
        )
        await waitUntil { fixture.events.value.contains(expected) }

        #expect(fixture.events.value.contains(expected))
        #expect(captured.value.count == 1)
    }

    @Test @MainActor
    func bootstrapRoomStateReportsCaptureFailureAndKeepsAdvancedPhase() throws {
        let failWrites = LockedTestValue(false)
        let url = temporaryURL()
        let store = IrohRoomStore(
            fileURL: url,
            secretStore: MemoryIrohRoomSecretStore(),
            durableStore: AtomicDurableFileStore(fileURL: url) {
                if failWrites.value { throw TestRoomServiceError.endpointUnavailable }
            }
        )
        var completed = PersistedTimerState.fresh()
        completed.canonicalTimer = TestFixtures.terminalTimer(status: .completed, elapsed: 60_000)
        completed.history = [TestFixtures.history(
            id: completed.canonicalTimer!.id,
            durationMs: 60_000,
            date: TestFixtures.anchor
        )]
        completed.settings.selectedPhase = .focus
        _ = try makeActiveRoom(in: store, returnState: completed)
        failWrites.value = true

        let captured = LockedTestValue<[String]>([])
        SentryCapture.setTestBackend { error in
            var current = captured.value
            current.append(error.localizedDescription)
            captured.value = current
        }
        defer { SentryCapture.resetForTesting() }

        let bootstrap = RoomReplicationController.bootstrapRoomState(
            mode: .iroh,
            localState: .fresh(),
            roomStore: store
        )

        #expect(bootstrap.mode == .iroh)
        #expect(bootstrap.state.settings.selectedPhase == .shortBreak)
        #expect(bootstrap.errorMessage != nil)
        #expect(captured.value.count == 1)
        #expect(store.activeRoomState?.settings.selectedPhase == .focus)
    }

    @Test func secureRandomBytesReturnsRequestedIndependentPayloads() {
        let first = RoomReplicationController.secureRandomBytes(count: 32)
        let second = RoomReplicationController.secureRandomBytes(count: 32)

        #expect(first.count == 32)
        #expect(second.count == 32)
        #expect(first != second)
    }

    private func signedInState(
        sessionGeneration: Int,
        eventLogActive: Bool
    ) -> RoomReplicationCentralizedState {
        RoomReplicationCentralizedState(
            sessionGeneration: sessionGeneration,
            isSignedIn: true,
            isWorkspaceMutationBlocked: false,
            isSessionVerified: true,
            localRevision: 0,
            isSyncing: false,
            isTimerActive: false,
            isHistoryResolutionBlocking: false,
            eventLogActive: eventLogActive
        )
    }

    @MainActor
    private func makeFixture(
        mode: ReplicationMode,
        revision: Int64 = 0,
        isSyncing: Bool = false,
        revisionStreamUnauthorized: Bool = false,
        cancelsSleep: Bool = true,
        isHistoryResolutionBlocking: Bool = false,
        revisionEvents: (@Sendable () async throws -> AsyncThrowingStream<Int64, Error>)? = nil,
        eventLogHeadEvents: (@Sendable () async throws -> AsyncThrowingStream<EventLogHeadHint, Error>)? = nil,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        sleep: (@Sendable (Duration) async throws -> Void)? = nil,
        store: IrohRoomStore? = nil
    ) -> ControllerFixture {
        let store = store ?? IrohRoomStore(
            fileURL: temporaryURL(),
            secretStore: MemoryIrohRoomSecretStore()
        )
        let service = RoomReplicationServiceSpy()
        let state = LockedTestValue(RoomReplicationCentralizedState(
            sessionGeneration: 7,
            isSignedIn: true,
            isWorkspaceMutationBlocked: false,
            isSessionVerified: true,
            localRevision: revision,
            isSyncing: isSyncing,
            isTimerActive: false,
            isHistoryResolutionBlocking: isHistoryResolutionBlocking
        ))
        let events = LockedTestValue<[RoomReplicationEvent]>([])
        let operations = LockedTestValue<[RoomReplicationOperation]>([])
        let randomBytes = LockedTestValue(Data(repeating: 3, count: 32))
        let sleeps = LockedTestValue<[Duration]>([])
        let revisionRequests = LockedTestValue(0)
        let workspace = LockedTestValue(self.workspace(from: .fresh()))
        let dependencies = RoomReplicationController.Dependencies(
            roomStore: store,
            retryDelay: .seconds(5),
            centralizedState: { state.value },
            workspaceSnapshot: { workspace.value },
            revisionEvents: {
                revisionRequests.value += 1
                if let revisionEvents { return try await revisionEvents() }
                return AsyncThrowingStream { continuation in
                    if revisionStreamUnauthorized {
                        continuation.finish(throwing: AppError.unauthorized)
                        return
                    }
                    continuation.yield(12)
                    continuation.finish()
                }
            },
            sleep: { duration in
                if let sleep { return try await sleep(duration) }
                sleeps.value.append(duration)
                if cancelsSleep { throw CancellationError() }
            },
            secureRandomBytes: { _ in randomBytes.value },
            encodeInvite: { _, _, _, _ in "encoded-invite" },
            makeService: { _ in service },
            eventLogHeadEvents: eventLogHeadEvents,
            now: now
        )
        let controller = RoomReplicationController(
            mode: mode,
            dependencies: dependencies,
            eventHandler: { event in events.value.append(event) },
            operationHandler: { operation in operations.value.append(operation) }
        )
        return ControllerFixture(
            controller: controller,
            store: store,
            service: service,
            centralizedState: state,
            workspace: workspace,
            events: events,
            operations: operations,
            randomBytes: randomBytes,
            sleeps: sleeps,
            revisionRequests: revisionRequests
        )
    }

    private func makeActiveRoom(
        in store: IrohRoomStore,
        returnState: PersistedTimerState
    ) throws -> PersistedTimerState {
        let secret = Data(repeating: 9, count: 32)
        return try store.createRoom(
            roomID: IrohProtocolV1.roomID(for: secret), roomSecret: secret, name: "Existing",
            returnState: returnState, seed: genesis(from: returnState)
        )
    }

    private func genesis(from state: PersistedTimerState) -> RoomLogSeed {
        RoomLogSeed(
            canonicalTimer: state.canonicalTimer,
            history: state.history,
            tasks: state.tasks,
            durationsMs: state.settings.durationsMs,
            autoStartBreaks: state.autoStartBreaks,
            selectedTaskId: state.selectedTaskID?.uuidString.lowercased()
        )
    }

    private func workspace(from state: PersistedTimerState) -> RoomReplicationWorkspaceSnapshot {
        RoomReplicationWorkspaceSnapshot(state: state, seed: genesis(from: state))
    }

    private func environment(for state: PersistedTimerState = .fresh()) -> RoomReplicationEnvironment {
        RoomReplicationEnvironment(displayName: nil)
    }

    private func durationOperation(minutes: Int64) -> DurationOperation {
        TestFixtures.durationOperation(
            id: "duration-controller-conflict",
            phase: .focus,
            durationMs: minutes * 60_000,
            wallMs: 1_000
        )
    }

    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("RoomReplicationController-\(UUID().uuidString)")
            .appendingPathComponent("rooms.json")
    }
}

private final class RevisionStreamCancellationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let lifecycle: LockedTestValue<[String]>
    private var terminationContinuation: CheckedContinuation<Void, Never>?
    private var terminationReleased = false

    init(lifecycle: LockedTestValue<[String]>) {
        self.lifecycle = lifecycle
    }

    func events() async throws -> AsyncThrowingStream<Int64, Error> {
        try await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let resumesImmediately = lock.withLock {
                    if terminationReleased { return true }
                    terminationContinuation = continuation
                    return false
                }
                if resumesImmediately { continuation.resume() }
            }
            lifecycle.value.append("revision terminated")
            throw CancellationError()
        } onCancel: {
            self.lifecycle.value.append("revision cancellation requested")
        }
    }

    func releaseTermination() {
        let continuation = lock.withLock {
            terminationReleased = true
            defer { terminationContinuation = nil }
            return terminationContinuation
        }
        continuation?.resume()
    }
}

@MainActor
private struct ControllerFixture {
    let controller: RoomReplicationController
    let store: IrohRoomStore
    let service: RoomReplicationServiceSpy
    let centralizedState: LockedTestValue<RoomReplicationCentralizedState>
    let workspace: LockedTestValue<RoomReplicationWorkspaceSnapshot>
    let events: LockedTestValue<[RoomReplicationEvent]>
    let operations: LockedTestValue<[RoomReplicationOperation]>
    let randomBytes: LockedTestValue<Data>
    let sleeps: LockedTestValue<[Duration]>
    let revisionRequests: LockedTestValue<Int>
}

private actor RoomReplicationServiceSpy: RoomReplicationServing {
    enum LifecycleEvent: Equatable, Sendable {
        case startEntered
        case startCompleted
        case stop
    }

    private(set) var startedContexts: [IrohServiceContext] = []
    private(set) var startCompletionCount = 0
    private(set) var lifecycleEvents: [LifecycleEvent] = []
    private(set) var stopCount = 0
    private(set) var syncCount = 0
    private(set) var ticketRequestCount = 0
    private(set) var joinCount = 0
    private var startHook: (@Sendable () -> Void)?
    private var suspendsStart = false
    private var startContinuation: CheckedContinuation<Void, Never>?
    private var startError: TestRoomServiceError?
    private var ticketError: TestRoomServiceError?

    func setStartHook(_ hook: @escaping @Sendable () -> Void) {
        startHook = hook
    }

    func setStartSuspended(_ suspended: Bool) { suspendsStart = suspended }

    func releaseStart() {
        suspendsStart = false
        startContinuation?.resume()
        startContinuation = nil
    }

    func setStartError(_ error: TestRoomServiceError?) { startError = error }
    func setTicketError(_ error: TestRoomServiceError?) { ticketError = error }

    func start(_ context: IrohServiceContext) async throws -> String {
        startedContexts.append(context)
        lifecycleEvents.append(.startEntered)
        startHook?()
        if suspendsStart {
            await withCheckedContinuation { startContinuation = $0 }
        }
        if let startError { throw startError }
        startCompletionCount += 1
        lifecycleEvents.append(.startCompleted)
        return "endpoint-ticket"
    }

    func stop() async {
        stopCount += 1
        lifecycleEvents.append(.stop)
    }

    func currentEndpointTicket() async throws -> String {
        ticketRequestCount += 1
        if let ticketError { throw ticketError }
        return "endpoint-ticket"
    }

    func syncNow() async { syncCount += 1 }
    func join(invite: IrohRoomInvite) async throws { joinCount += 1 }
}

private enum TestRoomServiceError: Error {
    case endpointUnavailable
}

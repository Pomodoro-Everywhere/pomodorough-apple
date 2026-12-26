import Foundation
import Testing
@testable import Pomodorough

@Suite("Sync attention")
struct SyncAttentionTests {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    @Test func healthySyncSaysNothing() {
        #expect(SyncAttention.current(.init(now: now)) == nil)
        let recent = now.addingTimeInterval(-60 * 60)
        #expect(SyncAttention.current(.init(oldestPendingChange: recent, now: now)) == nil)
    }

    @Test func highestPriorityCaseWins() {
        var signals = SyncAttention.Signals(
            signInExpired: true,
            needsAccountChoice: true,
            refusedChange: "Refused.",
            storageFailed: true,
            oldestPendingChange: now.addingTimeInterval(-3 * 24 * 60 * 60),
            now: now
        )
        #expect(SyncAttention.current(signals) == .signInExpired)
        signals.signInExpired = false
        #expect(SyncAttention.current(signals) == .accountChoice)
        signals.needsAccountChoice = false
        #expect(SyncAttention.current(signals) == .refusedChange("Refused."))
        signals.refusedChange = nil
        #expect(SyncAttention.current(signals) == .storageFailed)
        signals.storageFailed = false
        #expect(SyncAttention.current(signals) == .longWait)
    }

    @Test func waitingChangesNeedAttentionOnlyAfterADay() {
        let limit = SyncAttention.longWaitLimit
        #expect(limit == 24 * 60 * 60)
        let atLimit = now.addingTimeInterval(-limit)
        let pastLimit = now.addingTimeInterval(-limit - 1)
        #expect(SyncAttention.current(.init(oldestPendingChange: atLimit, now: now)) == nil)
        #expect(SyncAttention.current(.init(oldestPendingChange: pastLimit, now: now)) == .longWait)
    }

    @Test func oldestPendingChangeSpansEveryQueue() {
        var state = PersistedTimerState.fresh()
        #expect(state.oldestPendingChange == nil)
        state.pendingTaskOperations = [TaskOperation(
            id: "task-operation-old",
            taskId: UUID().uuidString.lowercased(),
            type: .delete,
            title: nil,
            occurredAt: Date(timeIntervalSince1970: 3),
            hlcWallMs: 3_000,
            hlcCounter: 0
        )]
        state.pendingDurationOperations = [TestFixtures.durationOperation(
            id: "duration-operation-new", phase: .focus, durationMs: 60_000, wallMs: 9_000
        )]
        #expect(state.oldestPendingChange == Date(timeIntervalSince1970: 3))
        state.pendingTaskOperations = []
        #expect(state.oldestPendingChange == state.pendingDurationOperations.first?.occurredAt)
    }

    @Test func onlyRefusedChangesAreDismissedInPlace() {
        #expect(SyncAttention.refusedChange("Refused.").message == "Refused.")
        #expect(SyncAttention.refusedChange("Refused.").actionTitle == "Dismiss")
        #expect(SyncAttention.signInExpired.actionTitle == "Sign in")
        #expect(SyncAttention.accountChoice.actionTitle == "Choose")
        for attention in [SyncAttention.storageFailed, .longWait] {
            #expect(attention.actionTitle == "Details")
            #expect(!attention.message.isEmpty)
        }
    }

    @Test func accountButtonCarriesABadgeOnlyForAttention() {
        #expect(PrimaryRouteToolbarLayout.accountSymbol(needsAttention: false) == "person.crop.circle")
        #expect(
            PrimaryRouteToolbarLayout.accountSymbol(needsAttention: true)
                == "person.crop.circle.badge.exclamationmark"
        )
    }

    @Test func openActionLabelNamesItsAction() {
        #expect(
            ConflictBanner.accessibilityLabel(message: "Your sign-in expired.", actionTitle: "Sign in")
                == "Sync needs attention. Your sign-in expired. Sign in"
        )
    }

    @Test @MainActor func healthyPreviewModelsSayNothing() {
        #expect(AppModel.preview(.signedIn).syncAttention == nil)
        #expect(AppModel.preview(.local).syncAttention == nil)
    }

    @Test @MainActor func signedOutLocalQueueNeverTriggersLongWaitBanner() throws {
        var state = TimerControlFixture.state(seededTimerStatus: nil)
        state.pendingDurationOperations = [TestFixtures.durationOperation(
            id: "old-local-op", phase: .focus, durationMs: 60_000, wallMs: 1_000
        )]
        let fixture = try TimerControlFixture(
            state: state,
            now: Date(timeIntervalSince1970: 10 * 24 * 60 * 60)
        )
        defer { fixture.cleanUp() }
        #expect(!fixture.model.isSignedIn)
        #expect(fixture.model.syncAttention == nil)
    }
}

import Foundation
import Testing
@testable import Pomodorough

struct TaskBoardPlanTests {
    @Test func migrationBatchesOnlyKnownTasksAndKeepsOfflineEdits() throws {
        let local = UUID()
        let account = Set((0..<257).map { _ in UUID() })
        var plan = TaskBoardPlan(legacyDone: account.union([local]))
        plan.bind(to: "account-a")
        let first = plan.batch(for: account)
        #expect(first.count == 256)
        #expect(first.allSatisfy { $0.updatedAtMs == 0 && $0.taskId != local && $0.done })
        try plan.apply(.init(completions: first), sent: first, live: account)
        let restored = try JSONDecoder().decode(TaskBoardPlan.self, from: JSONEncoder().encode(plan))
        #expect(restored == plan)
        #expect(restored.batch(for: account).count == 1)
        #expect(restored.pending[local]?.done == true)
        plan.bind(to: "account-b")
        #expect(plan.pending.isEmpty)
        #expect(plan.acceptedAtMs.isEmpty)
        #expect(plan.done.isEmpty)
    }

    @Test func reopenSurvivesAnInflightAckAndAClockBehindTheWinner() throws {
        let id = UUID()
        var plan = TaskBoardPlan()
        plan.setDone(true, id: id, at: 10)
        let sent = plan.batch(for: [id])
        plan.setDone(false, id: id, at: 9)
        try plan.apply(.init(completions: sent), sent: sent, live: [id])
        #expect(!plan.done.contains(id))
        #expect(plan.pending[id]?.done == false)
        #expect(plan.pending[id]?.updatedAtMs == 11)
        let remote = TaskCompletionEdit(taskId: id, done: true, updatedAtMs: 90)
        let reopened = plan.batch(for: [id])
        try plan.apply(.init(completions: [remote]), sent: reopened, live: [id])
        #expect(plan.done.contains(id))
        #expect(plan.pending.isEmpty)
        var restored = try JSONDecoder().decode(TaskBoardPlan.self, from: JSONEncoder().encode(plan))
        restored.setDone(false, id: id, at: 12)
        #expect(restored.pending[id]?.updatedAtMs == 91)
        let newer = restored.batch(for: [id])
        try restored.apply(.init(completions: newer), sent: newer, live: [id])
        #expect(restored.pending.isEmpty)
        #expect(!restored.done.contains(id))
    }

    @Test func malformedSnapshotsCannotRetirePendingEdits() throws {
        let id = UUID()
        var initial = TaskBoardPlan()
        initial.setDone(true, id: id, at: 10)
        initial.pending[id]?.editId = try #require(UUID(uuidString: "aaaaaaaa-0000-4000-8000-000000000000"))
        let sent = initial.batch(for: [id])
        let invalid = TaskCompletionEdit(taskId: id, done: false, updatedAtMs: -1)
        let stale = TaskCompletionEdit(taskId: id, done: false, updatedAtMs: 9)
        let reused = TaskCompletionEdit(taskId: id, done: false, editId: sent[0].editId, updatedAtMs: 10)
        let badMigration = TaskCompletionEdit(taskId: UUID(), done: false, updatedAtMs: 0)
        let earlierID = try #require(UUID(uuidString: "99999999-0000-4000-8000-000000000000"))
        let lostTie = TaskCompletionEdit(taskId: id, done: false, editId: earlierID, updatedAtMs: 10)
        for response in [[], sent + sent, [invalid], [stale], [lostTie], [reused], sent + [badMigration]] {
            var plan = initial
            #expect(throws: AppError.self) {
                try plan.apply(.init(completions: response), sent: sent, live: [id])
            }
            #expect(plan == initial)
        }
    }

    @Test func dailyPinsExpireAndDeletedTasksLoseTheirEstimates() throws {
        let id = UUID()
        var plan = TaskBoardPlan(legacyDone: [id])
        let calendar = Calendar(identifier: .gregorian)
        let today = TestFixtures.anchor
        let tomorrow = try #require(calendar.date(byAdding: .day, value: 1, to: today))
        plan.pinned[id] = today
        plan.estimates[id] = 2
        #expect(plan.isPinned(id, on: today, calendar: calendar))
        #expect(!plan.isPinned(id, on: tomorrow, calendar: calendar))
        plan.keepOnly([])
        #expect(plan == TaskBoardPlan())
    }
}

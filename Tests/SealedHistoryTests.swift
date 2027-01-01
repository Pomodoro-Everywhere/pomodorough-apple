import Foundation
import Testing
@testable import Pomodorough

private let focusMs: Int64 = 1_500_000
private let dayMs: Int64 = 86_400_000
private let startMs: Int64 = 1_736_499_600_000
private let slowDownloadMs: Int64 = 60_000
private let timerIDs = (1...5).map { "sealed-timer-\($0)" }

/// The whole history stays visible when the server seals old months into segments.
@MainActor
struct SealedHistoryTests {
    @Test func aSealedPageShowsTheSameHistoryAsAnUnsealedOne() async throws {
        let unsealedDevice = try SealedHistoryDevice()
        defer { unsealedDevice.cleanUp() }
        let device = try SealedHistoryDevice()
        defer { device.cleanUp() }
        let account = device.account

        let unsealed = await unsealedDevice.start(with: account.page(snapshot: account.unsealed))
        let sealed = await device.start(with: account.page())

        #expect(account.segments.count == 2)
        #expect(unsealed.sealedTestTimerIDs == timerIDs)
        #expect(sealed.history == unsealed.history)
        #expect(device.server.downloads == account.segments.keys.sorted())
        #expect(try device.storedMonths() == Set(account.segments.keys))

        let restarted = device.makeModel()
        #expect(restarted.sealedTestTimerIDs == timerIDs)
        await restarted.restore()
        #expect(restarted.history == unsealed.history)
        #expect(device.server.downloads.count == 2)
    }

    @Test func anEditKeepsTheMonthsAndARenameReachesThem() async throws {
        let device = try SealedHistoryDevice()
        defer { device.cleanUp() }
        let model = await device.start(with: device.account.page())

        #expect(await model.addTask("Another task"))
        #expect(model.sealedTestTimerIDs == timerIDs)

        let id = try #require(UUID(uuidString: device.account.taskID))
        #expect(await model.renameTask(id: id, title: "New name"))
        #expect(model.sealedTestTaskIDs == [try device.account.canonicalTaskID("New name")])
        #expect(model.sealedTestTimerIDs == timerIDs)
    }

    /// Every action writes the state, so the state must not grow with the sealed months.
    @Test func theStateLeavesOutTheSealedRows() async throws {
        let device = try SealedHistoryDevice()
        defer { device.cleanUp() }
        let model = await device.start(with: device.account.page())
        #expect(try device.savedState().history.map(\.timerId) == Array(timerIDs.suffix(2)))

        #expect(await model.addTask("Another task"))

        let saved = try device.savedState()
        #expect(saved.history.map(\.timerId) == Array(timerIDs.suffix(2)))
        #expect(saved.sealedMonthIDs.map(Set.init) == Set(device.account.segments.keys))
        #expect(model.sealedTestTimerIDs == timerIDs)
    }

    /// Older versions wrote the sealed rows into the state.
    @Test func aStateOfAnOlderVersionShowsEveryRowOnce() async throws {
        let device = try SealedHistoryDevice()
        defer { device.cleanUp() }
        let history = await device.start(with: device.account.page()).history
        var old = try device.savedState()
        old.history = history
        old.sealedMonthIDs = nil
        try device.save(old)

        let model = device.makeModel()
        #expect(model.history == history)
        #expect(await model.addTask("Another task"))

        #expect(model.history == history)
        #expect(try device.savedState().history.map(\.timerId) == Array(timerIDs.suffix(2)))
    }

    @Test func markingATaskDoneKeepsTheMonths() async throws {
        let device = try SealedHistoryDevice()
        defer { device.cleanUp() }
        let model = await device.start(with: device.account.page())
        let id = try #require(UUID(uuidString: device.account.taskID))

        model.toggleTaskBoardDone(id)

        #expect(model.taskBoardDone.contains(id))
        #expect(device.makeModel().sealedTestTimerIDs == timerIDs)
    }

    @Test func aRenameCompactedIntoTheSnapshotReachesTheSealedMonths() async throws {
        let device = try SealedHistoryDevice()
        defer { device.cleanUp() }
        let account = device.account
        let model = await device.start(with: account.page())
        let newID = try account.canonicalTaskID("New name")
        let seq = account.headSeq + 1
        let rename = account.event(seq, atMs: account.nowMs, [
            "type": "task.rename", "taskId": account.taskID, "newTaskId": newID, "title": "New name"
        ])
        let compacted = try account.compact([rename], upToSeq: seq, snapshot: account.snapshot)
        let renamed = try #require(compacted["snapshot"] as? [String: Any])
        #expect(renamed["historySegments"] as? NSDictionary == account.snapshot["historySegments"] as? NSDictionary)

        await device.sync(model, account.page(snapshot: renamed).merging(["baseSeq": seq, "headSeq": seq]) { $1 })

        #expect(model.sealedTestTaskIDs == [newID])
        #expect(device.server.downloads.count == 2)
    }

    @Test func aLateActionOnASealedSessionUsesTheStoredMonths() async throws {
        let device = try SealedHistoryDevice()
        defer { device.cleanUp() }
        let account = device.account
        let model = await device.start(with: account.page())
        let seq = account.headSeq + 1
        let late = account.lateCancel(timerIDs[0], atMs: startMs + 2_000)

        await device.sync(model, account.emptyPage().merging(["headSeq": seq, "events": [late]]) { $1 })

        #expect(model.sealedTestTimerIDs == timerIDs)
        #expect(model.history.first { $0.timerId == timerIDs[0] }?.elapsedMs == 1_000)
        #expect(device.makeModel().history == model.history)
    }

    @Test func aPageWithoutEveryMonthChangesNothing() async throws {
        let device = try SealedHistoryDevice()
        defer { device.cleanUp() }
        let lost = try #require(device.account.segments.keys.max())
        device.server.segments[lost] = nil

        let model = await device.start(with: device.account.page())

        #expect(model.errorMessage == nil)
        #expect(model.isOffline)
        #expect(model.history.isEmpty)
        try await device.syncFromTheStart(model)
    }

    /// An account reset between the page and the download removes the months.
    @Test func aMonthRemovedByAnAccountResetIsNotATerminalFailure() async throws {
        let device = try SealedHistoryDevice()
        defer { device.cleanUp() }
        device.server.segments = [:]
        let model = await device.start(with: device.account.page())
        #expect(model.errorMessage == nil)
        #expect(model.isOffline)

        await device.sync(model, device.account.resetPage())
        await device.sync(model, device.account.resetPage().merging(["reset": false]) { $1 })

        #expect(!model.isOffline)
        #expect(device.server.requests.last?["expectedLogEpoch"] as? Int64 == 2)
    }

    @Test func aTamperedMonthIsRefused() async throws {
        let account = try SealedAccount()
        let changed = try #require(account.segments.keys.min())
        var segments = account.segments
        segments[changed] = try account.tampered(changed)
        try await refusesMonths(segments, refused: changed)
    }

    @Test func swappedMonthsAreRefused() async throws {
        let account = try SealedAccount()
        let ids = account.segments.keys.sorted()
        try await refusesMonths(
            [ids[0]: account.segments[ids[1]]!, ids[1]: account.segments[ids[0]]!], refused: ids[0]
        )
    }

    private func refusesMonths(_ segments: [String: Data], refused: String) async throws {
        let device = try SealedHistoryDevice()
        defer { device.cleanUp() }
        device.server.segments = segments

        let model = await device.start(with: device.account.page())

        #expect(model.errorMessage != nil)
        #expect(model.history.isEmpty)
        #expect(try !device.storedMonths().contains(refused))
        try await device.syncFromTheStart(model)
    }

    @Test func aLostMonthShowsRecentHistoryAndComesBackWithTheNextSync() async throws {
        let device = try SealedHistoryDevice()
        defer { device.cleanUp() }
        _ = await device.start(with: device.account.page())
        let lost = try #require(device.account.segments.keys.min())
        try device.months.remove(lost)
        device.server.downloads = []

        let model = device.makeModel()
        #expect(await model.addTask("Another task"))
        #expect(model.sealedTestTimerIDs == Array(timerIDs.suffix(2)))

        await model.restore()
        await device.sync(model, device.account.emptyPage())
        #expect(device.server.downloads == [lost])
        #expect(model.sealedTestTimerIDs == timerIDs)
    }

    @Test func aMonthThatCannotBeReadCountsAsLost() async throws {
        let device = try SealedHistoryDevice()
        defer { device.cleanUp() }
        _ = await device.start(with: device.account.page())
        let lost = try #require(device.account.segments.keys.min())
        try device.setPermissions(0o000, onMonth: lost)
        device.server.downloads = []

        let model = device.makeModel()
        #expect(await model.addTask("Another task"))
        #expect(model.sealedTestTimerIDs == Array(timerIDs.suffix(2)))

        await model.restore()
        await device.syncWithoutPage(model)
        #expect(device.server.downloads == [lost])
        #expect(model.sealedTestTimerIDs == timerIDs)
    }

    @Test func aMonthLostAfterTheStartComesBack() async throws {
        let device = try SealedHistoryDevice()
        defer { device.cleanUp() }
        let account = device.account
        let model = await device.start(with: account.page())
        let lost = try #require(account.segments.keys.min())
        try device.months.remove(lost)
        device.server.downloads = []
        let seq = account.headSeq + 1
        let rename = account.event(seq, atMs: account.nowMs, [
            "type": "task.rename", "taskId": account.taskID,
            "newTaskId": try account.canonicalTaskID("New name"), "title": "New name"
        ])

        await device.sync(model, account.emptyPage().merging(["headSeq": seq, "events": [rename]]) { $1 })
        #expect(model.sealedTestTimerIDs == Array(timerIDs.suffix(2)))
        await device.sync(model, account.emptyPage().merging(["headSeq": seq, "baseSeq": seq]) { $1 })

        #expect(device.server.downloads == [lost])
        #expect(model.sealedTestTimerIDs == timerIDs)
    }

    @Test func aResetLogDropsTheMonthsOfTheOldOne() async throws {
        let device = try SealedHistoryDevice()
        defer { device.cleanUp() }
        let model = await device.start(with: device.account.page())
        device.server.downloads = []

        await device.sync(model, device.account.resetPage())

        #expect(device.server.downloads.isEmpty)
        #expect(try device.storedMonths().isEmpty)
        #expect(model.history.isEmpty)
    }

    @Test func aResetLogNeedsNoMonthOfTheOldOne() async throws {
        let device = try SealedHistoryDevice()
        defer { device.cleanUp() }
        _ = await device.start(with: device.account.page())
        try device.months.remove(try #require(device.account.segments.keys.min()))
        device.server.segments = [:]
        device.server.downloads = []
        let model = device.makeModel()
        await model.restore()

        await device.sync(model, device.account.resetPage())

        #expect(device.server.downloads.isEmpty)
        #expect(!model.isOffline)
        #expect(model.history.isEmpty)
    }

    @Test func healingKeepsTheMonthsOfTheConfirmedSnapshot() async throws {
        let device = try SealedHistoryDevice()
        defer { device.cleanUp() }
        let account = device.account
        let model = await device.start(with: account.page())
        device.server.downloads = []
        device.server.refusesMorePages = true

        await device.sync(model, try account.divergentPage(account.snapshot))
        await device.syncWithoutPage(model)

        #expect(device.server.requests.last?["afterSeq"] as? Int64 == 0)
        #expect(try device.storedMonths() == Set(account.segments.keys))
        #expect(model.sealedTestTimerIDs == timerIDs)

        await device.sync(model, account.firstHealingPage())
        #expect(device.server.downloads.isEmpty)
    }

    @Test func healingKeepsTheMonthsOfTheStagedSnapshot() async throws {
        let device = try SealedHistoryDevice()
        defer { device.cleanUp() }
        let account = device.account
        let model = await device.start(with: account.page(snapshot: account.unsealed))
        #expect(try device.storedMonths().isEmpty)
        device.server.refusesMorePages = true

        await device.sync(model, try account.divergentPage(account.unsealed))
        await device.sync(model, account.firstHealingPage())
        await device.syncWithoutPage(model)

        #expect(device.server.requests.last?["afterSeq"] as? Int64 == account.headSeq + 1)
        #expect(try device.storedMonths() == Set(account.segments.keys))
        #expect(model.sealedTestTimerIDs == timerIDs)

        try device.months.remove(try #require(account.segments.keys.min()))
        let restarted = device.makeModel()
        device.server.pages.append(account.secondHealingPage())
        await restarted.restore()
        await device.waitForPages(restarted)
        #expect(try device.storedMonths() == Set(account.segments.keys))
        #expect(restarted.sealedTestTimerIDs == timerIDs)
        let healed = try #require(try device.savedState().eventLogState)
        #expect(healed.lastSeq == account.headSeq + 2)
        #expect(healed.healingStagingJSON == nil)
    }

    @Test func aSlowMonthDownloadDoesNotMoveTheTrustedClock() async throws {
        let device = try SealedHistoryDevice()
        defer { device.cleanUp() }
        device.server.downloadMs = slowDownloadMs

        let model = await device.start(with: device.account.page())

        #expect(model.sealedTestTimerIDs == timerIDs)
        #expect(device.server.nowMs == device.account.nowMs + 2 * slowDownloadMs)
        #expect(try device.savedState().trustedClockState.offsetMs == 0)
    }

    @Test func signingOutRemovesTheMonths() async throws {
        let device = try SealedHistoryDevice()
        defer { device.cleanUp() }
        let model = await device.start(with: device.account.page())
        #expect(try !device.storedMonths().isEmpty)

        model.signOut()
        await waitUntil { !model.isWorking }

        #expect(model.user == nil)
        #expect(try device.storedMonths().isEmpty)
    }

    @Test func deletingTheAccountRemovesTheMonths() async throws {
        let device = try SealedHistoryDevice()
        defer { device.cleanUp() }
        let model = await device.start(with: device.account.page())

        await model.deleteAccount(confirmation: "DELETE")

        #expect(model.user == nil)
        #expect(!model.hasPendingAccountDeletionRecovery)
        #expect(try device.storedMonths().isEmpty)
    }

    @Test func monthsThatCannotBeRemovedKeepTheAccountDeletionPending() async throws {
        let device = try SealedHistoryDevice()
        defer { device.cleanUp() }
        let model = await device.start(with: device.account.page())
        try device.setPermissions(0o500)

        await model.deleteAccount(confirmation: "DELETE")
        #expect(model.hasPendingAccountDeletionRecovery)
        #expect(model.errorMessage != nil)

        try device.setPermissions(0o700)
        await model.retryAccountDeletionRecovery()
        #expect(!model.hasPendingAccountDeletionRecovery)
        #expect(try device.storedMonths().isEmpty)
    }

    @Test func sealedRowsAreProjectedAgainOnlyForARename() throws {
        let account = try SealedAccount()
        let sealedHistory = SealedHistory(store: HistorySegmentStore(besides: nil))
        defer { try? sealedHistory.removeAll() }
        let refs = try SealedHistory.refs(in: account.snapshot)
        try sealedHistory.insert(account.segments, refs: refs, coreCall: account.coreCall)
        var projections = 0
        let coreCall: EventLogSyncEngine.CoreCall = { operation, input in
            projections += operation == "eventLog.projectSegments.v1" ? 1 : 0
            return try account.coreCall(operation, input)
        }
        let seq = account.headSeq + 1
        let newID = try account.canonicalTaskID("New name")
        let added = account.event(seq, atMs: account.nowMs, [
            "type": "task.upsert", "taskId": newID, "title": "New name"
        ])
        let rename = account.event(seq, atMs: account.nowMs, [
            "type": "task.rename", "taskId": account.taskID, "newTaskId": newID, "title": "New name"
        ])

        for events in [[], [added]] {
            #expect(try account.sealedTaskIDs(in: sealedHistory, events, coreCall) == [account.taskID])
        }
        #expect(projections == 1)
        for _ in 1...2 {
            #expect(try account.sealedTaskIDs(in: sealedHistory, [rename], coreCall) == [newID])
        }
        #expect(projections == 2)
    }

    /// Core gives the recent rows in this order, and the sealed rows follow them.
    @Test func sealedRowsThatEndedTogetherAreOrderedByTimer() throws {
        let account = try SealedAccount()
        let sealedHistory = SealedHistory(store: HistorySegmentStore(besides: nil))
        defer { try? sealedHistory.removeAll() }
        let refs = try SealedHistory.refs(in: account.snapshot)
        try sealedHistory.insert(account.segments, refs: refs, coreCall: account.coreCall)
        var log = PersistedEventLogState.initial(ownerID: nil, deviceID: "device", cutoverRevision: 0)
        log.snapshotJSON = try SealedAccount.text(account.snapshot)

        let rows = try sealedHistory.rows(Array(account.segments.keys), log: log) { operation, input in
            let output = try account.coreCall(operation, input)
            guard operation == "eventLog.projectSegments.v1" else { return output }
            var projection = try #require(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
            let row = try #require((projection["history"] as? [[String: Any]])?.first)
            projection["history"] = ["c", "a", "b"].map { row.merging(["id": $0, "timerId": $0]) { $1 } }
            return try SealedAccount.text(projection)
        }

        #expect(rows?.map(\.timerId) == ["a", "b", "c"])
    }

    @Test func aLateActionOpensOnlyTheMonthsFromItsSessionOn() throws {
        let account = try SealedAccount()
        let late = account.lateCancel(timerIDs[2], atMs: startMs + 31 * dayMs + 2_000)
        let reduction = try SealedReduction(account)
        defer { reduction.cleanUp() }

        let history = try reduction.history(account.snapshot, [late])

        #expect(try history == reduction.history(account.unsealed, [late]))
        #expect(history.filter { $0.elapsedMs == 1_000 }.map(\.timerId) == [timerIDs[2]])
        #expect(reduction.months("eventLog.reduce.v1") == [[], ["2025-02"], []])
        #expect(reduction.months("eventLog.projectSegments.v1") == [["2025-01"]])
    }

    /// The February session started before the last January session ended.
    @Test func aLateActionOpensAnOlderMonthThatItsSessionReaches() throws {
        let monthEnd = 21 * dayMs + 14 * 3_600_000
        let account = try SealedAccount(sessionOffsets: [0, monthEnd + 2_400_000, monthEnd + 3_000_000, 300 * dayMs])
        let late = account.lateCancel(timerIDs[2], atMs: startMs + monthEnd + 3_002_000)
        let reduction = try SealedReduction(account)
        defer { reduction.cleanUp() }

        let history = try reduction.history(account.snapshot, [late])

        #expect(reduction.months("eventLog.reduce.v1") == [[], ["2025-02"], ["2025-01", "2025-02"]])
        #expect(reduction.months("eventLog.projectSegments.v1").isEmpty)
        #expect(try history == reduction.history(account.unsealed, [late]))
        #expect(history.contains { $0.timerId == timerIDs[2] && $0.elapsedMs == 1_000 })
    }

    @Test func aLateActionWaitsWhileItsMonthsDoNotFitInOneRequest() throws {
        let account = try SealedAccount()
        let late = account.lateCancel(timerIDs[0], atMs: startMs + 2_000)
        let reduction = try SealedReduction(account, refusesSegments: true)
        defer { reduction.cleanUp() }

        #expect(try reduction.history(account.snapshot, [late]) == reduction.history(account.unsealed, []))
        let outcomes = try #require(reduction.reduce(account.snapshot, [late])["outcomes"] as? [String: [String: Any]])
        #expect(outcomes[late["id"] as? String ?? ""]?["reason"] as? String == "requires archived history")
    }

    @Test func aCoreThatAsksForTheSameMonthsAgainIsRefused() throws {
        let account = try SealedAccount()
        let late = account.lateCancel(timerIDs[0], atMs: startMs + 2_000)
        let reduction = try SealedReduction(account, ignoresSegments: true)
        defer { reduction.cleanUp() }

        #expect(throws: AppError.invalidResponse) { try reduction.reduce(account.snapshot, [late]) }
        #expect(reduction.months("eventLog.reduce.v1").count == 2)
    }

    @Test func monthsThatDoNotFitInOneProjectionAreProjectedInParts() throws {
        let account = try SealedAccount()
        let reduction = try SealedReduction(account, maxProjectedBytes: 1)
        defer { reduction.cleanUp() }

        #expect(try reduction.history(account.snapshot, []) == reduction.history(account.unsealed, []))
        #expect(reduction.months("eventLog.projectSegments.v1") == [["2025-01"], ["2025-02"]])
    }

    @Test func sealedRowsFollowEveryRenameOfTheirTask() throws {
        let account = try SealedAccount()
        let newID = try account.canonicalTaskID("New name")
        let newestID = try account.canonicalTaskID("Newest name")

        #expect(try sealedTaskIDs(after: [
            account.nextEvent(1, [
                "type": "task.rename", "taskId": account.taskID, "newTaskId": newID, "title": "New name"
            ]),
            account.nextEvent(2, [
                "type": "task.rename", "taskId": newID, "newTaskId": newestID, "title": "Newest name"
            ])
        ], in: account) == [newID, newestID])
    }

    @Test func sealedRowsOfAnEditMadeAfterTheRenameFollowTheOldTask() throws {
        let newID = try SealedAccount().canonicalTaskID("New name")
        let account = try SealedAccount(renamedTaskID: newID)

        #expect(try sealedTaskIDs(after: [
            account.nextEvent(1, ["type": "task.upsert", "taskId": account.taskID, "title": "Archived work"]),
            account.nextEvent(2, ["type": "task.delete", "taskId": account.taskID])
        ], in: account) == [account.taskID, newID])
    }

    /// The late focus opens February and uses the old name again, so the January row has it too.
    @Test func sealedRowsFollowALateFocusThatOpensAnotherMonth() throws {
        let account = try SealedAccount(renamedTaskID: SealedAccount().canonicalTaskID("New name"))
        let late = account.lateFocus("late-focus", atMs: startMs + 30 * dayMs)
        let reduction = try SealedReduction(account)
        defer { reduction.cleanUp() }

        let history = try reduction.history(account.snapshot, [late])

        #expect(try history == reduction.history(account.unsealed, [late]))
        #expect(history.last?.taskId == account.taskID)
        #expect(reduction.months("eventLog.projectSegments.v1") == [["2025-01"]])
    }

    /// The task of the oldest sealed row after each event, first while the events are pending and
    /// then once they are in the snapshot. Every step has the rows that an unsealed account has.
    private func sealedTaskIDs(after events: [[String: Any]], in account: SealedAccount) throws -> [String] {
        let reduction = try SealedReduction(account)
        defer { reduction.cleanUp() }
        let steps = (1...events.count).map { Array(events.prefix($0)) }
        let pending = try steps.map { step in
            let history = try reduction.history(account.snapshot, step)
            #expect(try history == reduction.history(account.unsealed, step), "pending \(step.count)")
            return try #require(history.last?.taskId)
        }
        let compacted = try steps.map { step in
            let histories = try [account.snapshot, account.unsealed].map { snapshot in
                let seq = account.headSeq + Int64(step.count)
                let compacted = try account.compact(step, upToSeq: seq, snapshot: snapshot)
                return try reduction.history(try #require(compacted["snapshot"] as? [String: Any]), [])
            }
            #expect(histories[0] == histories[1], "compacted \(step.count)")
            return try #require(histories[0].last?.taskId)
        }
        #expect(pending == compacted)
        return pending
    }

    /// An action between the request and the page can find that a stored month is gone.
    @Test func aMonthLostDuringTheRequestAsksForTheNextPage() throws {
        let account = try SealedAccount()
        let months = HistorySegmentStore(besides: nil)
        let sealedHistory = SealedHistory(store: months)
        defer { try? sealedHistory.removeAll() }
        let refs = try SealedHistory.refs(in: account.snapshot)
        try sealedHistory.insert(account.segments, refs: refs, coreCall: account.coreCall)
        let lost = try #require(account.segments.keys.min())
        #expect(try sealedHistory.missing(from: refs).isEmpty)
        try months.remove(lost)
        #expect(try account.sealedTaskIDs(in: sealedHistory, [], account.coreCall) == nil)

        #expect(throws: AppError.server("Sealed history is incomplete.")) {
            try sealedHistory.insert([:], refs: refs, coreCall: account.coreCall)
        }
        #expect(try sealedHistory.missing(from: refs) == [lost])
    }

    @Test(arguments: ["../2025-01:0123456789abcdef", "2025-01:0123456789ABCDEF", "2025-01_0123456789abcdef", ""])
    nonisolated func theStoreRefusesAnotherFileName(_ id: String) throws {
        let store = HistorySegmentStore(besides: nil)
        #expect(throws: AppError.invalidResponse) { try store.insert(id, body: Data("{}".utf8)) }
        #expect(throws: AppError.invalidResponse) { try store.body(id) }
        #expect(throws: AppError.invalidResponse) { try store.remove(id) }
        #expect(throws: AppError.invalidResponse) {
            try SealedHistory.refs(in: ["historySegments": [id: ["segmentId": id]]])
        }
    }
}

private extension AppModel {
    var sealedTestTimerIDs: [String] { history.map(\.timerId).sorted() }
    var sealedTestTaskIDs: Set<String> { Set(history.compactMap { $0.taskId?.lowercased() }) }
}

/// A signed-in device whose state lives on disk, and the server it syncs with.
@MainActor
private final class SealedHistoryDevice {
    let account: SealedAccount
    let server: SealedHistoryServer
    private let id = "SealedHistory-\(UUID().uuidString)"
    private let directory: URL
    private let defaults: UserDefaults
    private let tokens = RecordingTokenStore(tokens: TokenPair(
        accessToken: "sealed-access", accessTokenExpiresAt: .distantFuture,
        refreshToken: "sealed-refresh", refreshTokenExpiresAt: .distantFuture
    ))

    private var stateURL: URL { directory.appendingPathComponent("workspace.json") }
    var months: HistorySegmentStore { HistorySegmentStore(besides: stateURL) }

    init() throws {
        account = try SealedAccount()
        server = SealedHistoryServer(segments: account.segments, nowMs: account.nowMs)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(id, isDirectory: true)
        defaults = try #require(UserDefaults(suiteName: id))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try EventLogRuntimeTests.seedActiveEventLog(in: defaults)
        let seed = try #require(defaults.data(forKey: PersistedStateLoader.storageKey))
        try AtomicDurableFileStore(fileURL: stateURL).write(seed)
    }

    func makeModel() -> AppModel {
        let server = server
        return AppModel(
            api: APIClient(
                session: EventLogV2URLProtocol.session(for: id, handler: server.respond),
                keychain: tokens, wallNow: { server.now }, uptime: { server.uptime }
            ),
            defaults: defaults,
            accountDeletionJournal: AccountDeletionJournal(
                fileURL: directory.appendingPathComponent("account-deletion.json")
            ),
            durableLocalStore: AtomicDurableFileStore(fileURL: stateURL),
            roomStore: TestFixtures.emptyIrohRoomStore(in: directory),
            endpointKeyStore: PreviewEndpointKeyStore(),
            alarmScheduler: RecordingAlarmScheduler(),
            googleIdentityProvider: RecordingGoogleIdentityProvider(),
            retryDelay: .seconds(3_600),
            now: { server.now }, uptime: { server.uptime }
        )
    }

    func start(with page: [String: Any]) async -> AppModel {
        let model = makeModel()
        server.pages.append(page)
        await model.restore()
        await waitForPages(model)
        return model
    }

    func sync(_ model: AppModel, _ page: [String: Any]) async {
        await waitUntil { !model.isSyncing }
        server.pages.append(page)
        await model.sync(force: true)
        await waitForPages(model)
    }

    func syncWithoutPage(_ model: AppModel) async {
        await waitUntil { !model.isSyncing }
        await model.sync(force: true)
        await waitUntil { !model.isSyncing }
    }

    func waitForPages(_ model: AppModel) async {
        let server = server
        await waitUntil { server.pages.isEmpty && !model.isSyncing }
    }

    func syncFromTheStart(_ model: AppModel) async throws {
        server.segments = account.segments
        server.requests = []
        await sync(model, account.page())
        #expect(server.requests.first?["afterSeq"] as? Int64 == 0)
        #expect(model.sealedTestTimerIDs == timerIDs)
    }

    func storedMonths() throws -> Set<String> { try months.segmentIDs() }

    /// Changes the folder of the months, or the file of one month.
    func setPermissions(_ permissions: Int, onMonth id: String? = nil) throws {
        var url = stateURL.deletingPathExtension().appendingPathExtension("history-segments")
        if let id { url.appendPathComponent(id.replacingOccurrences(of: ":", with: "_") + ".json") }
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
    }

    func savedState() throws -> PersistedTimerState {
        try JSONDecoder.api.decode(PersistedTimerState.self, from: Data(contentsOf: stateURL))
    }

    func save(_ state: PersistedTimerState) throws {
        try AtomicDurableFileStore(fileURL: stateURL).write(JSONEncoder.api.encode(state))
    }

    func cleanUp() {
        defaults.removePersistentDomain(forName: id)
        try? FileManager.default.removeItem(at: directory)
    }
}

/// Sends the scripted pages once. After them it accepts every push, as an idle account does.
private final class SealedHistoryServer: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private let startedMs: Int64
    private var state: State

    private struct State {
        var segments: [String: Data]
        var nowMs: Int64
        var pages: [[String: Any]] = []
        var requests: [[String: Any]] = []
        var downloads: [String] = []
        var refusesMorePages = false
        var downloadMs: Int64 = 0
    }

    init(segments: [String: Data], nowMs: Int64) {
        startedMs = nowMs
        state = State(segments: segments, nowMs: nowMs)
    }

    var segments: [String: Data] { get { read(\.segments) } set { write(\.segments, newValue) } }
    var pages: [[String: Any]] { get { read(\.pages) } set { write(\.pages, newValue) } }
    var requests: [[String: Any]] { get { read(\.requests) } set { write(\.requests, newValue) } }
    var downloads: [String] { get { read(\.downloads) } set { write(\.downloads, newValue) } }
    var refusesMorePages: Bool { get { read(\.refusesMorePages) } set { write(\.refusesMorePages, newValue) } }
    var downloadMs: Int64 { get { read(\.downloadMs) } set { write(\.downloadMs, newValue) } }
    var nowMs: Int64 { read(\.nowMs) }
    var now: Date { Date(timeIntervalSince1970: TimeInterval(nowMs) / 1_000) }
    var uptime: TimeInterval { 100 + TimeInterval(nowMs - startedMs) / 1_000 }

    private func read<Value>(_ path: KeyPath<State, Value>) -> Value { lock.withLock { state[keyPath: path] } }
    private func write<Value>(_ path: WritableKeyPath<State, Value>, _ value: Value) {
        lock.withLock { state[keyPath: path] = value }
    }

    func respond(to request: URLRequest) throws -> (Int, Data) {
        let path = request.url?.path ?? ""
        switch path {
        case "/api/v1/me":
            return (200, try JSONSerialization.data(withJSONObject: [
                "user": try JSONSerialization.jsonObject(with: JSONEncoder.api.encode(TestFixtures.user)),
                "csrfToken": "csrf"
            ]))
        case "/api/v1/auth/logout", "/api/v1/account":
            return (204, Data())
        case "/api/v2/sync":
            let body = EventLogV2URLProtocol.bodyData(from: request)
            return try lock.withLock { try page(for: body) }
        default:
            let prefix = "/api/v2/sync/segments/"
            guard path.hasPrefix(prefix) else { return (404, Data(#"{"error":"not found"}"#.utf8)) }
            return lock.withLock { segment(String(path.dropFirst(prefix.count))) }
        }
    }

    private func segment(_ id: String) -> (Int, Data) {
        state.nowMs += state.downloadMs
        guard let body = state.segments[id] else {
            return (404, Data(#"{"error":"history segment not found"}"#.utf8))
        }
        state.downloads.append(id)
        return (200, body)
    }

    private func page(for body: Data) throws -> (Int, Data) {
        let request = try JSONSerialization.jsonObject(with: body) as? [String: Any] ?? [:]
        state.requests.append(request)
        if !state.pages.isEmpty {
            return (200, try JSONSerialization.data(withJSONObject: state.pages.removeFirst()))
        }
        if state.refusesMorePages { throw URLError(.networkConnectionLost) }
        let afterSeq = (request["afterSeq"] as? NSNumber)?.int64Value ?? 0
        let accepted = (request["push"] as? [[String: Any]] ?? []).enumerated().map { index, event in
            event.merging(["seq": afterSeq + Int64(index) + 1]) { $1 }
        }
        return (200, try JSONSerialization.data(withJSONObject: [
            "serverTimeMs": state.nowMs, "logEpoch": request["expectedLogEpoch"] ?? 1,
            "headSeq": afterSeq + Int64(accepted.count), "baseSeq": afterSeq, "hasMore": false, "reset": false,
            "acks": accepted.map { ["id": $0["id"]!, "status": "accepted", "seq": $0["seq"]!] },
            "events": accepted
        ] as [String: Any]))
    }
}

/// Reductions of an account whose months are stored, with the months that Core got in each call.
@MainActor
private final class SealedReduction {
    private let account: SealedAccount
    private let sealedHistory: SealedHistory
    private let refusesSegments: Bool
    private let ignoresSegments: Bool
    private var calls: [(operation: String, months: [String])] = []

    init(
        _ account: SealedAccount, refusesSegments: Bool = false, ignoresSegments: Bool = false,
        maxProjectedBytes: Int = 4 * 1024 * 1024
    ) throws {
        self.account = account
        self.refusesSegments = refusesSegments
        self.ignoresSegments = ignoresSegments
        sealedHistory = SealedHistory(store: HistorySegmentStore(besides: nil), maxProjectedBytes: maxProjectedBytes)
        try sealedHistory.insert(
            account.segments, refs: SealedHistory.refs(in: account.snapshot), coreCall: account.coreCall
        )
    }

    func cleanUp() { try? sealedHistory.removeAll() }

    func months(_ operation: String) -> [[String]] { calls.filter { $0.operation == operation }.map(\.months) }

    func reduce(_ snapshot: [String: Any], _ events: [[String: Any]]) throws -> [String: Any] {
        let input = try SealedAccount.text([
            "snapshot": snapshot, "events": events, "nowMs": account.nowMs + 60_000
        ])
        let output = try sealedHistory.completing(call)("eventLog.reduce.v1", input)
        return try #require(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
    }

    /// Every row, newest first, as the app shows them.
    func history(_ snapshot: [String: Any], _ events: [[String: Any]]) throws -> [HistoryItem] {
        let reduced = try reduce(snapshot, events)
        let recent = try JSONDecoder.apiResponse([HistoryItem].self, from: JSONSerialization.data(
            withJSONObject: try #require(reduced["history"] as? [Any])
        ))
        let sealedIDs = (reduced["historySegments"] as? [[String: Any]] ?? []).compactMap { $0["segmentId"] as? String }
        guard !sealedIDs.isEmpty else { return recent.reversed() }
        var log = PersistedEventLogState.initial(ownerID: nil, deviceID: "device", cutoverRevision: 0)
        log.snapshotJSON = try SealedAccount.text(snapshot)
        log.pendingEventsJSON = try SealedAccount.text(
            Dictionary(uniqueKeysWithValues: events.map { ($0["id"] as? String ?? "", $0) })
        )
        return recent.reversed() + (try #require(try sealedHistory.rows(sealedIDs, log: log, coreCall: call)))
    }

    private func call(_ operation: String, _ input: String) throws -> String {
        var request = try #require(JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any])
        let segments = request["segments"] as? [[String: Any]] ?? []
        calls.append((operation, segments.compactMap { $0["month"] as? String }))
        guard operation == "eventLog.reduce.v1", !segments.isEmpty else { return try account.coreCall(operation, input) }
        if refusesSegments { throw SharedCoreError.inputTooLarge(input.utf8.count) }
        if ignoresSegments { request["segments"] = nil }
        return try account.coreCall(operation, SealedAccount.text(request))
    }
}

/// Sessions in two sealed months and two recent sessions, before and after sealing.
@MainActor
private final class SealedAccount {
    let taskID: String
    let headSeq: Int64
    let nowMs: Int64
    let snapshot: [String: Any]
    let unsealed: [String: Any]
    let segments: [String: Data]
    let coreCall: EventLogSyncEngine.CoreCall
    private let peerEventCount: Int64

    /// With `renamedTaskID`, another device renamed the task before this one recorded its sessions.
    init(
        sessionOffsets: [Int64] = [0, 1, 31, 300, 301].map { $0 * dayMs }, renamedTaskID: String? = nil
    ) throws {
        let coreCall = EventLogRuntime.makeCoreCall(try SharedCore.bundled())
        self.coreCall = coreCall
        taskID = try Self.canonicalTaskID("Archived work", coreCall)
        var events = Self.events(taskID, sessionOffsets)
        nowMs = (events.last?["atMs"] as? Int64 ?? 0) + 1_000
        peerEventCount = Int64(events.count)
        if let renamedTaskID {
            events.append(Self.lateEvent(peerEventCount + 1, atMs: startMs + 500, [
                "type": "task.rename", "taskId": taskID, "newTaskId": renamedTaskID, "title": "New name"
            ]))
        }
        headSeq = Int64(events.count)
        let sealed = try Self.compact(
            events, upToSeq: headSeq, sealBeforeMs: startMs + 200 * dayMs, coreCall
        )
        snapshot = try #require(sealed["snapshot"] as? [String: Any])
        unsealed = try #require(
            try Self.compact(events, upToSeq: headSeq, coreCall)["snapshot"] as? [String: Any]
        )
        segments = try (sealed["emittedSegments"] as? [[String: Any]] ?? []).reduce(into: [:]) { segments, emitted in
            let id = try #require(emitted["segmentId"] as? String)
            segments[id] = try JSONSerialization.data(withJSONObject: try #require(emitted["segment"]))
        }
    }

    func canonicalTaskID(_ title: String) throws -> String { try Self.canonicalTaskID(title, coreCall) }

    /// The tasks of the sealed rows while `events` wait on top of the snapshot.
    func sealedTaskIDs(
        in sealedHistory: SealedHistory, _ events: [[String: Any]], _ coreCall: EventLogSyncEngine.CoreCall
    ) throws -> Set<String>? {
        var log = PersistedEventLogState.initial(ownerID: nil, deviceID: "device", cutoverRevision: 0)
        log.snapshotJSON = try Self.text(snapshot)
        log.pendingEventsJSON = try Self.text(
            Dictionary(uniqueKeysWithValues: events.map { ($0["id"] as? String ?? "", $0) })
        )
        let rows = try sealedHistory.rows(Array(segments.keys), log: log, coreCall: coreCall)
        return rows.map { Set($0.compactMap(\.taskId)) }
    }

    func compact(
        _ events: [[String: Any]], upToSeq: Int64, snapshot: [String: Any]
    ) throws -> [String: Any] {
        try Self.compact(events, upToSeq: upToSeq, snapshot: snapshot, coreCall)
    }

    func event(_ seq: Int64, atMs: Int64, _ action: [String: Any]) -> [String: Any] {
        Self.event(seq, atMs: atMs, action)
    }

    /// An event that follows everything in the account.
    func nextEvent(_ offset: Int64, _ action: [String: Any]) -> [String: Any] {
        event(headSeq + offset, atMs: nowMs + offset, action)
            .merging(["originSeq": peerEventCount + offset]) { $1 }
    }

    func lateCancel(_ timerID: String, atMs: Int64) -> [String: Any] {
        Self.lateEvent(headSeq + 1, atMs: atMs, [
            "type": "timer.cancel", "timerId": timerID, "observedElapsedMs": 1_000
        ])
    }

    func lateFocus(_ timerID: String, atMs: Int64) -> [String: Any] {
        Self.lateEvent(headSeq + 1, atMs: atMs, [
            "type": "task.startFocus", "timerId": timerID, "taskId": taskID, "title": "Archived work",
            "plannedDurationMs": focusMs
        ]).merging(["originSeq": 2]) { $1 }
    }

    func page(snapshot: [String: Any]? = nil) -> [String: Any] {
        emptyPage().merging(["snapshot": snapshot ?? self.snapshot]) { $1 }
    }

    func emptyPage() -> [String: Any] {
        [
            "serverTimeMs": nowMs, "logEpoch": 1, "headSeq": headSeq, "baseSeq": headSeq,
            "hasMore": false, "reset": false, "acks": [Any](), "events": [Any]()
        ]
    }

    func resetPage() -> [String: Any] {
        emptyPage().merging(["logEpoch": 2, "baseSeq": 0, "headSeq": 0, "reset": true]) { $1 }
    }

    func divergentPage(_ snapshot: [String: Any]) throws -> [String: Any] {
        let reduced = try Self.call("eventLog.reduce.v1", [
            "snapshot": snapshot, "events": [Any](), "nowMs": nowMs, "includeFingerprint": true
        ], coreCall)
        let fingerprint = try #require(reduced["fingerprint"] as? String)
        let scheme = try #require(fingerprint.split(separator: ":").first)
        return emptyPage().merging(["fingerprint": "\(scheme):\(String(repeating: "0", count: 64))"]) { $1 }
    }

    /// The snapshot and one of the two events after it.
    func firstHealingPage() -> [String: Any] {
        page().merging(["hasMore": true, "headSeq": headSeq + 2, "events": [upsert(headSeq + 1)]]) { $1 }
    }

    func secondHealingPage() -> [String: Any] {
        emptyPage().merging([
            "baseSeq": headSeq + 1, "headSeq": headSeq + 2, "events": [upsert(headSeq + 2)]
        ]) { $1 }
    }

    func tampered(_ id: String) throws -> Data {
        let segment = try JSONSerialization.jsonObject(
            with: try #require(segments[id]), options: .mutableContainers
        ) as? NSMutableDictionary
        let changed = try #require(segment)
        let session = changed.value(forKeyPath: "evidence.sessions.\(timerIDs[0])") as? NSMutableDictionary
        try #require(session)["elapsedAtAnchorMs"] = 1
        return try JSONSerialization.data(withJSONObject: changed)
    }

    private func upsert(_ seq: Int64) -> [String: Any] {
        event(seq, atMs: nowMs, ["type": "task.upsert", "taskId": taskID, "title": "Archived work"])
    }

    private static func events(_ taskID: String, _ sessionOffsets: [Int64]) -> [[String: Any]] {
        var actions: [(atMs: Int64, action: [String: Any])] = [
            (startMs, ["type": "task.upsert", "taskId": taskID, "title": "Archived work"])
        ]
        for (timerID, offset) in zip(timerIDs, sessionOffsets) {
            let startedMs = startMs + offset + 1_000
            actions.append((startedMs, [
                "type": "timer.start", "timerId": timerID, "phase": "focus",
                "plannedDurationMs": focusMs, "taskId": taskID
            ]))
            actions.append((startedMs + focusMs, ["type": "timer.finish", "timerId": timerID]))
        }
        return actions.sorted { $0.atMs < $1.atMs }.enumerated().map { index, action in
            event(Int64(index) + 1, atMs: action.atMs, action.action)
        }
    }

    private static func lateEvent(_ seq: Int64, atMs: Int64, _ action: [String: Any]) -> [String: Any] {
        event(seq, atMs: atMs, action).merging(["deviceId": "late-peer", "originSeq": 1]) { $1 }
    }

    private static func event(_ seq: Int64, atMs: Int64, _ action: [String: Any]) -> [String: Any] {
        [
            "id": "sealed-event-\(seq)", "seq": seq, "deviceId": "peer", "originSeq": seq,
            "atMs": atMs, "hlcCounter": 0, "action": action
        ]
    }

    private static func canonicalTaskID(
        _ title: String, _ coreCall: EventLogSyncEngine.CoreCall
    ) throws -> String {
        try #require(try call("task.identity.v1", ["title": title], coreCall)["id"] as? String)
    }

    private static func compact(
        _ events: [[String: Any]], upToSeq: Int64, snapshot: [String: Any]? = nil, sealBeforeMs: Int64? = nil,
        _ coreCall: EventLogSyncEngine.CoreCall
    ) throws -> [String: Any] {
        var input: [String: Any] = [
            "events": events, "nowMs": (events.compactMap { $0["atMs"] as? Int64 }.max() ?? 0) + 1_000, "compactedUpToSeq": upToSeq
        ]
        input["snapshot"] = snapshot
        input["sealHistoryBeforeMs"] = sealBeforeMs
        return try call("eventLog.compact.v1", input, coreCall)
    }

    private static func call(
        _ operation: String, _ input: [String: Any], _ coreCall: EventLogSyncEngine.CoreCall
    ) throws -> [String: Any] {
        let output = try JSONSerialization.jsonObject(with: Data(try coreCall(operation, text(input)).utf8))
        return try #require(output as? [String: Any])
    }

    static func text(_ object: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }
}

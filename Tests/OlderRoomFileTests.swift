import Foundation
import Testing
@testable import Pomodorough

/// Files that versions before the event log saved for a room.
struct OlderRoomFileTests {
    private static let start = Date(timeIntervalSince1970: 1_780_000_000)

    @Test(arguments: [("genesis", true), ("task", false)])
    func onlyARoomThatWasJoinedStartsFromItsSavedState(firstRecord domain: String, isJoined: Bool) throws {
        let room = try LogRoom("device-room-a001", hasLog: false)
        defer { room.remove() }

        let decoded = try JSONDecoder.api.decode(
            IrohRoomWorkspace.self, from: olderFile(of: room.store.openRoom(room.roomID), firstRecord: domain)
        )

        #expect(decoded.startsFromSavedState == isJoined)
        #expect(decoded.hasSharedState == isJoined)
        // Another change to the file saves the room without its old records.
        let rewritten = try JSONEncoder.api.encode(decoded)
        #expect(try fields(rewritten)["records"] == nil)
        #expect(try JSONDecoder.api.decode(IrohRoomWorkspace.self, from: rewritten).startsFromSavedState == isJoined)
    }

    /// The state of an older room does not hold its day plans. Its records do.
    @Test func dayPlansInTheRecordsReachTheLog() throws {
        let room = try LogRoom("device-room-a001", hasLog: false)
        defer { room.remove() }
        let write = try #require(FocusTask(title: "Write")), read = try #require(FocusTask(title: "Read"))
        try room.store.changeRoom(room.roomID) { room in
            room.roomState.tasks = [write, read]
            return .durable
        }
        let decoded = try JSONDecoder.api.decode(IrohRoomWorkspace.self, from: olderFile(
            of: room.store.openRoom(room.roomID), firstRecord: "genesis", plans: [
                plan(of: write, estimate: 4, updatedAtMs: 2_000), plan(of: write, estimate: 2, updatedAtMs: 1_000),
                plan(of: read, day: "2026-05-29", rank: 7, updatedAtMs: 1_000)
            ]
        ))
        // The room can be saved without its old records before it is opened.
        var opened = try JSONDecoder.api.decode(IrohRoomWorkspace.self, from: JSONEncoder.api.encode(decoded))
        let newerEdit = TaskPlan(
            taskId: read.id.uuidString.lowercased(), day: nil, rank: 0, estimate: 5,
            editId: UUID().uuidString.lowercased(), updatedAtMs: 3_000
        )

        #expect(try shownPlans(of: &opened, room: room) == [write.id: "4", read.id: "2026-05-29 7"])
        #expect(opened.savedPlans.isEmpty)
        var openedWithEdit = decoded
        #expect(try shownPlans(of: &openedWithEdit, room: room, edits: [newerEdit])
            == [write.id: "4", read.id: "5"])
    }

    /// Version 0.65 kept the state of the open room as the workspace to
    /// return to from a room created inside it.
    @Test(arguments: [false, true])
    func roomsCreatedInsideAnotherOneReturnToTheWorkspaceOfThisDevice(onTheLog: Bool) throws {
        let rooms = try NestedRooms(onTheLog: onTheLog)
        defer { rooms.remove() }
        #expect(try rooms.store.activeReturnState?.tasks.map(\.title) == ["Shared"])

        let reopened = rooms.reopened()

        #expect(reopened.activeReturnState == rooms.own)
        #expect(try reopened.openRoom(rooms.roomIDs[2]).roomState.tasks.map(\.title) == ["Shared"])
    }

    /// The log names the other room, so the order of the two does not matter.
    @Test func roomCreatedAfterTheClockMovedBackReturnsToTheWorkspaceOfThisDevice() throws {
        let rooms = try NestedRooms(onTheLog: true, clockStep: -1)
        defer { rooms.remove() }

        #expect(rooms.reopened().activeReturnState == rooms.own)
    }

    /// The workspace of this device can have the board of a room it was in.
    /// Until the whole log of the account has arrived, it is not active.
    @Test(arguments: [nil, false, true])
    func laterWorkspaceOfThisDeviceWithTheBoardOfARoomStays(accountLogIsActive: Bool?) throws {
        let rooms = try NestedRooms(onTheLog: false)
        defer { rooms.remove() }
        if let accountLogIsActive {
            try rooms.store.changeRoom(rooms.roomIDs[2]) { room in
                var log = PersistedEventLogState.initial(
                    ownerID: "account", deviceID: "device", cutoverRevision: 0
                )
                log.active = accountLogIsActive
                room.returnState.eventLogState = log
                return .durable
            }
        }
        let later = try #require(rooms.store.activeReturnState)
        var earlier = accountLogIsActive == nil ? later : rooms.own
        earlier.settings.selectedPhase = .longBreak
        for roomID in rooms.roomIDs.prefix(2) {
            try rooms.store.changeRoom(roomID) { room in
                room.returnState = earlier
                return .durable
            }
        }

        #expect(rooms.reopened().activeReturnState == later)
    }

    /// Only a workspace that is the one of the other room is replaced.
    @Test(arguments: OtherWorkspace.allCases)
    fileprivate func aWorkspaceThatIsNotTheOneOfAnotherRoomStays(_ other: OtherWorkspace) throws {
        let rooms = try NestedRooms(onTheLog: other.isNextToARoomOnTheLog)
        defer { rooms.remove() }
        if other == .isEmptyLikeTheRoom {
            try rooms.store.changeRoom(rooms.roomIDs[1]) { room in
                room.roomState.tasks = []
                return .durable
            }
        }
        try rooms.store.changeRoom(rooms.roomIDs[2]) { room in
            switch other {
            case .hasAnotherTask: room.returnState.tasks.append(try #require(FocusTask(title: "Mine too")))
            case .hasAnotherFocus: room.returnState.history = [NestedRooms.focus]
            case .hasAnotherTimer: room.returnState.canonicalTimer = NestedRooms.timer
            case .hasAChangeToSend: room.returnState.pendingTaskOperations = rooms.own.pendingTaskOperations
            case .wasSynchronized: room.returnState.revision = 3
            case .isEmptyLikeTheRoom: room.returnState.tasks = []
            case .isOnTheLogOfTheAccount: room.returnState.eventLogState?.ownerID = "account"
            case .hasNoLog: room.returnState.eventLogState = nil
            case .isSignedOut: room.returnState.cachedUser = nil
            }
            return .durable
        }
        let saved = try #require(rooms.store.activeReturnState)

        #expect(rooms.reopened().activeReturnState == saved)
    }

    @Test func roomOnTheLogIsNotMarked() throws {
        let room = try LogRoom("device-room-a001")
        defer { room.remove() }
        let saved = try JSONEncoder.api.encode(room.store.openRoom(room.roomID))
        #expect(try fields(saved)["startsFromSavedState"] == nil)
        #expect(try JSONDecoder.api.decode(IrohRoomWorkspace.self, from: saved).hasSharedState)
    }

    @Test func proofOfMigratedTasksKeepsItsOperations() throws {
        let taskID = UUID().uuidString.lowercased(), selectionID = UUID()
        let operation = TaskOperation(
            id: "legacy-operation-1", taskId: taskID, type: .upsert, title: "Write",
            occurredAt: Self.start, hlcWallMs: 1_780_000_000_000, hlcCounter: 1
        )
        let selection: [String: Any] = [
            "id": selectionID.uuidString.lowercased(), "taskId": taskID,
            "occurredAt": "2026-05-28T20:26:40Z", "hlcWallMs": 1_780_000_000_000, "hlcCounter": 2
        ]
        let saved: [String: Any] = [
            "roomID": "room", "source": Data("{}".utf8).base64EncodedString(), "deviceID": "device-room-a001",
            "records": [
                ["domain": "task", "deviceId": "device-room-a001",
                 "operation": try fields(JSONEncoder.api.encode(operation))],
                ["domain": "selectedTask", "deviceId": "device-room-a001", "operation": selection]
            ]
        ]

        let proof = try JSONDecoder.api.decode(
            IrohLegacyTaskMigration.self, from: JSONSerialization.data(withJSONObject: saved)
        )

        #expect(proof.taskOperations == [operation])
        #expect(proof.selectionOperations == [SelectedTaskOperation(
            id: selectionID, deviceId: "device-room-a001", taskId: taskID,
            occurredAt: Self.start, hlcWallMs: 1_780_000_000_000, hlcCounter: 2
        )])
        #expect(proof.operationIDs == ["legacy-operation-1", selectionID.uuidString.lowercased()])
        #expect(try JSONDecoder.api.decode(
            IrohLegacyTaskMigration.self, from: JSONEncoder.api.encode(proof)
        ) == proof)
    }

    private func olderFile(
        of room: IrohRoomWorkspace, firstRecord domain: String, plans: [[String: Any]] = []
    ) throws -> Data {
        var saved = try fields(JSONEncoder.api.encode(room))
        saved["startsFromSavedState"] = nil
        saved["records"] = ([(domain, ["schemaVersion": 1])] + plans.map { ("taskPlan", $0) }).map { record in
            [
                "record": ["domain": record.0, "deviceId": "device-room-b001", "operation": record.1],
                "digest": "digest", "canonicalData": Data("{}".utf8).base64EncodedString()
            ] as [String: Any]
        }
        return try JSONSerialization.data(withJSONObject: saved)
    }

    private func plan(
        of task: FocusTask, day: String? = nil, rank: Int64? = nil, estimate: Int? = nil, updatedAtMs: Int64
    ) -> [String: Any] {
        var plan: [String: Any] = [
            "id": UUID().uuidString.lowercased(), "taskId": task.id.uuidString.lowercased(), "updatedAtMs": updatedAtMs
        ]
        plan["day"] = day
        plan["rank"] = rank
        plan["estimate"] = estimate
        return plan
    }

    /// The day and rank, or the estimate, of each plan that the log of the room shows.
    private func shownPlans(
        of workspace: inout IrohRoomWorkspace, room: LogRoom, edits: [TaskPlan] = []
    ) throws -> [UUID: String] {
        try workspace.startLog(plans: edits, core: room.core, now: Self.start)
        let shown = try #require(try EventLogRuntime.reduceBoardProjection(
            state: workspace.roomState, coreCall: EventLogRuntime.makeCoreCall(room.core), nowMs: 1_780_000_100_000
        ))
        return try Dictionary(uniqueKeysWithValues: #require(shown.taskPlans).map { plan in
            (try #require(UUID(uuidString: plan.taskId)),
             plan.day.map { "\($0) \(plan.rank)" } ?? plan.estimate.map(String.init) ?? "")
        })
    }

    private func fields(_ data: Data) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

private enum OtherWorkspace: CaseIterable {
    case hasAnotherTask, hasAnotherFocus, hasAnotherTimer, hasAChangeToSend, wasSynchronized, isEmptyLikeTheRoom
    case isSignedOut, isOnTheLogOfTheAccount, hasNoLog

    var isNextToARoomOnTheLog: Bool { self == .isOnTheLogOfTheAccount || self == .hasNoLog }
}

/// Three rooms, each created by version 0.65 inside the one before it. Their
/// boards are the same. The last one is open.
private struct NestedRooms {
    static let focus = HistoryItem(
        id: "focus", timerId: "focus", commandId: nil, taskId: nil, phase: .focus, status: "completed",
        plannedDurationMs: 60_000, completedAt: Date(timeIntervalSince1970: 1_780_000_000),
        endedAt: Date(timeIntervalSince1970: 1_780_000_000)
    )
    static let timer = CanonicalTimer(
        id: "timer", taskId: nil, phase: .focus, status: .paused, plannedDurationMs: 60_000, elapsedAtAnchorMs: 0,
        anchorAt: Date(timeIntervalSince1970: 1_780_000_000), lastIntent: nil
    )
    let fileURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("nested-rooms-\(UUID().uuidString)").appendingPathComponent("rooms.json")
    let secrets = MemoryIrohRoomSecretStore()
    let store: IrohRoomStore
    let own: PersistedTimerState
    private(set) var roomIDs: [String] = []

    /// `onTheLog` is how a version between 0.65 and the repair left the rooms.
    init(onTheLog: Bool, clockStep: TimeInterval = 1) throws {
        store = IrohRoomStore(fileURL: fileURL, secretStore: secrets)
        let start = Date(timeIntervalSince1970: 1_780_000_000)
        let user = User(id: UUID().uuidString, email: "a@example.com", name: "A", avatarUrl: "")
        var own = PersistedTimerState.fresh()
        own.cachedUser = user
        own.tasks = [try #require(FocusTask(title: "Mine"))]
        own.pendingTaskOperations = [TaskOperation(
            id: UUID().uuidString.lowercased(), taskId: own.tasks[0].id.uuidString.lowercased(), type: .upsert,
            title: "Mine", occurredAt: start, hlcWallMs: 1_780_000_000_000, hlcCounter: 1
        )]
        self.own = own
        let seed = RoomLogSeed(
            canonicalTimer: nil, history: [], tasks: [try #require(FocusTask(title: "Shared"))],
            durationsMs: .defaults, autoStartBreaks: false
        )
        var held = own
        for number in 0..<3 {
            let secret = Data(repeating: UInt8(number), count: 32)
            let roomID = try IrohProtocolV1.roomID(for: secret)
            _ = try store.createRoom(
                roomID: roomID, roomSecret: secret, name: "Room \(number)", returnState: held, seed: seed,
                now: start.addingTimeInterval(Double(number) * clockStep)
            )
            if !onTheLog { try store.dropRoomLog(roomID) }
            held = try store.openRoom(roomID).roomState
            held.cachedUser = user
            roomIDs.append(roomID)
        }
    }

    /// The store after the app starts again.
    func reopened() -> IrohRoomStore { IrohRoomStore(fileURL: fileURL, secretStore: secrets) }
    func remove() { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
}

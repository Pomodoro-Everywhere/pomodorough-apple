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

    private func olderFile(of room: IrohRoomWorkspace, firstRecord domain: String) throws -> Data {
        var saved = try fields(JSONEncoder.api.encode(room))
        saved["startsFromSavedState"] = nil
        saved["records"] = [[
            "record": ["domain": domain, "deviceId": "device-room-b001", "operation": ["schemaVersion": 1]],
            "digest": "digest", "canonicalData": Data("{}".utf8).base64EncodedString()
        ]]
        return try JSONSerialization.data(withJSONObject: saved)
    }

    private func fields(_ data: Data) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

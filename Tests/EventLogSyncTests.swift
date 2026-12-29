import Foundation
import XCTest
@testable import Pomodorough

final class EventLogSyncTests: XCTestCase {
    func testDeliveryEvidenceSurvivesMissingAckSequencesAndResetPages() {
        let peer = EventLogSyncEngine(deviceID: "apple", coreCall: coreCall)
        let action: [String: Any] = ["type": "pref.autoStart", "enabled": true]
        var event = peer.recordLocalAction(action, wallNowMs: 1_766_728_800_000, eventID: "local")
        _ = peer.applySyncResponse(["acks": [["id": "local", "status": "accepted"]]])
        XCTAssertEqual(peer.pendingEventCount, 1)
        event["seq"] = 1
        _ = peer.applySyncResponse(["events": [event]])
        XCTAssertEqual(peer.pendingEventCount, 0)
        _ = peer.applySyncResponse(["reset": true, "hasMore": true, "headSeq": 2])
        let next = peer.recordLocalAction(action, wallNowMs: 1_766_728_800_001, eventID: "next")
        XCTAssertEqual(next["originSeq"] as? Int64, 2)
        _ = peer.applySyncResponse(["snapshot": ["vectorClock": ["apple": 2]], "baseSeq": 2])
        XCTAssertEqual(peer.pendingEventCount, 0)
    }

    func testPushLimitPreservesOverflow() {
        let peer = EventLogSyncEngine(deviceID: "apple", coreCall: coreCall)
        for index in 1...501 {
            peer.recordLocalAction(["type": "pref.autoStart", "enabled": true],
                                   wallNowMs: 1_766_728_800_000, eventID: String(index))
        }
        let push = peer.buildSyncRequest()["push"] as? [[String: Any]]
        XCTAssertEqual(push?.count, 500)
        XCTAssertEqual(push?.last?["id"] as? String, "500")
        XCTAssertEqual(peer.pendingEventCount, 501)
        let outcome = peer.applySyncResponse([
            "reset": true, "logEpoch": 2, "hasMore": true, "headSeq": 2,
            "acks": (1...500).map { ["id": String($0), "status": "rejected"] },
        ])
        XCTAssertEqual(Set(outcome.rejectedIDs), Set((1...501).map(String.init)))
        XCTAssertEqual(outcome.displaced.count, 501)
        XCTAssertEqual(peer.pendingEventCount, 0)
        _ = peer.applySyncResponse(["logEpoch": 2, "hasMore": false])
        let first = peer.recordLocalAction(["type": "pref.autoStart", "enabled": true], wallNowMs: 1_766_728_802_000)
        XCTAssertEqual(first["originSeq"] as? Int64, 1)
        let restored = peer.applySyncResponse([
            "reset": true, "logEpoch": 1, "hasMore": true, "headSeq": 2, "originHead": 2,
        ])
        XCTAssertEqual(restored.displaced.count, 1)
        let next = peer.recordLocalAction(["type": "pref.autoStart", "enabled": true], wallNowMs: 1_766_728_803_000)
        XCTAssertEqual(next["originSeq"] as? Int64, 3)
    }

    func testAcknowledgementBeforeDeltaKeepsPendingAction() {
        let peer = EventLogSyncEngine(deviceID: "apple", coreCall: coreCall)
        var event = peer.recordLocalAction(["type": "pref.autoStart", "enabled": true],
                                           wallNowMs: 1_766_728_800_000, eventID: "local")
        _ = peer.applySyncResponse([
            "acks": [["id": "local", "status": "accepted", "seq": 2]],
            "hasMore": true, "headSeq": 2, "events": [["id": "remote", "seq": 1]],
        ])
        XCTAssertEqual(peer.pendingEventCount, 1)
        event["seq"] = 2
        _ = peer.applySyncResponse([
            "acks": [["id": "local", "status": "duplicate", "seq": 2]], "events": [event],
        ])
        XCTAssertEqual(peer.pendingEventCount, 0)
    }

    func testPeerRequestsMissingOriginAfterReceivingNewerEvent() throws {
        let sender = EventLogSyncEngine(deviceID: "origin", coreCall: coreCall)
        let receiver = EventLogSyncEngine(deviceID: "other", coreCall: coreCall)
        let now: Int64 = 1_766_728_800_000
        let first = sender.recordLocalAction(["type": "pref.autoStart", "enabled": true], wallNowMs: now, eventID: "first")
        let second = sender.recordLocalAction(["type": "pref.autoStart", "enabled": false], wallNowMs: now + 1, eventID: "second")
        try receiver.applyIrohDelta(["events": [second]], nowMs: now + 2)
        XCTAssertEqual(receiver.vectorClock(), [:])
        let delta = try sender.buildIrohDelta(roomID: "room", remoteHello: receiver.buildIrohHello(roomID: "room"))
        let ids = ((delta["events"] as? [[String: Any]]) ?? []).compactMap { $0["id"] as? String }
        XCTAssertEqual(ids, [first["id"] as? String, second["id"] as? String])
        try receiver.applyIrohDelta(delta, nowMs: now + 3)
        XCTAssertEqual(receiver.vectorClock(), ["origin": 2])
        let empty = try sender.buildIrohDelta(roomID: "room", remoteHello: receiver.buildIrohHello(roomID: "room"))
        XCTAssertEqual((empty["events"] as? [[String: Any]])?.count, 0)
    }

    private func coreCall(_ operation: String, _ inputJSON: String) throws -> String {
        try SharedCore.bundled().dispatchRawJSON(operation, inputJSON: inputJSON)
    }

    func testSyncV2AndIrohV3CompactionConvergeAcrossLongOfflinePeer() throws {
        let baseMs: Int64 = 1_766_728_800_000
        let alphaJSON = try coreCall("task.identity.v1", #"{"title":"Alpha"}"#)
        let betaJSON = try coreCall("task.identity.v1", #"{"title":"Beta"}"#)
        let alphaID = ((try JSONSerialization.jsonObject(with: Data(alphaJSON.utf8)) as? [String: Any])?["id"] as? String) ?? ""
        let betaID = ((try JSONSerialization.jsonObject(with: Data(betaJSON.utf8)) as? [String: Any])?["id"] as? String) ?? ""
        XCTAssertFalse(alphaID.isEmpty)
        XCTAssertFalse(betaID.isEmpty)

        let peerA = EventLogSyncEngine(deviceID: "apple-peer-a", coreCall: coreCall)
        let peerB = EventLogSyncEngine(deviceID: "apple-peer-b", coreCall: coreCall)
        let peerOffline = EventLogSyncEngine(deviceID: "apple-peer-off", coreCall: coreCall)

        peerA.recordLocalAction(["type": "task.upsert", "taskId": alphaID, "title": "Alpha"], wallNowMs: baseMs + 1_000)
        peerA.recordLocalAction(["type": "pref.autoStart", "enabled": true], wallNowMs: baseMs + 2_000)

        for peer in [peerB, peerOffline] {
            let delta = try peerA.buildIrohDelta(roomID: "room-1", remoteHello: peer.buildIrohHello(roomID: "room-1"))
            try peer.applyIrohDelta(delta, nowMs: baseMs + 3_000)
            let back = try peer.buildIrohDelta(roomID: "room-1", remoteHello: peerA.buildIrohHello(roomID: "room-1"))
            try peerA.applyIrohDelta(back, nowMs: baseMs + 3_000)
        }

        let laterMs = baseMs + 45 * 24 * 60 * 60 * 1000
        peerA.recordLocalAction(["type": "task.delete", "taskId": alphaID], wallNowMs: laterMs)
        peerA.recordLocalAction(["type": "task.upsert", "taskId": betaID, "title": "Beta"], wallNowMs: laterMs + 1_000)
        peerA.recordLocalAction([
            "type": "timer.start", "timerId": "tm-a", "phase": "focus", "plannedDurationMs": 60_000, "taskId": betaID,
        ], wallNowMs: laterMs + 2_000)
        peerA.recordLocalAction(["type": "timer.finish", "timerId": "tm-a"], wallNowMs: laterMs + 50_000)

        try peerB.applyIrohDelta(peerA.buildIrohDelta(roomID: "room-1", remoteHello: peerB.buildIrohHello(roomID: "room-1")), nowMs: laterMs + 60_000)
        try peerA.applyIrohDelta(peerB.buildIrohDelta(roomID: "room-1", remoteHello: peerA.buildIrohHello(roomID: "room-1")), nowMs: laterMs + 60_000)

        let compacted = try peerB.maybeCompactLocal(
            nowMs: laterMs + 65_000,
            policy: .init(triggerRowCount: 4, minTailEvents: 1, maxUncompactedRows: 100)
        )
        XCTAssertTrue(compacted)
        XCTAssertEqual(peerB.syncedEventCount, 1)

        let day10Ms = baseMs + 10 * 24 * 60 * 60 * 1000
        peerOffline.recordLocalAction(["type": "task.upsert", "taskId": alphaID, "title": "Alpha"], wallNowMs: day10Ms)
        peerOffline.recordLocalAction([
            "type": "timer.start", "timerId": "tm-off", "phase": "focus", "plannedDurationMs": 60_000,
        ], wallNowMs: day10Ms + 1_000)
        peerOffline.recordLocalAction(["type": "timer.finish", "timerId": "tm-off"], wallNowMs: day10Ms + 40_000)

        let deltaToOffline = try peerB.buildIrohDelta(roomID: "room-1", remoteHello: peerOffline.buildIrohHello(roomID: "room-1"))
        XCTAssertNotNil(deltaToOffline["snapshot"])
        try peerOffline.applyIrohDelta(deltaToOffline, nowMs: laterMs + 70_000)
        try peerB.applyIrohDelta(peerOffline.buildIrohDelta(roomID: "room-1", remoteHello: peerB.buildIrohHello(roomID: "room-1")), nowMs: laterMs + 70_000)

        let finalNow = laterMs + 80_000
        let stateB = try peerB.reduce(nowMs: finalNow)
        let stateOff = try peerOffline.reduce(nowMs: finalNow)
        let tasksB = (stateB["tasks"] as? [[String: Any]]) ?? []
        let tasksOff = (stateOff["tasks"] as? [[String: Any]]) ?? []
        let histB = (stateB["history"] as? [[String: Any]]) ?? []
        let histOff = (stateOff["history"] as? [[String: Any]]) ?? []

        XCTAssertEqual(tasksB.count, 1)
        XCTAssertEqual(tasksOff.count, 1)
        XCTAssertEqual(tasksB[0]["id"] as? String, betaID)
        XCTAssertEqual(tasksOff[0]["id"] as? String, betaID)
        XCTAssertEqual(histB.count, 2)
        XCTAssertEqual(histOff.count, 2)
    }

    func testPeerCheckpointDoesNotConfirmServerUpload() throws {
        let engine = EventLogSyncEngine(deviceID: "apple", coreCall: coreCall)
        _ = engine.recordLocalAction(["type": "pref.autoStart", "enabled": true], wallNowMs: 1000)
        try engine.applyIrohDelta([
            "type": "event_log_delta", "deviceId": "peer", "roomId": "r",
            "snapshot": ["version": 1, "compactedAtMs": 1000, "vectorClock": ["apple": 1]],
            "events": [], "vectorClock": ["apple": 1], "compactedClock": ["apple": 1],
        ], nowMs: 2000)
        XCTAssertEqual(engine.pendingEventCount, 1)
    }

    func testHydrationAdvancesOriginSeqAndCompactedClockAndResetRestartsAtOne() throws {
        let engine = EventLogSyncEngine(deviceID: "apple-rehyd", coreCall: coreCall)
        let baseMs: Int64 = 1_766_728_800_000
        try engine.applyIrohDelta([
            "type": "event_log_delta",
            "roomId": "r",
            "deviceId": "peer-1",
            "snapshot": [
                "version": 1,
                "compactedAtMs": baseMs + 100_000,
                "vectorClock": ["apple-rehyd": 6],
            ],
            "events": [],
            "vectorClock": ["apple-rehyd": 6],
            "compactedClock": ["apple-rehyd": 6],
        ], nowMs: baseMs + 100_000)
        let ev1 = engine.recordLocalAction(["type": "pref.autoStart", "enabled": true], wallNowMs: baseMs + 50_000)
        XCTAssertEqual(ev1["originSeq"] as? Int64, 7)
        XCTAssertEqual(ev1["atMs"] as? Int64, baseMs + 100_001)

        _ = engine.applySyncResponse([
            "serverTimeMs": baseMs + 200_000,
            "logEpoch": 2,
            "reset": true,
            "headSeq": 0,
            "baseSeq": 0,
            "acks": [["id": ev1["id"] as! String, "status": "accepted"]],
            "events": [],
        ])
        let ev2 = engine.recordLocalAction(["type": "pref.autoStart", "enabled": false], wallNowMs: baseMs + 200_000)
        XCTAssertEqual(ev2["originSeq"] as? Int64, 1)

        // Verify dispatchRawJSON handles JSON primitive values without crashing.
        let primitive = try coreCall("selectedTask.classify", "{}")
        XCTAssertEqual(primitive, "\"omitted\"")
    }
}

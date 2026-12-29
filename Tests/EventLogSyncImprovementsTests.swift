import CryptoKit
import Foundation
import XCTest
@testable import Pomodorough

final class EventLogSyncImprovementsTests: XCTestCase {
    private func coreCall(_ operation: String, _ input: String) throws -> String {
        let core = try SharedCore.bundled()
        return try core.dispatchRawJSON(operation, inputJSON: input)
    }

    func testClockSkewRestampUnverifiedCompactedRestoreRotationAndDivergence() throws {
        let engine = EventLogSyncEngine(deviceID: "apple-skew-1", coreCall: coreCall)
        let serverNow: Int64 = 1_766_728_800_000
        let ev = engine.recordLocalAction(
            ["type": "pref.autoStart", "enabled": true],
            wallNowMs: serverNow + 900_000,
            eventID: "apple-ev-skew"
        )
        let evID = try XCTUnwrap(ev["id"] as? String)
        let skewOutcome = engine.applySyncResponse([
            "serverTimeMs": serverNow,
            "logEpoch": 1,
            "reset": false,
            "headSeq": 0,
            "baseSeq": 0,
            "hasMore": false,
            "originHead": 0,
            "acks": [[
                "id": evID,
                "status": "rejected",
                "code": "clock_skew",
                "reason": "event timestamp outside allowed bounds",
            ]],
            "events": [],
        ])
        XCTAssertEqual(skewOutcome.restampedCount, 1)
        XCTAssertTrue(skewOutcome.retrySuggested)
        XCTAssertEqual(engine.pendingEventCount, 1)
        XCTAssertEqual(engine.archivedRejectedEvents.count, 0)

        let unverified = engine.applySyncResponse([
            "serverTimeMs": serverNow + 2_000,
            "logEpoch": 1,
            "reset": false,
            "headSeq": 5,
            "baseSeq": 5,
            "hasMore": false,
            "originHead": 5,
            "acks": [[
                "id": evID,
                "status": "unverified_compacted",
                "code": "compacted_unverified",
                "reason": "origin sequence already compacted",
            ]],
            "events": [],
        ])
        XCTAssertEqual(unverified.rejectedIDs, [evID])
        XCTAssertEqual(engine.archivedRejectedEvents.count, 1)
        XCTAssertEqual(engine.nextOriginSeq, 6)

        let restored = try engine.restoreRejectedEdit(eventID: evID, wallNowMs: serverNow + 3_000)
        XCTAssertEqual(restored["originSeq"] as? Int64, 6)
        XCTAssertEqual(engine.archivedRejectedEvents.count, 0)

        let rebased = try engine.rotateDeviceID("apple-restored-2")
        XCTAssertEqual(rebased, 1)
        XCTAssertEqual(engine.deviceID, "apple-restored-2")

        let divOutcome = engine.applySyncResponse([
            "serverTimeMs": serverNow + 4_000,
            "logEpoch": 1,
            "reset": false,
            "headSeq": 5,
            "baseSeq": 5,
            "hasMore": false,
            "originHead": 0,
            "acks": [],
            "events": [],
            "fingerprint": "0.65.0:0000000000000000000000000000000000000000000000000000000000000000",
        ])
        XCTAssertNotNil(divOutcome.fingerprintMismatch)
    }

    func testIrohV3EventLogSyncAndMemberKeyRotation() throws {
        let secret1 = Data(SymmetricKey(size: .bits256).withUnsafeBytes { Array($0) })
        let members = ["peer-owner", "peer-retained", "peer-removed"]
        let engA = EventLogSyncEngine(deviceID: "peer-owner", coreCall: coreCall)
        let engB = EventLogSyncEngine(deviceID: "peer-retained", coreCall: coreCall)
        let engC = EventLogSyncEngine(deviceID: "peer-removed", coreCall: coreCall)
        let sessA = IrohV3RoomSession(engine: engA, coreCall: coreCall, roomID: "room-apple", roomSecret: secret1, activePeerIDs: members)
        let sessB = IrohV3RoomSession(engine: engB, coreCall: coreCall, roomID: "room-apple", roomSecret: secret1, activePeerIDs: members)
        let sessC = IrohV3RoomSession(engine: engC, coreCall: coreCall, roomID: "room-apple", roomSecret: secret1, activePeerIDs: members)

        let nowMs: Int64 = 1_766_728_800_000
        engA.recordLocalAction(["type": "pref.autoStart", "enabled": true], wallNowMs: nowMs)
        let helloB = try sessB.buildHelloFrame()
        let deltaA = try sessA.handleHelloFrame(peerID: "peer-retained", frame: helloB)
        try sessB.applyDeltaFrame(peerID: "peer-owner", frame: deltaA, nowMs: nowMs + 1_000)
        XCTAssertEqual(engB.syncedEventCount, 1)

        let (retained, rotFrame) = try sessA.revokeMember("peer-removed", rotatedByDeviceID: "peer-owner", nowMs: nowMs + 2_000)
        XCTAssertEqual(retained, ["peer-owner", "peer-retained"])
        XCTAssertEqual(sessA.keyEpoch, 2)
        let localRevoked = try sessB.applyRotationFrame(localPeerID: "peer-retained", frame: rotFrame)
        XCTAssertFalse(localRevoked)
        XCTAssertEqual(sessB.keyEpoch, 2)

        let inviteStr = try IrohV3Protocol.createInvite(IrohV3Protocol.InviteV3(
            roomID: sessA.roomID,
            keyEpoch: sessA.keyEpoch,
            roomName: "Focus",
            endpointTicket: "endpoint-apple-ticket",
            roomSecret: sessA.roomSecret
        ))
        let parsed = try IrohV3Protocol.parseInvite(inviteStr)
        XCTAssertEqual(parsed.keyEpoch, 2)
        XCTAssertEqual(parsed.roomSecret, sessA.roomSecret)

        let staleHello = try sessC.buildHelloFrame()
        XCTAssertThrowsError(try sessA.handleHelloFrame(peerID: "peer-removed", frame: staleHello))
    }
}

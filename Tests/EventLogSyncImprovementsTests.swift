import CryptoKit
import Foundation
import XCTest
@testable import Pomodorough

final class EventLogSyncImprovementsTests: XCTestCase {
    private func coreCall(_ operation: String, _ input: String) throws -> String {
        let core = try SharedCore.bundled()
        return try core.dispatchRawJSON(operation, inputJSON: input)
    }

    /// Core compares fingerprints only when both sides run the same Core version,
    /// and the bundled Core tracks the latest release, so the version is read from it.
    private func divergentFingerprint() throws -> String {
        let report = try JSONSerialization.jsonObject(with: Data(coreCall("core.version", "{}").utf8))
        let version = try XCTUnwrap((report as? [String: Any])?["coreVersion"] as? String)
        return "\(version):" + String(repeating: "0", count: 64)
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
            "fingerprint": try divergentFingerprint(),
        ])
        XCTAssertNotNil(divOutcome.fingerprintMismatch)
    }

    func testFoldsTheConfirmedEventsThatTheServerFolded() throws {
        let engine = EventLogSyncEngine(deviceID: "apple-fold", coreCall: coreCall)
        let atMs: Int64 = 1_766_728_800_000
        let events: [[String: Any]] = (1...3).map { seq in
            ["id": "pref-\(seq)", "deviceId": "peer", "originSeq": seq, "seq": seq, "atMs": atMs + Int64(seq),
             "action": ["type": "pref.autoStart", "enabled": seq != 2]]
        }
        let page: [String: Any] = [
            "serverTimeMs": atMs + 10, "logEpoch": 1, "reset": false, "headSeq": 3, "baseSeq": 0,
            "hasMore": false, "acks": [], "events": events,
        ]
        _ = try engine.applySyncResponseChecked(page)
        XCTAssertEqual(engine.syncedEventCount, 3)

        _ = try engine.applySyncResponseChecked(page.merging(["events": [], "compactedSeq": 3]) { $1 })
        XCTAssertEqual(engine.syncedEventCount, 0)
        XCTAssertEqual(try engine.reduce(nowMs: atMs + 10)["autoStartBreaks"] as? Bool, true)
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

        let staleHello = try sessC.buildHelloFrame()
        XCTAssertThrowsError(try sessA.handleHelloFrame(peerID: "peer-removed", frame: staleHello))
    }

    func testBackupRestoreAtomicAndDistinguishesUpgradeFromRestore() throws {
        var state = PersistedTimerState.fresh()
        state.deviceId = "apple-old"
        let engine = EventLogSyncEngine(deviceID: "apple-old", coreCall: coreCall)
        engine.recordLocalAction(["type": "pref.autoStart", "enabled": true], wallNowMs: 1_766_728_800_000)
        state.eventLogState = try engine.persistedState(
            ownerID: "user-1", active: true, cutoverRevision: nil, divergenceHealing: false, healingStagingJSON: nil
        )

        // Upgrade seeding marks state migrated without rotating matching ID.
        XCTAssertTrue(try DeviceInstallIdentity.reconcileBackupRestore(
            state: &state, coreCall: coreCall, installDeviceID: "apple-old"
        ))
        XCTAssertEqual(state.installIdentitySeeded, true)
        XCTAssertEqual(state.deviceId, "apple-old")

        // Throwing Core call must leave state.deviceId untouched so retry still rotates.
        let failingCore: EventLogSyncEngine.CoreCall = { _, _ in throw AppError.invalidResponse }
        XCTAssertThrowsError(try DeviceInstallIdentity.reconcileBackupRestore(
            state: &state, coreCall: failingCore, installDeviceID: "apple-restored"
        ))
        XCTAssertEqual(state.deviceId, "apple-old")
        XCTAssertEqual(state.eventLogState?.deviceID, "apple-old")

        // Subsequent retry rotates both state.deviceId and eventLogState atomically.
        XCTAssertTrue(try DeviceInstallIdentity.reconcileBackupRestore(
            state: &state, coreCall: coreCall, installDeviceID: "apple-restored"
        ))
        XCTAssertEqual(state.deviceId, "apple-restored")
        XCTAssertEqual(state.eventLogState?.deviceID, "apple-restored")
    }

    func testDivergenceHealRetainsLiveBaselineAcrossFailedPullAndLocalEdit() throws {
        let nowMs: Int64 = 1_766_728_800_000
        let task = try XCTUnwrap(FocusTask(title: "Keep Me"))
        let taskID = task.id.uuidString.lowercased()
        let engine = EventLogSyncEngine(deviceID: "apple-heal", coreCall: coreCall)
        _ = try engine.applySyncResponseChecked([
            "serverTimeMs": nowMs,
            "logEpoch": 1,
            "reset": false,
            "headSeq": 1,
            "baseSeq": 0,
            "hasMore": false,
            "originHead": 0,
            "acks": [],
            "events": [[
                "seq": 1, "id": "ev-task-1", "deviceId": "peer-1", "originSeq": 1, "atMs": nowMs,
                "action": ["type": "task.upsert", "taskId": taskID, "title": "Keep Me"],
            ]],
        ])
        var state = PersistedTimerState.fresh()
        state.deviceId = "apple-heal"
        state.eventLogState = try engine.persistedState(
            ownerID: "u1", active: true, cutoverRevision: nil, divergenceHealing: false, healingStagingJSON: nil
        )

        // Fingerprint mismatch starts healing while keeping live confirmed tasks intact.
        let req1 = try EventLogRuntime.buildSyncRequestData(state: state, coreCall: coreCall).request
        let mismatchPage = try JSONSerialization.data(withJSONObject: [
            "serverTimeMs": nowMs + 1_000, "logEpoch": 1, "reset": false,
            "headSeq": 1, "baseSeq": 1, "hasMore": false, "acks": [], "events": [],
            "fingerprint": try divergentFingerprint(),
        ])
        let out1 = try EventLogRuntime.applySyncResponse(mismatchPage, request: req1, state: &state, coreCall: coreCall)
        XCTAssertTrue(out1.hasMore)
        XCTAssertEqual(state.eventLogState?.divergenceHealing, true)
        XCTAssertEqual(state.tasks.map(\.title), ["Keep Me"])

        // Replacement pull fails (offline), user edits pref.autoStart: live task MUST stay & healing flag MUST stay true!
        let localProj = try EventLogRuntime.recordActions(
            [(nil, ["type": "pref.autoStart", "enabled": true])],
            state: &state, coreCall: coreCall, nowMs: nowMs + 2_000
        )
        XCTAssertEqual(localProj.tasks.map(\.title), ["Keep Me"])
        XCTAssertEqual(state.tasks.map(\.title), ["Keep Me"])
        XCTAssertEqual(state.eventLogState?.divergenceHealing, true)

        // Next sync request fetches from afterSeq = 0 via staging while live tasks remain intact.
        let req2 = try EventLogRuntime.buildSyncRequestData(state: state, coreCall: coreCall).request
        XCTAssertEqual(req2["afterSeq"] as? Int64, 0)
    }
}

import Foundation
import Testing
@testable import Pomodorough

// R55-AP02, Watch side: a typed refusal from the phone travels in the timer
// snapshot, survives the wire, and makes the Watch model show a short,
// localized explanation once per refused command. Runs in the iOS/macOS
// bundle because the Watch target has no test host; the decision type is
// compiled into both the Watch app and this bundle.
struct R55AP02WatchRefusalTests {
    static let explanationKey = "Not finished: iPhone could not sync. Open Pomodorough on your iPhone."

    private func snapshot(refusal: WatchCommandRefusal?) -> WatchTimerSnapshot {
        WatchTimerSnapshot(
            phase: "focus", status: "running", sequence: 7,
            timerId: "watch-timer", workspaceGeneration: nil, timerRevision: nil,
            plannedDurationMs: 60_000, elapsedAtAnchorMs: 0,
            anchorAt: Date(timeIntervalSince1970: 1_784_620_800),
            selectedPhase: "focus",
            focusDurationMs: 1_500_000, shortBreakDurationMs: 300_000, longBreakDurationMs: 900_000,
            updatedAt: Date(timeIntervalSince1970: 1_784_620_800),
            commandRefusal: refusal
        )
    }

    private func overTheWire(_ snapshot: WatchTimerSnapshot) throws -> WatchTimerSnapshot {
        try JSONDecoder().decode(WatchTimerSnapshot.self, from: JSONEncoder().encode(snapshot))
    }

    @Test
    func refusalReachesWatchModelAndExplainsOnce() throws {
        let refusal = WatchCommandRefusal(commandId: UUID(), reason: .finishNeedsPhoneSync)
        let received = try overTheWire(snapshot(refusal: refusal))
        #expect(received.commandRefusal == refusal)
        var notices = WatchRefusalNotices()
        #expect(notices.notice(for: received) == .explain(String(localized: "Not finished: iPhone could not sync. Open Pomodorough on your iPhone.")))
        #expect(notices.notice(for: received) == .keep, "a re-pushed refusal is not shown again")
        let next = WatchCommandRefusal(commandId: UUID(), reason: .finishNeedsPhoneSync)
        #expect(notices.notice(for: try overTheWire(snapshot(refusal: next))) != .keep, "a new refusal is shown")
        #expect(notices.notice(for: try overTheWire(snapshot(refusal: nil))) == .clear)
    }

    @Test
    func olderPhoneSnapshotHasNoRefusal() throws {
        var object = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot(refusal: nil))) as? [String: Any]
        )
        object.removeValue(forKey: "commandRefusal")
        let decoded = try JSONDecoder().decode(
            WatchTimerSnapshot.self, from: JSONSerialization.data(withJSONObject: object)
        )
        #expect(decoded.commandRefusal == nil)
    }

    @Test
    func unknownReasonFromNewerPhoneKeepsSnapshot() throws {
        var object = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot(refusal: nil))) as? [String: Any]
        )
        object["commandRefusal"] = ["commandId": UUID().uuidString, "reason": "some_future_reason"]
        let decoded = try JSONDecoder().decode(
            WatchTimerSnapshot.self, from: JSONSerialization.data(withJSONObject: object)
        )
        #expect(decoded.commandRefusal == nil)
        #expect(decoded.timerId == "watch-timer")
    }

    @Test
    func refusalFollowsTheRefusedTimerRevision() {
        let revision = WatchTimerRevision(
            timerId: "watch-timer", intentId: nil, phase: "focus", status: "running",
            plannedDurationMs: 60_000, elapsedAtAnchorMs: 0,
            anchorAt: Date(timeIntervalSince1970: 1_784_620_800)
        )
        let refusal = WatchCommandRefusal(commandId: UUID(), reason: .finishNeedsPhoneSync)
        let record = WatchCommandRefusalRecord(refusal: refusal, timerRevision: revision)
        var same = snapshot(refusal: nil)
        same.timerRevision = revision
        var changed = same
        changed.timerRevision?.status = "paused"
        #expect(record.refusal(for: same) == refusal)
        #expect(record.refusal(for: changed) == nil)
    }

    @Test
    func watchIngestPresentsRefusalAndPhoneRoutesFinish() throws {
        let watch = try source("Watch/WatchSyncService.swift")
        #expect(watch.contains("presentRefusal(in: snapshot)"))
        #expect(watch.contains("refusalNotices.notice(for: snapshot)"))
        let phone = try source("Sources/WatchSyncService.swift")
        #expect(phone.contains("await model.applyWatchFinish(command, isDeferred: isDeferred) == false"))
        let shared = try source("Sources/WatchCommandRefusal.swift")
        #expect(shared.contains("String(localized: \"\(Self.explanationKey)\")"))
    }

    @Test
    func explanationInShippingCatalogAndPseudoFixture() throws {
        let catalog = try json("Resources/Localizable.xcstrings")
        let pseudo = try json("UITests/Fixtures/Localizable.ar-XB.json")
        let shipping = try #require(catalog["strings"] as? [String: Any])
        let entry = try #require(shipping[Self.explanationKey] as? [String: Any])
        let localizations = try #require(entry["localizations"] as? [String: Any])
        let english = try #require((localizations["en"] as? [String: Any])?["stringUnit"] as? [String: Any])
        #expect(english["value"] as? String == Self.explanationKey)
        #expect(Set(localizations.keys) == ["en"], "every locale the catalog ships")
        let fixture = try #require(pseudo["strings"] as? [String: Any])
        let pseudoUnit = try #require((fixture[Self.explanationKey] as? [String: Any])?["stringUnit"] as? [String: Any])
        #expect(pseudoUnit["value"] as? String == "\u{200F}⟦\(Self.explanationKey)⟧")
    }

    private func root() -> URL {
        URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: root().appending(path: path), encoding: .utf8)
    }

    private func json(_ path: String) throws -> [String: Any] {
        let decoded = try JSONSerialization.jsonObject(with: Data(contentsOf: root().appending(path: path)))
        return try #require(decoded as? [String: Any])
    }
}

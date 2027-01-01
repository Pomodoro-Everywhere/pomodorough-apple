import Foundation
import Testing
@testable import Pomodorough

/// What a room keeps and shows after an exchange, and which frames it accepts.
struct RoomLogPersistenceTests {
    private static let start = Date(timeIntervalSince1970: 1_780_000_000)
    private static let timerID = "11111111-2222-4333-8444-555555555555"

    private static var startFocus: [String: Any] {
        ["type": "timer.start", "timerId": timerID, "phase": "focus", "plannedDurationMs": 60_000]
    }

    // MARK: - Stored state

    @Test func deltaIsSavedWithTheStateItShows() throws {
        let a = try LogRoom("device-room-a001"), b = try LogRoom("device-room-b001")
        defer { a.remove(); b.remove() }
        try a.record(upsertTask("From A"), at: Self.start)

        let shown = try #require(try b.pull(from: a, at: Self.start))

        #expect(shown.tasks.map(\.title) == ["From A"])
        #expect(try String(contentsOf: b.fileURL, encoding: .utf8).contains("From A"))
        #expect(try b.state == shown)
    }

    @Test func exchangeWithoutNewsChangesNothingAUserSees() throws {
        let a = try LogRoom("device-room-a001"), b = try LogRoom("device-room-b001")
        defer { a.remove(); b.remove() }
        try a.record(upsertTask("From A"), at: Self.start)
        try b.pull(from: a, at: Self.start)
        let saved = try Data(contentsOf: b.fileURL)
        let cursors = try b.state.eventLogState?.peerCursorsJSON

        #expect(try b.pull(from: a, at: Self.start.addingTimeInterval(60)) == nil)

        #expect(try Data(contentsOf: b.fileURL) == saved)
        #expect(try b.state.eventLogState?.peerCursorsJSON != cursors)
    }

    @Test func logOfAnAccountIsNotTheLogOfTheRoom() throws {
        let room = try LogRoom("device-room-a001")
        defer { room.remove() }
        try room.store.changeOpenRoom(room.roomID) {
            $0.roomState.eventLogState?.ownerID = "account-1"
            return .durable
        }
        #expect(!room.store.hasOpenRoomLog(room.roomID))
        #expect {
            try room.store.applyRoomLogDelta([:], roomID: room.roomID, core: room.core)
        } throws: { isProtocolError($0, .notFound) }
    }

    @Test func ownSessionStaysOpenAfterItsTimeUntilThisDeviceEndsIt() throws {
        let a = try LogRoom("device-room-a001"), b = try LogRoom("device-room-b001")
        defer { a.remove(); b.remove() }
        let later = Self.start.addingTimeInterval(300)
        try a.record(Self.startFocus, at: Self.start)
        try b.record(upsertTask("From B"), at: later)

        let shownByOwner = try #require(try a.pull(from: b, at: later))
        let shownByPeer = try #require(try b.pull(from: a, at: later))

        #expect(shownByOwner.canonicalTimer?.status == .running)
        #expect(shownByOwner.tasks.map(\.title) == ["From B"])
        #expect(shownByPeer.canonicalTimer?.status != .running)
    }

    @Test(arguments: [false, true])
    func peerClearingACompletedFocusDropsOnlyTheSuggestedBreak(isChosen: Bool) throws {
        let a = try LogRoom("device-room-a001"), b = try LogRoom("device-room-b001")
        defer { a.remove(); b.remove() }
        let end = Self.start.addingTimeInterval(61)
        try a.record(Self.startFocus, at: Self.start)
        try a.record(["type": "timer.finish", "timerId": Self.timerID], at: end)
        try b.pull(from: a, at: end)
        #expect(try b.state.canonicalTimer?.status == .completed)
        try b.store.changeOpenRoom(b.roomID) {
            $0.roomState.settings.selectedPhase = .shortBreak
            $0.roomState.hasExplicitPhaseSelection = isChosen
            return .durable
        }
        try a.record(["type": "timer.clear", "timerId": Self.timerID], at: end.addingTimeInterval(1))

        let shown = try #require(try b.pull(from: a, at: end.addingTimeInterval(2)))

        #expect(shown.canonicalTimer == nil)
        #expect(shown.settings.selectedPhase == (isChosen ? .shortBreak : .focus))
    }

    // MARK: - Exchange

    @Test func bothSidesHaveEverythingAfterOneExchange() async throws {
        let a = try LogRoom("device-room-a001"), b = try LogRoom("device-room-b001")
        defer { a.remove(); b.remove() }
        try a.record(upsertTask("From A"), at: Self.start)
        try b.record(upsertTask("From B"), at: Self.start)
        let (first, second) = MemoryLogStream.pair()

        async let answered: Void = b.exchange(over: second, peerID: "peer-a").answer()
        try await a.exchange(over: first, peerID: "peer-b").asInitiator()
        try await answered

        #expect(try Set(a.state.tasks.map(\.title)) == ["From A", "From B"])
        #expect(try Set(b.state.tasks.map(\.title)) == ["From A", "From B"])
    }

    @Test(arguments: BadHello.allCases)
    func badHelloChangesNothingAndGetsNoAnswer(_ bad: BadHello) async throws {
        let room = try LogRoom("device-room-a001")
        defer { room.remove() }
        let before = try room.state
        let (peer, own) = MemoryLogStream.pair()
        try await peer.write(bad.frame(for: room))
        try await peer.finish()

        await #expect(throws: (any Error).self) {
            try await room.exchange(over: own, peerID: "peer-b").answer()
        }

        #expect(try room.state == before)
        try await own.finish()
        await #expect { try await peer.readExact(1) } throws: { isProtocolError($0, .invalidFrame) }
    }

    enum BadHello: CaseIterable {
        case otherSecret, otherRoom, olderKey, laterKeyClaimed, wrongType, oversized, empty, repeatedField
        case endlessNumber, endlessNesting

        func frame(for room: LogRoom) throws -> Data {
            let epoch = RoomLogExchange.roomKeyEpoch
            var hello = try room.store.roomLogEngine(room.roomID, core: room.core)
                .roomHello(roomID: room.roomID, keyEpoch: epoch)
            switch self {
            case .otherSecret:
                return try IrohV3Protocol.encodeEpochFrame(
                    secret: Data(repeating: 9, count: 32), keyEpoch: epoch, payload: hello
                )
            case .olderKey:
                return try IrohV3Protocol.encodeEpochFrame(
                    secret: LogRoom.secret, keyEpoch: epoch + 1, payload: hello
                )
            case .oversized: return Data([0xFF, 0xFF, 0xFF, 0xFF]) + Data(count: 64)
            case .empty: return Data(count: 64)
            case .otherRoom: hello["roomId"] = "another-room"
            case .laterKeyClaimed: hello["keyEpoch"] = epoch + 1
            case .wrongType: hello["type"] = "event_log_delta"
            case .repeatedField: return try frame(hello, startingWith: #""type":"other""#, epoch: epoch)
            case .endlessNumber: return try frame(hello, startingWith: #""extra":-1e999"#, epoch: epoch)
            case .endlessNesting:
                let nested = String(repeating: "[", count: 200_000) + String(repeating: "]", count: 200_000)
                return try frame(hello, startingWith: #""extra":"# + nested, epoch: epoch)
            }
            return try IrohV3Protocol.encodeEpochFrame(secret: LogRoom.secret, keyEpoch: epoch, payload: hello)
        }

        private func frame(_ hello: [String: Any], startingWith field: String, epoch: UInt64) throws -> Data {
            let text = try String(decoding: JSONSerialization.data(withJSONObject: hello), as: UTF8.self)
            return signedRoomFrame(Data(("{" + field + "," + text.dropFirst()).utf8), epoch: epoch)
        }
    }

    // MARK: - Routes

    @Test func ownTicketMustBelongToTheConnectedPeer() throws {
        let room = try LogRoom("device-room-a001")
        defer { room.remove() }
        let peer = try unusedPeer(seed: 7), other = try unusedPeer(seed: 8)
        let routes = try #require(try PeerRoutes(hello: Self.hello(of: peer)))

        #expect {
            try room.store.savePeerRoutes(
                routes, peerID: other.endpointID, localEndpointID: "local", roomID: room.roomID
            )
        } throws: { isProtocolError($0, .authenticationFailed) }
        #expect(try room.store.peers(roomID: room.roomID).isEmpty)
    }

    @Test func aRouteSeenByThisDeviceWinsOverHearsay() throws {
        let sender = try unusedPeer(seed: 7), local = try unusedPeer(seed: 8)
        let seen = try unusedPeer(seed: 9), unknown = try unusedPeer(seed: 10)
        var claimed = seen
        claimed.displayName = "Other"
        var broken = try unusedPeer(seed: 11)
        broken.endpointTicket = "not a ticket"
        let routes = try #require(try PeerRoutes(hello: Self.hello(of: sender, knows: [claimed, local, broken, unknown])))

        let peers = routes.addingKnownPeers(to: [seen], localEndpointID: local.endpointID)

        #expect(peers.map(\.endpointID) == [seen.endpointID, unknown.endpointID])
        #expect(peers.first == seen)
        #expect(peers.last?.lastSeenAt == nil)
    }

    @Test func helloWithoutARouteIsAcceptedAndABadRouteIsNot() throws {
        #expect(try PeerRoutes(hello: ["deviceId": "device-room-b001"]) == nil)
        var hello = try Self.hello(of: unusedPeer(seed: 7))
        hello["deviceId"] = "short"
        #expect(throws: IrohProtocolError.self) { try PeerRoutes(hello: hello) }
    }

    private static func hello(of peer: IrohPeer, knows peers: [IrohPeer] = []) -> [String: Any] {
        PeerRoutes.helloFields(endpointTicket: peer.endpointTicket, displayName: peer.displayName, peers: peers)
            .merging(["deviceId": peer.deviceID as Any]) { $1 }
    }
}

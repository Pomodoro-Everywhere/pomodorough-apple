import Foundation
import IrohLib

struct IrohRoomInvite: Equatable, Sendable {
    let roomID: String
    let roomName: String?
    let endpointTicket: String
    let endpointID: String
    let roomSecret: Data

    init(roomID: String, roomName: String?, endpointTicket: String, roomSecret: Data) throws {
        guard try IrohProtocolV1.roomID(for: roomSecret) == roomID else {
            throw IrohProtocolError.invalidInvite("room ID does not match room secret")
        }
        guard IrohProtocolV1.isValidDisplayName(roomName) else {
            throw IrohProtocolError.invalidInvite("room name must contain 1 through 64 Unicode scalars")
        }
        guard !endpointTicket.isEmpty,
              endpointTicket.utf8.count <= IrohProtocolV1.maxEndpointTicketBytes else {
            throw IrohProtocolError.invalidInvite("endpoint ticket exceeds 16 KiB")
        }
        let endpointID = try IrohEndpointIdentity.endpointID(from: endpointTicket)
        self.roomID = roomID
        self.roomName = roomName
        self.endpointTicket = endpointTicket
        self.endpointID = endpointID
        self.roomSecret = roomSecret
    }

    func encoded() throws -> String {
        var object: [String: Any] = [
            "v": IrohV3Protocol.version,
            "roomId": roomID,
            "keyEpoch": RoomLogExchange.roomKeyEpoch,
            "endpointTicket": endpointTicket,
            "roomSecret": Base64URL.encode(roomSecret)
        ]
        if let roomName { object["roomName"] = roomName }
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return IrohV3Protocol.invitePrefix + Base64URL.encode(data)
    }

    static func decode(_ text: String) throws -> Self {
        let prefix = IrohV3Protocol.invitePrefix
        guard !text.hasPrefix(IrohV3Protocol.outdatedInvitePrefix) else {
            throw IrohProtocolError.outdatedInvite
        }
        guard text.hasPrefix(prefix) else {
            throw IrohProtocolError.invalidInvite("expected \(prefix) prefix")
        }
        guard text.utf8.count - prefix.utf8.count <= maxEncodedPayloadBytes else {
            throw IrohProtocolError.invalidInvite("payload exceeds the maximum size")
        }
        let data = try Base64URL.decode(String(text.dropFirst(prefix.count)))
        guard let object = try? StrictJSON.object(from: data) else {
            throw IrohProtocolError.invalidInvite("payload must be a JSON object")
        }
        return try Self(payload: object)
    }

    /// Every field at its limit, JSON-escaped, stays under 100 KiB.
    private static let maxPayloadBytes = 128 * 1_024
    private static let maxEncodedPayloadBytes = (maxPayloadBytes * 4 + 2) / 3
    private static let requiredFields = Set(["v", "roomId", "keyEpoch", "endpointTicket", "roomSecret"])

    /// A newer app may add fields; they are ignored.
    private init(payload: [String: Any]) throws {
        guard Self.requiredFields.isSubset(of: payload.keys) else {
            throw IrohProtocolError.invalidInvite("payload has missing fields")
        }
        guard IrohV3Protocol.strictUInt64(payload["v"]) == UInt64(IrohV3Protocol.version) else {
            throw IrohProtocolError.invalidInvite("unsupported version")
        }
        // Rooms do not save a key epoch yet, so a later epoch could join but never sync.
        guard IrohV3Protocol.strictUInt64(payload["keyEpoch"]) == RoomLogExchange.roomKeyEpoch else {
            throw IrohProtocolError.invalidInvite("unsupported room key epoch")
        }
        guard let roomID = payload["roomId"] as? String,
              IrohProtocolV1.isValidRoomID(roomID),
              let endpointTicket = payload["endpointTicket"] as? String,
              let secretText = payload["roomSecret"] as? String else {
            throw IrohProtocolError.invalidInvite("payload field types are invalid")
        }
        let roomName = payload["roomName"] as? String
        guard roomName != nil || payload["roomName"] == nil else {
            throw IrohProtocolError.invalidInvite("roomName must be text or omitted")
        }
        try self.init(
            roomID: roomID,
            roomName: roomName,
            endpointTicket: endpointTicket,
            roomSecret: Base64URL.decode(secretText)
        )
    }
}

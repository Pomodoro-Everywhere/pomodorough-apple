import Foundation

struct IrohPeer: Codable, Equatable, Sendable {
    let endpointID: String
    var endpointTicket: String
    var deviceID: String?
    var displayName: String?
    var lastSeenAt: Date?
}

struct IrohRoomWorkspace: Codable, Equatable, Sendable {
    let roomID: String
    var roomSecret: Data?
    var roomName: String?
    var returnState: PersistedTimerState
    var roomState: PersistedTimerState
    var peers: [IrohPeer]
    /// A version before the event log saved this room. Its log still has to
    /// start from `roomState`, so other changes to the file keep this mark.
    var startsFromSavedState: Bool
    let createdAt: Date

    private enum CodingKeys: String, CodingKey {
        case roomID, roomSecret, roomName, returnState, roomState, peers, records, startsFromSavedState, createdAt
    }

    /// What is left to know about a record of an older version: a room whose
    /// join finished has a genesis record.
    private struct SavedRecord: Decodable {
        struct Header: Decodable { let domain: String }
        let record: Header
    }

    init(
        roomID: String,
        roomSecret: Data,
        roomName: String?,
        returnState: PersistedTimerState,
        roomState: PersistedTimerState,
        peers: [IrohPeer],
        startsFromSavedState: Bool = false,
        createdAt: Date
    ) {
        self.roomID = roomID
        self.roomSecret = roomSecret
        self.roomName = roomName
        self.returnState = returnState
        self.roomState = roomState
        self.peers = peers
        self.startsFromSavedState = startsFromSavedState
        self.createdAt = createdAt
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        roomID = try values.decode(String.self, forKey: .roomID)
        roomSecret = try values.decodeIfPresent(Data.self, forKey: .roomSecret)
        roomName = try values.decodeIfPresent(String.self, forKey: .roomName)
        returnState = try values.decode(PersistedTimerState.self, forKey: .returnState)
        roomState = try values.decode(PersistedTimerState.self, forKey: .roomState)
        peers = try values.decode([IrohPeer].self, forKey: .peers)
        startsFromSavedState = try values.decodeIfPresent(Bool.self, forKey: .startsFromSavedState)
            ?? values.decodeIfPresent([SavedRecord].self, forKey: .records)?
            .contains { $0.record.domain == "genesis" }
            ?? false
        createdAt = try values.decode(Date.self, forKey: .createdAt)
        if let roomSecret, try IrohProtocolV1.roomID(for: roomSecret) != roomID {
            throw IrohProtocolError.invalidMessage("saved room secret does not match its room")
        }
        guard IrohProtocolV1.isValidRoomID(roomID),
              IrohProtocolV1.isValidDisplayName(roomName),
              peers.count <= IrohProtocolV1.maxPeers,
              peers.allSatisfy({
                  $0.endpointTicket.utf8.count <= IrohProtocolV1.maxEndpointTicketBytes
                      && IrohProtocolV1.isValidDisplayName($0.displayName)
              }) else {
            throw IrohProtocolError.invalidMessage("saved room metadata is invalid")
        }
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(roomID, forKey: .roomID)
        try values.encodeIfPresent(roomName, forKey: .roomName)
        try values.encode(returnState, forKey: .returnState)
        try values.encode(roomState, forKey: .roomState)
        try values.encode(peers, forKey: .peers)
        if startsFromSavedState { try values.encode(true, forKey: .startsFromSavedState) }
        try values.encode(createdAt, forKey: .createdAt)
    }
}

struct IrohReplicationState: Codable, Equatable, Sendable {
    var activeRoomID: String?
    var rooms: [IrohRoomWorkspace]

    static let empty = Self(activeRoomID: nil, rooms: [])
}

struct IrohRoomSnapshot: Equatable, Sendable {
    let roomID: String
    let roomName: String?
    let peerCount: Int
}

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
    /// The newest day plan of each task in the records of an older version.
    /// `roomState` does not hold plans, so they wait here until the log starts.
    var savedPlans: [TaskPlan] = []
    let createdAt: Date

    private enum CodingKeys: String, CodingKey {
        case roomID, roomSecret, roomName, returnState, roomState, peers, records, startsFromSavedState, savedPlans
        case createdAt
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
        let records = try values.decodeIfPresent([OlderRoomRecord].self, forKey: .records) ?? []
        startsFromSavedState = try values.decodeIfPresent(Bool.self, forKey: .startsFromSavedState)
            ?? records.contains(where: \.startsRoom)
        savedPlans = try values.decodeIfPresent([TaskPlan].self, forKey: .savedPlans)
            ?? TaskPlan.newest(of: records.compactMap(\.taskPlan))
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
        if startsFromSavedState {
            try values.encode(true, forKey: .startsFromSavedState)
            if !savedPlans.isEmpty { try values.encode(savedPlans, forKey: .savedPlans) }
        }
        try values.encode(createdAt, forKey: .createdAt)
    }
}

struct IrohReplicationState: Codable, Equatable, Sendable {
    var activeRoomID: String?
    var rooms: [IrohRoomWorkspace]

    static let empty = Self(activeRoomID: nil, rooms: [])
}

/// What is left to know about a record that a version before the event log saved.
private struct OlderRoomRecord: Decodable {
    /// A room whose join finished has one of these.
    let startsRoom: Bool
    let taskPlan: TaskPlan?

    private enum CodingKeys: String, CodingKey { case record }
    private enum RecordKeys: String, CodingKey { case domain, operation }

    private struct PlanOperation: Decodable {
        let id: String
        let taskId: String
        let day: String?
        let rank: Int64?
        let estimate: Int?
        let updatedAtMs: Int64
    }

    init(from decoder: Decoder) throws {
        let record = try decoder.container(keyedBy: CodingKeys.self)
            .nestedContainer(keyedBy: RecordKeys.self, forKey: .record)
        let domain = try record.decode(String.self, forKey: .domain)
        startsRoom = domain == "genesis"
        guard domain == "taskPlan" else {
            taskPlan = nil
            return
        }
        let plan = try record.decode(PlanOperation.self, forKey: .operation)
        taskPlan = TaskPlan(
            taskId: plan.taskId, day: plan.day, rank: plan.rank ?? 0, estimate: plan.estimate,
            editId: plan.id, updatedAtMs: plan.updatedAtMs
        )
    }
}

struct IrohRoomSnapshot: Equatable, Sendable {
    let roomID: String
    let roomName: String?
    let peerCount: Int
}

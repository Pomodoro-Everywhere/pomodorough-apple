import Foundation

/// Proof that the open room took over the tasks of `local-tasks-v1`.
struct IrohLegacyTaskMigration: Codable, Equatable, Sendable {
    let roomID: String
    let source: Data
    let deviceID: String
    let taskOperations: [TaskOperation]
    let selectionOperations: [SelectedTaskOperation]

    init(roomID: String, source: Data, state: PersistedTimerState) {
        self.roomID = roomID
        self.source = source
        deviceID = state.deviceId
        taskOperations = state.pendingTaskOperations
        selectionOperations = state.pendingSelectedTaskOperations
    }

    /// The IDs that the events of the operations have in the room log.
    var operationIDs: [String] {
        taskOperations.map(\.id) + selectionOperations.map { $0.id.uuidString.lowercased() }
    }

    func holdsOnlyPendingOperations(of state: PersistedTimerState) -> Bool {
        taskOperations.allSatisfy(state.pendingTaskOperations.contains)
            && selectionOperations.allSatisfy(state.pendingSelectedTaskOperations.contains)
    }

    func holdsPendingOperations(of state: PersistedTimerState) -> Bool {
        state.pendingTaskOperations.allSatisfy(taskOperations.contains)
            && state.pendingSelectedTaskOperations.allSatisfy(selectionOperations.contains)
    }

    func validate(in workspace: IrohRoomWorkspace) throws {
        let legacy = try JSONDecoder.api.decode(LocalTaskState.self, from: source)
        guard workspace.roomID == roomID, workspace.roomState.deviceId == deviceID,
              IrohProtocolV1.isValidIdentifier(deviceID),
              (legacy.tasks + Array(legacy.assignments.values)).allSatisfy(\.isValid),
              taskOperations.allSatisfy({ $0.isValid && IrohProtocolV1.isValidIdentifier($0.id) }),
              selectionOperations.allSatisfy({ $0.isValid && $0.deviceId == deviceID }),
              legacy.tasks.allSatisfy(hasTaskEvidence),
              hasSelectionEvidence(for: legacy) else {
            throw IrohProtocolError.invalidMessage("legacy task migration evidence does not match its room")
        }
    }

    func restoreMetadata(to state: inout PersistedTimerState) throws {
        let legacy = try JSONDecoder.api.decode(LocalTaskState.self, from: source)
        PersistedLegacyMigration.restoreTaskMetadata(legacy, state: &state)
    }

    private func hasTaskEvidence(_ task: FocusTask) -> Bool {
        taskOperations.contains { operation in
            operation.type == .upsert && UUID(uuidString: operation.taskId) == task.id
                && operation.title == task.title
        }
    }

    private func hasSelectionEvidence(for legacy: LocalTaskState) -> Bool {
        guard let selected = legacy.selectedTaskID,
              legacy.tasks.contains(where: { $0.id == selected }) else { return true }
        return selectionOperations.contains { $0.taskId.flatMap(UUID.init(uuidString:)) == selected }
    }
}

extension IrohLegacyTaskMigration {
    private enum CodingKeys: String, CodingKey {
        case roomID, source, deviceID, taskOperations, selectionOperations, records
    }

    /// An operation as versions before the event log saved it.
    private struct SavedRecord: Decodable {
        enum Operation {
            case task(TaskOperation)
            case selection(SelectedTaskOperation)
        }

        private enum CodingKeys: String, CodingKey { case domain, deviceId, operation }
        private struct Selection: Decodable {
            let id: UUID
            let taskId: String?
            let occurredAt: Date
            let hlcWallMs: Int64
            let hlcCounter: Int64
        }

        let operation: Operation

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            guard try values.decode(String.self, forKey: .domain) == "selectedTask" else {
                operation = .task(try values.decode(TaskOperation.self, forKey: .operation))
                return
            }
            let saved = try values.decode(Selection.self, forKey: .operation)
            operation = .selection(SelectedTaskOperation(
                id: saved.id, deviceId: try values.decode(String.self, forKey: .deviceId),
                taskId: saved.taskId, occurredAt: saved.occurredAt,
                hlcWallMs: saved.hlcWallMs, hlcCounter: saved.hlcCounter
            ))
        }
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        roomID = try values.decode(String.self, forKey: .roomID)
        source = try values.decode(Data.self, forKey: .source)
        deviceID = try values.decode(String.self, forKey: .deviceID)
        guard let records = try values.decodeIfPresent([SavedRecord].self, forKey: .records) else {
            taskOperations = try values.decode([TaskOperation].self, forKey: .taskOperations)
            selectionOperations = try values.decode([SelectedTaskOperation].self, forKey: .selectionOperations)
            return
        }
        taskOperations = records.compactMap { if case .task(let value) = $0.operation { value } else { nil } }
        selectionOperations = records.compactMap { if case .selection(let value) = $0.operation { value } else { nil } }
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(roomID, forKey: .roomID)
        try values.encode(source, forKey: .source)
        try values.encode(deviceID, forKey: .deviceID)
        try values.encode(taskOperations, forKey: .taskOperations)
        try values.encode(selectionOperations, forKey: .selectionOperations)
    }
}

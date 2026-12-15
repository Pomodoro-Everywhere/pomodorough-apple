import Foundation

struct SyncRequest: Codable, Equatable, Sendable {
    let deviceId: String
    let lastRevision: Int64
    let commands: [TimerCommand]
    let taskOperations: [TaskOperation]
    let durationOperations: [DurationOperation]
    let autoStartOperations: [AutoStartOperation]?
    let selectedTaskOperations: [SelectedTaskOperation]

    init(
        deviceId: String,
        lastRevision: Int64,
        commands: [TimerCommand],
        taskOperations: [TaskOperation],
        durationOperations: [DurationOperation],
        autoStartOperations: [AutoStartOperation]?,
        selectedTaskOperations: [SelectedTaskOperation] = []
    ) {
        self.deviceId = deviceId
        self.lastRevision = lastRevision
        self.commands = commands
        self.taskOperations = taskOperations
        self.durationOperations = durationOperations
        self.autoStartOperations = autoStartOperations
        self.selectedTaskOperations = selectedTaskOperations
    }

    private enum CodingKeys: String, CodingKey {
        case deviceId, lastRevision, commands, taskOperations
        case durationOperations, autoStartOperations, selectedTaskOperations
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        deviceId = try values.decode(String.self, forKey: .deviceId)
        lastRevision = try values.decode(Int64.self, forKey: .lastRevision)
        commands = try values.decode([TimerCommand].self, forKey: .commands)
        taskOperations = try values.decode([TaskOperation].self, forKey: .taskOperations)
        durationOperations = try values.decode([DurationOperation].self, forKey: .durationOperations)
        autoStartOperations = try values.decodeIfPresent(
            [AutoStartOperation].self,
            forKey: .autoStartOperations
        )
        selectedTaskOperations = try values.decodeIfPresent(
            [SelectedTaskOperation].self,
            forKey: .selectedTaskOperations
        ) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(deviceId, forKey: .deviceId)
        try values.encode(lastRevision, forKey: .lastRevision)
        try values.encode(commands, forKey: .commands)
        try values.encode(taskOperations, forKey: .taskOperations)
        try values.encode(durationOperations, forKey: .durationOperations)
        try values.encodeIfPresent(autoStartOperations, forKey: .autoStartOperations)
        try values.encode(selectedTaskOperations, forKey: .selectedTaskOperations)
    }
}

enum BootstrapResolutionStrategy: String, Codable, Equatable, Sendable {
    case keepRemote = "keep_remote"
    case replaceRemote = "replace_remote"
    case merge

    var title: String {
        switch self {
        case .keepRemote: String(localized: "Use account history")
        case .replaceRemote: String(localized: "Use this device")
        case .merge: String(localized: "Keep both")
        }
    }
}

struct BootstrapResolveRequest: Codable, Equatable, Sendable {
    let requestId: String
    let deviceId: String
    let expectedRevision: Int64
    let strategy: BootstrapResolutionStrategy
    let commands: [TimerCommand]
    let taskOperations: [TaskOperation]
    let durationOperations: [DurationOperation]
    let autoStartOperations: [AutoStartOperation]?
    let selectedTaskOperations: [SelectedTaskOperation]?

    init(
        requestId: String,
        deviceId: String,
        expectedRevision: Int64,
        strategy: BootstrapResolutionStrategy,
        commands: [TimerCommand],
        taskOperations: [TaskOperation],
        durationOperations: [DurationOperation],
        autoStartOperations: [AutoStartOperation]?,
        selectedTaskOperations: [SelectedTaskOperation]? = nil
    ) {
        self.requestId = requestId
        self.deviceId = deviceId
        self.expectedRevision = expectedRevision
        self.strategy = strategy
        self.commands = commands
        self.taskOperations = taskOperations
        self.durationOperations = durationOperations
        self.autoStartOperations = autoStartOperations
        self.selectedTaskOperations = selectedTaskOperations
    }

    private enum CodingKeys: String, CodingKey {
        case requestId, deviceId, expectedRevision, strategy, commands, taskOperations
        case durationOperations, autoStartOperations, selectedTaskOperations
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        requestId = try values.decode(String.self, forKey: .requestId)
        deviceId = try values.decode(String.self, forKey: .deviceId)
        expectedRevision = try values.decode(Int64.self, forKey: .expectedRevision)
        strategy = try values.decode(BootstrapResolutionStrategy.self, forKey: .strategy)
        commands = try values.decode([TimerCommand].self, forKey: .commands)
        taskOperations = try values.decode([TaskOperation].self, forKey: .taskOperations)
        durationOperations = try values.decode([DurationOperation].self, forKey: .durationOperations)
        autoStartOperations = try values.decodeIfPresent(
            [AutoStartOperation].self,
            forKey: .autoStartOperations
        )
        selectedTaskOperations = try values.decodeIfPresent(
            [SelectedTaskOperation].self,
            forKey: .selectedTaskOperations
        )
    }
}

struct SyncResponse: CarriesCanonicalHeadPair, Sendable {
    let acknowledgements: [Acknowledgement]
    let taskAcknowledgements: [TaskAcknowledgement]
    let durationAcknowledgements: [DurationAcknowledgement]
    let autoStartAcknowledgements: [AutoStartAcknowledgement]
    let selectedTaskAcknowledgements: [SelectedTaskAcknowledgement]
    let durationsMs: DurationValues
    let autoStartBreaks: Bool
    let selectedTaskId: String?
    let revision: Int64
    let canonicalTimer: CanonicalTimer?
    let history: [HistoryItem]
    let tasks: [FocusTask]
    let serverTime: Date
    let serverHlcWallMs: Int64
    let serverHlcCounter: Int64
    let accountIncarnation: String?
    /// Canonical head pair; nil when an older server omits it.
    let canonicalHlc: CoreHLC?

    private enum CodingKeys: String, CodingKey {
        case acknowledgements, taskAcknowledgements, durationAcknowledgements, autoStartAcknowledgements
        case selectedTaskAcknowledgements, durationsMs, autoStartBreaks, selectedTaskId
        case revision, canonicalTimer
        case history, tasks, serverTime, serverHlcWallMs, serverHlcCounter
        case canonicalHlcWallMs, canonicalHlcCounter, accountIncarnation
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        acknowledgements = try values.decode([Acknowledgement].self, forKey: .acknowledgements)
        taskAcknowledgements = try values.decodeIfPresent([TaskAcknowledgement].self, forKey: .taskAcknowledgements) ?? []
        durationAcknowledgements = try values.decode([DurationAcknowledgement].self, forKey: .durationAcknowledgements)
        autoStartAcknowledgements = try values.decode([AutoStartAcknowledgement].self, forKey: .autoStartAcknowledgements)
        selectedTaskAcknowledgements = try values.decode(
            [SelectedTaskAcknowledgement].self,
            forKey: .selectedTaskAcknowledgements
        )
        durationsMs = try values.decode(DurationValues.self, forKey: .durationsMs)
        autoStartBreaks = try values.decode(Bool.self, forKey: .autoStartBreaks)
        guard values.contains(.selectedTaskId) else {
            throw DecodingError.keyNotFound(
                CodingKeys.selectedTaskId,
                .init(codingPath: values.codingPath, debugDescription: "Sync response requires selectedTaskId.")
            )
        }
        selectedTaskId = try values.decodeIfPresent(String.self, forKey: .selectedTaskId)
        revision = try values.decode(Int64.self, forKey: .revision)
        canonicalTimer = try values.decodeIfPresent(CanonicalTimer.self, forKey: .canonicalTimer)
        history = try values.decode([HistoryItem].self, forKey: .history)
        tasks = try values.decode([FocusTask].self, forKey: .tasks)
        serverTime = try values.decode(Date.self, forKey: .serverTime)
        serverHlcWallMs = try values.decode(Int64.self, forKey: .serverHlcWallMs)
        serverHlcCounter = try values.decode(Int64.self, forKey: .serverHlcCounter)
        accountIncarnation = try values.decodeIfPresent(String.self, forKey: .accountIncarnation)
        canonicalHlc = try CanonicalHeadReceiverRule.decode(
            from: values, wallKey: .canonicalHlcWallMs, counterKey: .canonicalHlcCounter,
            server: CoreHLC(wallMs: serverHlcWallMs, counter: serverHlcCounter)
        )
    }

    var hasValidCanonicalSnapshot: Bool {
        CanonicalSnapshotValidation.isValid(
            timer: canonicalTimer,
            history: history,
            tasks: tasks,
            durations: durationsMs,
            selectedTaskId: selectedTaskId
        )
    }
}

struct BootstrapResponse: CarriesCanonicalHeadPair, Sendable {
    let acknowledgements: [Acknowledgement]
    let taskAcknowledgements: [TaskAcknowledgement]
    let durationAcknowledgements: [DurationAcknowledgement]
    let autoStartAcknowledgements: [AutoStartAcknowledgement]
    let selectedTaskAcknowledgements: [SelectedTaskAcknowledgement]
    let durationsMs: DurationValues
    let autoStartBreaks: Bool
    let selectedTaskId: String?
    let revision: Int64
    let canonicalTimer: CanonicalTimer?
    let history: [HistoryItem]
    let tasks: [FocusTask]
    let serverTime: Date
    let serverHlcWallMs: Int64
    let serverHlcCounter: Int64
    /// Canonical head pair; nil when an older server omits it.
    let canonicalHlc: CoreHLC?

    private enum CodingKeys: String, CodingKey {
        case acknowledgements, taskAcknowledgements, durationAcknowledgements, autoStartAcknowledgements
        case selectedTaskAcknowledgements, durationsMs, autoStartBreaks, selectedTaskId
        case revision, canonicalTimer
        case history, tasks, serverTime, serverHlcWallMs, serverHlcCounter
        case canonicalHlcWallMs, canonicalHlcCounter
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard values.contains(.canonicalTimer), values.contains(.selectedTaskId) else {
            throw DecodingError.keyNotFound(
                values.contains(.canonicalTimer) ? CodingKeys.selectedTaskId : CodingKeys.canonicalTimer,
                DecodingError.Context(
                    codingPath: values.codingPath,
                    debugDescription: "Bootstrap response must include canonicalTimer and selectedTaskId."
                )
            )
        }
        acknowledgements = try values.decode([Acknowledgement].self, forKey: .acknowledgements)
        taskAcknowledgements = try values.decode([TaskAcknowledgement].self, forKey: .taskAcknowledgements)
        durationAcknowledgements = try values.decode([DurationAcknowledgement].self, forKey: .durationAcknowledgements)
        autoStartAcknowledgements = try values.decode([AutoStartAcknowledgement].self, forKey: .autoStartAcknowledgements)
        selectedTaskAcknowledgements = try values.decode(
            [SelectedTaskAcknowledgement].self,
            forKey: .selectedTaskAcknowledgements
        )
        durationsMs = try values.decode(DurationValues.self, forKey: .durationsMs)
        autoStartBreaks = try values.decode(Bool.self, forKey: .autoStartBreaks)
        selectedTaskId = try values.decodeIfPresent(String.self, forKey: .selectedTaskId)
        revision = try values.decode(Int64.self, forKey: .revision)
        canonicalTimer = try values.decodeIfPresent(CanonicalTimer.self, forKey: .canonicalTimer)
        history = try values.decode([HistoryItem].self, forKey: .history)
        tasks = try values.decode([FocusTask].self, forKey: .tasks)
        serverTime = try values.decode(Date.self, forKey: .serverTime)
        serverHlcWallMs = try values.decode(Int64.self, forKey: .serverHlcWallMs)
        serverHlcCounter = try values.decode(Int64.self, forKey: .serverHlcCounter)
        canonicalHlc = try CanonicalHeadReceiverRule.decode(
            from: values, wallKey: .canonicalHlcWallMs, counterKey: .canonicalHlcCounter,
            server: CoreHLC(wallMs: serverHlcWallMs, counter: serverHlcCounter)
        )
    }

    var hasValidCanonicalSnapshot: Bool {
        CanonicalSnapshotValidation.isValid(
            timer: canonicalTimer,
            history: history,
            tasks: tasks,
            durations: durationsMs,
            selectedTaskId: selectedTaskId
        )
    }
}

/// Receiver rule for the canonical HLC head (R55-C14 contract).
///
/// `canonicalHlcWallMs`/`canonicalHlcCounter` cover only operations the server
/// ordered into the workspace. `serverHlc*` also covers the server's physical
/// clock, so installing it as the head hides a never-sent operation queued while
/// the request was in flight. An older server omits the pair; the caller then
/// keeps `serverHlc*` as the head. A malformed pair rejects the whole response,
/// exactly as a malformed `serverHlc*` does. A key with an explicit `null` value
/// counts as present, so `null` fails closed instead of reading as absent. The
/// literal form (no `5.0`, `1e0` or `-0`) is checked on the raw body by
/// `CanonicalHeadLiteralRule` before decoding.
enum CanonicalHeadReceiverRule {
    static func decode<Key: CodingKey>(
        from values: KeyedDecodingContainer<Key>,
        wallKey: Key,
        counterKey: Key,
        server: CoreHLC
    ) throws -> CoreHLC? {
        let hasWall = values.contains(wallKey)
        guard hasWall == values.contains(counterKey) else {
            throw DecodingError.dataCorruptedError(
                forKey: hasWall ? counterKey : wallKey, in: values,
                debugDescription: "canonicalHlcWallMs and canonicalHlcCounter must be present together."
            )
        }
        guard hasWall else { return nil }
        let head = CoreHLC(
            wallMs: try values.decode(Int64.self, forKey: wallKey),
            counter: try values.decode(Int64.self, forKey: counterKey)
        )
        guard WireBounds.containsUnsigned(head.wallMs),
              WireBounds.containsUnsigned(head.counter),
              (head.wallMs, head.counter) <= (server.wallMs, server.counter) else {
            throw DecodingError.dataCorruptedError(
                forKey: wallKey, in: values,
                debugDescription: "Canonical HLC head must be a safe non-negative pair not above serverHlc."
            )
        }
        return head
    }
}

enum CanonicalSnapshotValidation {
    static func isValid(
        timer: CanonicalTimer?,
        history: [HistoryItem],
        tasks: [FocusTask],
        durations: DurationValues,
        selectedTaskId: String?
    ) -> Bool {
        durations.isValid
            && (timer?.isValid ?? true)
            && history.allSatisfy(\.isValid)
            && tasks.allSatisfy(\.isValid)
            && Set(history.map(\.id)).count == history.count
            && Set(history.map(\.timerId)).count == history.count
            && Set(tasks.map(\.id)).count == tasks.count
            && (selectedTaskId == nil || selectedTaskId.flatMap(UUID.init(uuidString:)).map { selected in
                tasks.contains { $0.id == selected }
            } == true)
    }
}

struct HistoryResponse: Decodable, Sendable { let history: [HistoryItem] }

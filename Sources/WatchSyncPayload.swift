import Foundation
import Synchronization

/// WatchConnectivity wire payload shared by the iOS app and the watch app.
/// Primitives only, so the watch target compiles this file without the heavy iOS deps.
/// iOS is the source of truth: it pushes snapshots, the watch sends back commands.
enum WatchSyncKeys {
    static let snapshot = "snapshot"
    static let command = "command"
    static let requestSync = "requestSync"
    static let report = "report"
}

struct WatchTimerRevision: Codable, Equatable, Sendable {
    var timerId: String
    var intentId: String?
    var phase: String
    var status: String
    var plannedDurationMs: Int64
    var elapsedAtAnchorMs: Int64
    var anchorAt: Date
}

struct WatchTaskSummary: Codable, Equatable, Identifiable, Hashable, Sendable {
    var id: String
    var title: String
}

struct WatchTimerSnapshot: Codable, Equatable, Sendable {
    /// TimerPhase rawValue ("focus" | "short_break" | "long_break"); active timer's phase.
    var phase: String
    /// "running" | "paused" | "idle" (no active timer).
    var status: String
    /// Phone-owned monotonic emission order. High 32 bits seed a random
    /// per-install epoch at first emission; low 32 bits count emissions
    /// within the install, so order never depends on the snapshot's
    /// wall-clock `updatedAt` (which can move backward) and two installs
    /// never share an epoch (wall-clock low32 seeds collided).
    /// Defaults 0 so snapshots from older iOS apps still decode; 0 adopts
    /// only over a missing or legacy (0) current snapshot, otherwise it is
    /// treated as stale (see shouldAdoptWatchSnapshot).
    var sequence: UInt64 = 0
    /// Canonical timer id when a timer is active; nil when idle. Lets the
    /// phone reject delayed watch commands aimed at a previous timer.
    /// Defaults nil so snapshots from older iOS apps still decode.
    var timerId: String? = nil
    /// Phone-owned workspace epoch binding deferred settings to the
    /// workspace that was current when the watch built the command
    /// (R52-AP03). Nil for snapshots from older iOS apps; defaults nil so
    /// they still decode.
    var workspaceGeneration: UUID? = nil
    var timerRevision: WatchTimerRevision? = nil
    var plannedDurationMs: Int64
    var elapsedAtAnchorMs: Int64
    var anchorAt: Date
    /// TimerPhase rawValue of the selected phase.
    var selectedPhase: String
    var focusDurationMs: Int64
    var shortBreakDurationMs: Int64
    var longBreakDurationMs: Int64
    var updatedAt: Date
    var openEnded: Bool = false
    /// R55-AP02: the phone refused a command from this Watch and says why.
    /// Nil when nothing was refused, and in snapshots from older iOS apps.
    var commandRefusal: WatchCommandRefusal? = nil

    static let complicationGroup = "group.me.egigoka.pomodorough"
    static let complicationKind = "PomodoroughWatchTimer"
    var longBreakProgress: Int? = nil
    var longBreakProgressDay: DateInterval? = nil
    var upcomingBreak: String? = nil
    var activeTaskTitle: String? = nil
    /// Currently selected (or active focus) task id on the phone, lowercased UUID.
    /// Nil when unassigned or in snapshots from older iOS apps.
    var selectedTaskId: String? = nil
    /// Open tasks the watch can switch between; empty in snapshots from older iOS apps.
    var tasks: [WatchTaskSummary] = []

    var forCache: Self {
        var copy = self
        copy.activeTaskTitle = nil
        copy.selectedTaskId = nil
        copy.tasks = []
        return copy
    }

    enum PhaseCue { case focus, shortBreak, longBreak }

    func phaseCue(after previous: Self?, at now: Date) -> PhaseCue? {
        guard let previous, workspaceGeneration == previous.workspaceGeneration,
              isRunning, let timerId, timerId != previous.timerId,
              abs(now.timeIntervalSince(updatedAt)) < 10,
              abs(now.timeIntervalSince(anchorAt)) < 10, elapsedAtAnchorMs < 10_000,
              remaining(at: now) > 0 else { return nil }
        switch phase {
        case "focus": return .focus
        case "short_break": return .shortBreak
        case "long_break": return .longBreak
        default: return nil
        }
    }

    var isRunning: Bool { status == "running" }
    var isPaused: Bool { status == "paused" }

    func focusProgress(at date: Date) -> Int? {
        guard let longBreakProgress, (0...4).contains(longBreakProgress),
              let longBreakProgressDay,
              longBreakProgressDay == Calendar.current.dateInterval(of: .day, for: date) else { return nil }
        return longBreakProgress
    }

    func durationMs(forPhaseRawValue rawValue: String) -> Int64 {
        switch rawValue {
        case "short_break": shortBreakDurationMs
        case "long_break": longBreakDurationMs
        default: focusDurationMs
        }
    }

    func elapsed(at date: Date) -> TimeInterval {
        let planned = TimeInterval(plannedDurationMs) / 1_000
        let limit = (openEnded && phase == "focus") ? 14_400 : planned
        let anchored = TimeInterval(elapsedAtAnchorMs) / 1_000
        if isRunning {
            return min(limit, anchored + max(0, date.timeIntervalSince(anchorAt)))
        }
        return min(limit, anchored)
    }

    func remaining(at date: Date) -> TimeInterval {
        let planned = TimeInterval(plannedDurationMs) / 1_000
        return max(0, planned - elapsed(at: date))
    }

    func overtime(at date: Date) -> TimeInterval {
        guard openEnded && phase == "focus" else { return 0 }
        let planned = TimeInterval(plannedDurationMs) / 1_000
        return max(0, elapsed(at: date) - planned)
    }

    func isInFlowOvertime(at date: Date) -> Bool {
        guard openEnded && phase == "focus", isRunning || isPaused else { return false }
        let planned = TimeInterval(plannedDurationMs) / 1_000
        return elapsed(at: date) >= planned
    }
}

extension WatchTimerSnapshot {
    // Custom decoding: snapshots from older iOS apps predate the sequence
    // field; the synthesized decoder would throw keyNotFound, so an absent
    // sequence falls back to 0 (legacy, always adopts). Memberwise init is
    // preserved because this lives in an extension, not the struct body.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        phase = try container.decode(String.self, forKey: .phase)
        status = try container.decode(String.self, forKey: .status)
        sequence = try container.decodeIfPresent(UInt64.self, forKey: .sequence) ?? 0
        timerId = try container.decodeIfPresent(String.self, forKey: .timerId)
        workspaceGeneration = try container.decodeIfPresent(UUID.self, forKey: .workspaceGeneration)
        timerRevision = try container.decodeIfPresent(WatchTimerRevision.self, forKey: .timerRevision)
        plannedDurationMs = try container.decode(Int64.self, forKey: .plannedDurationMs)
        elapsedAtAnchorMs = try container.decode(Int64.self, forKey: .elapsedAtAnchorMs)
        anchorAt = try container.decode(Date.self, forKey: .anchorAt)
        selectedPhase = try container.decode(String.self, forKey: .selectedPhase)
        focusDurationMs = try container.decode(Int64.self, forKey: .focusDurationMs)
        shortBreakDurationMs = try container.decode(Int64.self, forKey: .shortBreakDurationMs)
        longBreakDurationMs = try container.decode(Int64.self, forKey: .longBreakDurationMs)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        openEnded = try container.decodeIfPresent(Bool.self, forKey: .openEnded) ?? false
        activeTaskTitle = try container.decodeIfPresent(String.self, forKey: .activeTaskTitle)
        selectedTaskId = try container.decodeIfPresent(String.self, forKey: .selectedTaskId)
        tasks = try container.decodeIfPresent([WatchTaskSummary].self, forKey: .tasks) ?? []
        longBreakProgress = try container.decodeIfPresent(Int.self, forKey: .longBreakProgress)
        longBreakProgressDay = try container.decodeIfPresent(DateInterval.self, forKey: .longBreakProgressDay)
        upcomingBreak = try container.decodeIfPresent(String.self, forKey: .upcomingBreak)
        commandRefusal = try container
            .decodeIfPresent(WatchCommandRefusalWire.self, forKey: .commandRefusal)?
            .refusal
    }
}

struct WatchTimerCommand: Codable, Equatable, Sendable {
    /// Unique command identity for dedupe/diagnostics.
    /// Defaults to a fresh id so commands from older watch apps still decode.
    var id: UUID = UUID()
    /// Target canonical timer id for pause/resume/finish; nil for start,
    /// selectPhase, setDuration and for payloads from older watch apps.
    var timerId: String? = nil
    /// Phone-owned workspace epoch copied from the last snapshot the watch
    /// had adopted when it built the command (R52-AP03). Nil for commands
    /// from older watch apps; defaults nil so they still decode.
    var workspaceGeneration: UUID? = nil
    /// Compare-and-set precondition from the phone's last snapshot.
    var expectedTimerRevision: WatchTimerRevision? = nil
    /// "start" | "pause" | "resume" | "finish" | "selectPhase" | "setDuration" | "selectTask".
    var name: String
    /// TimerPhase rawValue, for selectPhase / setDuration.
    var phase: String?
    /// Minutes, for setDuration.
    var minutes: Int?
    /// Lowercased task UUID for selectTask; nil selects no task.
    var taskId: String? = nil
    var sentAt: Date

    /// Starting later changes the meaning of a tap; only live delivery is allowed.
    var allowsDeferredDelivery: Bool { name != "start" }

    // Explicit memberwise init (a custom init(from:) below suppresses the
    // synthesized one).
    init(
        id: UUID = UUID(),
        timerId: String? = nil,
        expectedTimerRevision: WatchTimerRevision? = nil,
        workspaceGeneration: UUID? = nil,
        name: String,
        phase: String? = nil,
        minutes: Int? = nil,
        taskId: String? = nil,
        sentAt: Date
    ) {
        self.id = id
        self.timerId = timerId
        self.expectedTimerRevision = expectedTimerRevision
        self.workspaceGeneration = workspaceGeneration
        self.name = name
        self.phase = phase
        self.minutes = minutes
        self.taskId = taskId
        self.sentAt = sentAt
    }

    // Custom decoding: keys absent from older watch apps fall back to the
    // defaults above instead of failing the whole command.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        timerId = try container.decodeIfPresent(String.self, forKey: .timerId)
        expectedTimerRevision = try container.decodeIfPresent(WatchTimerRevision.self, forKey: .expectedTimerRevision)
        workspaceGeneration = try container.decodeIfPresent(UUID.self, forKey: .workspaceGeneration)
        name = try container.decode(String.self, forKey: .name)
        phase = try container.decodeIfPresent(String.self, forKey: .phase)
        minutes = try container.decodeIfPresent(Int.self, forKey: .minutes)
        taskId = try container.decodeIfPresent(String.self, forKey: .taskId)
        sentAt = try container.decode(Date.self, forKey: .sentAt)
    }

    static func start(timerId: String? = nil) -> Self {
        Self(id: UUID(), timerId: timerId, name: "start", sentAt: .now)
    }
    static func pause(timerId: String? = nil) -> Self {
        Self(id: UUID(), timerId: timerId, name: "pause", sentAt: .now)
    }
    static func resume(timerId: String? = nil) -> Self {
        Self(id: UUID(), timerId: timerId, name: "resume", sentAt: .now)
    }
    static func finish(timerId: String? = nil) -> Self {
        Self(id: UUID(), timerId: timerId, name: "finish", sentAt: .now)
    }
    static func selectPhase(_ rawValue: String) -> Self {
        Self(id: UUID(), timerId: nil, name: "selectPhase", phase: rawValue, sentAt: .now)
    }
    static func setDuration(minutes: Int, forPhaseRawValue rawValue: String) -> Self {
        Self(id: UUID(), timerId: nil, name: "setDuration", phase: rawValue, minutes: minutes, sentAt: .now)
    }
    static func selectTask(_ taskId: String?) -> Self {
        Self(id: UUID(), timerId: nil, name: "selectTask", taskId: taskId, sentAt: .now)
    }
}

/// Snapshot cache missed on a refresh: no payload, never user content.
struct WatchSnapshotUnavailableError: Error, Sendable {}

/// Unknown command name only: never timer ids, revisions, or snapshots.
/// Fixed taxonomy: unknown input maps to `unknown_command` with a capped
/// UTF-16 length so Sentry groups one issue and no companion content leaks.
struct WatchUnknownCommandError: Error, Sendable {
    static let maxNameLength = 8_192
    let nameLength: Int

    init(name: String) {
        self.nameLength = min(name.count, Self.maxNameLength)
    }

    init(nameLength: Int) {
        self.nameLength = min(max(0, nameLength), Self.maxNameLength)
    }
}

extension WatchUnknownCommandError: LocalizedError {
    // Fixed reason plus capped length: no raw unknown string retained.
    var errorDescription: String? { "unknown_command len=\(nameLength)" }
}

/// Pause refused after current-target validation: bare name only, never
/// timer ids, revisions, or snapshots. Distinct from unknown-command key
/// so transport receipt separates vocabulary from application failure.
struct WatchPauseRefusedError: Error, Sendable {}

extension WatchPauseRefusedError: LocalizedError {
    var errorDescription: String? { "pause" }
}

/// Start refused after commit attempt: bare name only, never timer ids,
/// revisions, or snapshots. Mirrors Pause refusal separation.
struct WatchStartRefusedError: Error, Sendable {}

extension WatchStartRefusedError: LocalizedError {
    var errorDescription: String? { "start" }
}

/// Resume refused after current-target validation: bare name only, never
/// timer ids, revisions, or snapshots. Mirrors Pause refusal separation.
struct WatchResumeRefusedError: Error, Sendable {}

extension WatchResumeRefusedError: LocalizedError {
    var errorDescription: String? { "resume" }
}

/// Finish refused after current-target validation: bare name only, never
/// timer ids, revisions, or snapshots. Mirrors Pause refusal separation.
struct WatchFinishRefusedError: Error, Sendable {}

extension WatchFinishRefusedError: LocalizedError {
    var errorDescription: String? { "finish" }
}

/// Deferred settings refused at a changed workspace epoch: fixed reason
/// only, never generations, timer ids, revisions, or settings content.
/// Distinct from unknown-command so transport receipt separates a stale
/// workspace from unknown vocabulary.
struct WatchStaleWorkspaceError: Error, Sendable {}

extension WatchStaleWorkspaceError: LocalizedError {
    var errorDescription: String? { "stale_workspace" }
}

/// Watch ingest ordering: a delayed refresh reply must not overwrite a
/// newer application-context snapshot adopted earlier. A changed install
/// seed (high 32 bits) always adopts, so a reinstall — or an epoch
/// rollover — can never brick the watch behind a numerically larger
/// pre-reinstall sequence; otherwise the incoming snapshot adopts only
/// when its phone-owned sequence is strictly newer. Legacy snapshots
/// (sequence 0, from iOS apps predating the sequence field) adopt only
/// over a missing or legacy current snapshot: during the upgrade window
/// the watch starts empty and adopts the first legacy snapshot, but once
/// a sequenced snapshot is adopted a legacy 0 is stale and rejected.
/// Tradeoff: downgrading the iOS app to a pre-sequence build leaves the
/// watch pinned on its last sequenced snapshot until its cache is cleared
/// (downgrades are unsupported; reinstall resets the cache). Pure so the
/// macOS/iOS unit-test bundle covers the decision without a watchOS host.
func shouldAdoptWatchSnapshot(
    _ incoming: WatchTimerSnapshot,
    over current: WatchTimerSnapshot?
) -> Bool {
    guard let current else { return true }
    guard current.sequence != 0 else { return true }
    guard incoming.sequence != 0 else { return false }
    guard incoming.installSeed == current.installSeed else { return true }
    return incoming.sequence > current.sequence
}

/// High 32 bits of a phone-owned emission sequence: the per-install epoch.
extension WatchTimerSnapshot {
    var installSeed: UInt32 { UInt32(truncatingIfNeeded: sequence >> 32) }
}

/// Random per-install epoch for phone-owned emission sequences.
/// Never 0, so the "unseeded" sentinel stays unambiguous. SystemRandomNumberGenerator
/// keeps two installs from sharing an epoch (wall-clock low32 seeds collided
/// for installs within the same millisecond). Pure so the macOS/iOS
/// unit-test bundle covers the install-separation property.
func makeWatchInstallSeed() -> UInt32 {
    var generator = SystemRandomNumberGenerator()
    return UInt32.random(in: 1...UInt32.max, using: &generator)
}

/// Next phone-owned emission sequence for an initialized install seed.
/// A saturated counter rolls the install epoch instead of repeating a
/// sequence the watch would reject as stale, keeping emissions strictly
/// monotonic. At the absolute ceiling (seed and counter both saturated)
/// the sequence cannot advance; the caller still reports saturation.
/// Pure so the macOS/iOS unit-test bundle covers the rollover.
func nextWatchSnapshotSequence(
    seed: UInt32,
    count: UInt32
) -> (sequence: UInt64, seed: UInt32, count: UInt32) {
    if count < UInt32.max {
        let count = count + 1
        return ((UInt64(seed) << 32) | UInt64(count), seed, count)
    }
    guard seed < UInt32.max else { return ((UInt64(seed) << 32) | UInt64(count), seed, count) }
    return ((UInt64(seed + 1) << 32) | 1, seed + 1, 1)
}

/// Attaches the phone-owned workspace epoch to settings commands so the
/// phone can reject deferred settings aimed at a previous workspace
/// (R52-AP03). Timer controls keep their revision guard and are untouched.
/// A nil snapshot (or a legacy snapshot without an epoch) leaves a legacy
/// command: live delivery stays accepted, deferred delivery is rejected
/// as stale by the phone. Pure so the macOS/iOS unit-test bundle covers
/// the watch decision without a host.
func stampWatchSettingsCommand(
    _ command: WatchTimerCommand,
    snapshot: WatchTimerSnapshot?
) -> WatchTimerCommand {
    guard ["selectPhase", "setDuration", "selectTask"].contains(command.name) else { return command }
    var stamped = command
    stamped.workspaceGeneration = snapshot?.workspaceGeneration
    return stamped
}

/// Attaches the snapshot's compare-and-set revision to timer controls.
/// Returns nil when no snapshot can ground the control. Pure so the
/// macOS/iOS unit-test bundle covers the watch decision without a host.
func stampWatchTimerControl(
    _ command: WatchTimerCommand,
    snapshot: WatchTimerSnapshot?
) -> WatchTimerCommand? {
    guard ["pause", "resume", "finish"].contains(command.name) else { return command }
    guard let revision = snapshot?.timerRevision,
          revision.timerId == command.timerId else { return nil }
    var stamped = command
    stamped.expectedTimerRevision = revision
    return stamped
}

/// Watch send outcome. Live/queued plans imply clearing commandError;
/// fail plans carry the user-facing failure.
enum WatchCommandSendFailure: String, Equatable, Sendable {
    case notActivated
    case startRequiresConnection
    case ungrounded
    case liveStartUnconfirmed
}

enum WatchCommandSendPlan: Equatable, Sendable {
    case live(WatchTimerCommand)
    case queued(WatchTimerCommand)
    case fail(WatchCommandSendFailure)
}

/// Pure send decision shared by the watch app and unit tests.
func planWatchCommandSend(
    _ command: WatchTimerCommand,
    snapshot: WatchTimerSnapshot?,
    isActivated: Bool,
    isReachable: Bool
) -> WatchCommandSendPlan {
    guard isActivated else { return .fail(.notActivated) }
    guard isReachable || command.allowsDeferredDelivery else {
        return .fail(.startRequiresConnection)
    }
    guard let stamped = stampWatchTimerControl(command, snapshot: snapshot) else {
        return .fail(.ungrounded)
    }
    let bound = stampWatchSettingsCommand(stamped, snapshot: snapshot)
    if isReachable { return .live(bound) }
    return .queued(bound)
}

/// Live-send failure decision: Start never queues, others fall back ordered.
func planWatchCommandSendError(_ command: WatchTimerCommand) -> WatchCommandSendPlan {
    guard command.allowsDeferredDelivery else { return .fail(.liveStartUnconfirmed) }
    return .queued(command)
}

/// Phone-side FIFO for incoming watch commands. Each enqueue chains onto
/// the previous tail, so pause-then-resume applies in arrival order even
/// when the first work suspends. Sendable so nonisolated WC delegates share it.
final class WatchCommandSerialQueue: Sendable {
    private let tail = Mutex<Task<Void, Never>?>(nil)

    func enqueue(_ work: @Sendable @escaping @MainActor () async -> Void) {
        tail.withLock { current in
            let previous = current
            current = Task { @MainActor in
                await previous?.value
                await work()
            }
        }
    }

    func flush() async {
        await tail.withLock { $0 }?.value
    }
}

// Log dedupe shared by iOS/watchOS sync: first failure per key logs,
// repeats stay silent. No Sentry here; keeps flaky-link failures from
// spamming dev logs. Lives in this shared payload file so the macOS/iOS
// unit-test bundle can cover the decision without a watchOS test host.
enum WatchSyncLogDedupe {
    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var seen = Set<String>()
    }

    private static let state = State()

    static func shouldLog(key: String) -> Bool {
        state.lock.withLock {
            guard !state.seen.contains(key) else { return false }
            state.seen.insert(key)
            return true
        }
    }
}

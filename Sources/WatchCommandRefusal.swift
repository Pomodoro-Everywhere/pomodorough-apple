import Foundation

/// R55-AP02: the phone refused a Watch command and says why. The refusal
/// travels in the next timer snapshot and names the refused command, so the
/// Watch explains each refusal once. Shared by the iOS app and the watch app.
struct WatchCommandRefusal: Codable, Equatable, Sendable {
    enum Reason: String, Codable, Sendable {
        /// The phone could not sync before a Finish, so it kept the timer.
        case finishNeedsPhoneSync = "finish_needs_phone_sync"
    }

    var commandId: UUID
    var reason: Reason
}

/// Wire form read by the Watch. A reason this Watch does not know yields no
/// refusal instead of failing the whole snapshot, so a newer phone can add
/// reasons without breaking an older Watch.
struct WatchCommandRefusalWire: Decodable {
    var commandId: UUID
    var reason: String

    var refusal: WatchCommandRefusal? {
        guard let known = WatchCommandRefusal.Reason(rawValue: reason) else { return nil }
        return WatchCommandRefusal(commandId: commandId, reason: known)
    }
}

/// Phone-side record of the last refusal. It belongs to the timer revision
/// the refused command named: once the timer changes, snapshots stop
/// carrying it.
struct WatchCommandRefusalRecord: Equatable, Sendable {
    let refusal: WatchCommandRefusal
    let timerRevision: WatchTimerRevision?

    func refusal(for snapshot: WatchTimerSnapshot) -> WatchCommandRefusal? {
        guard let timerRevision, snapshot.timerRevision == timerRevision else { return nil }
        return refusal
    }
}

/// What the Watch does with the refusal in an adopted snapshot.
enum WatchRefusalNotice: Equatable, Sendable {
    /// A refusal not yet explained: show this text.
    case explain(String)
    /// The refusal was already explained: keep the current alert state.
    case keep
    /// No refusal: clear the alert, as every adopted snapshot did before.
    case clear
}

/// Watch-side memory of explained refusals. A snapshot that repeats an
/// explained refusal (a re-push, a refresh reply) does not show it again.
/// Pure so the iOS/macOS unit-test bundle covers it without a watchOS host.
struct WatchRefusalNotices: Sendable {
    private(set) var explainedCommandId: UUID?

    mutating func notice(for snapshot: WatchTimerSnapshot) -> WatchRefusalNotice {
        guard let refusal = snapshot.commandRefusal else { return .clear }
        guard refusal.commandId != explainedCommandId else { return .keep }
        explainedCommandId = refusal.commandId
        return .explain(Self.explanation(for: refusal.reason))
    }

    static func explanation(for reason: WatchCommandRefusal.Reason) -> String {
        switch reason {
        case .finishNeedsPhoneSync:
            String(localized: "Not finished: iPhone could not sync. Open Pomodorough on your iPhone.")
        }
    }
}

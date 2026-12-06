import Foundation

/// R55-AP02: the timer a gated Watch Finish names, held across its sync.
///
/// The Watch names a timer by its revision in the phone's physical clock,
/// which is the stored trusted (server) time minus the server offset. A
/// server sync resamples that offset, so an unchanged timer gets a new
/// physical anchor. The new anchor cannot be predicted from the offset
/// change: the physical anchor is rebuilt in whole milliseconds and then
/// projected, so it can land a millisecond away from any arithmetic carry.
/// The sync's effect is therefore judged on the stored trusted timer, which
/// a sync leaves untouched unless the timer really changed.
struct WatchFinishTarget: Equatable, Sendable {
    /// The revision the Watch named; the phone showed it before the sync.
    let named: WatchTimerRevision
    /// The stored trusted timer before the sync, as a revision.
    let storedBeforeSync: WatchTimerRevision?

    /// The named timer is still current when the sync left the stored
    /// trusted timer unchanged and the phone still shows the named timer
    /// in every field but the physical anchor. Any other change, including
    /// one from a local command the sync settled, makes it stale.
    func isCurrent(shown: WatchTimerRevision?, stored: WatchTimerRevision?) -> Bool {
        guard stored == storedBeforeSync, var shown else { return false }
        shown.anchorAt = named.anchorAt
        return shown == named
    }
}

extension WatchTimerRevision {
    /// The revision the Watch sees for a timer.
    init(timer: CanonicalTimer) {
        self.init(
            timerId: timer.id,
            intentId: timer.lastIntent?.commandId,
            phase: timer.phase.rawValue,
            status: timer.status.rawValue,
            plannedDurationMs: timer.plannedDurationMs,
            elapsedAtAnchorMs: timer.elapsedAtAnchorMs,
            anchorAt: timer.anchorAt
        )
    }
}

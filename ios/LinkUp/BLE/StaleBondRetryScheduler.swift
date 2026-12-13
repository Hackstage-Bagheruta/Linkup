import Foundation

/// PAIR-ACK-STALE-BOND, review nit 1 (632ae482): when the stale-bond gate refuses a connect that a pairing window
/// needs *right now*, the code had no way to come back — the retry waited for the next ranked pass, which is
/// advert-driven and has no bound (`scheduleRankedPass` is one-shot). In a quiet room, or on the very first
/// `FRIEND_REQ` of the day, that is exactly the field failure: the ACK's 30 s tick away while nothing is scheduled.
///
/// This is the scheduling decision, extracted so it can be tested without a radio: given the failure, the window's
/// deadline and how many attempts are left, when (if ever) should an early retry be queued?
///
/// Contract, all four of the properties the review asked for:
///  * **fires**: a refusal inside the retry interval yields the remaining wait (≤ `retryInterval`);
///  * **never after the window**: no delay is returned once `now` is within `deadlineMargin` of the deadline, or
///    when the earliest possible retry would land past it — the initiator has stopped waiting by then;
///  * **bounded**: no delay once `attemptsUsed >= maxAttempts` (the 3-per-peripheral cap);
///  * **no double-connect**: the delay is only a *wake-up*; the caller re-runs its ordinary connect path, which
///    re-checks the gate, the free slots and `hasNewEligibleFrame`, so a ranked pass that already connected makes
///    the wake-up a no-op.
public enum StaleBondRetryScheduler {
    /// Smallest delay worth scheduling (a wake-up already due is not worth a timer hop).
    public static let minimumDelay: TimeInterval = 0.05

    /// - Returns: the delay to wait before retrying, or `nil` when no retry should be scheduled at all.
    public static func scheduledRetryDelay(
        failedAt: Date?,
        now: Date,
        deadline: Date?,
        retryInterval: TimeInterval,
        deadlineMargin: TimeInterval,
        attemptsUsed: Int,
        maxAttempts: Int
    ) -> TimeInterval? {
        guard let failedAt, let deadline else { return nil }
        guard attemptsUsed < maxAttempts else { return nil }
        let earliest = failedAt.addingTimeInterval(retryInterval)
        let latest = deadline.addingTimeInterval(-deadlineMargin)
        guard now < latest else { return nil }       // the window has effectively closed
        guard earliest <= latest else { return nil } // a retry could not fit inside the window at all
        return max(minimumDelay, earliest.timeIntervalSince(now))
    }
}

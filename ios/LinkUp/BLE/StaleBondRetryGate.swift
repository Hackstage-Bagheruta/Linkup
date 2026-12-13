import Foundation

/// PAIR-ACK-STALE-BOND (632ae482) — the connect gate, extracted so the arithmetic is executable without
/// CoreBluetooth.
///
/// This is **byte-for-byte the predicate `LinkUpBLEManager.isStaleBondBlockingConnect` applied** (the manager now
/// calls this function), so a Linux test measures the thing that ships instead of a copy of it. Reviewers asked
/// three questions that are pure arithmetic, and none of them need a radio to answer:
///
///  * does the urgent retry fit inside the initiator's wait (a `FRIEND_ACK` lives 30 s)?
///  * how many attempts can one urgent window produce?
///  * does the 60 s backoff come back when nothing is urgent (a crowd must not drain the battery)?
public enum StaleBondRetryGate {
    /// `true` ⇒ the caller must NOT start a connection now.
    ///
    /// - Parameters:
    ///   - failedAt: when the last `CBError 14` (`peerRemovedPairingInformation`) was observed, or `nil` if this
    ///     peripheral has no stale-bond history.
    ///   - now: the instant being judged.
    ///   - backoffSeconds: the full stale-bond backoff (`LinkUpBLEManager.pairingErrorBackoffSeconds`, 60 s).
    ///   - urgent: whether any delivery is urgent (`hasUrgentDelivery`, i.e. a `FRIEND_ACK`/`RECEIPT` is queued
    ///     inside its window).
    ///   - urgentRetryInterval: the shortened wait while urgent
    ///     (`LinkUpBLEManager.urgentStaleBondRetryInterval`, 3 s).
    public static func isBlocking(
        failedAt: Date?,
        now: Date,
        backoffSeconds: TimeInterval,
        urgent: Bool,
        urgentRetryInterval: TimeInterval
    ) -> Bool {
        guard let failedAt, now < failedAt.addingTimeInterval(backoffSeconds) else { return false }
        guard urgent else { return true }
        return now.timeIntervalSince(failedAt) < urgentRetryInterval
    }

    /// How many connect attempts the gate can let through inside one urgent window of `windowSeconds`, given a
    /// failure at `failedAt` and a caller that retries as soon as it is allowed. Pure counting, so a test can pin
    /// the storm bound instead of trusting the comment.
    public static func attemptsWithinWindow(
        failedAt: Date,
        windowSeconds: TimeInterval,
        urgentRetryInterval: TimeInterval
    ) -> Int {
        // First permitted attempt at failedAt + urgentRetryInterval; then one per urgentRetryInterval.
        guard windowSeconds > urgentRetryInterval, urgentRetryInterval > 0 else {
            return windowSeconds >= urgentRetryInterval ? 1 : 0
        }
        return Int(((windowSeconds - urgentRetryInterval) / urgentRetryInterval).rounded(.down)) + 1
    }
}

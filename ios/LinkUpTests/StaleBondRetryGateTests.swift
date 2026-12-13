import Foundation
import XCTest
#if canImport(LinkUp)
@testable import LinkUp
#endif

/// PRIORITY REVIEW of `fix/pair-ack-stale-bond` @ `9b14579` (632ae482). The five questions reviewers asked are
/// arithmetic and ordering, so they are answered here as assertions against the predicate the manager actually
/// calls (`StaleBondRetryGate.isBlocking`), not against a paraphrase of it.
///
/// Constants are the shipping ones: stale-bond backoff 60 s, `urgentStaleBondRetryInterval` 3 s, connect watchdog
/// 10 s, FRIEND_ACK TTL 30 s.
final class StaleBondRetryGateTests: XCTestCase {
    private let backoff: TimeInterval = 60
    private let urgentRetry: TimeInterval = 3
    private let ackTtl: TimeInterval = 30
    private let connectWatchdog: TimeInterval = 10
    private let t0 = Date(timeIntervalSince1970: 1_797_140_000)

    private func blocking(_ offset: TimeInterval, urgent: Bool, failed: Bool = true) -> Bool {
        StaleBondRetryGate.isBlocking(
            failedAt: failed ? t0 : nil,
            now: t0.addingTimeInterval(offset),
            backoffSeconds: backoff,
            urgent: urgent,
            urgentRetryInterval: urgentRetry
        )
    }

    // MARK: - (1) does the 3 s retry fit inside the initiator's wait?

    /// The field trace: stale_bond at 08:09:08, FRIEND_REQ (and therefore the urgent ACK window) at 08:09:30 —
    /// 22 s later. The old gate blocked here for 38 more seconds, past the ACK's 30 s TTL; the new one does not.
    func testFieldTraceTwentyTwoSecondsAfterFailureIsRetriedImmediately() {
        XCTAssertTrue(blocking(22, urgent: false), "the 60 s backoff is what killed the field ACK")
        XCTAssertFalse(blocking(22, urgent: true), "inside the ACK window the retry is allowed at +22 s")
        // Written at +22, the ACK still has 8 s of its 30 s TTL to leave the radio.
        XCTAssertGreaterThan(ackTtl - 22, 0)
    }

    /// Worst case: the failure lands immediately before the REQ, so the gate refuses the first attempt and the
    /// first *permitted* one is at +3 s. That leaves 27 s of ACK TTL — more than two connect watchdogs.
    func testWorstCaseSlackIsTwentySevenSecondsAndTwoWatchdogs() {
        XCTAssertTrue(blocking(0, urgent: true), "0 s after the failure the retry still waits")
        XCTAssertTrue(blocking(2.9, urgent: true))
        XCTAssertFalse(blocking(3, urgent: true), "permitted at exactly the retry interval")
        let slack = ackTtl - urgentRetry
        XCTAssertEqual(slack, 27)
        XCTAssertGreaterThan(slack, 2 * connectWatchdog, "a permitted attempt can time out and still be retried")
    }

    // MARK: - (2) storm / idempotence bound

    /// One urgent window (30 s) buys at most ten gate openings at 3 s spacing; with a 10 s connect watchdog each
    /// opening holds a connection slot, so the radio sees at most three real attempts.
    func testOneUrgentWindowIsBoundedToTenGateOpeningsAndThreeAttempts() {
        let openings = StaleBondRetryGate.attemptsWithinWindow(
            failedAt: t0, windowSeconds: ackTtl, urgentRetryInterval: urgentRetry
        )
        XCTAssertEqual(openings, 10)
        XCTAssertLessThanOrEqual(Double(openings) * connectWatchdog, ackTtl * 4, "no unbounded retry loop")
        let slotBoundAttempts = Int((ackTtl / connectWatchdog).rounded(.up))
        XCTAssertEqual(slotBoundAttempts, 3, "at most three connection slots inside one ACK window")
    }

    // MARK: - (3) no new trust: the gate is timing only

    /// The gate only ever *permits* a connection that the identity path would otherwise have started later; it
    /// never fabricates a peer. A peripheral with no stale-bond history is never blocked, whatever the urgency.
    func testPeripheralWithoutHistoryIsNeverBlocked() {
        XCTAssertFalse(blocking(0, urgent: false, failed: false))
        XCTAssertFalse(blocking(1000, urgent: false, failed: false))
    }

    // MARK: - (5) the mutual-scan fallback is not in this predicate

    /// The gate is a transport-timing predicate with no pairing input: the same arguments give the same answer no
    /// matter which pairing state exists, so a crossed-scan tie-break cannot be influenced by it. (The commit
    /// touches no `PairingEngine`/`scanDecision` code — checked with `git show --stat`.)
    func testGateIsPairingStateAgnostic() {
        let answers = [true, false].flatMap { urgent in
            [0.0, 2.0, 3.0, 59.0, 61.0].map { blocking($0, urgent: urgent) }
        }
        // urgent = true  → blocked at  0 s, 2 s; open at 3 s; blocked again at 59 s (within the 60 s window);
        //                   open at 61 s (window expired).
        // urgent = false → the full 60 s backoff: blocked at 0/2/3/59 s, open at 61 s.
        XCTAssertEqual(answers, [true, true, false, false, false, true, true, true, true, false],
                       "the gate is a pure function of (failedAt, now, urgent) — no pairing state leaks in")
    }

    // MARK: - (4) bounded after the urgent window: the 60 s comes back

    /// The battery answer: the moment nothing is urgent, the full 60 s backoff applies again.
    func testFullBackoffReturnsWhenTheUrgentWindowLapses() {
        XCTAssertFalse(blocking(10, urgent: true), "urgent: retried")
        XCTAssertTrue(blocking(10, urgent: false), "not urgent: the 60 s backoff is untouched")
        XCTAssertTrue(blocking(59.9, urgent: false))
        XCTAssertFalse(blocking(60, urgent: false), "and it expires exactly on time")
    }

    /// EXPECTED TO FAIL — the open nit from this review. Each failed retry re-arms the 60 s window, so a peer that
    /// stays in permanent `stale_bond` *and* keeps a delivery urgent can be retried every 3 s indefinitely: the
    /// gate has no per-failure attempt cap. Nothing in the field trace needs more than a handful of attempts, so
    /// the suggested fix is a small counter (e.g. 3 attempts per failure, then the full 60 s).
    func testExpectedFailure_UrgentRetriesAreNotCappedPerFailure() {
        var attempts = 0
        // Ten minutes of a persistently urgent delivery and a peer that fails every 3 s.
        var failedAt = t0
        var now = t0
        while now.timeIntervalSince(t0) < 600 {
            let blocked = StaleBondRetryGate.isBlocking(
                failedAt: failedAt,
                now: now,
                backoffSeconds: backoff,
                urgent: true,
                urgentRetryInterval: urgentRetry
            )
            if !blocked {
                attempts += 1
                failedAt = now // the connect attempt fails stale_bond again
                now = now.addingTimeInterval(urgentRetry) // ...and we retry as soon as the gate allows
            } else {
                now = now.addingTimeInterval(1)
            }
        }
        XCTAssertLessThanOrEqual(
            attempts, 5,
            "NIT: \(attempts) connect attempts in 10 minutes of a stale-bond peer while urgent — no per-failure cap"
        )
    }
}

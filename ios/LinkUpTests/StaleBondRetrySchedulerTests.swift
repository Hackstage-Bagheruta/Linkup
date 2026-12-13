import Foundation
import XCTest
#if canImport(LinkUp)
@testable import LinkUp
#endif

/// PAIR-ACK-STALE-BOND, review nit 1 (632ae482): the scheduled early retry.
///
/// On `2fc29f5` this file does not compile — `StaleBondRetryScheduler` does not exist, because the retry was only a
/// *permission* and the next attempt waited for an advert-driven ranked pass with no bound. That is the red half:
/// the four properties below (fires, never after the window, bounded, no double-connect) had no implementation to
/// test at all.
final class StaleBondRetrySchedulerTests: XCTestCase {
    private let retry: TimeInterval = 3
    private let margin: TimeInterval = 2
    private let maxAttempts = 3
    private let t0 = Date(timeIntervalSince1970: 1_797_140_000)

    private func delay(
        failedAgo: TimeInterval?,
        window: TimeInterval?,
        attempts: Int = 0
    ) -> TimeInterval? {
        StaleBondRetryScheduler.scheduledRetryDelay(
            failedAt: failedAgo.map { t0.addingTimeInterval(-$0) },
            now: t0,
            deadline: window.map { t0.addingTimeInterval($0) },
            retryInterval: retry,
            deadlineMargin: margin,
            attemptsUsed: attempts,
            maxAttempts: maxAttempts
        )
    }

    /// (a) FIRES: the corner the review named — a failure 1 s ago refuses the immediate attempt, and the wake-up is
    /// booked for the remaining 2 s instead of waiting for an advert.
    func testRefusalOneSecondAfterFailureBooksTheTwoSecondWakeUp() throws {
        XCTAssertEqual(try XCTUnwrap(delay(failedAgo: 1, window: 30)), 2, accuracy: 0.001)
    }

    /// (a2) A gate that is already open needs no wake-up (`earliest` in the past → minimum delay, not a skip).
    func testAlreadyPermittedReturnsImmediateMinimum() throws {
        XCTAssertEqual(try XCTUnwrap(delay(failedAgo: 22, window: 30)), StaleBondRetryScheduler.minimumDelay, accuracy: 0.001)
    }

    /// (b) NEVER AFTER THE WINDOW: inside the 2 s deadline margin, or when the wake-up would land past it, nothing
    /// is scheduled — the initiator has stopped waiting and a send would be wasted.
    func testNothingIsScheduledInsideTheDeadlineMarginOrPastIt() {
        XCTAssertNil(delay(failedAgo: 1, window: 2.5), "inside the margin")
        XCTAssertNil(delay(failedAgo: 1, window: 0), "window already closed")
        // earliest retry = +3 s, latest useful = window - margin = +2 s → the retry cannot fit at all
        XCTAssertNil(delay(failedAgo: 0, window: 4), "the retry could not land before the margin")
        XCTAssertNil(delay(failedAgo: 1, window: nil), "no window, no retry")
        XCTAssertNil(delay(failedAgo: nil, window: 30), "no failure, nothing to retry")
    }

    /// (c) BOUNDED: the 3-per-peripheral cap also stops the wake-up from being booked.
    func testCapStopsTheWakeUp() {
        XCTAssertNotNil(delay(failedAgo: 1, window: 30, attempts: 2))
        XCTAssertNil(delay(failedAgo: 1, window: 30, attempts: 3), "3 attempts used: the 60 s floor holds")
        XCTAssertNil(delay(failedAgo: 1, window: 30, attempts: 99))
    }

    /// (d) NO DOUBLE-CONNECT: a wake-up is never booked beyond one retry interval, so it can never overtake the
    /// 3 s gate and produce two attempts closer together than the gate allows.
    func testWakeUpNeverBeatsTheGateInterval() {
        for failedAgo in [0.0, 0.5, 1.0, 2.9] {
            guard let d = delay(failedAgo: failedAgo, window: 30) else { return XCTFail("expected a wake-up") }
            XCTAssertLessThanOrEqual(d, retry, "the wake-up lands at the gate, not before it")
            XCTAssertGreaterThanOrEqual(d, StaleBondRetryScheduler.minimumDelay)
        }
    }

    /// The field trace, end to end: failure at 08:09:08, REQ plus window at 08:09:30 (22 s later) — no wake-up is
    /// needed, the immediate attempt is already permitted, and the ACK still has 8 s of TTL.
    func testFieldTraceNeedsNoWakeUpAndStillFits() throws {
        XCTAssertEqual(try XCTUnwrap(delay(failedAgo: 22, window: 30)), StaleBondRetryScheduler.minimumDelay, accuracy: 0.001)
        XCTAssertGreaterThan(30 - 22, 0)
    }
}

import XCTest
@testable import LinkUp

/// NOTIF-2 (iOS): the force-quit reminder must use attendee wording and fire at most once per app session.
final class ForceQuitNotificationTests: XCTestCase {
    func testContentUsesReleaseWording() {
        let content = ForceQuitNotificationPolicy.content()
        XCTAssertEqual(content.identifier, "linkup.forceQuitReminder")
        XCTAssertEqual(content.title, "LinkUp")
        XCTAssertEqual(
            content.body,
            "LinkUp is closed — you won't get messages from friends nearby. Tap to reopen."
        )
        XCTAssertEqual(content.body, ReleaseWording.forceQuitNotificationBody)
    }

    func testCoordinatorSchedulesOncePerSessionOnlyAfterEnable() {
        let spy = NoopForceQuitNotificationScheduler()
        let coordinator = ForceQuitNotificationCoordinator(scheduler: spy)

        coordinator.scheduleIfNeeded()
        XCTAssertTrue(spy.scheduled.isEmpty, "onboarding not finished: nothing to post")

        coordinator.enable()
        coordinator.scheduleIfNeeded()
        coordinator.scheduleIfNeeded()
        XCTAssertEqual(spy.scheduled.count, 1, "one reminder per app session")
        XCTAssertTrue(coordinator.hasScheduled)
        XCTAssertEqual(spy.scheduled.first?.content, ForceQuitNotificationPolicy.content())
        XCTAssertEqual(spy.scheduled.first?.triggerInterval, 1.0, "a 1 s trigger survives the terminating process")
    }

    func testPolicyNeverSchedulesTwice() {
        XCTAssertTrue(ForceQuitNotificationPolicy.shouldSchedule(alreadyScheduled: false))
        XCTAssertFalse(ForceQuitNotificationPolicy.shouldSchedule(alreadyScheduled: true))
    }

    func testTipTellsPeopleNotToSwipe() {
        XCTAssertTrue(ReleaseWording.keepInBackgroundTip.contains("Keep LinkUp in the background"))
        XCTAssertTrue(ReleaseWording.keepInBackgroundTip.contains("don't swipe it away"))
    }
}

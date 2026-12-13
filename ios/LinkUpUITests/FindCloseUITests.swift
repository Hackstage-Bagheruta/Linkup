import XCTest

/// FIND-X-BUTTON-HANG (task `aeb2124f`): the half of the "the X does nothing / the screen hangs" fix that only a
/// running app can prove.
///
/// `tools/ios/find_close_tests.sh` proves the numbers and the order on a Linux host (see
/// `ios/LinkUpTests/FindCloseTests.swift`): a 28 pt glyph is not a 44 pt target, and `AppState.stopFind()` publishes
/// the state before it defers the NI/CoreMotion teardown. What it cannot see is SwiftUI. These three cases close that
/// gap on the Mac lane and nothing else:
///
///  1. the X is laid out at the minimum target, and
///  2. ONE tap dismisses the cover — not two, not "after a beat", and
///  3. a tap that lands ~15 pt off the glyph centre still counts, which is the field miss that started this.
///
/// Same seed as `Radar6UITests`: `-LinkUpUITestRadar6` makes Ana a GPS friend ~18 m away with no BLE and no prompts.
/// Run with: `xcodebuild test -scheme LinkUp -only-testing:LinkUpUITests/FindCloseUITests -destination
/// 'platform=iOS,name=<phone>'` — a simulator is enough for cases 1-3; the device half is the log line in
/// `docs/ops/FIND-CLOSE-BUTTON.md` §4.
final class FindCloseUITests: XCTestCase {
    private let ana = "a1a1a1a1a1a1a1a1"
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-LinkUpUITestRadar6", "-linkup.radar3.promptSeen.v1", "YES"]
        app.launch()
    }

    /// Opens Find on Ana and returns the close button, failing the test if the cover never appeared.
    private func openFind() -> XCUIElement {
        let row = app.buttons["radar.friend.\(ana)"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        app.buttons["radar.find.\(ana)"].tap()
        let close = app.buttons["find.close"]
        XCTAssertTrue(close.waitForExistence(timeout: 8), "Find did not open")
        return close
    }

    /// The control must be a 44 pt target in the running layout, not just in the source.
    func testCloseButtonIsAtLeast44Points() {
        let close = openFind()
        XCTAssertGreaterThanOrEqual(close.frame.width, 44, "the X must be laid out at the minimum tap target")
        XCTAssertGreaterThanOrEqual(close.frame.height, 44, "the X must be laid out at the minimum tap target")
        XCTAssertGreaterThanOrEqual(app.buttons["find.minimize"].frame.height, 44,
                                    "the chevron sits next to the X and had the same defect")
    }

    /// ONE tap closes Find. Before the fix this needed a second tap whenever the teardown blocked the frame, so a
    /// retry here is exactly the regression.
    func testOneTapClosesFind() {
        let close = openFind()
        let started = Date()
        close.tap()
        XCTAssertTrue(app.buttons["radar.friend.\(ana)"].waitForExistence(timeout: 2),
                      "one tap on the X must return to the friend list")
        XCTAssertFalse(close.exists)
        // Generous, because the cover animates: the report was "nothing happened at all", not "slow".
        XCTAssertLessThan(Date().timeIntervalSince(started), 2.5)
    }

    /// A tap 15 pt BELOW the glyph centre: the realistic one-handed/thumb miss that the 28 pt glyph rejected.
    /// Against the old layout this case fails (nothing closes); it passes only with the 44 pt frame.
    func testATapOffTheGlyphCentreStillCloses() {
        let close = openFind()
        let offCentre = close.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .withOffset(CGVector(dx: 0, dy: 15))
        offCentre.tap()
        XCTAssertTrue(app.buttons["radar.friend.\(ana)"].waitForExistence(timeout: 2),
                      "a tap 15 pt off the glyph centre must still close Find")
    }
}

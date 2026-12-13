import XCTest

/// RADAR-6b (9ba33e47) / FIND-COMPASS (a72003be): friend list → Find (or card → Find) → exit.
/// `-LinkUpUITestRadar6` (DEBUG) seeds Ana with GPS (~18 m) and Bob over Bluetooth only; no BLE, no prompts.
final class Radar6UITests: XCTestCase {
    private let ana = "a1a1a1a1a1a1a1a1"
    private let bob = "b2b2b2b2b2b2b2b2"
    private let cleo = "c3c3c3c3c3c3c3c3"
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        // Argument-domain default: the RADAR-3 share prompt is already answered, so no alert covers the radar.
        app.launchArguments = ["-LinkUpUITestRadar6", "-linkup.radar3.promptSeen.v1", "YES"]
        app.launch()
    }

    /// FIND-COMPASS (a72003be): the radar canvas is gone — a friend list with honest labels and a Find button
    /// per friend. Ana (~18 m, accurate GPS) gets the arrow after the 2-tick enter hysteresis.
    func testListRowFindShowsArrowThenExit() {
        let row = app.buttons["radar.friend.\(ana)"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertTrue(row.label.contains("Ana"))
        XCTAssertTrue(row.label.contains("m"))
        XCTAssertFalse(app.buttons["radar.point.\(ana)"].exists, "no radar canvas")
        XCTAssertFalse(app.otherElements["radar.range"].exists, "no radar canvas")
        app.buttons["radar.find.\(ana)"].tap()

        XCTAssertTrue(app.images["find.arrow"].waitForExistence(timeout: 8))
        XCTAssertEqual(app.staticTexts["find.name"].label, "Ana")
        XCTAssertTrue(app.staticTexts["find.distance"].exists)
        XCTAssertTrue(app.staticTexts["find.precision"].label.contains("±"))
        XCTAssertFalse(app.staticTexts["find.lookAround"].exists)
        // FIND-WARMTH (d4b9c76f): Ana ~18 m by GPS → level by distance "Warm" under the arrow.
        let anaLevel = app.staticTexts["find.levelTitle"]
        XCTAssertTrue(anaLevel.waitForExistence(timeout: 5))
        XCTAssertEqual(anaLevel.label, "Warm")
        app.buttons["find.close"].tap()

        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["find.close"].exists)
    }

    /// Bob is Bluetooth-only at ~8 m: a list row (no geometry) → "Look around" + the warmth level, never an arrow.
    func testBluetoothOnlyRowCardThenFindIsLookAround() {
        let row = app.buttons["radar.friend.\(bob)"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertTrue(row.label.contains("Nearby, no direction"))
        row.tap()

        let find = app.buttons["radar.card.find"]
        XCTAssertTrue(find.waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["radar.card.name"].label, "Bob")
        find.tap()

        XCTAssertTrue(app.staticTexts["find.lookAround"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["find.lookAround"].label, "Look around")
        XCTAssertTrue(app.images["find.level"].exists)
        XCTAssertEqual(app.staticTexts["find.levelTitle"].label, "Hot")
        XCTAssertFalse(app.staticTexts["Warmer"].exists)
        XCTAssertFalse(app.staticTexts["Colder"].exists)
        sleep(3) // several compass ticks: a list row never enters the arrow
        XCTAssertFalse(app.images["find.arrow"].exists)
        app.buttons["find.close"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
    }

    /// RADAR-PRECISION F2/F3 (5151407c): Cleo is ~4 m away with an 18 m fix → "close by" (no halo number) and,
    /// in Find, "Look around" — the bearing is unknown, so no arrow ever.
    func testUnknownBearingFriendIsLookAroundNotArrow() {
        let row = app.buttons["radar.friend.\(cleo)"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertTrue(row.label.contains("Cleo"))
        XCTAssertTrue(row.label.contains("close by"))
        XCTAssertFalse(row.label.contains("close by ("), "the halo is not a distance")
        app.buttons["radar.find.\(cleo)"].tap()

        XCTAssertTrue(app.staticTexts["find.lookAround"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["find.directionUnknown"].exists)
        sleep(3)
        XCTAssertFalse(app.images["find.arrow"].exists)
        app.buttons["find.close"].tap()
    }
}

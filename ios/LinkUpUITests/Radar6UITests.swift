import XCTest

/// RADAR-6b (9ba33e47): tap a friend (point or "no direction" row) → card → Find → exit.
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

    func testPointTapOpensCardThenFindThenExit() {
        let point = app.buttons["radar.point.\(ana)"]
        XCTAssertTrue(point.waitForExistence(timeout: 10))
        // r6: GPS friend is a POINT with a distance label, never a "?" ring.
        XCTAssertTrue(point.label.contains("Ana"))
        XCTAssertTrue(point.label.contains("m"))
        XCTAssertFalse(app.staticTexts["?"].exists)
        point.tap()

        let find = app.buttons["radar.card.find"]
        XCTAssertTrue(find.waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["radar.card.name"].label, "Ana")
        XCTAssertTrue(app.staticTexts["radar.card.distance"].label.contains("m"))
        find.tap()

        XCTAssertTrue(app.images["find.arrow"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["find.name"].label, "Ana")
        XCTAssertTrue(app.staticTexts["find.distance"].exists)
        // FIND-WARMTH (d4b9c76f): Ana ~18 m by GPS → level by distance "Warm" under the arrow.
        let anaLevel = app.staticTexts["find.levelTitle"]
        XCTAssertTrue(anaLevel.waitForExistence(timeout: 5))
        XCTAssertEqual(anaLevel.label, "Warm")
        app.buttons["find.close"].tap()

        XCTAssertTrue(point.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["find.close"].exists)
    }

    func testNoDirectionRowOpensCardThenFindWarmthLevel() {
        let row = app.buttons["radar.nodir.\(bob)"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertTrue(row.label.contains("Nearby, no direction"))
        // RSSI-only friend is listed, not plotted.
        XCTAssertFalse(app.buttons["radar.point.\(bob)"].exists)
        row.tap()

        let find = app.buttons["radar.card.find"]
        XCTAssertTrue(find.waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["radar.card.name"].label, "Bob")
        find.tap()

        // FIND-WARMTH (d4b9c76f): Bob is Bluetooth-only at ~8 m → the main state is the level "Hot" (by distance),
        // never "Warmer" / "Colder" from RSSI noise.
        XCTAssertTrue(app.images["find.level"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.images["find.arrow"].exists)
        XCTAssertEqual(app.staticTexts["find.levelTitle"].label, "Hot")
        XCTAssertFalse(app.staticTexts["Warmer"].exists)
        XCTAssertFalse(app.staticTexts["Colder"].exists)
        app.buttons["find.close"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
    }

    /// RADAR-PRECISION F2/F3 (5151407c): Cleo is ~4 m away with an 18 m fix → "close by" with no halo number, on
    /// the centre "direction unknown" marker; Find shows no arrow and suggests the 360° turn.
    func testUnknownBearingFriendIsNotDrawnAtABearing() {
        let marker = app.buttons["radar.unknownBearing.\(cleo)"]
        XCTAssertTrue(marker.waitForExistence(timeout: 10))
        XCTAssertTrue(marker.label.contains("Cleo"))
        XCTAssertTrue(marker.label.contains("close by"))
        XCTAssertTrue(marker.label.contains("direction unknown"))
        XCTAssertFalse(marker.label.contains("close by ("), "the halo is not a distance")
        XCTAssertFalse(app.buttons["radar.point.\(cleo)"].exists)
        marker.tap()

        let find = app.buttons["radar.card.find"]
        XCTAssertTrue(find.waitForExistence(timeout: 5))
        find.tap()
        XCTAssertTrue(app.staticTexts["find.directionUnknown"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.images["find.arrow"].exists)
        app.buttons["find.close"].tap()
    }
}

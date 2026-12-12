import XCTest

/// RADAR-6b (9ba33e47): tap a friend (point or "no direction" row) → card → Find → exit.
/// `-LinkUpUITestRadar6` (DEBUG) seeds Ana with GPS (~18 m) and Bob over Bluetooth only; no BLE, no prompts.
final class Radar6UITests: XCTestCase {
    private let ana = "a1a1a1a1a1a1a1a1"
    private let bob = "b2b2b2b2b2b2b2b2"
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
        app.buttons["find.close"].tap()

        XCTAssertTrue(point.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["find.close"].exists)
    }

    func testNoDirectionRowOpensCardThenFindWarmerColder() {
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

        XCTAssertTrue(app.images["find.trend"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.images["find.arrow"].exists)
        app.buttons["find.close"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
    }
}

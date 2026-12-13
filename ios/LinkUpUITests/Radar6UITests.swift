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
        // COMPASS tab (2026-12-13): arrow + approximate remaining distance, no warmth level / flame.
        XCTAssertTrue(app.staticTexts["find.distance"].label.hasPrefix("~"))
        // FIND-DISTANCE-TRUTH (727cf0a4, human lead 2026-12-14): Find carries NO sigma copy. The "Precision: ±N m"
        // line and the "arrow ±N°" line are gone; the sigma only gates whether an arrow may be drawn
        // (`FindCompass.maxWedgeDeg`) and is printed on the DEBUG diagnostics line (`find.measuredDebug`).
        XCTAssertFalse(app.staticTexts["find.precision"].exists, "no ±sigma copy in Find")
        XCTAssertFalse(app.staticTexts["find.wedge"].exists, "no ±wedge-degree copy in Find")
        XCTAssertFalse(app.staticTexts["find.lookAround"].exists)
        XCTAssertFalse(app.staticTexts["find.levelTitle"].exists)
        XCTAssertFalse(app.images["find.level"].exists)
        app.buttons["find.close"].tap()

        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["find.close"].exists)
    }

    /// Bob is Bluetooth-only at ~8 m: a list row (no geometry) → "Direction unknown here" + distance, never an arrow.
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
        XCTAssertEqual(app.staticTexts["find.lookAround"].label, "Direction unknown here")
        XCTAssertTrue(app.staticTexts["find.distance"].label.contains("m"))
        XCTAssertFalse(app.images["find.level"].exists, "no flame")
        XCTAssertFalse(app.staticTexts["find.levelTitle"].exists, "no warmth level")
        XCTAssertFalse(app.staticTexts["Warmer"].exists)
        XCTAssertFalse(app.staticTexts["Colder"].exists)
        sleep(3) // several compass ticks: a list row never enters the arrow
        XCTAssertFalse(app.images["find.arrow"].exists)
        app.buttons["find.close"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
    }

    /// RADAR-PRECISION F2/F3 (5151407c): Cleo is ~4 m away with an 18 m fix → "close by" (no halo number) and,
    /// in Find, "Direction unknown here" — the bearing is unknown, so no arrow ever.
    func testUnknownBearingFriendIsLookAroundNotArrow() {
        let row = app.buttons["radar.friend.\(cleo)"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertTrue(row.label.contains("Cleo"))
        XCTAssertTrue(row.label.contains("close by"))
        XCTAssertFalse(row.label.contains("close by ("), "the halo is not a distance")
        app.buttons["radar.find.\(cleo)"].tap()

        XCTAssertTrue(app.staticTexts["find.lookAround"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["find.lookAround"].label, "Direction unknown here")
        XCTAssertEqual(app.staticTexts["find.distance"].label, "close by")
        sleep(3)
        XCTAssertFalse(app.images["find.arrow"].exists)
        app.buttons["find.close"].tap()
    }

    /// COMPASS tab (human lead 2026-12-13): the tab is "Compass"; idle dial = north only + "Tap Find on a friend";
    /// with Find minimised the dial shows the friend (arrow only in the arrow state) and reopens Find on tap.
    func testCompassTabDialIdleThenFind() {
        XCTAssertTrue(app.tabBars.buttons["Compass"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.tabBars.buttons["Radar"].exists)
        XCTAssertTrue(app.navigationBars["COMPASS"].exists)
        let dial = app.descendants(matching: .any)["compass.dial"]
        XCTAssertTrue(dial.waitForExistence(timeout: 5))
        XCTAssertTrue(dial.label.contains("Tap Find on a friend"))

        app.buttons["radar.find.\(ana)"].tap()
        XCTAssertTrue(app.images["find.arrow"].waitForExistence(timeout: 8))
        app.buttons["find.minimize"].tap()
        XCTAssertTrue(dial.waitForExistence(timeout: 5))
        XCTAssertTrue(dial.label.contains("Finding Ana"))
        XCTAssertFalse(dial.label.contains("Tap Find on a friend"))
        dial.tap()
        XCTAssertTrue(app.images["find.arrow"].waitForExistence(timeout: 5))
        app.buttons["find.close"].tap()
        XCTAssertTrue(dial.waitForExistence(timeout: 5))
        XCTAssertTrue(dial.label.contains("Tap Find on a friend"))

        // Bluetooth-only Bob: the dial never draws an arrow, the caption carries the Find text.
        app.buttons["radar.find.\(bob)"].tap()
        XCTAssertTrue(app.staticTexts["find.lookAround"].waitForExistence(timeout: 5))
        app.buttons["find.minimize"].tap()
        XCTAssertTrue(dial.waitForExistence(timeout: 5))
        XCTAssertTrue(dial.label.contains("Direction unknown here"))
    }
}

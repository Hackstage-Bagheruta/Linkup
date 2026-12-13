import XCTest

/// LOC-ASSIST phase 1 (0fff0301): no own GPS inside Sala Halo, two friends heard strongly →
/// the map shows "Approximate, via nearby friends" and the venue picker auto-selects Sala Halo.
/// `-LinkUpUITestLocAssist` (DEBUG) seeds the friends; no BLE, no location prompt.
final class LocAssistUITests: XCTestCase {
    func testMapShowsApproximatePositionAndSelectsHalo() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-LinkUpUITestLocAssist", "-linkup.radar3.promptSeen.v1", "YES"]
        app.launch()

        app.tabBars.buttons["Stages"].tap()
        let mapSegment = app.segmentedControls.buttons["Map"]
        XCTAssertTrue(mapSegment.waitForExistence(timeout: 10))
        mapSegment.tap()

        let picker = app.buttons["map.venuePicker"]
        XCTAssertTrue(picker.waitForExistence(timeout: 15))
        XCTAssertTrue(picker.label.contains("Sala Halo"), "venue auto-selected from the assisted position: \(picker.label)")

        let dot = app.descendants(matching: .any)["map.assistedPosition"]
        XCTAssertTrue(dot.waitForExistence(timeout: 15))
        // MapLibre may expose the annotation title ("Approximate, via nearby friends") instead of the view's
        // longer label ("You are here, approximately: …"); both say it is approximate, never a GPS fix.
        XCTAssertTrue(dot.label.lowercased().contains("approximate"), dot.label)
    }
}

import XCTest

/// LOC-ASSIST phase 1 (0fff0301): no own GPS inside Sala Halo, two friends heard strongly →
/// the map shows "Approximate, via nearby friends" and the venue picker auto-selects Sala Halo.
/// `-LinkUpUITestLocAssist` (DEBUG) seeds the friends; no BLE, no location prompt.
final class LocAssistUITests: XCTestCase {
    /// = `LocAssistWording.label` (docs/spec/LOC-ASSIST.md).
    static let assistedLabel = "Approximate position, via nearby friends"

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
        // Same string as LocAssistWording.label (UI tests cannot import the app module): caption, annotation
        // title and accessibility label are one constant, so MapLibre exposes it whichever it picks.
        XCTAssertEqual(dot.label, Self.assistedLabel)
    }
}

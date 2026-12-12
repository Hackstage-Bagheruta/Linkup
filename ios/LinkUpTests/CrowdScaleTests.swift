import SwiftUI
import XCTest
@testable import LinkUp

/// CROWD-COLORS: level -> colour / label and queue minutes -> colour.
final class CrowdScaleTests: XCTestCase {
    func testLevelToColour() {
        XCTAssertEqual(CrowdScale.color(forLevel: 0), CrowdScale.green)
        XCTAssertEqual(CrowdScale.color(forLevel: 1), CrowdScale.green)
        XCTAssertEqual(CrowdScale.color(forLevel: 2), CrowdScale.yellow)
        XCTAssertEqual(CrowdScale.color(forLevel: 3), CrowdScale.orange)
        XCTAssertEqual(CrowdScale.color(forLevel: 4), CrowdScale.red)
    }

    func testOutOfRangeLevelsAreClamped() {
        XCTAssertEqual(CrowdScale.clampedLevel(-3), 0)
        XCTAssertEqual(CrowdScale.clampedLevel(9), 4)
        XCTAssertEqual(CrowdScale.color(forLevel: -1), CrowdScale.green)
        XCTAssertEqual(CrowdScale.color(forLevel: 7), CrowdScale.red)
    }

    func testLevelLabels() {
        XCTAssertEqual((0...4).map(CrowdScale.label(forLevel:)), ["Quiet", "Easy", "Busy", "Crowded", "Packed"])
    }

    func testQueueMinutesToColour() {
        XCTAssertEqual(CrowdScale.color(forQueueMinutes: 0), CrowdScale.green)
        XCTAssertEqual(CrowdScale.color(forQueueMinutes: 4), CrowdScale.green)
        XCTAssertEqual(CrowdScale.color(forQueueMinutes: 5), CrowdScale.yellow)
        XCTAssertEqual(CrowdScale.color(forQueueMinutes: 14), CrowdScale.yellow)
        XCTAssertEqual(CrowdScale.color(forQueueMinutes: 15), CrowdScale.orange)
        XCTAssertEqual(CrowdScale.color(forQueueMinutes: 29), CrowdScale.orange)
        XCTAssertEqual(CrowdScale.color(forQueueMinutes: 30), CrowdScale.red)
        XCTAssertEqual(CrowdScale.color(forQueueMinutes: 120), CrowdScale.red)
    }

    func testCrowdTokensMatchDoc() {
        func hex(_ c: Color) -> [Int] {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            UIColor(c).getRed(&r, green: &g, blue: &b, alpha: &a)
            return [r, g, b].map { Int(($0 * 255).rounded()) }
        }
        XCTAssertEqual(hex(LUColor.crowd0), [0x00, 0xFF, 0x00])
        XCTAssertEqual(hex(LUColor.crowd1), [0x00, 0xFF, 0x00])
        XCTAssertEqual(hex(LUColor.crowd2), [0xFF, 0xE1, 0x4D])
        XCTAssertEqual(hex(LUColor.crowd3), [0xFF, 0x9F, 0x1C])
        XCTAssertEqual(hex(LUColor.crowd4), [0xFF, 0x3B, 0x30])
    }
}

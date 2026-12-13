import Foundation
import XCTest
@testable import LinkUp

/// COMPASS tab (human lead 2026-12-13): the dial follows the Find screen's gating — only `FindCompass.Screen.arrow`
/// draws a friend arrow — and the Find distance is "approximate remaining distance".
final class CompassDialTests: XCTestCase {
    func testIdleShowsNorthOnlyAndHint() {
        let m = CompassDialModel.make(findFriendName: nil, screen: .arrow(deg: 30), distance: "~18 m")
        XCTAssertNil(m.arrowDeg, "no friend arrow without a Find")
        XCTAssertNil(m.friendName)
        XCTAssertFalse(m.findActive)
        XCTAssertEqual(m.caption, "Tap Find on a friend")
    }

    func testArrowOnlyForArrowScreen() {
        let arrow = CompassDialModel.make(findFriendName: "Ana", screen: .arrow(deg: 30), distance: "~18 m")
        XCTAssertEqual(arrow.arrowDeg, 30)
        XCTAssertEqual(arrow.caption, "~18 m")
        XCTAssertTrue(arrow.findActive)

        let look = CompassDialModel.make(findFriendName: "Bob", screen: .lookAround, distance: "~8 m")
        XCTAssertNil(look.arrowDeg, "look_around never draws an arrow")
        XCTAssertEqual(look.caption, "Direction unknown here · ~8 m")

        let none = CompassDialModel.make(findFriendName: "Cleo", screen: .noData, distance: nil)
        XCTAssertNil(none.arrowDeg, "no_data never draws an arrow")
        XCTAssertEqual(none.caption, "Not nearby right now")
    }

    /// A tick that said `arrow` but whose compass went bad is drawn as look_around (REQ-1) — on the dial too.
    func testBadHeadingNeverFabricatesArrow() {
        let r6 = Radar6.Plot(bearingDeg: 45, distanceM: 40, haloM: 8, precision: .precise, label: "40 m", bearingKnown: true)
        var out = FindCompass.step(plot: .init(point: r6), headingDeg: 0, headingAccuracyDeg: 10, now: 0)
        out = FindCompass.step(plot: .init(point: r6), headingDeg: 0, headingAccuracyDeg: 10, prev: out.state, now: 1)
        XCTAssertEqual(out.mode, .arrow)
        let bad = FindCompass.screen(out, hasFriend: true, headingDeg: 0, headingAccuracyDeg: 90)
        let m = CompassDialModel.make(findFriendName: "Ana", screen: bad, distance: "~40 m")
        XCTAssertNil(m.arrowDeg)
        XCTAssertEqual(m.caption, "Direction unknown here · ~40 m")
    }

    func testFindDistanceIsApproximate() {
        func friend(plot: Radar6.Plot?, rssi: Double?) -> Radar6Friend {
            Radar6Friend(id: Data([1]), name: "Ana", plot: plot, rssiDistanceM: rssi, updatedAgeSec: nil,
                         viaInternet: false, uwb: false)
        }
        let precise = Radar6.Plot(bearingDeg: 0, distanceM: 40, haloM: 8, precision: .precise, label: "40 m")
        XCTAssertEqual(Radar6Wording.findDistance(friend(plot: precise, rssi: nil)), "~40 m")
        let approx = Radar6.Plot(bearingDeg: 0, distanceM: 12, haloM: 8, precision: .approximate, label: "~12 m")
        XCTAssertEqual(Radar6Wording.findDistance(friend(plot: approx, rssi: nil)), "~12 m")
        let close = Radar6.Plot(bearingDeg: 0, distanceM: 4, haloM: 18, precision: .closeBy, label: "close by")
        XCTAssertEqual(Radar6Wording.findDistance(friend(plot: close, rssi: nil)), "close by")
        XCTAssertEqual(Radar6Wording.findDistance(friend(plot: nil, rssi: 8)), "~8 m")
        XCTAssertNil(Radar6Wording.findDistance(friend(plot: nil, rssi: nil)))
        XCTAssertNil(Radar6Wording.findDistance(nil))
    }
}

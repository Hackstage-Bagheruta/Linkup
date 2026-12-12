import SwiftUI
import XCTest
@testable import LinkUp

/// REDESIGN-2: three colours, each with a job (docs/design/tokens.md rule 2).
final class Redesign2ThemeTests: XCTestCase {
    func testActiveTabTintFollowsTheTab() {
        XCTAssertEqual(LinkUpTab.radar.tint, LUColor.accent, "Radar stays green")
        XCTAssertEqual(LinkUpTab.conversations.tint, LUColor.violet, "People tab is violet")
        XCTAssertEqual(LinkUpTab.stages.tint, LUColor.accent, "Stages stays green")
    }

    func testVioletTokenMatchesTokensDoc() {
        // #E24CF8 in sRGB, as in tokens.md §1b.
        let ui = UIColor(LUColor.violet)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        XCTAssertTrue(ui.getRed(&r, green: &g, blue: &b, alpha: &a))
        XCTAssertEqual(Int((r * 255).rounded()), 0xE2)
        XCTAssertEqual(Int((g * 255).rounded()), 0x4C)
        XCTAssertEqual(Int((b * 255).rounded()), 0xF8)
        XCTAssertEqual(a, 1, accuracy: 0.001)
    }
}

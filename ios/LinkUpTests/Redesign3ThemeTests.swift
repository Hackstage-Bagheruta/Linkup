import SwiftUI
import XCTest
@testable import LinkUp

/// REDESIGN-3: balanced palette on every screen (docs/design/tokens.md rule 2).
final class Redesign3ThemeTests: XCTestCase {
    private func rgb(_ color: Color) -> [Int] {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a)
        return [r, g, b].map { Int(($0 * 255).rounded()) }
    }

    func testOneActiveTabColourForEveryTab() {
        // No per-tab tint any more: green pill, black icon/label.
        XCTAssertEqual(LUColor.tabActive, LUColor.accent)
        XCTAssertEqual(LUColor.onTabActive, LUColor.onAccent)
        XCTAssertEqual(rgb(LUColor.tabActive), [0x00, 0xFF, 0x00])
        XCTAssertEqual(rgb(LUColor.onTabActive), [0x00, 0x00, 0x00])
    }

    func testPinkTokenMatchesTokensDoc() {
        XCTAssertEqual(rgb(LUColor.violet), [0xE2, 0x4C, 0xF8])
        XCTAssertEqual(rgb(LUColor.violetGlow), [0xDF, 0x0B, 0xF6])
    }

    func testGlowAndFeaturedTintStaySubtle() {
        XCTAssertLessThanOrEqual(LUColor.maxGlowOpacity, 0.08)
        XCTAssertEqual(LUColor.featuredTintOpacity, 0.07, accuracy: 0.0001)
    }

    func testPreIOS26ActiveTabPillIsGreen() throws {
        let image = LUAppearance.activeTabPill()
        let cg = try XCTUnwrap(image.cgImage)
        // Sample the centre pixel.
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(cg, in: CGRect(x: -CGFloat(cg.width) / 2, y: -CGFloat(cg.height) / 2,
                                    width: CGFloat(cg.width), height: CGFloat(cg.height)))
        let px = try XCTUnwrap(context.data?.assumingMemoryBound(to: UInt8.self))
        XCTAssertLessThan(Int(px[0]), 30)
        XCTAssertGreaterThan(Int(px[1]), 225)
        XCTAssertLessThan(Int(px[2]), 30)
    }
}

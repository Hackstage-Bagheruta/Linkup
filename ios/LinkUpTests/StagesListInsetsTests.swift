import CoreGraphics
import XCTest
@testable import LinkUp

/// FIELD-MAP (`4e3dc1fd`), iOS half — the Stages list bottom clearance policy, mirroring Android
/// `android/app/src/main/java/org/linkup/app/map/StagesListInsets.kt` (d01b03c) and its
/// `StagesListInsetsTest.kt`. Both numbers are pinned so a half-change (iOS only, or Android only) fails here or
/// there and the two platforms cannot drift apart silently.
///
/// Status: **UNRUN**. No Swift toolchain on the authoring machine. Run on a Mac with:
///
///     cd ios && xcodegen generate && \
///     xcodebuild test -scheme LinkUp -destination 'platform=iOS Simulator,name=iPhone 15' \
///         -only-testing:LinkUpTests/StagesListInsetsTests
final class StagesListInsetsTests: XCTestCase {

    func testPortraitKeepsTheAndroidPolicyValue() {
        XCTAssertEqual(StagesListInsets.portraitBottom, 20)
        XCTAssertEqual(StagesListInsets.scrollBottomPadding(landscape: false), 20)
    }

    func testLandscapeAddsTheBottomBarClearance() {
        XCTAssertEqual(StagesListInsets.bottomBarClearance, 76)
        XCTAssertEqual(StagesListInsets.scrollBottomPadding(landscape: true), 96)
    }

    /// The gap between the two states has to be the clearance itself — that is the whole point of the policy.
    func testLandscapePaddingIsPortraitPlusClearance() {
        XCTAssertEqual(
            StagesListInsets.scrollBottomPadding(landscape: true),
            StagesListInsets.scrollBottomPadding(landscape: false) + StagesListInsets.bottomBarClearance,
            accuracy: 0.0001
        )
    }

    /// Landscape must never end up with less room than portrait (that was the reported bug: the last Stages row
    /// could not be scrolled clear of the bottom bar).
    func testLandscapeIsNeverTighterThanPortrait() {
        XCTAssertGreaterThanOrEqual(
            StagesListInsets.scrollBottomPadding(landscape: true),
            StagesListInsets.scrollBottomPadding(landscape: false)
        )
    }

    /// The policy is the single place the number lives: a non-empty coordinate-space name is what
    /// `BroadcastsView` and the row frames agree on.
    func testScrollSpaceNameIsStable() {
        XCTAssertEqual(StagesListInsets.scrollSpace, "linkup.stages.scroll")
    }
}

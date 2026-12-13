import XCTest
@testable import LinkUp

/// Task 35e4c10d regression: one confirmation per successful pairing, even when both banner
/// producers receive the same notice or callbacks/navigation repeat.
final class ConversationBannerPolicyTests: XCTestCase {
    func testSameNoticeRendersOnlyTheStatusBanner() {
        XCTAssertFalse(
            ConversationBannerPolicy.showsPairingBanner(
                status: "Added Ania",
                pairing: "Added Ania"
            )
        )
    }

    func testDifferentNoticeRendersThePairingBanner() {
        XCTAssertTrue(
            ConversationBannerPolicy.showsPairingBanner(
                status: "Added Ania",
                pairing: "Pairing with Ania timed out. Scan their QR again."
            )
        )
    }

    func testPairingBannerWithoutStatusStillRenders() {
        XCTAssertTrue(
            ConversationBannerPolicy.showsPairingBanner(
                status: nil,
                pairing: "Added Ania"
            )
        )
    }

    func testNilAndEmptyPairingBannerAreHidden() {
        XCTAssertFalse(
            ConversationBannerPolicy.showsPairingBanner(status: "Added Ania", pairing: nil)
        )
        XCTAssertFalse(
            ConversationBannerPolicy.showsPairingBanner(status: "Added Ania", pairing: "")
        )
    }

    /// Repeated pairing callbacks and list navigation/re-render must stay idempotent.
    func testRepeatedCallbacksAndNavigationStayIdempotent() {
        let status = "Added Ania"
        let pairing = "Added Ania"
        for _ in 0..<10 {
            XCTAssertFalse(
                ConversationBannerPolicy.showsPairingBanner(status: status, pairing: pairing)
            )
        }
    }
}

import Foundation
import XCTest
@testable import LinkUp

/// STUCK-ACK-COPY (632ae482): the pairing timeout wording must match the ROLE of the phone showing it.
///
/// The initiator (the phone that scanned the QR) is the one that must scan again; it must never be told that
/// the *other* person needs to scan "your QR", which is the responder's instruction. The field symptom was an
/// initiator stuck on "waiting for <peer> phone to respond over Bluetooth" and then handed the responder copy.
final class PairingTimeoutCopyTests: XCTestCase {

    func testInitiatorAckTimeoutNeverAsksTheOtherPersonToScanMyQR() {
        let copy = PairingTimeoutCopy.outboundAckTimeout()
        let lower = copy.lowercased()
        XCTAssertFalse(lower.contains("other person"), "this is the initiator's screen: \(copy)")
        XCTAssertFalse(lower.contains("scan your qr"), "the initiator has no QR to scan: \(copy)")
        XCTAssertTrue(lower.contains("scan"), "the initiator should be told to scan the peer's QR again: \(copy)")
    }

    func testInitiatorAckTimeoutTellsThemWhatToActuallyDo() {
        let copy = PairingTimeoutCopy.outboundAckTimeout()
        let lower = copy.lowercased()
        XCTAssertTrue(lower.contains("close") || lower.contains("near"), "keep the phones close: \(copy)")
        XCTAssertTrue(lower.contains("again"), "it invites a retry rather than blaming the peer: \(copy)")
    }

    /// The responder-side copies are already role-correct and must not be touched by this fix.
    func testResponderAndSasCopiesAreUnchanged() {
        XCTAssertEqual(
            PairingTimeoutCopy.outboundSASTimeout(peerDisplayName: "Ada"),
            "Pairing with Ada timed out. Scan their QR again."
        )
        XCTAssertEqual(
            PairingTimeoutCopy.inboundPromptTimeout(peerDisplayName: "Ada"),
            "Friend request from Ada timed out."
        )
    }
}

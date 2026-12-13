import Foundation

/// STUCK-ACK-COPY (632ae482): pairing timeout wording, keyed by the ROLE that sees it.
///
/// Both phones run the same timeout ticker, but a `FRIEND_ACK` wait only ever happens on the INITIATOR (the
/// phone that scanned the QR). The responder is the one showing the six digits, and it never waits for an ACK.
/// So the initiator's copy must send the user back to scan the peer's QR again — telling them "the other person
/// needs to update or scan your QR" was the responder's instruction shown on the wrong phone, which is what the
/// human lead saw after the ACK leg failed.
enum PairingTimeoutCopy {
    /// INITIATOR (scanned the QR): the peer never answered our `FRIEND_REQ`, or its `FRIEND_ACK` never arrived.
    static func outboundAckTimeout() -> String {
        "No reply from the other phone. Keep both phones close together and unlocked, then scan their QR again."
    }

    /// INITIATOR: it received the ACK and showed the six digits, but Confirm did not complete in 60 s.
    static func outboundSASTimeout(peerDisplayName: String) -> String {
        "Pairing with \(peerDisplayName) timed out. Scan their QR again."
    }

    /// RESPONDER: its own request prompt (from someone who scanned our QR) expired, or its SAS was not confirmed.
    static func inboundPromptTimeout(peerDisplayName: String) -> String {
        "Friend request from \(peerDisplayName) timed out."
    }
}

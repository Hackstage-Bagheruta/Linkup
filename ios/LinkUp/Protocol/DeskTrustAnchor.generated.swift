// GENERATED FILE — DO NOT EDIT.
// Source: fixtures/org/desk_key.debug.json   Generator: tools/org/debug_trust_anchor.mjs
// Check:  node tools/org/debug_trust_anchor.mjs --check
//
// ANNOUNCE-KEY: DEBUG-ONLY organizer trust anchors. Everything here is inside `#if DEBUG`, so a
// release build compiles none of it and ios/LinkUp/Resources/org_keys.json stays `[]` (the security
// property: a shipped app trusts no organizer until the attendee confirms one).
#if DEBUG
import Foundation

public enum DeskTrustAnchorDebug {
    public struct Key: Sendable {
        public let keyId: UInt8
        public let publicKeyHex: String
        public let label: String

        public init(keyId: UInt8, publicKeyHex: String, label: String) {
            self.keyId = keyId
            self.publicKeyHex = publicKeyHex
            self.label = label
        }
    }

    /// Empty unless fixtures/org/desk_key.debug.json#desk names a real desk key (key_id 2..8).
    public static let keys: [Key] = [
    ]
}
#endif

#if DEBUG
import Foundation

/// QR-MUTUAL-SCAN-FALLBACK (DEBUG only, default OFF): the human lead's demo fallback for a failing v2 handshake.
///
/// # The problem this answers
///
/// The v2 pairing QR (`linkup://pair?v=2&id=…&n=…&pk=…&ik=…&t=…`) already carries everything a friend needs: the 8-byte
/// `user_id`, the display name, the 32-byte X25519 location key (`pk`) and the 32-byte Ed25519 identity key (`ik`).
/// The app then runs a four-message handshake to obtain the *same* four fields — `FRIEND_REQ` (`0x05`) →
/// `FRIEND_ACK` (`0x06`) → SAS compare → `FRIEND_CONFIRM` (`0x07`) → `RECEIPT`. The lead's field report is that the
/// handshake is what fails ("pair once, then never again"), so the demo needs the original mutual-scan behaviour back.
///
/// # What this is, and what it is not
///
/// This is **not** v1 support. AUDIT-3 dropped v1 (iOS `000d82b`, Android `5ed784f`) precisely because a keyless QR
/// was insecure: a v1 payload has no `ik`/`pk`, so the friend it created could not be authenticated or encrypted to.
/// That is still refused here (`Refusal.v1Keyless`) and nothing in this file resurrects it. What this does is take the
/// keys the **v2** payload already carries and skip only the round-trip that would have re-delivered them.
///
/// Consequences, stated rather than implied:
/// * **No wire change, no new opcode.** This type builds no frame and imports nothing that can send one; it is a pure
///   function from a decoded payload to a decision. `QRMutualScanFallback` is asserted (in
///   `QRMutualScanFallbackTests`) to contain no `LinkUpFrame`, no `friendReq`/`friendAck`/`friendConfirm`, no
///   `relayEngine`, no `bleManager` and no signature call.
/// * **No proof of possession.** The handshake proves the phone that answered actually holds `ik`. A QR scan proves
///   only that somebody displayed the code. Both phones still scan each other (mutual scan), which is why the flag is
///   named for the scan, not for a unilateral add — but a phone could display a code it does not own the keys for.
///   That is the reason this lives behind a DEBUG flag defaulting to OFF, and not in Release.
/// * **Fail closed.** Own code, v1 (keyless), a key of the wrong length, or an undecodable payload is refused with the
///   same user-visible wording the existing path uses. Adding a friend is the only success.
///
/// The friend is written by `AppState.addOrUpdateFriend(userId:name:ed25519PublicKey:x25519PublicKey:)` — the exact
/// function the completed handshake calls with the exact same four fields — so the rest of the app cannot tell how the
/// friend arrived: same `PairedFriend` shape, same keys, same `pairedAt`, encryption and location (which read
/// `x25519PublicKey`) work unchanged.
public enum QRMutualScanFallback {
    /// The flag. `UserDefaults.bool(forKey:)` is `false` when unset, which is the default this feature wants — unlike
    /// `linkup.uwbRangeTokenExchange.v1`, whose field-test default is ON, this one must never be on by accident.
    public static let defaultsKey = "linkup.qrMutualScanFallback.v1"

    public static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: defaultsKey)
    }

    /// The four fields a completed handshake writes, taken from a v2 QR instead.
    public struct Seed: Equatable, Sendable {
        public let userId: Data
        public let displayName: String
        public let ed25519PublicKey: Data
        public let x25519PublicKey: Data

        public init(userId: Data, displayName: String, ed25519PublicKey: Data, x25519PublicKey: Data) {
            self.userId = userId
            self.displayName = displayName
            self.ed25519PublicKey = ed25519PublicKey
            self.x25519PublicKey = x25519PublicKey
        }
    }

    /// Why the scan was refused. Every one of these is a *refusal*: no friend is added, and the caller shows a message.
    public enum Refusal: String, Equatable, Sendable, CaseIterable {
        /// The QR is this phone's own (`id` == `ownUserId`). Refused before anything else, as on every other path.
        case ownCode = "own_code"
        /// A v1 `linkup://pair?v=1` payload: no `ik`, no `pk`. AUDIT-3 dropped v1 and this does not bring it back.
        case v1Keyless = "v1_keyless"
        /// A v2 payload whose keys are not 32 bytes, or a URI that does not decode at all. Never added.
        case malformed = "malformed"
    }

    /// What the scan handler should do.
    public enum Decision: Equatable, Sendable {
        /// Take exactly the code path that exists today (the handshake for v2, the organizer import for `linkup://org`).
        /// This is the only decision reachable with the flag off, which is what makes "flag off = unchanged" checkable.
        case existingPath
        /// Add the friend locally from these keys. No frame is sent and no handshake is started.
        case addLocally(Seed)
        case refuse(Refusal)
    }

    /// The decision for an already-decoded payload. Pure: no state, no clock, no I/O.
    public static func decide(payload: QRPayload, ownUserId: Data, enabled: Bool) -> Decision {
        // Flag off: today's behaviour, untouched. Deliberately the first statement, and deliberately before any
        // payload inspection, so a disabled flag cannot change any scan outcome.
        guard enabled else { return .existingPath }

        switch payload {
        case .pair:
            // v1: keyless and dropped by AUDIT-3. Refused, never added.
            return .refuse(.v1Keyless)

        case let .pairV2(userId, displayName, x25519PublicKey, ed25519PublicKey, _):
            guard userId != ownUserId else { return .refuse(.ownCode) }
            // The decoder already enforces 32-byte keys for v2 (43 base64url chars). This is the defensive half of
            // fail-closed: if a future decoder ever relaxes, a short key is refused here rather than stored.
            guard x25519PublicKey.count == 32, ed25519PublicKey.count == 32 else { return .refuse(.malformed) }
            return .addLocally(Seed(
                userId: userId,
                // Same truncation the encoder applies, so the stored name is the one the other phone shows.
                displayName: PeerIdentity.truncateDisplayName(displayName),
                ed25519PublicKey: ed25519PublicKey,
                x25519PublicKey: x25519PublicKey
            ))

        case .organizer:
            // Organizer keys keep their own path (AUDIT-2 confirmation included). Not this feature's business.
            return .existingPath
        }
    }

    /// The decision for a raw scanned string: the entry point that also makes "a malformed payload is still refused"
    /// true by construction rather than by the caller remembering to catch.
    public static func decide(uri: String, ownUserId: Data, enabled: Bool) -> Decision {
        guard enabled else { return .existingPath }
        do {
            return decide(payload: try QRPayload.decodeURI(uri), ownUserId: ownUserId, enabled: true)
        } catch {
            return .refuse(.malformed)
        }
    }

    /// The message shown for a refusal. These are the *existing* strings on the existing path
    /// (`AppState.describeQRError` and the v1/own-code branches), so a fallback refusal reads exactly like a refusal
    /// today — the flag must not invent new wording for a failure that already had some.
    public static func refusalMessage(_ refusal: Refusal) -> String {
        switch refusal {
        case .ownCode:
            return "That's your own LinkUp QR code."
        case .v1Keyless:
            return "Ask your friend to update LinkUp."
        case .malformed:
            return "That link didn't work. Ask your friend to show their LinkUp code again."
        }
    }
}
#endif

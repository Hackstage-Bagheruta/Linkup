import Foundation

// ANNOUNCE-TRUST-FETCH: the announcement **verification gate**, extracted from AnnouncementsSync.swift so it can be
// compiled and executed without SwiftUI, CoreBluetooth or UIKit — it is the one function that decides whether a
// fetched `frame_hex` may reach the screen, so it must be provable off-device
// (`tools/ios/announce_trust_pure_tests.sh` runs it, and every case in
// `LinkUpTests/OrganizerKeyTrustFetchTests.swift`, on Linux with Swift 6.3.2 and swift-crypto).
//
// What stays behind in AnnouncementsSync.swift is the transport side (the `?since=` cursor, the `?zone=` query, the
// envelope and the URLSession seam), which needs `HeatZone`/`CrowdDisplay` and therefore SwiftUI.
//
// `announcementGate(keyStore:nowSec:)` is still the SINGLE gate — `AppState.applyAnnouncementRows` is its only
// caller — and the only trust decision inside it is `OrganizerKeyStore.verify` (§7.1: key_id 1..8,
// `src_id == SHA-256(pk)[0..<8]`, Ed25519), exactly as on the BLE path.
//
// ANNOUNCE-PEER-RELAY (6f6fcbb) is preserved verbatim here: `.awaitingKey` distinguishes "this phone cannot judge
// these bytes yet" from "these bytes are refused", so a relayed copy can be held and re-verified when the key
// arrives while nothing unverified is ever rendered.
//
// Interaction with the fetched desk key (Models/OrganizerKeyFetch.swift, rules R1–R7): on a fresh install the
// `key_id` is only in the table after a successful HTTPS `GET /org/v1/keys`, so a row that arrives first is
// `.awaitingKey` — held by `OrganizerFrameKeyWaitlist`, never shown — and the key round re-checks the waitlist.

// MARK: - Settings

public enum AnnouncementsSyncSettings {
    /// Consent gate for `GET /device/v1/announcements` (§5.3). ON when the build has an organizer host **and**
    /// the user left "Organizer announcements online" on; turning the switch off makes no request at all.
    public static func isEnabled(fetchOnline: Bool, isConfigured: Bool) -> Bool {
        fetchOnline && isConfigured
    }

    /// One fetch per minute while the app is in the foreground: quick enough for a closing gate, cheap enough
    /// that a phone in a crowd does not burn battery on a route that usually answers "nothing new".
    public static let fetchIntervalSec: UInt64 = 60

    /// Longest alert body this client will display (BLE-SPEC §5.3 limits: alert text ≤ 200 UTF-8 bytes).
    public static let maxAlertBodyBytes = BLEConstants.maxBcastAlertBodySize
}
// MARK: - Audience (§5.3)


/// `audience` as §5.3 spells it. The live desk sends `{kind:"all"}` with **no** `zone_ids`, so the array is
/// optional on the wire and an empty list means "everyone".
public struct AnnouncementAudience: Codable, Equatable, Sendable {
    public let kind: String?
    public let zoneIds: [Int]

    enum CodingKeys: String, CodingKey {
        case kind
        case zoneIds = "zone_ids"
    }

    public init(kind: String? = nil, zoneIds: [Int] = []) {
        self.kind = kind
        self.zoneIds = zoneIds
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = try? container.decodeIfPresent(String.self, forKey: .kind)
        zoneIds = (try? container.decodeIfPresent([Int].self, forKey: .zoneIds)) ?? []
    }

    /// A broadcast row (no zones) reaches every reader; a zone-scoped row only readers inside one of its zones.
    public func reaches(zoneIds wanted: [Int]) -> Bool {
        zoneIds.isEmpty || !Set(zoneIds).isDisjoint(with: Set(wanted))
    }
}
// MARK: - One row, the gate's verdict, and a verified row (§5.3)

/// One row of `GET /device/v1/announcements` (§5.3). Every field except `frameHex` is optional because the only
/// authoritative statement is the frame; a field that *is* present must agree with it (see `verifiedAnnouncement`).
public struct AnnouncementDTO: Codable, Equatable, Sendable {
    public let msgId: String?
    public let kind: String?
    public let keyId: Int?
    public let createdAt: UInt64?
    public let ttlSec: Int?
    public let expiresTs: UInt64?
    public let title: String?
    public let body: String?
    public let priority: Int?
    public let audience: AnnouncementAudience?
    public let frameHex: String
    public let signedFrameB64: String?

    enum CodingKeys: String, CodingKey {
        case msgId = "msg_id"
        case kind
        case keyId = "key_id"
        case createdAt = "created_at"
        case ttlSec = "ttl_sec"
        case expiresTs = "expires_ts"
        case title, body, priority, audience
        case frameHex = "frame_hex"
        case signedFrameB64 = "signed_frame_b64"
    }

    public init(
        msgId: String? = nil,
        kind: String? = nil,
        keyId: Int? = nil,
        createdAt: UInt64? = nil,
        ttlSec: Int? = nil,
        expiresTs: UInt64? = nil,
        title: String? = nil,
        body: String? = nil,
        priority: Int? = nil,
        audience: AnnouncementAudience? = nil,
        frameHex: String,
        signedFrameB64: String? = nil
    ) {
        self.msgId = msgId
        self.kind = kind
        self.keyId = keyId
        self.createdAt = createdAt
        self.ttlSec = ttlSec
        self.expiresTs = expiresTs
        self.title = title
        self.body = body
        self.priority = priority
        self.audience = audience
        self.frameHex = frameHex
        self.signedFrameB64 = signedFrameB64
    }

    /// Frame bytes from `frame_hex`, falling back to `signed_frame_b64`.
    public var frameData: Data? {
        Data(hexString: frameHex) ?? signedFrameB64.flatMap { Data(base64Encoded: $0) }
    }

    /// The exact bytes the receive path will see, or nil when the row is not a well-formed, correctly signed,
    /// unexpired organizer announcement. This is the gate that keeps an unverified frame off the screen.
    ///
    /// ANNOUNCE-PEER-RELAY: a row that fails only because this phone has not fetched its organizer key yet is
    /// *not* a refusal — see `announcementGate`, which returns `.awaitingKey` for exactly that case. The
    /// convenience wrapper below stays nil for it, so "shown" can never mean "unverified".
    public func verifiedAnnouncement(keyStore: OrganizerKeyStore, nowSec: UInt64) -> VerifiedAnnouncement? {
        guard case let .verified(verified) = announcementGate(keyStore: keyStore, nowSec: nowSec) else { return nil }
        return verified
    }

    /// ANNOUNCE-PEER-RELAY: the same §5.3 gate as `verifiedAnnouncement`, but it tells the caller *why* a row did
    /// not produce an announcement. The caller needs the distinction for one reason only:
    ///
    /// - `.verified`    → the frame is signed by an organizer key in the table; hand its bytes to the ONE receive
    ///                    path (`AppState.handleIncomingRawFrame`), which dedupes and relays it like a radio copy.
    /// - `.awaitingKey` → the frame is well formed and its own copies agree, but `keyStore` has no key for
    ///                    `payload.keyId`. Hold the bytes (`OrganizerFrameKeyWaitlist`) and re-verify when the
    ///                    key arrives. Never render: an unverifiable frame is not a warning, it is nothing.
    /// - `.refused`     → a real refusal (bad signature, wrong `src_id`, expired, mirrors disagreeing with the
    ///                    signed bytes). Nothing is displayed and nothing is remembered.
    ///
    /// The verification itself is unchanged: `keyStore.verify(frame:)` (key_id table → `src_id` binding →
    /// Ed25519) is the only trust decision here, exactly as on the BLE path.
    public func announcementGate(keyStore: OrganizerKeyStore, nowSec: UInt64) -> AnnouncementGate {
        guard let raw = frameData, !raw.isEmpty, raw.count <= BLEConstants.maxFrameSize,
              let frame = try? LinkUpFrame.decode(raw) else { return .refused(.notAFrame) }
        guard frame.type == .bcast else { return .refused(.notBroadcast) }
        guard let payload = frame.broadcastPayload else { return .refused(.notAFrame) }

        // §5.3 announcements are the two text kinds; a REPORT/VOTE/RESOLVE/HEATMAP is not an announcement.
        let kind = payload.kind
        guard kind == .alert || kind == .stageUpdate else { return .refused(.notAnnouncement) }

        // The body may not claim a statement its frame does not carry (same rule as `HeatGridResponse`).
        if let msgId, msgId.lowercased() != frame.msgId.hexString { return .refused(.mirrorMismatch) }
        if let createdAt, createdAt != UInt64(frame.createdAt) { return .refused(.mirrorMismatch) }
        if let ttlSec, ttlSec != Int(frame.ttlSec) { return .refused(.mirrorMismatch) }
        if let expiresTs, expiresTs != frame.expiresAt { return .refused(.mirrorMismatch) }
        if let keyId {
            guard (1...Int(BLEConstants.maxOrganizerKeys)).contains(keyId), keyId == Int(payload.keyId) else {
                return .refused(.mirrorMismatch)
            }
        }
        if let kindName = self.kind, let mirrored = Self.broadcastKind(mirror: kindName), mirrored != kind {
            return .refused(.mirrorMismatch)
        }
        // `title`/`body` are descriptive only (the live desk sends them null); the text lives in the frame.
        if kind == .alert, let alertBody = payload.alertText,
           alertBody.utf8.count > AnnouncementsSyncSettings.maxAlertBodyBytes {
            return .refused(.notAnnouncement)
        }

        // Expiry, same rule as `RelayEngine` step 2: a fetched frame past its TTL is never shown (§5.3 "applies
        // expiry, then renders"). Checked before the key question, so a stale row is never held either.
        guard nowSec <= frame.expiresAt else { return .refused(.expired) }

        // §7.1 verification against `org_keys.json`: key_id 1..8, `src_id` binding and the Ed25519 signature.
        switch keyStore.verify(frame: frame) {
        case .valid:
            return .verified(VerifiedAnnouncement(rawFrame: raw, frame: frame, kind: kind))
        case let .unknownKey(unknownKeyId):
            return .awaitingKey(rawFrame: raw, keyId: unknownKeyId)
        case .organizerSourceMismatch, .badSignature, .notBroadcast:
            return .refused(.unverifiable)
        }
    }

    /// `kind` is only a convenience mirror (§5.3). Unknown spellings are not checked — the frame decides.
    static func broadcastKind(mirror: String) -> BroadcastKind? {
        switch mirror.lowercased() {
        case "alert": return .alert
        case "stage", "stage_update", "stageupdate": return .stageUpdate
        default: return nil
        }
    }
}

/// ANNOUNCE-PEER-RELAY: what the §5.3 announcement gate decided about one row.
///
/// `.awaitingKey` exists so the caller can tell "this phone cannot judge these bytes yet" apart from "these bytes
/// are refused": the first is a wait (hold, re-verify when the organizer key arrives), the second is final. The
/// two must never be conflated, because conflating them in the other direction — showing a frame while its key is
/// unknown — would let any peer or proxy put unsigned text on the screen.
public enum AnnouncementGate: Equatable {
    /// Correctly signed by an organizer key this phone trusts, unexpired, mirrors agree.
    case verified(VerifiedAnnouncement)
    /// Well formed, but `keyId` is not in the organizer key table yet. HOLD the bytes; never render them.
    case awaitingKey(rawFrame: Data, keyId: UInt8)
    /// Refused. Nothing displayed, nothing remembered.
    case refused(AnnouncementRefusal)
}

/// Why a fetched row did not become an announcement. Local vocabulary only — never sent, never on the wire.
public enum AnnouncementRefusal: String, Equatable, Sendable {
    /// `frame_hex`/`signed_frame_b64` missing, unusable hex, or not a decodable frame.
    case notAFrame
    /// Not a BCAST frame (type 0x03), so not an announcement at all.
    case notBroadcast
    /// A BCAST kind that is not ALERT (0x01) or STAGE_UPDATE (0x02).
    case notAnnouncement
    /// The row's own copy of the announcement disagrees with the signed frame it ships.
    case mirrorMismatch
    /// Past `created_at + ttl_sec`.
    case expired
    /// `keyStore.verify` refused it: bad Ed25519 signature, or a `src_id` that is not the key's.
    case unverifiable
}

/// A row that passed `verifiedAnnouncement`, together with the bytes that were verified.
public struct VerifiedAnnouncement: Equatable, Sendable {
    public let rawFrame: Data
    public let frame: LinkUpFrame
    public let kind: BroadcastKind

    public init(rawFrame: Data, frame: LinkUpFrame, kind: BroadcastKind) {
        self.rawFrame = rawFrame
        self.frame = frame
        self.kind = kind
    }

    /// Text the frame carries (alert body, or the STAGE_UPDATE JSON as text); nil when not UTF-8.
    public var text: String? {
        frame.broadcastPayload.flatMap { String(data: $0.body, encoding: .utf8) }
    }
}

import Foundation

// ANNOUNCE-TRUST-FETCH: the announcement **verification gate**, extracted from AnnouncementsSync.swift so it can be
// compiled and executed without SwiftUI, CoreBluetooth or UIKit — it is the one function that decides whether a
// fetched `frame_hex` may reach the screen, so it must be provable off-device (`tools/ios/announce_trust_pure_tests.sh`
// runs it, and every other case in `LinkUpTests/OrganizerKeyTrustFetchTests.swift`, on Linux with Swift 6.3.2).
//
// Nothing here changed behaviour-wise; the types are verbatim from AnnouncementsSync.swift. What stays behind in that
// file is the transport side (cursor, zone query, envelope, URLSession seam), which needs `HeatZone`/`CrowdDisplay`
// and therefore SwiftUI. `verifiedAnnouncement(keyStore:nowSec:)` is still the SINGLE gate `AppState` uses, and it
// still depends on `OrganizerKeyStore.verify` (§7.1: key_id 1..8, `src_id == SHA-256(pk)[0..<8]`, Ed25519).
//
// Trust interaction with the fetched desk key (Models/OrganizerKeyFetch.swift, rules R1–R7): an announcement is
// displayable only if its `key_id` is in the store, which — on a fresh install — is only true after a successful
// HTTPS `GET /org/v1/keys`. No key → `unknown_key` → nil → never rendered (R4).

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

/// One row of `GET /device/v1/announcements` (§5.3). Every field except `frameHex` is optional because the only
/// authoritative statement is the frame; a field that *is* present must agree with it (see `verifiedAnnouncement`).

// MARK: - One row (§5.3)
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
    public func verifiedAnnouncement(keyStore: OrganizerKeyStore, nowSec: UInt64) -> VerifiedAnnouncement? {
        guard let raw = frameData, !raw.isEmpty, raw.count <= BLEConstants.maxFrameSize,
              let frame = try? LinkUpFrame.decode(raw),
              frame.type == .bcast,
              let payload = frame.broadcastPayload else { return nil }

        // §5.3 announcements are the two text kinds; a REPORT/VOTE/RESOLVE/HEATMAP is not an announcement.
        let kind = payload.kind
        guard kind == .alert || kind == .stageUpdate else { return nil }

        // The body may not claim a statement its frame does not carry (same rule as `HeatGridResponse`).
        if let msgId, msgId.lowercased() != frame.msgId.hexString { return nil }
        if let createdAt, createdAt != UInt64(frame.createdAt) { return nil }
        if let ttlSec, ttlSec != Int(frame.ttlSec) { return nil }
        if let expiresTs, expiresTs != frame.expiresAt { return nil }
        if let keyId {
            guard (1...Int(BLEConstants.maxOrganizerKeys)).contains(keyId), keyId == Int(payload.keyId) else {
                return nil
            }
        }
        if let kindName = self.kind, let mirrored = Self.broadcastKind(mirror: kindName), mirrored != kind { return nil }
        // `title`/`body` are descriptive only (the live desk sends them null); the text lives in the frame.
        if kind == .alert, let alertBody = payload.alertText,
           alertBody.utf8.count > AnnouncementsSyncSettings.maxAlertBodyBytes {
            return nil
        }

        // Expiry, same rule as `RelayEngine` step 2: a fetched frame past its TTL is never shown (§5.3 "applies
        // expiry, then renders"), and the relay engine would drop it anyway.
        guard nowSec <= frame.expiresAt else { return nil }

        // §7.1 verification against `org_keys.json`: key_id 1..8, `src_id` binding and the Ed25519 signature.
        guard case .valid = keyStore.verify(frame: frame) else { return nil }

        return VerifiedAnnouncement(rawFrame: raw, frame: frame, kind: kind)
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

/// A row that passed `verifiedAnnouncement`, together with the bytes that were verified.

// MARK: - Verified row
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

/// `200` body of `GET /device/v1/announcements` (§5.3).

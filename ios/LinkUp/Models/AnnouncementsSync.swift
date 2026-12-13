import Foundation

// ANNOUNCE-IOS (4a890f62): the device announcement fetch — `GET /device/v1/announcements?since=`
// (docs/ops/ORGANIZER-PLATFORM.md §5.3).
//
// The desk's rows are already signed `BCAST` frames (`frame_hex`, key_id 1..8), so nothing new is decoded here:
// `frame_hex` goes through `LinkUpFrame.decode` + `OrganizerKeyStore.verify` + the same expiry rule the BLE path
// applies, and only a frame that passes is handed to `AppState.handleIncomingRawFrame` — the one receive path.
// The DTO's `title`/`body` are never rendered (§5.3: "the authoritative value is inside the frame"), which is
// also why the live desk's `title: null` rows are harmless.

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

// MARK: - `?since=` cursor (§5.3 `server_time`)

/// The cursor is the **server's** clock (`server_time`), never the phone's: a handset with a wrong clock can
/// neither skip an announcement nor replay one. It only ever moves forward, so a server restart or a second node
/// answering a smaller `server_time` cannot make the client walk backwards.
public enum AnnouncementsCursor {
    public static func next(current: UInt64?, serverTime: UInt64) -> UInt64 {
        guard let current else { return serverTime }
        return max(current, serverTime)
    }

    public static func isDue(last: UInt64?, now: UInt64) -> Bool {
        guard let last else { return true }
        // Symmetric, so a clock set back by more than the interval does not block the fetch until it catches up.
        return (now > last ? now - last : last - now) >= AnnouncementsSyncSettings.fetchIntervalSec
    }
}

// MARK: - Query (§5.3 audience zone scoping)

public enum AnnouncementsQuery {
    /// Query items for `GET /device/v1/announcements`. `since` only exists once a cursor exists (§5.3: without it
    /// the server answers its newest 20). `zone` names the zone the reader is standing in; it is **omitted** when
    /// unknown, which the server reads as "no zone filter" — a zone is never invented locally.
    public static func items(since: UInt64?, zones: [Int]) -> [URLQueryItem] {
        var items: [URLQueryItem] = []
        if let since {
            items.append(URLQueryItem(name: "since", value: String(since)))
        }
        let wanted = orderedUnique(zones)
        if !wanted.isEmpty {
            items.append(URLQueryItem(name: "zone", value: wanted.map(String.init).joined(separator: ",")))
        }
        return items
    }

    /// Zone ids whose polygon contains the reader's fix (`heat_zones.json`, HEAT §2), ascending. No fix, a
    /// non-finite coordinate or a point outside every zone → no zone named.
    public static func zoneIds(lat: Double?, lon: Double?, zones: [HeatZone]) -> [Int] {
        guard let lat, let lon, lat.isFinite, lon.isFinite else { return [] }
        let inside = zones
            .filter { HeatZoneAttribution.pointInPolygon(lon: lon, lat: lat, polygon: $0.polygon) }
            .map(\.id)
        return orderedUnique(inside)
    }

    private static func orderedUnique(_ values: [Int]) -> [Int] {
        var seen = Set<Int>()
        var out: [Int] = []
        for value in values where value >= 0 && seen.insert(value).inserted {
            out.append(value)
        }
        return out
    }
}

// MARK: - Response (§5.3)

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

/// `200` body of `GET /device/v1/announcements` (§5.3).
public struct AnnouncementsResponse: Codable, Equatable, Sendable {
    public let serverTime: UInt64
    public let announcements: [AnnouncementDTO]

    enum CodingKeys: String, CodingKey {
        case serverTime = "server_time"
        case announcements
    }

    public init(serverTime: UInt64, announcements: [AnnouncementDTO]) {
        self.serverTime = serverTime
        self.announcements = announcements
    }

    /// Shape gate: a body without a usable `server_time` cannot advance the cursor, so it is not usable at all.
    public static func parse(_ data: Data) -> AnnouncementsResponse? {
        guard let response = try? JSONDecoder().decode(AnnouncementsResponse.self, from: data),
              response.serverTime > 0 else { return nil }
        return response
    }
}

// MARK: - Transport seam

public protocol AnnouncementsSyncService: AnyObject {
    /// `GET /device/v1/announcements?since=&zone=`. nil when the deployment has no device surface (404).
    func fetchAnnouncements(since: UInt64?, zones: [Int]) async throws -> AnnouncementsResponse?
}

/// In-memory service for tests: records what was asked and answers a preset body.
public final class MockAnnouncementsSyncService: AnnouncementsSyncService {
    public private(set) var requestedSince: [UInt64?] = []
    public private(set) var requestedZones: [[Int]] = []
    public var response: AnnouncementsResponse?
    public var error: Error?
    public private(set) var fetchCount = 0

    public init() {}

    public func fetchAnnouncements(since: UInt64?, zones: [Int]) async throws -> AnnouncementsResponse? {
        fetchCount += 1
        requestedSince.append(since)
        requestedZones.append(zones)
        if let error { throw error }
        return response
    }
}

import CryptoKit
import Foundation

// HEAT-2 (1212a965): POST /crowd and GET /heatmap (docs/spec/HEAT.md §3, §6); HEAT-GRID v2 adds POST /grid and
// GET /grid?cell= (docs/spec/HEAT-GRID.md §4) behind the same opt-in. UPLINK-IOS: the server is the
// LinkUp cloud backend (`CloudBackend`, host set once in ios/project.yml) and the transport is opt-in — the app
// only talks to it after the user turns "Share crowd data" on (HEAT.md §8.2, OFF by default).

public enum HeatmapSyncSettings {
    /// Consent gate for `POST /crowd` and `GET /heatmap` (HEAT.md §2 rule 1, §8.2): the user's "Share crowd
    /// data" switch. OFF by default; `isConfigured` is false on a build without a crowd server. Until both hold,
    /// nothing is uploaded and no snapshot is downloaded — the heatmap arrives over BLE only (HEAT.md §5).
    public static func isEnabled(shareCrowdData: Bool, isConfigured: Bool) -> Bool {
        CloudBackend.crowdSyncEnabled(shareCrowdData: shareCrowdData, isConfigured: isConfigured)
    }
}

/// `POST /crowd` body (§3.1). Never carries a username, user_id, coordinates or BLE addresses.
public struct CrowdUplink: Codable, Equatable, Sendable {
    public let zoneId: Int
    public let level: Int
    public let peopleRangeBucket: Int
    public let windowEnd: UInt32
    /// 64 lowercase hex chars: the per-install crowd key (PRIV-KEYLINK, HEAT.md §3.1), not the LOW-6 report key.
    public let installPubkey: String
    /// 128 lowercase hex chars: Ed25519 over the 56-byte preimage (§3.2).
    public let sig: String

    enum CodingKeys: String, CodingKey {
        case zoneId = "zone_id"
        case level
        case peopleRangeBucket = "people_range_bucket"
        case windowEnd = "window_end"
        case installPubkey = "install_pubkey"
        case sig
    }

    public init(zoneId: Int, level: Int, peopleRangeBucket: Int, windowEnd: UInt32, installPubkey: String, sig: String) {
        self.zoneId = zoneId
        self.level = level
        self.peopleRangeBucket = peopleRangeBucket
        self.windowEnd = windowEnd
        self.installPubkey = installPubkey
        self.sig = sig
    }

    /// Signs `plan` with `key`. In the app this is always the crowd key (`CrowdKey`), never the report key.
    public static func signed(_ plan: HeatmapUplinkRules.Plan, key: Curve25519.Signing.PrivateKey) throws -> CrowdUplink {
        let pk = key.publicKey.rawRepresentation
        let preimage = HeatmapCodec.uplinkSignedBytes(
            zoneId: plan.zoneId, level: plan.level, peopleRangeBucket: plan.peopleRangeBucket,
            windowEnd: plan.windowEnd, installPublicKey: pk
        )
        return CrowdUplink(
            zoneId: Int(plan.zoneId),
            level: Int(plan.level),
            peopleRangeBucket: Int(plan.peopleRangeBucket),
            windowEnd: plan.windowEnd,
            installPubkey: pk.hexString,
            sig: try key.signature(for: preimage).hexString
        )
    }
}

/// Response to `POST /crowd`. `reason` uses the reference strings (`rate_limited`, `bad_signature`, …).
public struct CrowdUplinkResponse: Codable, Equatable, Sendable {
    public let accepted: Bool
    public let reason: String?

    public init(accepted: Bool, reason: String? = nil) {
        self.accepted = accepted
        self.reason = reason
    }
}

/// `GET /heatmap` (§6): the exact hop-0 signed BCAST 0x06 frame, verified like a BLE frame.
public struct HeatmapResponse: Codable, Equatable, Sendable {
    public let version: Int
    public let snapshotAt: UInt32
    public let ttlSec: Int
    public let reemitSec: Int
    public let zoneCount: Int
    public let frameHex: String
    public let frameB64: String

    enum CodingKeys: String, CodingKey {
        case version
        case snapshotAt = "snapshot_at"
        case ttlSec = "ttl_sec"
        case reemitSec = "reemit_sec"
        case zoneCount = "zone_count"
        case frameHex = "frame_hex"
        case frameB64 = "frame_b64"
    }

    /// Frame bytes from `frame_hex`, falling back to `frame_b64`.
    public var frameData: Data? {
        Data(hexString: frameHex) ?? Data(base64Encoded: frameB64)
    }
}

// MARK: - HEAT-GRID v2 (docs/spec/HEAT-GRID.md §4)

/// `POST /grid` body (HEAT-GRID §4.1): the v1 crowd fields keyed by a ~50 m cell instead of a Nibiru zone.
/// Never carries a username, user_id, coordinates or BLE addresses; the cell id is the only place information.
public struct GridUplink: Codable, Equatable, Sendable {
    public let cellId: Int64
    public let level: Int
    public let peopleBucket: Int
    public let windowEnd: UInt32
    /// 64 lowercase hex chars: the PRIV-KEYLINK crowd key (same key as `POST /crowd`), never the report key.
    public let installPubkey: String
    /// 128 lowercase hex chars: Ed25519 over the 63-byte v2 preimage (`HeatGridUplinkPreimage`).
    public let sig: String

    enum CodingKeys: String, CodingKey {
        case cellId = "cell_id"
        case level
        case peopleBucket = "people_bucket"
        case windowEnd = "window_end"
        case installPubkey = "install_pubkey"
        case sig
    }

    public init(cellId: Int64, level: Int, peopleBucket: Int, windowEnd: UInt32, installPubkey: String, sig: String) {
        self.cellId = cellId
        self.level = level
        self.peopleBucket = peopleBucket
        self.windowEnd = windowEnd
        self.installPubkey = installPubkey
        self.sig = sig
    }

    /// Signs `plan` with `key`. In the app this is always the crowd key (`CrowdKey`), never the report key.
    public static func signed(_ plan: HeatGridUplinkRules.Plan, key: Curve25519.Signing.PrivateKey) throws -> GridUplink {
        let pk = key.publicKey.rawRepresentation
        let preimage = try HeatGridUplinkPreimage.signedBytes(
            cellId: plan.cellId, level: Int(plan.level), peopleBucket: Int(plan.peopleBucket),
            windowEnd: Int64(plan.windowEnd), installPublicKey: pk
        )
        return GridUplink(
            cellId: plan.cellId,
            level: Int(plan.level),
            peopleBucket: Int(plan.peopleBucket),
            windowEnd: plan.windowEnd,
            installPubkey: pk.hexString,
            sig: try key.signature(for: preimage).hexString
        )
    }
}

/// `GET /grid?cell=` (HEAT-GRID §4.2): the signed hop-0 region frame. Not trusted: the frame goes through the
/// ordinary HEATMAP envelope + organizer signature check (`HeatGridCodec`) before any cell is used.
public struct HeatGridResponse: Codable, Equatable, Sendable {
    public let version: Int
    public let snapshotAt: UInt32
    public let ttlSec: Int
    public let reemitSec: Int
    public let cellCount: Int
    public let frameHex: String

    enum CodingKeys: String, CodingKey {
        case version
        case snapshotAt = "snapshot_at"
        case ttlSec = "ttl_sec"
        case reemitSec = "reemit_sec"
        case cellCount = "cell_count"
        case frameHex = "frame_hex"
    }

    public init(version: Int, snapshotAt: UInt32, ttlSec: Int, reemitSec: Int, cellCount: Int, frameHex: String) {
        self.version = version
        self.snapshotAt = snapshotAt
        self.ttlSec = ttlSec
        self.reemitSec = reemitSec
        self.cellCount = cellCount
        self.frameHex = frameHex
    }

    /// Same shape gate as Android `HeatGridSync.parseResponse`: version 2, positive snapshot/ttl, non-negative
    /// reemit, 1…16 cells, a non-empty even-length hex frame. nil = "not a usable v2 response" (no cells shown).
    public static func parse(_ data: Data) -> HeatGridResponse? {
        guard let r = try? JSONDecoder().decode(HeatGridResponse.self, from: data),
              r.version == HeatGrid.payloadVersion,
              r.snapshotAt > 0, r.ttlSec > 0, r.reemitSec >= 0,
              (1...HeatGrid.maxCellsPerPayload).contains(r.cellCount),
              !r.frameHex.isEmpty, r.frameHex.utf8.count % 2 == 0,
              r.frameHex.allSatisfy({ $0.isHexDigit && $0.isASCII }) else { return nil }
        return r
    }

    public var frameData: Data? { Data(hexString: frameHex) }

    /// Verifies the frame and that the body's own `snapshot_at` / `cell_count` are the same statement as the
    /// signed payload (a body cannot claim a different snapshot than its frame carries).
    public func verifiedSnapshot(keyStore: OrganizerKeyStore, nowSec: UInt64) -> HeatGridSnapshot? {
        guard let raw = frameData,
              case let .success(snapshot) = HeatGridCodec.decode(rawFrame: raw, keyStore: keyStore, nowSec: nowSec),
              snapshot.snapshotAt == snapshotAt, snapshot.cells.count == cellCount else { return nil }
        return snapshot
    }
}

/// `POST /grid` gating: the SAME gates as `POST /crowd` (opt-in, CAL-1 reading with a CAL-3 level, fresh ≤ 120 s
/// fix with accuracy in (0, 30] m, 60 s client floor) — only the Nibiru zone is replaced by the fix's own cell, so
/// it works at every venue. Mirrors Android `HeatGridUplink.canUpload` + `runGridUplink`.
public enum HeatGridUplinkRules {
    public struct Plan: Equatable, Sendable {
        public let cellId: Int64
        public let level: UInt8
        public let peopleBucket: UInt8
        public let windowEnd: UInt32
    }

    public enum Blocked: String, Error, Equatable, Sendable {
        case sharingOff = "sharing_off"
        case noCrowdReading = "no_crowd_reading"
        case noFix = "no_fix"
        case rateLimited = "rate_limited"
        case staleFix = "stale_fix"
        case lowAccuracy = "low_accuracy"
        case outsideDomain = "outside_domain"
    }

    public static func plan(
        sharingEnabled: Bool,
        crowd: CrowdDisplay,
        crowdLevel: Int?,
        fix: HeatmapUplinkRules.Fix?,
        lastUploadAt: UInt64?,
        nowSec: UInt64
    ) -> Result<Plan, Blocked> {
        guard sharingEnabled else { return .failure(.sharingOff) }
        guard crowd.text != nil, let crowdLevel else { return .failure(.noCrowdReading) }
        guard let fix else { return .failure(.noFix) }
        guard HeatmapUplinkRules.canUpload(lastUploadAt: lastUploadAt, nowSec: nowSec) else { return .failure(.rateLimited) }
        guard fix.timestampSec.isFinite else { return .failure(.staleFix) }
        let age = Double(nowSec) - fix.timestampSec
        guard age >= 0, age <= HeatConstants.maxFixAgeSec else { return .failure(.staleFix) }
        guard fix.accuracyM.isFinite, fix.accuracyM > 0, fix.accuracyM <= HeatConstants.maxAccuracyM else {
            return .failure(.lowAccuracy)
        }
        guard let cellId = HeatGrid.cellIdOf(latitude: fix.lat, longitude: fix.lon) else {
            return .failure(.outsideDomain)
        }
        return .success(Plan(
            cellId: cellId,
            level: UInt8(CrowdScale.clampedLevel(crowdLevel)),
            peopleBucket: HeatmapUplinkRules.peopleRangeBucket(for: crowd),
            windowEnd: UInt32(clamping: nowSec)
        ))
    }
}

public protocol HeatmapSyncService: AnyObject {
    func postCrowd(_ uplink: CrowdUplink) async throws -> CrowdUplinkResponse
    /// nil when the server has no snapshot yet.
    func fetchHeatmap() async throws -> HeatmapResponse?
    /// HEAT-GRID v2 `POST /grid`, same opt-in gate as `POST /crowd`, signed with the crowd key.
    func postGrid(_ uplink: GridUplink) async throws -> CrowdUplinkResponse
    /// HEAT-GRID v2 `GET /grid?cell=`: nil for 404 (`not_found` / `no_grid_data`) or an unusable body.
    func fetchGrid(cellId: Int64) async throws -> HeatGridResponse?
}

public extension HeatmapSyncService {
    /// Defaults: a service without the v2 routes simply has no grid (never a made-up cell).
    func postGrid(_ uplink: GridUplink) async throws -> CrowdUplinkResponse {
        CrowdUplinkResponse(accepted: false, reason: "not_found")
    }

    func fetchGrid(cellId: Int64) async throws -> HeatGridResponse? { nil }
}

/// In-memory server for tests: checks uplinks like `verifyUplink` + the 60 s per-install limit and serves a
/// preset GET /heatmap response.
public final class MockHeatmapSyncService: HeatmapSyncService {
    public private(set) var acceptedUplinks: [CrowdUplink] = []
    public private(set) var fetchCount = 0
    public var heatmapResponse: HeatmapResponse?
    private let zoneCount: Int
    private let now: () -> UInt64
    private var lastAcceptedAt: [String: UInt64] = [:]

    public init(zoneCount: Int = 32, now: @escaping () -> UInt64 = { UInt64(Date().timeIntervalSince1970) }) {
        self.zoneCount = zoneCount
        self.now = now
    }

    public func postCrowd(_ uplink: CrowdUplink) async throws -> CrowdUplinkResponse {
        let t = now()
        if let reason = Self.verify(uplink, zoneCount: zoneCount, nowSec: t) {
            return CrowdUplinkResponse(accepted: false, reason: reason)
        }
        if !HeatmapUplinkRules.canUpload(lastUploadAt: lastAcceptedAt[uplink.installPubkey], nowSec: t) {
            return CrowdUplinkResponse(accepted: false, reason: "rate_limited")
        }
        lastAcceptedAt[uplink.installPubkey] = t
        acceptedUplinks.append(uplink)
        return CrowdUplinkResponse(accepted: true)
    }

    public func fetchHeatmap() async throws -> HeatmapResponse? {
        fetchCount += 1
        return heatmapResponse
    }

    // HEAT-GRID v2: `verifyGridUplink` checks + its own 60 s per-install limit, and a preset GET /grid answer.
    public private(set) var acceptedGridUplinks: [GridUplink] = []
    public private(set) var gridFetchCells: [Int64] = []
    public var gridResponse: HeatGridResponse?
    private var lastGridAcceptedAt: [String: UInt64] = [:]

    public func postGrid(_ uplink: GridUplink) async throws -> CrowdUplinkResponse {
        let t = now()
        if let reason = Self.verifyGrid(uplink, nowSec: t) {
            return CrowdUplinkResponse(accepted: false, reason: reason)
        }
        if !HeatmapUplinkRules.canUpload(lastUploadAt: lastGridAcceptedAt[uplink.installPubkey], nowSec: t) {
            return CrowdUplinkResponse(accepted: false, reason: "rate_limited")
        }
        lastGridAcceptedAt[uplink.installPubkey] = t
        acceptedGridUplinks.append(uplink)
        return CrowdUplinkResponse(accepted: true)
    }

    public func fetchGrid(cellId: Int64) async throws -> HeatGridResponse? {
        gridFetchCells.append(cellId)
        return gridResponse
    }

    /// server/heatmap `verifyGridUplink` checks in reference order; nil = valid.
    static func verifyGrid(_ u: GridUplink, nowSec: UInt64) -> String? {
        guard u.cellId >= 0 else { return "invalid_cell_id" }
        guard u.cellId < HeatGridUplinkPreimage.cellIdLimit else { return "cell_id_range" }
        guard (try? HeatGrid.unpackCell(u.cellId)) != nil else { return "invalid_cell_id" }
        guard u.level >= 0, u.level <= Int(HeatConstants.maxLevel) else { return "invalid_level" }
        guard (0...4).contains(u.peopleBucket) || u.peopleBucket == Int(HeatConstants.bucketUnknown) else {
            return "invalid_bucket"
        }
        let windowEnd = UInt64(u.windowEnd)
        guard windowEnd + UInt64(HeatConstants.windowSec) >= nowSec,
              windowEnd <= nowSec + HeatConstants.maxClockSkewSec else { return "window_out_of_range" }
        let lowerHex = Set("0123456789abcdef")
        guard u.installPubkey.count == 64, u.installPubkey.allSatisfy(lowerHex.contains),
              let pk = Data(hexString: u.installPubkey) else { return "invalid_pubkey" }
        guard u.sig.count == 128, u.sig.allSatisfy(lowerHex.contains), let sig = Data(hexString: u.sig) else {
            return "invalid_signature"
        }
        let srcId = IssueReportCodec.sourceId(for: pk)
        guard srcId != BLEConstants.zeroId, srcId != BLEConstants.broadcastId else { return "src_id_reserved" }
        guard let preimage = try? HeatGridUplinkPreimage.signedBytes(
            cellId: u.cellId, level: u.level, peopleBucket: u.peopleBucket,
            windowEnd: Int64(u.windowEnd), installPublicKey: pk
        ), let key = try? Curve25519.Signing.PublicKey(rawRepresentation: pk),
              key.isValidSignature(sig, for: preimage) else { return "bad_signature" }
        return nil
    }

    /// `verifyUplink` checks in reference order; nil = valid.
    static func verify(_ u: CrowdUplink, zoneCount: Int, nowSec: UInt64) -> String? {
        guard u.zoneId >= 0, u.zoneId < zoneCount else { return "invalid_zone" }
        guard u.level >= 0, u.level <= Int(HeatConstants.maxLevel) else { return "invalid_level" }
        guard (0...4).contains(u.peopleRangeBucket) || u.peopleRangeBucket == Int(HeatConstants.bucketUnknown) else {
            return "invalid_bucket"
        }
        let windowEnd = UInt64(u.windowEnd)
        guard windowEnd + UInt64(HeatConstants.windowSec) >= nowSec,
              windowEnd <= nowSec + HeatConstants.maxClockSkewSec else { return "window_out_of_range" }
        let lowerHex = Set("0123456789abcdef")
        guard u.installPubkey.count == 64, u.installPubkey.allSatisfy(lowerHex.contains),
              let pk = Data(hexString: u.installPubkey) else { return "invalid_pubkey" }
        guard u.sig.count == 128, u.sig.allSatisfy(lowerHex.contains), let sig = Data(hexString: u.sig) else {
            return "invalid_signature"
        }
        let srcId = IssueReportCodec.sourceId(for: pk)
        guard srcId != BLEConstants.zeroId, srcId != BLEConstants.broadcastId else { return "src_id_reserved" }
        let preimage = HeatmapCodec.uplinkSignedBytes(
            zoneId: UInt8(u.zoneId), level: UInt8(u.level), peopleRangeBucket: UInt8(u.peopleRangeBucket),
            windowEnd: u.windowEnd, installPublicKey: pk
        )
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: pk),
              key.isValidSignature(sig, for: preimage) else { return "bad_signature" }
        return nil
    }
}

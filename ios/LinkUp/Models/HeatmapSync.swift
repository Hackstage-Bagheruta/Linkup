import CryptoKit
import Foundation

// HEAT-2 (1212a965): POST /crowd and GET /heatmap (docs/spec/HEAT.md §3, §6). UPLINK-IOS: the server is the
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

public protocol HeatmapSyncService: AnyObject {
    func postCrowd(_ uplink: CrowdUplink) async throws -> CrowdUplinkResponse
    /// nil when the server has no snapshot yet.
    func fetchHeatmap() async throws -> HeatmapResponse?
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

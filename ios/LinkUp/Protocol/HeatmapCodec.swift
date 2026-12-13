import CryptoKit
import Foundation

// HEAT-2 (1212a965): BCAST kind 0x06 HEATMAP (BLE-SPEC v1.6 proposal, docs/spec/HEAT.md §5) and the
// POST /crowd uplink preimage (§3.2). Mirrors decodeHeatmapFrame / buildHeatmapFrame / uplinkSignedBytes in
// core/heatmap/heatmap.mjs; error raw values are the vector `expected_reason` strings.

/// HEAT-0 constants (`HEAT_CONSTANTS` in core/heatmap/heatmap.mjs, `constants` in the vectors).
public enum HeatConstants {
    public static let payloadVersion: UInt8 = 0x01
    public static let payloadHeaderLen = 8
    public static let maxHops: UInt8 = 2
    /// HEATMAP broadcast TTL (5 min); receivers drop `ttl_sec < 1` or `> 300`.
    public static let ttlSec: UInt16 = 300
    public static let reemitSec: UInt32 = 90
    public static let windowSec: UInt32 = 180
    /// Future clock skew accepted on a snapshot (`future_timestamp` beyond it).
    public static let maxClockSkewSec: UInt64 = 60
    /// A local organizer STAGE_UPDATE level wins while younger than 15 min.
    public static let organizerFreshSec: UInt64 = 900
    /// Client throttle between uplinks (server rule: |now − last| < 60 → `rate_limited`).
    public static let rateLimitSec: UInt64 = 60
    public static let maxFixAgeSec: Double = 120
    public static let maxAccuracyM: Double = 30
    public static let maxLevel: UInt8 = 4
    public static let unknownNibble: UInt8 = 0x0F
    public static let minZones = 1
    public static let maxZones = 64
    public static let bucketUnknown: UInt8 = 255
    /// 17 ASCII bytes of domain separation in the uplink preimage.
    public static let uplinkDomain = "linkup-heat-up-v1"
    public static let maxPayloadLen = 394
}

public enum HeatmapDecodeError: String, Error, Equatable, Sendable {
    case frameTooShort = "frame_too_short"
    case frameTooLarge = "frame_too_large"
    case badVersion = "bad_version"
    case badType = "bad_type"
    case badFlags = "bad_flags"
    case badHops = "bad_hops"
    case badTtl = "bad_ttl"
    case srcIdReserved = "src_id_reserved"
    case badDstId = "bad_dst_id"
    case lengthMismatch = "length_mismatch"
    case badPayloadLen = "bad_payload_len"
    case badKeyId = "bad_key_id"
    case badKind = "bad_kind"
    case badPayloadVer = "bad_payload_ver"
    case timestampMismatch = "timestamp_mismatch"
    case invalidZoneCount = "invalid_zone_count"
    case payloadLengthMismatch = "payload_length_mismatch"
    case invalidLevelNibble = "invalid_level_nibble"
    case invalidPaddingNibble = "invalid_padding_nibble"
    case unknownKeyId = "unknown_key_id"
    case srcIdMismatch = "src_id_mismatch"
    case badSignature = "bad_signature"
    case futureTimestamp = "future_timestamp"
    case expired
}

/// A verified HEATMAP snapshot. `levels[i]` is the CrowdScale level 0…4 of zone `i`, `nil` = unknown (0x0F).
public struct HeatmapSnapshot: Equatable, Sendable {
    public let keyId: UInt8
    public let msgId: Data
    public let srcId: Data
    public let hopCount: UInt8
    public let maxHops: UInt8
    public let trace: [Data]
    public let createdAt: UInt32
    public let snapshotAt: UInt32
    public let ttlSec: UInt16
    public let levels: [UInt8?]

    public var zoneCount: Int { levels.count }
    public var expiresAt: UInt64 { UInt64(createdAt) + UInt64(ttlSec) }
}

public enum HeatmapCodec {
    // MARK: - Decode + verify (§5.2–§5.5)

    /// Decodes and verifies a raw HEATMAP frame in the reference order. With `nowSec`, also rejects
    /// `created_at > now + 60` (`future_timestamp`) and `now > created_at + ttl` (`expired`).
    /// BLE and GET /heatmap frames both go through here (§6: same decode path).
    public static func decode(
        rawFrame: Data,
        keyStore: OrganizerKeyStore,
        nowSec: UInt64? = nil
    ) -> Result<HeatmapSnapshot, HeatmapDecodeError> {
        let buf = [UInt8](rawFrame)
        let env: Envelope
        switch envelope(buf, minPayloadLen: HeatConstants.payloadHeaderLen + 1) {
        case let .success(e): env = e
        case let .failure(error): return .failure(error)
        }
        let payload = env.payload
        let createdAt = env.createdAt

        let keyId = payload[0]
        let snapshotAt = readUInt32BE(payload, at: 3)
        guard (1...8).contains(keyId) else { return .failure(.badKeyId) }
        guard payload[1] == BroadcastKind.heatmap.rawValue else { return .failure(.badKind) }
        guard payload[2] == HeatConstants.payloadVersion else { return .failure(.badPayloadVer) }
        guard snapshotAt == createdAt else { return .failure(.timestampMismatch) }

        let levels: [UInt8?]
        switch unpackLevels(Array(payload[HeatConstants.payloadHeaderLen...]), zoneCount: Int(payload[7])) {
        case let .success(unpacked): levels = unpacked
        case let .failure(error): return .failure(error)
        }

        if let error = verifySignatureAndTime(env, keyId: keyId, keyStore: keyStore, nowSec: nowSec) {
            return .failure(error)
        }

        return .success(HeatmapSnapshot(
            keyId: keyId,
            msgId: env.msgId,
            srcId: env.srcId,
            hopCount: env.hopCount,
            maxHops: env.maxHops,
            trace: env.trace,
            createdAt: createdAt,
            snapshotAt: snapshotAt,
            ttlSec: env.ttlSec,
            levels: levels
        ))
    }

    /// The HEATMAP BCAST envelope (header, hop trace, payload, signature) shared by v1 zones and v2 grid frames
    /// (HEAT-GRID §3: a v2 payload travels in the unchanged v1 frame).
    struct Envelope {
        let header: [UInt8]
        let hopCount: UInt8
        let maxHops: UInt8
        let msgId: Data
        let createdAt: UInt32
        let ttlSec: UInt16
        let srcId: Data
        let trace: [Data]
        let payload: [UInt8]
        let signature: Data
    }

    /// §5.2 header checks in the reference order, then the length split. `minPayloadLen` is the smallest payload
    /// the caller's layout can have (v1: 9, v2 is re-checked by its own payload decoder).
    static func envelope(_ buf: [UInt8], minPayloadLen: Int) -> Result<Envelope, HeatmapDecodeError> {
        let headerLen = BLEConstants.headerSize
        let sigLen = BLEConstants.signatureSize
        guard buf.count >= headerLen + minPayloadLen + sigLen else { return .failure(.frameTooShort) }
        guard buf.count <= BLEConstants.maxFrameSize else { return .failure(.frameTooLarge) }

        let flags = buf[2]
        let hopCount = buf[3]
        let maxHops = buf[4]
        let reserved = buf[5]
        let msgId = Data(buf[6..<14])
        let createdAt = readUInt32BE(buf, at: 14)
        let ttlSec = UInt16(buf[18]) << 8 | UInt16(buf[19])
        let srcId = Data(buf[20..<28])
        let dstId = Data(buf[28..<36])
        let payloadLen = Int(buf[36]) << 8 | Int(buf[37])

        guard buf[0] == BLEConstants.version else { return .failure(.badVersion) }
        guard buf[1] == FrameType.bcast.rawValue else { return .failure(.badType) }
        guard flags == 0, reserved == 0 else { return .failure(.badFlags) }
        guard maxHops <= HeatConstants.maxHops, hopCount <= maxHops else { return .failure(.badHops) }
        guard ttlSec >= 1, ttlSec <= HeatConstants.ttlSec else { return .failure(.badTtl) }
        guard srcId != BLEConstants.zeroId, srcId != BLEConstants.broadcastId else { return .failure(.srcIdReserved) }
        guard dstId == BLEConstants.broadcastId else { return .failure(.badDstId) }

        let traceLen = BLEConstants.userIdLength * Int(hopCount)
        guard buf.count == headerLen + traceLen + payloadLen + sigLen else { return .failure(.lengthMismatch) }
        guard payloadLen >= minPayloadLen, payloadLen <= HeatConstants.maxPayloadLen else {
            return .failure(.badPayloadLen)
        }

        let trace = (0..<Int(hopCount)).map { i -> Data in
            let off = headerLen + BLEConstants.userIdLength * i
            return Data(buf[off..<(off + BLEConstants.userIdLength)])
        }
        let payloadStart = headerLen + traceLen
        return .success(Envelope(
            header: Array(buf[0..<headerLen]),
            hopCount: hopCount,
            maxHops: maxHops,
            msgId: msgId,
            createdAt: createdAt,
            ttlSec: ttlSec,
            srcId: srcId,
            trace: trace,
            payload: Array(buf[payloadStart..<(payloadStart + payloadLen)]),
            signature: Data(buf[(payloadStart + payloadLen)...])
        ))
    }

    /// Key lookup, the SPEC §7.1 src_id binding, the Ed25519 signature over `header(hop 0) || payload`, then
    /// (with `nowSec`) `future_timestamp` / `expired`. nil = verified.
    static func verifySignatureAndTime(
        _ env: Envelope,
        keyId: UInt8,
        keyStore: OrganizerKeyStore,
        nowSec: UInt64?
    ) -> HeatmapDecodeError? {
        guard let orgKey = keyStore.key(for: keyId) else { return .unknownKeyId }
        guard env.srcId == orgKey.expectedSourceId else { return .srcIdMismatch }
        var signed = env.header
        signed[3] = 0
        signed.append(contentsOf: env.payload)
        guard let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: orgKey.publicKey),
              publicKey.isValidSignature(env.signature, for: Data(signed)) else {
            return .badSignature
        }
        if let nowSec {
            // R2: a far-future frame must not block later snapshots through snapshot_at > latest.
            if UInt64(env.createdAt) > nowSec + HeatConstants.maxClockSkewSec { return .futureTimestamp }
            if nowSec > UInt64(env.createdAt) + UInt64(env.ttlSec) { return .expired }
        }
        return nil
    }

    /// Same checks on a frame that already passed SPEC §5 validation (relay pipeline §6.1 step 4).
    public static func decode(
        frame: LinkUpFrame,
        keyStore: OrganizerKeyStore,
        nowSec: UInt64? = nil
    ) -> Result<HeatmapSnapshot, HeatmapDecodeError> {
        guard let raw = try? frame.encode() else { return .failure(.lengthMismatch) }
        return decode(rawFrame: raw, keyStore: keyStore, nowSec: nowSec)
    }

    /// §6.1 drop reason for the relay pipeline / LOG v1. Same buckets as LOW-6 (`IssueReportCodec`):
    /// key_id / kind → `broadcast_kind`; payload content → `payload_len`; signature, key and src binding as
    /// for every organizer BCAST.
    public static func dropReason(for error: HeatmapDecodeError) -> DropReason {
        switch error {
        case .badSignature: return .badSignature
        case .unknownKeyId: return .unknownKey
        case .srcIdMismatch: return .organizerSource
        case .srcIdReserved: return .source
        case .badDstId: return .destination
        case .badTtl: return .ttl
        case .badVersion: return .version
        case .badType: return .type
        case .badHops: return .hopCount
        case .frameTooLarge: return .oversized
        case .frameTooShort, .lengthMismatch: return .lengthMismatch
        case .badKeyId, .badKind: return .broadcastKind
        case .badFlags, .badPayloadLen, .badPayloadVer, .timestampMismatch, .invalidZoneCount,
             .payloadLengthMismatch, .invalidLevelNibble, .invalidPaddingNibble:
            return .payloadLen
        case .futureTimestamp: return .clockSkew
        case .expired: return .expired
        }
    }

    // MARK: - 4-bit level packing (§5.3)

    /// High nibble = even zone, low nibble = odd zone; unknown = 0x0F; odd count pads the last low nibble with 0x0F.
    public static func packLevels(_ levels: [UInt8?]) -> Data? {
        guard (HeatConstants.minZones...HeatConstants.maxZones).contains(levels.count) else { return nil }
        guard levels.allSatisfy({ $0 == nil || $0! <= HeatConstants.maxLevel }) else { return nil }
        var out = Data()
        var i = 0
        while i < levels.count {
            let hi = levels[i] ?? HeatConstants.unknownNibble
            let lo = i + 1 < levels.count ? (levels[i + 1] ?? HeatConstants.unknownNibble) : HeatConstants.unknownNibble
            out.append(hi << 4 | lo)
            i += 2
        }
        return out
    }

    public static func unpackLevels(_ packed: [UInt8], zoneCount: Int) -> Result<[UInt8?], HeatmapDecodeError> {
        guard (HeatConstants.minZones...HeatConstants.maxZones).contains(zoneCount) else {
            return .failure(.invalidZoneCount)
        }
        guard packed.count == (zoneCount + 1) / 2 else { return .failure(.payloadLengthMismatch) }
        func valid(_ nibble: UInt8) -> Bool { nibble <= HeatConstants.maxLevel || nibble == HeatConstants.unknownNibble }
        var levels: [UInt8?] = []
        levels.reserveCapacity(zoneCount)
        for (i, byte) in packed.enumerated() {
            let hi = byte >> 4
            let lo = byte & 0x0F
            guard valid(hi) else { return .failure(.invalidLevelNibble) }
            levels.append(hi == HeatConstants.unknownNibble ? nil : hi)
            if 2 * i + 1 < zoneCount {
                guard valid(lo) else { return .failure(.invalidLevelNibble) }
                levels.append(lo == HeatConstants.unknownNibble ? nil : lo)
            } else if lo != HeatConstants.unknownNibble {
                return .failure(.invalidPaddingNibble)
            }
        }
        return .success(levels)
    }

    // MARK: - Build (mock server and tests; production frames come from the HEAT-1 server)

    public static func payload(keyId: UInt8, snapshotAt: UInt32, levels: [UInt8?]) -> Data? {
        guard (1...8).contains(keyId), let packed = packLevels(levels) else { return nil }
        var p = Data([keyId, BroadcastKind.heatmap.rawValue, HeatConstants.payloadVersion])
        appendUInt32BE(snapshotAt, to: &p)
        p.append(UInt8(levels.count))
        p.append(packed)
        return p
    }

    /// Hop-0 HEATMAP frame signed with an organizer/server key (`created_at = snapshot_at`).
    public static func makeFrame(
        keyId: UInt8,
        signingKey: Curve25519.Signing.PrivateKey,
        snapshotAt: UInt32,
        levels: [UInt8?],
        msgId: Data = IssueReportCodec.randomMsgId(),
        ttlSec: UInt16 = HeatConstants.ttlSec
    ) throws -> LinkUpFrame {
        guard let payload = payload(keyId: keyId, snapshotAt: snapshotAt, levels: levels) else {
            throw FrameValidationError.invalidBroadcastBody
        }
        let srcId = IssueReportCodec.sourceId(for: signingKey.publicKey.rawRepresentation)
        func frame(_ signature: Data?) -> LinkUpFrame {
            LinkUpFrame(
                type: .bcast,
                flags: [],
                hopCount: 0,
                maxHops: HeatConstants.maxHops,
                msgId: msgId,
                createdAt: snapshotAt,
                ttlSec: ttlSec,
                srcId: srcId,
                dstId: BLEConstants.broadcastId,
                hopTrace: [],
                payload: payload,
                signature: signature
            )
        }
        let signature = try signingKey.signature(for: frame(nil).signedBytes())
        return frame(signature)
    }

    // MARK: - POST /crowd uplink preimage (§3.2)

    /// 56 bytes: "linkup-heat-up-v1" | zone_id | level | people_range_bucket | window_end (u32 BE) | install_pubkey.
    public static func uplinkSignedBytes(
        zoneId: UInt8,
        level: UInt8,
        peopleRangeBucket: UInt8,
        windowEnd: UInt32,
        installPublicKey: Data
    ) -> Data {
        var out = Data(HeatConstants.uplinkDomain.utf8)
        out.append(contentsOf: [zoneId, level, peopleRangeBucket])
        appendUInt32BE(windowEnd, to: &out)
        out.append(installPublicKey)
        return out
    }

    // MARK: - Helpers

    static func readUInt32BE(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16 | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3])
    }

    private static func appendUInt32BE(_ value: UInt32, to data: inout Data) {
        data.append(contentsOf: [UInt8(value >> 24 & 0xFF), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)])
    }
}

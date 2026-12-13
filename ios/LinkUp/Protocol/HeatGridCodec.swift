import Foundation

// HEAT-GRID v2 frames (docs/spec/HEAT-GRID.md §3, §4.2): a v2 grid payload inside the UNCHANGED v1 HEATMAP BCAST
// frame (same kind 0x06, payload version byte 2). Same envelope checks, src_id binding and organizer signature as
// v1 (`HeatmapCodec.envelope` / `verifySignatureAndTime`); only the payload decoder differs, and the version byte
// keeps the two layouts mutually unreadable rather than mutually corrupting. BLE and `GET /grid` frames both come
// through here, exactly like Android `HeatGridSync.decodeFrame`.

/// One verified v2 region snapshot, as the map layer consumes it.
public struct HeatGridSnapshot: Equatable, Sendable {
    public let keyId: UInt8
    public let msgId: Data
    public let srcId: Data
    public let hopCount: UInt8
    public let createdAt: UInt32
    public let snapshotAt: UInt32
    public let ttlSec: UInt16
    public let cells: [HeatGrid.PayloadCell]

    public var expiresAt: UInt64 { UInt64(createdAt) + UInt64(ttlSec) }
}

public enum HeatGridFrameError: Error, Equatable, Sendable {
    /// Envelope, signature, key binding or clock (v1 vocabulary).
    case frame(HeatmapDecodeError)
    /// The v2 payload itself (`decodeGridPayload` reasons).
    case payload(HeatGrid.RejectReason)
}

public enum HeatGridCodec {
    /// True when a HEATMAP BCAST payload carries the v2 version byte (the decoder picks the layout by it).
    public static func isGridPayload(_ payload: Data) -> Bool {
        payload.count > 2 && Int(payload[payload.startIndex + 2]) == HeatGrid.payloadVersion
    }

    /// Decodes and verifies a raw v2 frame: envelope → v2 payload → `snapshot_at == created_at` → key, src_id and
    /// signature → (with `nowSec`) future / expired. Nothing about the cells is trusted before the signature.
    public static func decode(
        rawFrame: Data,
        keyStore: OrganizerKeyStore,
        nowSec: UInt64? = nil
    ) -> Result<HeatGridSnapshot, HeatGridFrameError> {
        let env: HeatmapCodec.Envelope
        switch HeatmapCodec.envelope([UInt8](rawFrame), minPayloadLen: HeatGrid.payloadHeaderLen) {
        case let .success(e): env = e
        case let .failure(error): return .failure(.frame(error))
        }
        let payload: HeatGrid.DecodedPayload
        switch HeatGrid.decodeGridPayload(Data(env.payload)) {
        case let .success(p): payload = p
        case let .failure(reason): return .failure(.payload(reason))
        }
        guard payload.snapshotAt == env.createdAt else { return .failure(.frame(.timestampMismatch)) }
        if let error = HeatmapCodec.verifySignatureAndTime(
            env, keyId: UInt8(payload.keyId), keyStore: keyStore, nowSec: nowSec
        ) {
            return .failure(.frame(error))
        }
        return .success(HeatGridSnapshot(
            keyId: UInt8(payload.keyId),
            msgId: env.msgId,
            srcId: env.srcId,
            hopCount: env.hopCount,
            createdAt: env.createdAt,
            snapshotAt: payload.snapshotAt,
            ttlSec: env.ttlSec,
            cells: payload.cells
        ))
    }

    /// Same checks on a frame that already passed SPEC §5 validation (relay pipeline §6.1 step 4).
    public static func decode(
        frame: LinkUpFrame,
        keyStore: OrganizerKeyStore,
        nowSec: UInt64? = nil
    ) -> Result<HeatGridSnapshot, HeatGridFrameError> {
        guard let raw = try? frame.encode() else { return .failure(.frame(.lengthMismatch)) }
        return decode(rawFrame: raw, keyStore: keyStore, nowSec: nowSec)
    }

    /// §6.1 drop reason, same buckets as v1/Android: key id / kind → `broadcast_kind`, payload → `payload_len`.
    public static func dropReason(for error: HeatGridFrameError) -> DropReason {
        switch error {
        case let .frame(e): return HeatmapCodec.dropReason(for: e)
        case .payload(.keyIdZero), .payload(.keyIdRange), .payload(.wrongKind): return .broadcastKind
        case .payload: return .payloadLen
        }
    }
}

/// The phone's newest verified grid snapshot (RAM only), like Android `latestHeatGrid`: applied only when it
/// verifies, is not future-dated beyond 60 s or expired (HEAT §5.5), and is strictly newer than the current one.
public struct HeatGridClientStore: Equatable, Sendable {
    public enum ApplyResult: Equatable, Sendable {
        case applied(HeatGridSnapshot)
        case notNewer(HeatGridSnapshot)
        case rejected(HeatGridFrameError)
    }

    public private(set) var latestSnapshot: HeatGridSnapshot?

    public init() {}

    public mutating func apply(rawFrame: Data, keyStore: OrganizerKeyStore, nowSec: UInt64) -> ApplyResult {
        switch HeatGridCodec.decode(rawFrame: rawFrame, keyStore: keyStore, nowSec: nowSec) {
        case let .failure(error):
            return .rejected(error)
        case let .success(snapshot):
            if let latest = latestSnapshot, snapshot.snapshotAt <= latest.snapshotAt {
                return .notNewer(snapshot)
            }
            latestSnapshot = snapshot
            return .applied(snapshot)
        }
    }

    /// The snapshot for the map, or nil once it expired (no stale crowd drawn as current).
    public func current(nowSec: UInt64) -> HeatGridSnapshot? {
        guard let snapshot = latestSnapshot, nowSec <= snapshot.expiresAt else { return nil }
        return snapshot
    }
}

import Foundation

/// A mutually paired friend stored locally (`SPEC.md §8.1`).
public struct PairedFriend: Identifiable, Codable, Equatable, Hashable, Sendable {
    /// 8-byte `user_id` of the friend.
    public let id: Data
    /// UTF-8 display name (1..32 bytes).
    public var displayName: String
    /// Timestamp when the friend was paired.
    public let pairedAt: Date
    /// Optional 32-byte Ed25519 identity public key (`ik`, SPEC v1.3 §7.3/§7.4). `nil` for legacy v1 pairs.
    public var ed25519PublicKey: Data?
    /// Optional 32-byte X25519 location public key (`pk`, SPEC v1.3 §7.3). `nil` for legacy v1 pairs.
    public var x25519PublicKey: Data?

    /// Lowercase 16-character hex representation of `id`.
    public var idHex: String {
        id.map { String(format: "%02x", $0) }.joined()
    }

    public init(
        id: Data,
        displayName: String,
        pairedAt: Date = Date(),
        ed25519PublicKey: Data? = nil,
        x25519PublicKey: Data? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.pairedAt = pairedAt
        self.ed25519PublicKey = ed25519PublicKey
        self.x25519PublicKey = x25519PublicKey
    }
}

/// Direct friend-to-friend chat message (`SPEC.md §5.3` MSG + RECEIPT).
public struct ChatMessage: Identifiable, Codable, Equatable, Hashable, Sendable {
    /// 8-byte `msg_id` (dedup key).
    public let id: Data
    /// 8-byte originator `user_id`.
    public let senderId: Data
    /// 8-byte recipient `user_id`.
    public let recipientId: Data
    /// UTF-8 message body (1..280 bytes).
    public let text: String
    /// Origin timestamp (`created_at`).
    public let createdAt: Date
    /// Ordered list of 8-byte relay `user_id`s traversed by the MSG frame.
    public var hopTrace: [Data]
    /// `true` if originated by the local user.
    public let isOutgoing: Bool
    /// `true` once a matching `RECEIPT` frame has been received (for outgoing messages).
    public var delivered: Bool
    /// Ordered list of 8-byte relay `user_id`s traversed by the returning `RECEIPT` frame.
    public var receiptTrace: [Data]?

    public init(
        id: Data,
        senderId: Data,
        recipientId: Data,
        text: String,
        createdAt: Date,
        hopTrace: [Data] = [],
        isOutgoing: Bool,
        delivered: Bool = false,
        receiptTrace: [Data]? = nil
    ) {
        self.id = id
        self.senderId = senderId
        self.recipientId = recipientId
        self.text = text
        self.createdAt = createdAt
        self.hopTrace = hopTrace
        self.isOutgoing = isOutgoing
        self.delivered = delivered
        self.receiptTrace = receiptTrace
    }
}

/// Signed organizer broadcast (`SPEC.md §5.3` BCAST, `§7`).
public struct OrganizerBroadcast: Identifiable, Codable, Equatable, Hashable, Sendable {
    /// 8-byte `msg_id`.
    public let id: Data
    /// Preloaded organizer `key_id` that signed this broadcast.
    public let keyId: UInt8
    /// Broadcast kind (`0x01` alert text, `0x02` stage update JSON).
    public let kind: UInt8
    /// Decoded UTF-8 body (alert text or raw JSON string for kind `0x02`).
    public let text: String
    /// Origin timestamp (`created_at`).
    public let createdAt: Date
    /// Ordered list of 8-byte relay `user_id`s traversed.
    public let hopTrace: [Data]
    /// `true` when Ed25519 signature and `org_src_id` verified against `keyId`.
    public let verified: Bool

    public init(
        id: Data,
        keyId: UInt8,
        kind: UInt8,
        text: String,
        createdAt: Date,
        hopTrace: [Data] = [],
        verified: Bool
    ) {
        self.id = id
        self.keyId = keyId
        self.kind = kind
        self.text = text
        self.createdAt = createdAt
        self.hopTrace = hopTrace
        self.verified = verified
    }
}

/// Live proximity radar entry for a nearby LinkUp peer (`SPEC.md §3.2`).
///
/// Keyed by `userId` (not `peripheralId`) so radar state survives Android RPA address rotation.
public struct RadarPeer: Identifiable, Equatable, Hashable, Sendable {
    /// 8-byte `user_id` read from the peer's `IDENTITY` characteristic.
    public let userId: Data
    /// UTF-8 display name from `IDENTITY` (or paired friend override).
    public var displayName: String
    /// Most recent raw CoreBluetooth RSSI (dBm).
    public var rawRSSI: Int
    /// Kalman-smoothed RSSI (dBm).
    public var smoothedRSSI: Double
    /// Estimated line-of-sight distance in meters.
    public var estimatedMeters: Double
    /// Timestamp of most recent RSSI observation.
    public var lastSeen: Date
    /// Hop count (`0` for directly seen BLE neighbor).
    public var hopCount: Int
    /// Most recent CoreBluetooth peripheral UUID handle.
    public var peripheralId: UUID
    /// CAL-2 RSSI band (hysteresis + 30 s timeout).
    public var proximity: ProximityBucket
    /// Release wording: "Very close · About 1 m" / "Nearby" / "Far" (meters only inside Very close).
    public var proximityText: String

    public var id: Data { userId }

    public init(
        userId: Data,
        displayName: String,
        rawRSSI: Int,
        smoothedRSSI: Double,
        estimatedMeters: Double,
        lastSeen: Date = Date(),
        hopCount: Int = 0,
        peripheralId: UUID,
        proximity: ProximityBucket = .outOfRange,
        proximityText: String = Cal2Rssi.bandWord(.outOfRange)
    ) {
        self.userId = userId
        self.displayName = displayName
        self.rawRSSI = rawRSSI
        self.smoothedRSSI = smoothedRSSI
        self.estimatedMeters = estimatedMeters
        self.lastSeen = lastSeen
        self.hopCount = hopCount
        self.peripheralId = peripheralId
        self.proximity = proximity
        self.proximityText = proximityText
    }
}

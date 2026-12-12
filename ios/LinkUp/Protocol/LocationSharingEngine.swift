import CryptoKit
import Foundation

// MARK: - Volatile Peer Location Fix (RAM-Only, Never Persisted)

/// In-memory peer GPS fix decrypted from a verified `LOC` (`0x04`) frame.
/// Intentionally NOT `Codable` — coordinates MUST NEVER be written to disk or logs (SPEC §7.3).
public struct PeerLocationFix: Equatable, Sendable {
    public let peerId: Data
    public let latitude: Double
    public let longitude: Double
    public let accuracyMeters: Double
    public let capturedAt: UInt32
    public let receivedAt: UInt32

    public init(
        peerId: Data,
        latitude: Double,
        longitude: Double,
        accuracyMeters: Double,
        capturedAt: UInt32,
        receivedAt: UInt32
    ) {
        self.peerId = peerId
        self.latitude = latitude
        self.longitude = longitude
        self.accuracyMeters = accuracyMeters
        self.capturedAt = capturedAt
        self.receivedAt = receivedAt
    }
}

public enum PeerLocationFreshness: Equatable, Sendable {
    /// `0...15` seconds old.
    case fresh(ageSeconds: Int)
    /// `16...60` seconds old.
    case aging(ageSeconds: Int)
    /// Missing, revoked (`FLAG_STOP`), or expired (`> 60` s).
    case unknown
}

// MARK: - Persisted Monotonic Sequence Counters (§7.3)

/// Persisted per-key-fingerprint `LOC` sequence counters (zero coordinates stored).
public struct LocSequenceSnapshot: Codable, Equatable, Sendable {
    public var txSeqByKeyFp: [String: UInt32]
    public var rxSeqByKeyFp: [String: UInt32]

    public init(
        txSeqByKeyFp: [String: UInt32] = [:],
        rxSeqByKeyFp: [String: UInt32] = [:]
    ) {
        self.txSeqByKeyFp = txSeqByKeyFp
        self.rxSeqByKeyFp = rxSeqByKeyFp
    }
}

// MARK: - LOC Receive Outcomes

public enum LocDropReason: String, Equatable, Hashable, Sendable {
    case unauthorizedPeer = "unauthorized_peer"
    case maxHops = "max_hops"
    case ttl = "ttl"
    case destination = "destination"
    case expired = "expired"
    case clockSkew = "clock_skew"
    case badAEAD = "bad_aead"
    case replaySeq = "replay_seq"
    case invalidPayload = "payload_len"
}

public enum LocReceiveOutcome: Equatable, Sendable {
    case updated(PeerLocationFix)
    case stopped(peerId: Data)
    case drop(LocDropReason)
}

// MARK: - LocationSharingEngine (LOW-1, BLE-SPEC v1.3 §5.3 & §7.3)

/// Opt-in, foreground-only, pairwise AEAD-encrypted direct friend location engine (`LOC`, `0x04`).
///
/// Privacy & safety invariants (SPEC §7.3):
/// - Sharing is OFF by default and auto-expires after 15 minutes (`900` s).
/// - Emits encrypted `FLAG_STOP` on disable, friend removal, or 15-minute expiry.
/// - Persists ONLY key-fingerprint monotonic sequence counters (`txSeqByKeyFp` / `rxSeqByKeyFp`).
/// - Coordinates live exclusively in volatile RAM (`cachedFixes`), auto-purged after 60 s or on `FLAG_STOP`.
/// - Zero coordinates or accuracy values are ever logged.
public final class LocationSharingEngine {
    public static let defaultTtlSec: UInt16 = 30
    public static let sessionMaxDurationSec: UInt32 = 900
    public static let minSendIntervalSec: UInt32 = 3
    public static let heartbeatIntervalSec: UInt32 = 10
    public static let minMoveMeters: Double = 2.0
    public static let maxAcceptableAccuracyMeters: Double = 25.0
    public static let maxFreshAgeSec: Int = 15
    public static let maxAgingAgeSec: Int = 60

    public let ownId: Data
    public let deviceKeys: DeviceKeyStore
    public let sequenceStorageURL: URL?

    private let randomBytesProvider: (Int) -> Data

    /// Currently active sharing recipient (default `nil` = OFF).
    public private(set) var activeSharingPeerId: Data? = nil
    /// Unix timestamp when the 15-minute sharing session auto-expires.
    public private(set) var sharingExpiresAt: UInt32? = nil

    private var activeSharingPeerXpk: Data? = nil
    private var lastSentTimestamp: UInt32? = nil
    private var lastSentLat: Double? = nil
    private var lastSentLon: Double? = nil

    /// Volatile RAM-only cache of received peer fixes (never persisted to disk).
    private var cachedFixes: [Data: PeerLocationFix] = [:]

    /// Persisted key-fingerprint monotonic sequence counters (`txSeqByKeyFp`, `rxSeqByKeyFp`).
    private var sequenceSnapshot: LocSequenceSnapshot
    /// Throttles persisted `rx_seq` writes to at most one per 10 s (SPEC §7.3 review nit).
    private var lastRxSeqPersistAt: UInt32? = nil

    public init(
        ownId: Data,
        deviceKeys: DeviceKeyStore,
        sequenceStorageURL: URL? = nil,
        randomBytesProvider: @escaping (Int) -> Data = PairingEngine.defaultRandomBytes
    ) {
        self.ownId = ownId
        self.deviceKeys = deviceKeys
        self.sequenceStorageURL = sequenceStorageURL
        self.randomBytesProvider = randomBytesProvider
        if let url = sequenceStorageURL {
            self.sequenceSnapshot = Self.loadSequenceSnapshot(from: url)
        } else {
            self.sequenceSnapshot = LocSequenceSnapshot()
        }
    }

    // MARK: - Opt-In Sharing Lifecycle

    /// Enables opt-in location sharing with a paired friend who has an authenticated 32-byte X25519 key.
    /// Sets the 15-minute auto-expiry cap (`now + 900`).
    @discardableResult
    public func enableSharing(
        with peerId: Data,
        peerX25519PublicKey: Data,
        now: UInt32
    ) -> Bool {
        guard PeerIdentity.isValidUserId(peerId),
              peerX25519PublicKey.count == 32,
              (try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerX25519PublicKey)) != nil else {
            return false
        }
        activeSharingPeerId = peerId
        activeSharingPeerXpk = peerX25519PublicKey
        sharingExpiresAt = now &+ Self.sessionMaxDurationSec
        lastSentTimestamp = nil
        lastSentLat = nil
        lastSentLon = nil
        return true
    }

    /// Immediately disables sharing and emits an encrypted `FLAG_STOP` `LOC` frame (`lat=0, lon=0, acc=0`).
    @discardableResult
    public func disableSharing(now: UInt32) -> LinkUpFrame? {
        guard let peerId = activeSharingPeerId,
              let peerXpk = activeSharingPeerXpk else {
            clearSharingState()
            return nil
        }
        clearSharingState()
        return buildEncryptedLocFrame(
            to: peerId,
            peerXpk: peerXpk,
            latE7: 0,
            lonE7: 0,
            accuracyDm: 0,
            locFlags: LocPlaintext.flagStop,
            now: now
        )
    }

    /// Erases any cached RAM fix for `peerId`, and if currently sharing with `peerId`, disables sharing
    /// and emits an encrypted `FLAG_STOP` frame.
    @discardableResult
    public func handleFriendRemoved(_ peerId: Data, now: UInt32) -> LinkUpFrame? {
        cachedFixes.removeValue(forKey: peerId)
        if activeSharingPeerId == peerId {
            return disableSharing(now: now)
        }
        return nil
    }

    // MARK: - Outgoing LOC Frame Production (§5.3, §7.3)

    /// Produces an encrypted 82-byte `LOC` (`0x04`) frame if sharing is active, unexpired, accurate (`<= 25 m`),
    /// and satisfies the cadence gate (`>= 3 s` since last send, and either moved `>= 2 m` or `>= 10 s` heartbeat).
    /// Persists the incremented `next_tx_seq[fp_send]` **before** returning the frame.
    public func produceLocationFrameIfDue(
        latitude: Double,
        longitude: Double,
        accuracyMeters: Double,
        now: UInt32
    ) -> LinkUpFrame? {
        guard let peerId = activeSharingPeerId,
              let peerXpk = activeSharingPeerXpk,
              let expiresAt = sharingExpiresAt,
              now < expiresAt else {
            return nil
        }

        guard latitude.isFinite, longitude.isFinite,
              abs(latitude) <= 90.0, abs(longitude) <= 180.0,
              accuracyMeters.isFinite,
              accuracyMeters >= 0.0,
              accuracyMeters <= Self.maxAcceptableAccuracyMeters else {
            return nil
        }

        // Cadence gate: min 3 s interval; < 10 s requires >= 2.0 m movement
        if let lastSentAt = lastSentTimestamp {
            let elapsed = now >= lastSentAt ? (now - lastSentAt) : 0
            if elapsed < Self.minSendIntervalSec {
                return nil
            }
            if elapsed < Self.heartbeatIntervalSec,
               let prevLat = lastSentLat,
               let prevLon = lastSentLon {
                let moved = FriendDirectionMath.haversineDistanceMeters(
                    fromLat: prevLat,
                    fromLon: prevLon,
                    toLat: latitude,
                    toLon: longitude
                )
                if moved < Self.minMoveMeters {
                    return nil
                }
            }
        }

        let latE7 = FriendDirectionMath.quantizeCoordE7(latitude)
        let lonE7 = FriendDirectionMath.quantizeCoordE7(longitude)
        let accuracyDm = UInt16(clamping: Int((accuracyMeters * 10.0).rounded()))

        guard let frame = buildEncryptedLocFrame(
            to: peerId,
            peerXpk: peerXpk,
            latE7: latE7,
            lonE7: lonE7,
            accuracyDm: accuracyDm,
            locFlags: 0,
            now: now
        ) else {
            return nil
        }

        lastSentTimestamp = now
        lastSentLat = latitude
        lastSentLon = longitude
        return frame
    }

    // MARK: - Incoming LOC Frame Handling (§6.1, §7.3)

    /// Validates, authenticates, decrypts, and replay-checks an incoming `LOC` (`0x04`) frame.
    public func handleIncomingLocFrame(
        _ frame: LinkUpFrame,
        senderX25519PublicKey: Data?,
        now: UInt32
    ) -> LocReceiveOutcome {
        guard frame.type == .loc else {
            return .drop(.invalidPayload)
        }
        guard frame.maxHops == 0, frame.hopCount == 0 else {
            return .drop(.maxHops)
        }
        guard (1...60).contains(frame.ttlSec) else {
            return .drop(.ttl)
        }
        guard frame.dstId == ownId else {
            return .drop(.destination)
        }
        guard frame.payload.count == 44 else {
            return .drop(.invalidPayload)
        }

        // Symmetric ±300 s offline clock skew (§6.1 / §7.3)
        let now64 = UInt64(now)
        let created64 = UInt64(frame.createdAt)
        let ttl64 = UInt64(frame.ttlSec)
        if now64 > created64 + ttl64 + BLEConstants.clockSkewSec {
            return .drop(.expired)
        }
        if created64 > now64 + BLEConstants.clockSkewSec {
            return .drop(.clockSkew)
        }

        guard let senderXpkData = senderX25519PublicKey,
              senderXpkData.count == 32,
              let senderPubKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: senderXpkData) else {
            return .drop(.unauthorizedPeer)
        }

        let keyFpHex: String
        let plaintext: LocPlaintext
        do {
            let (_, fp) = try PairingCrypto.deriveLocKey(
                myPrivateKey: deviceKeys.x25519PrivateKey,
                peerPublicKey: senderPubKey,
                srcId: frame.srcId,
                dstId: frame.dstId
            )
            keyFpHex = fp.hexString
            plaintext = try PairingCrypto.decryptLocPayload(
                frame: frame,
                myPrivateKey: deviceKeys.x25519PrivateKey,
                peerPublicKey: senderPubKey
            )
        } catch {
            return .drop(.badAEAD)
        }

        // Persisted key-fingerprint monotonic sequence replay protection (§7.3)
        let lastRxSeq = sequenceSnapshot.rxSeqByKeyFp[keyFpHex] ?? 0
        guard plaintext.seq > lastRxSeq else {
            return .drop(.replaySeq)
        }
        sequenceSnapshot.rxSeqByKeyFp[keyFpHex] = plaintext.seq
        // Batch the persisted rx_seq update: one fsync per 10 s is enough to survive a
        // restart without turning a 3 s location cadence into a disk-write loop. A
        // STOP (revocation) always persists immediately, and the first frame after a
        // launch has no throttle window, so the replay check is anchored right away.
        let mustPersist = lastRxSeqPersistAt == nil
            || plaintext.isStop
            || now >= (lastRxSeqPersistAt ?? 0) &+ 10
        if mustPersist {
            persistSequenceSnapshot()
            lastRxSeqPersistAt = now
        }

        if plaintext.isStop {
            cachedFixes.removeValue(forKey: frame.srcId)
            return .stopped(peerId: frame.srcId)
        }

        let fix = PeerLocationFix(
            peerId: frame.srcId,
            latitude: Double(plaintext.latE7) / 1e7,
            longitude: Double(plaintext.lonE7) / 1e7,
            accuracyMeters: Double(plaintext.accuracyDm) / 10.0,
            capturedAt: frame.createdAt,
            receivedAt: now
        )
        cachedFixes[frame.srcId] = fix
        return .updated(fix)
    }

    // MARK: - Freshness & Auto-Expiry

    /// Returns the volatile RAM fix and freshness state for `peerId`, auto-purging fixes older than 60 s.
    public func freshness(
        for peerId: Data,
        now: UInt32
    ) -> (fix: PeerLocationFix?, state: PeerLocationFreshness) {
        guard let fix = cachedFixes[peerId] else {
            return (nil, .unknown)
        }
        let age = now >= fix.receivedAt ? Int(now - fix.receivedAt) : 0
        if age > Self.maxAgingAgeSec {
            cachedFixes.removeValue(forKey: peerId)
            return (nil, .unknown)
        }
        if age <= Self.maxFreshAgeSec {
            return (fix, .fresh(ageSeconds: age))
        }
        return (fix, .aging(ageSeconds: age))
    }

    /// Purges any cached fixes older than 60 s and auto-stops sharing (emitting `FLAG_STOP`)
    /// if the 15-minute session cap has expired.
    @discardableResult
    public func tickExpiry(now: UInt32) -> LinkUpFrame? {
        cachedFixes = cachedFixes.filter { _, fix in
            let age = now >= fix.receivedAt ? Int(now - fix.receivedAt) : 0
            return age <= Self.maxAgingAgeSec
        }
        if let expiresAt = sharingExpiresAt, now >= expiresAt {
            return disableSharing(now: now)
        }
        return nil
    }

    // MARK: - Private Helpers

    private func clearSharingState() {
        activeSharingPeerId = nil
        activeSharingPeerXpk = nil
        sharingExpiresAt = nil
        lastSentTimestamp = nil
        lastSentLat = nil
        lastSentLon = nil
    }

    private func buildEncryptedLocFrame(
        to peerId: Data,
        peerXpk: Data,
        latE7: Int32,
        lonE7: Int32,
        accuracyDm: UInt16,
        locFlags: UInt8,
        now: UInt32
    ) -> LinkUpFrame? {
        guard let peerPubKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerXpk),
              let (key, fp) = try? PairingCrypto.deriveLocKey(
                myPrivateKey: deviceKeys.x25519PrivateKey,
                peerPublicKey: peerPubKey,
                srcId: ownId,
                dstId: peerId
              ) else {
            return nil
        }

        let fpHex = fp.hexString
        let nextSeq = (sequenceSnapshot.txSeqByKeyFp[fpHex] ?? 0) &+ 1
        // Persist incremented next_tx_seq BEFORE transmitting (SPEC §7.3)
        sequenceSnapshot.txSeqByKeyFp[fpHex] = nextSeq
        persistSequenceSnapshot()

        let msgId = randomBytesProvider(BLEConstants.msgIdLength)
        let placeholder = LinkUpFrame(
            type: .loc,
            flags: [],
            hopCount: 0,
            maxHops: 0,
            msgId: msgId,
            createdAt: now,
            ttlSec: Self.defaultTtlSec,
            srcId: ownId,
            dstId: peerId,
            hopTrace: [],
            payload: Data(repeating: 0, count: 44),
            signature: nil
        )
        let plaintext = LocPlaintext(
            latE7: latE7,
            lonE7: lonE7,
            accuracyDm: accuracyDm,
            seq: nextSeq,
            locFlags: locFlags
        )
        guard let encryptedPayload = try? PairingCrypto.encryptLocPayload(
            plaintext: plaintext,
            headerBytes: placeholder.headerBytes,
            key: key
        ) else {
            return nil
        }

        return LinkUpFrame(
            type: .loc,
            flags: [],
            hopCount: 0,
            maxHops: 0,
            msgId: msgId,
            createdAt: now,
            ttlSec: Self.defaultTtlSec,
            srcId: ownId,
            dstId: peerId,
            hopTrace: [],
            payload: encryptedPayload,
            signature: nil
        )
    }

    private func persistSequenceSnapshot() {
        guard let url = sequenceStorageURL else {
            return
        }
        let data: Data
        do {
            data = try JSONEncoder().encode(sequenceSnapshot)
        } catch {
            // Never include coordinates or sequence values in the log line.
            NSLog("LOW1 LOC sequence snapshot encode failed: %@", String(describing: error))
            return
        }
        let dir = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        } catch {
            NSLog("LOW1 LOC sequence snapshot persist failed: %@", String(describing: error))
        }
    }

    private static func loadSequenceSnapshot(from url: URL) -> LocSequenceSnapshot {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(LocSequenceSnapshot.self, from: data) else {
            return LocSequenceSnapshot()
        }
        return decoded
    }
}

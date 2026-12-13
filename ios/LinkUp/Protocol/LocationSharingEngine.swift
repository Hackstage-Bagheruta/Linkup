import CryptoKit
import Foundation
import Security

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
    /// SPEC v1.3.1: AEAD-valid but `loc_flags`/coordinates break the §5.3 rules (seq not advanced).
    case invalidFlags = "loc_flags"
}

public enum LocReceiveOutcome: Equatable, Sendable {
    /// Decrypted, flag-validated and replay-checked; `entry` is the friend's new RAM state.
    case accepted(peerId: Data, plaintext: LocPlaintext, entry: Radar3.ReceiverEntry)
    case drop(LocDropReason)
}

// MARK: - RADAR-3 Location Sharing Engine (LOC 0x04, SPEC v1.3.1 §5.3/§7.3, docs/spec/RADAR-3.md)

/// Builds and opens pairwise AEAD `LOC` frames and keeps the RAM-only per-friend radar state.
/// Policy (when to send) lives in `Radar3.senderDecision`; this class only does crypto, seq and bookkeeping.
/// Coordinates are never logged, never persisted, never handed to the map.
public final class LocationSharingEngine {
    public let ownId: Data
    public let deviceKeys: DeviceKeyStore
    public let sequenceStorageURL: URL?
    /// SPEC §7.3: seq counters share the storage lifetime of the keys (Keychain, survives reinstall like
    /// `DeviceKeyStore`), so a reinstall cannot restart `next_tx_seq` at 1 below the friend's `last_rx_seq`.
    public let sequenceKeychainService: String?
    public static let sequenceKeychainAccount = "loc.seq.v1"

    private let randomBytesProvider: (Int) -> Data

    /// RAM-only per-friend receiver state (fix + request window).
    public private(set) var entries: [Data: Radar3.ReceiverEntry] = [:]
    /// Last `LOC` sent to each friend (any flags) and last one that carried coordinates.
    public private(set) var lastTxAt: [Data: UInt32] = [:]
    public private(set) var lastCoordsTxAt: [Data: UInt32] = [:]

    #if DEBUG
    /// UI-test fixture only (`-LinkUpUITestRadar6`): seed a received fix without crypto. Not in Release.
    func debugSetReceivedFix(for peerId: Data, _ fix: Radar3.ReceivedFix) {
        var e = entries[peerId] ?? Radar3.ReceiverEntry()
        e.fix = fix
        entries[peerId] = e
    }
    #endif

    /// Persisted key-fingerprint monotonic sequence counters (`txSeqByKeyFp`, `rxSeqByKeyFp`).
    private var sequenceSnapshot: LocSequenceSnapshot
    /// Throttles persisted `rx_seq` writes to at most one per 10 s (SPEC §7.3 review nit).
    private var lastRxSeqPersistAt: UInt32? = nil

    /// BUGHUNT-1 F6: serial queue for the durable sequence snapshot (Keychain + file), so the 1 s RADAR-3 tick
    /// never waits on `SecItemUpdate` or an atomic rewrite.
    private let sequencePersistenceQueue = DispatchQueue(
        label: "org.linkup.loc.seq-persistence",
        qos: .utility
    )
    private let sequenceWriteCountLock = NSLock()
    private var sequenceWritesOffMain = 0

    public init(
        ownId: Data,
        deviceKeys: DeviceKeyStore,
        sequenceStorageURL: URL? = nil,
        sequenceKeychainService: String? = nil,
        randomBytesProvider: @escaping (Int) -> Data = PairingEngine.defaultRandomBytes
    ) {
        self.ownId = ownId
        self.deviceKeys = deviceKeys
        self.sequenceStorageURL = sequenceStorageURL
        self.sequenceKeychainService = sequenceKeychainService
        self.randomBytesProvider = randomBytesProvider
        if let service = sequenceKeychainService,
           let data = DeviceKeyStore.readKeychainData(service: service, account: Self.sequenceKeychainAccount),
           let decoded = try? JSONDecoder().decode(LocSequenceSnapshot.self, from: data) {
            self.sequenceSnapshot = decoded
        } else if let url = sequenceStorageURL {
            self.sequenceSnapshot = Self.loadSequenceSnapshot(from: url)
        } else {
            self.sequenceSnapshot = LocSequenceSnapshot()
        }
    }

    // MARK: Sending

    /// Builds one `LOC` for `peerId` per a `Radar3.senderDecision` result. With `coords`, the position is
    /// quantized here (SPEC §5.3); without, lat/lon/accuracy are 0 (`FLAG_NOFIX`). Records the send times.
    public func makeFrame(
        to peerId: Data,
        peerXpk: Data,
        flags: UInt8,
        coords: (latitude: Double, longitude: Double, accuracyMeters: Double)?,
        now: UInt32
    ) -> LinkUpFrame? {
        var latE7: Int32 = 0
        var lonE7: Int32 = 0
        var accDm: UInt16 = 0
        if let c = coords {
            guard c.latitude.isFinite, c.longitude.isFinite, abs(c.latitude) <= 90, abs(c.longitude) <= 180 else {
                return nil
            }
            latE7 = Radar3.quantizeE7(c.latitude)
            lonE7 = Radar3.quantizeE7(c.longitude)
            accDm = Radar3.accuracyDm(c.accuracyMeters)
            guard accDm > 0 else { return nil }
        }
        guard let frame = buildEncryptedLocFrame(
            to: peerId, peerXpk: peerXpk, latE7: latE7, lonE7: lonE7, accuracyDm: accDm, locFlags: flags, now: now
        ) else {
            return nil
        }
        lastTxAt[peerId] = now
        if coords != nil { lastCoordsTxAt[peerId] = now }
        return frame
    }

    /// `FLAG_STOP` (toggle OFF / unpair). Clears our send bookkeeping for that friend.
    public func makeStopFrame(to peerId: Data, peerXpk: Data, now: UInt32) -> LinkUpFrame? {
        let frame = buildEncryptedLocFrame(
            to: peerId, peerXpk: peerXpk, latE7: 0, lonE7: 0, accuracyDm: 0, locFlags: LocPlaintext.flagStop, now: now
        )
        lastTxAt[peerId] = now
        lastCoordsTxAt.removeValue(forKey: peerId)
        return frame
    }

    // MARK: Receiving

    /// Validates, authenticates, decrypts, flag-checks and replay-checks an incoming `LOC` (`0x04`) frame,
    /// then applies it to the friend's RAM entry (`Radar3.applyReceived`).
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

        // SPEC v1.3.1: invalid flags / coordinates are dropped WITHOUT advancing last_rx_seq.
        if plaintext.validationError != nil {
            return .drop(.invalidFlags)
        }

        // Persisted key-fingerprint monotonic sequence replay protection (§7.3)
        guard acceptRxSeq(plaintext, keyFpHex: keyFpHex, now: now) else {
            return .drop(.replaySeq)
        }

        let entry = Radar3.applyReceived(entries[frame.srcId], plaintext, now: now)
        if entry == Radar3.ReceiverEntry() {
            entries.removeValue(forKey: frame.srcId)
        } else {
            entries[frame.srcId] = entry
        }
        return .accepted(peerId: frame.srcId, plaintext: plaintext, entry: entry)
    }

    /// `seq > last_rx_seq[fp_recv]` (shared by BLE and NET), then advances and persists it.
    private func acceptRxSeq(_ plaintext: LocPlaintext, keyFpHex: String, now: UInt32) -> Bool {
        let lastRxSeq = sequenceSnapshot.rxSeqByKeyFp[keyFpHex] ?? 0
        guard plaintext.seq > lastRxSeq else { return false }
        sequenceSnapshot.rxSeqByKeyFp[keyFpHex] = plaintext.seq
        // Batch the persisted rx_seq update: one write per 10 s survives a restart without a disk-write loop.
        // A STOP (revocation) always persists immediately, as does the first frame after launch.
        let mustPersist = lastRxSeqPersistAt == nil
            || plaintext.isStop
            || now >= (lastRxSeqPersistAt ?? 0) &+ 10
        if mustPersist {
            persistSequenceSnapshot()
            lastRxSeqPersistAt = now
        }
        return true
    }

    /// Increments and persists `next_tx_seq[fp_send]` BEFORE transmitting (SPEC §7.3; shared by BLE and NET).
    private func nextTxSeq(keyFpHex: String) -> UInt32 {
        let next = (sequenceSnapshot.txSeqByKeyFp[keyFpHex] ?? 0) &+ 1
        sequenceSnapshot.txSeqByKeyFp[keyFpHex] = next
        persistSequenceSnapshot()
        return next
    }

    // MARK: NET-LOC (docs/spec/RADAR-3.md §NET): same plaintext, same K_send, same seq counters

    /// RAM-only per-friend NET receiver state (`netFix`, `netReqUntil`).
    public private(set) var netEntries: [Data: NetLoc.Entry] = [:]
    public private(set) var lastNetPutAt: [Data: UInt32] = [:]
    public private(set) var lastNetCoordsPutAt: [Data: UInt32] = [:]
    public private(set) var lastNetGetAt: [Data: UInt32] = [:]
    /// §NET.4 rule 6: `mid` of the last body read per friend; an unchanged one is skipped before opening.
    /// Kept for the last few bodies (not just one): during the 120 s epoch grace the reader polls two mailboxes,
    /// and alternating between their blobs must not re-open an old one (review #4926).
    private var recentNetMids: [Data: [String]] = [:]
    private static let recentNetMidsKept = 4

    private func keys(peerXpk: Data, srcId: Data, dstId: Data) -> (key: SymmetricKey, fpHex: String, mailboxKey: SymmetricKey)? {
        guard let peer = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerXpk),
              let (key, fp) = try? PairingCrypto.deriveLocKey(
                myPrivateKey: deviceKeys.x25519PrivateKey, peerPublicKey: peer, srcId: srcId, dstId: dstId
              ),
              let mbox = try? NetLoc.mailboxKey(
                myPrivateKey: deviceKeys.x25519PrivateKey, peerPublicKey: peer, srcId: srcId, dstId: dstId
              ) else {
            return nil
        }
        return (key, fp.hexString, mbox)
    }

    /// Writer: PUT path + body for one NET `LOC` to `peerId` (coordinates quantized like BLE).
    public func makeNetPut(
        to peerId: Data,
        peerXpk: Data,
        flags: UInt8,
        coords: (latitude: Double, longitude: Double, accuracyMeters: Double)?,
        now: UInt32
    ) -> (path: String, body: NetLoc.Body)? {
        var latE7: Int32 = 0
        var lonE7: Int32 = 0
        var accDm: UInt16 = 0
        if let c = coords {
            guard c.latitude.isFinite, c.longitude.isFinite, abs(c.latitude) <= 90, abs(c.longitude) <= 180 else {
                return nil
            }
            latE7 = Radar3.quantizeE7(c.latitude)
            lonE7 = Radar3.quantizeE7(c.longitude)
            accDm = Radar3.accuracyDm(c.accuracyMeters)
        }
        guard let k = keys(peerXpk: peerXpk, srcId: ownId, dstId: peerId) else { return nil }
        let plaintext = LocPlaintext(
            latE7: latE7, lonE7: lonE7, accuracyDm: accDm, seq: nextTxSeq(keyFpHex: k.fpHex), locFlags: flags
        )
        guard let put = try? NetLoc.seal(
            key: k.key,
            mailboxKey: k.mailboxKey,
            mid: randomBytesProvider(BLEConstants.msgIdLength),
            createdAt: now,
            srcId: ownId,
            dstId: peerId,
            plaintext: plaintext
        ) else {
            return nil
        }
        lastNetPutAt[peerId] = now
        if flags == LocPlaintext.flagStop {
            lastNetCoordsPutAt.removeValue(forKey: peerId)
        } else if coords != nil {
            lastNetCoordsPutAt[peerId] = now
        }
        return put
    }

    /// NET `FLAG_STOP` (toggle OFF): overwrites the mailbox blob at once.
    public func makeNetStop(to peerId: Data, peerXpk: Data, now: UInt32) -> (path: String, body: NetLoc.Body)? {
        makeNetPut(to: peerId, peerXpk: peerXpk, flags: LocPlaintext.flagStop, coords: nil, now: now)
    }

    /// Reader: the friend → me mailbox paths to GET now (current epoch, plus the previous one in the grace period).
    public func netReaderPaths(from peerId: Data, peerXpk: Data, now: UInt32) -> [String] {
        guard let k = keys(peerXpk: peerXpk, srcId: peerId, dstId: ownId) else { return [] }
        return NetLoc.readerEpochs(now: now).map { "/loc/" + NetLoc.mailboxId(k.mailboxKey, epoch: $0) }
    }

    public func markNetGet(_ peerId: Data, now: UInt32) {
        lastNetGetAt[peerId] = now
    }

    /// Reader: one GET body from `peerId`. Unchanged `mid` → skipped before opening; then AEAD, v1.3.1 flags,
    /// the shared seq replay check, and `NetLoc.applyNet` into RAM.
    public func handleNetBody(
        _ body: NetLoc.Body,
        from peerId: Data,
        senderXpk: Data?,
        now: UInt32
    ) -> Result<LocPlaintext, NetLocError> {
        guard !(recentNetMids[peerId] ?? []).contains(body.mid) else { return .failure(.unchangedMid) }
        guard let xpk = senderXpk, let k = keys(peerXpk: xpk, srcId: peerId, dstId: ownId) else {
            return .failure(.unauthorizedPeer)
        }
        recentNetMids[peerId, default: []].append(body.mid)
        if recentNetMids[peerId]!.count > Self.recentNetMidsKept { recentNetMids[peerId]!.removeFirst() }
        switch NetLoc.open(key: k.key, body: body, srcId: peerId, dstId: ownId, now: now) {
        case let .failure(e):
            return .failure(e)
        case let .success(p):
            guard acceptRxSeq(p, keyFpHex: k.fpHex, now: now) else { return .failure(.replaySeq) }
            let entry = NetLoc.applyNet(netEntries[peerId], p, createdAt: body.ts, now: now)
            if entry == NetLoc.Entry() {
                netEntries.removeValue(forKey: peerId)
            } else {
                netEntries[peerId] = entry
            }
            return .success(p)
        }
    }

    public func netEntry(for peerId: Data) -> NetLoc.Entry? {
        netEntries[peerId]
    }

    // MARK: RAM state

    public func entry(for peerId: Data) -> Radar3.ReceiverEntry? {
        entries[peerId]
    }

    /// Drops expired fixes and finished request windows (RAM hygiene; `Radar3.cachedFix` already ignores them).
    public func pruneExpired(now: UInt32) {
        entries = entries.filter { _, e in
            Radar3.cachedFix(e, now: now) != nil || Radar3.answersRequest(e, now: now)
        }
        netEntries = netEntries.filter { _, e in
            let fixLive = e.netFix.map { f in
                (now <= f.createdAt || now - f.createdAt <= Radar3.netFixMaxAgeSec)
                    && (f.rxAt.map { now <= $0 || now - $0 <= Radar3.netFixMaxAgeSec } ?? true)
            } ?? false
            return fixLive || (e.netReqUntil.map { now < $0 } ?? false)
        }
    }

    /// Friend removed: forget everything about them (RAM only; seq counters stay with the key fingerprint).
    public func forgetPeer(_ peerId: Data) {
        entries.removeValue(forKey: peerId)
        lastTxAt.removeValue(forKey: peerId)
        lastCoordsTxAt.removeValue(forKey: peerId)
        netEntries.removeValue(forKey: peerId)
        lastNetPutAt.removeValue(forKey: peerId)
        lastNetCoordsPutAt.removeValue(forKey: peerId)
        lastNetGetAt.removeValue(forKey: peerId)
        recentNetMids.removeValue(forKey: peerId)
    }

    public func clearAllReceived() {
        entries.removeAll()
        netEntries.removeAll()
    }

    // MARK: - Private Helpers

    func buildEncryptedLocFrame(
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

        let nextSeq = nextTxSeq(keyFpHex: fp.hexString)

        let msgId = randomBytesProvider(BLEConstants.msgIdLength)
        let placeholder = LinkUpFrame(
            type: .loc,
            flags: [],
            hopCount: 0,
            maxHops: 0,
            msgId: msgId,
            createdAt: now,
            ttlSec: Radar3.ttlSec,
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
            ttlSec: Radar3.ttlSec,
            srcId: ownId,
            dstId: peerId,
            hopTrace: [],
            payload: encryptedPayload,
            signature: nil
        )
    }

    private func persistSequenceSnapshot() {
        guard sequenceStorageURL != nil || sequenceKeychainService != nil else {
            return
        }
        let data: Data
        do {
            data = try JSONEncoder().encode(sequenceSnapshot)
        } catch {
            // Never include coordinates or sequence values in the log line.
            NSLog("RADAR3 LOC sequence snapshot encode failed: %@", String(describing: error))
            return
        }
        // BUGHUNT-1 F6: the snapshot is taken synchronously (so `next_tx_seq` is durably recorded before the
        // frame leaves the phone, SPEC §7.3) but the Keychain write and the atomic file rewrite happen off the
        // caller's thread. `nextTxSeq` is on the main actor and runs for every outbound LOC (once per friend per
        // send interval), and `SecItemUpdate` + a 4 KB file rewrite there is main-thread time for nothing.
        // `flushSequencePersistence()` is called when the app goes to the background so nothing is left in
        // flight at suspension.
        let url = sequenceStorageURL
        let service = sequenceKeychainService
        sequencePersistenceQueue.async { [weak self] in
            Self.writeSequenceSnapshot(data, url: url, keychainService: service)
            self?.noteSequenceWriteOffMain()
        }
    }

    /// Blocks until queued sequence writes are on disk. Safe to call from the main actor (nothing on the
    /// persistence queue calls back into it).
    public func flushSequencePersistence() {
        sequencePersistenceQueue.sync {}
    }

    private static func writeSequenceSnapshot(_ data: Data, url: URL?, keychainService: String?) {
        if let service = keychainService {
            let status = DeviceKeyStore.writeKeychainData(
                data, service: service, account: LocationSharingEngine.sequenceKeychainAccount
            )
            if status != errSecSuccess {
                NSLog("RADAR3 LOC sequence snapshot keychain write failed (status=%d)", Int(status))
            }
        }
        guard let url else { return }
        let dir = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        } catch {
            NSLog("RADAR3 LOC sequence snapshot persist failed: %@", String(describing: error))
        }
    }

    private func noteSequenceWriteOffMain() {
        sequenceWriteCountLock.lock()
        sequenceWritesOffMain += 1
        sequenceWriteCountLock.unlock()
    }

    /// Test seam (BUGHUNT-1 F6): sequence snapshots written off the main thread.
    internal var sequenceWritesOffMainForTesting: Int {
        sequenceWriteCountLock.lock()
        defer { sequenceWriteCountLock.unlock() }
        return sequenceWritesOffMain
    }

    private static func loadSequenceSnapshot(from url: URL) -> LocSequenceSnapshot {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(LocSequenceSnapshot.self, from: data) else {
            return LocSequenceSnapshot()
        }
        return decoded
    }
}

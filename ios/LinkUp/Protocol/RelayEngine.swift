import Foundation

// MARK: - Drop Reasons & Receive Outcome (§6.1, fixtures/ble-v1.json)

public enum DropReason: String, Equatable, Hashable, Sendable {
    case oversized = "oversized"
    case version = "version"
    case type = "type"
    case maxHops = "max_hops"
    case hopCount = "hop_count"
    case lengthMismatch = "length_mismatch"
    case ttl = "ttl"
    case source = "source"
    case destination = "destination"
    case payloadLen = "payload_len"
    case broadcastKind = "broadcast_kind"
    case payloadUTF8 = "payload_utf8"
    case expired = "expired"
    case clockSkew = "clock_skew"
    case duplicate = "duplicate"
    case unknownKey = "unknown_key"
    case organizerSource = "organizer_source"
    case badSignature = "bad_signature"
    case cannotRelay = "cannot_relay"
}

public enum ReceiveOutcome: Equatable, Sendable {
    case deliver(frame: LinkUpFrame, receiptToSend: LinkUpFrame?)
    case relay(relayedFrame: LinkUpFrame)
    case deliverAndRelay(frame: LinkUpFrame, relayedFrame: LinkUpFrame)
    case drop(DropReason)

    /// Canonical expectation string matching `fixtures/ble-v1.json`.
    public var fixtureExpectedString: String {
        switch self {
        case .deliver:
            return "deliver"
        case .relay:
            return "relay"
        case .deliverAndRelay:
            return "deliver_and_relay"
        case let .drop(reason):
            return "drop:\(reason.rawValue)"
        }
    }

    public var deliveredFrame: LinkUpFrame? {
        switch self {
        case let .deliver(frame, _), let .deliverAndRelay(frame, _):
            return frame
        case .relay, .drop:
            return nil
        }
    }

    public var receiptToSend: LinkUpFrame? {
        switch self {
        case let .deliver(_, receipt):
            return receipt
        case .relay, .deliverAndRelay, .drop:
            return nil
        }
    }

    public var relayed: Bool {
        switch self {
        case .relay, .deliverAndRelay:
            return true
        case .deliver, .drop:
            return false
        }
    }
}

// MARK: - Queued Outbound Frame (§6.2)

public struct QueuedFrame: Equatable, Sendable {
    public let frame: LinkUpFrame
    public let expiresAt: UInt64
    public var sentTo: Set<Data>

    public init(frame: LinkUpFrame, expiresAt: UInt64, sentTo: Set<Data> = []) {
        self.frame = frame
        self.expiresAt = expiresAt
        self.sentTo = sentTo
    }
}

// MARK: - RelayEngine (§6.1 & §6.2)

/// Implements the LinkUp BLE-SPEC v1.2 store-and-forward 1–2 hop relay pipeline and outbound queue.
public final class RelayEngine {
    private struct PersistedDedupSnapshot: Codable {
        let version: Int
        let entries: [String: UInt64]
    }

    public let ownId: Data
    public let keyStore: OrganizerKeyStore
    public let eventLogger: EventLogger?
    public let dedupStorageURL: URL?

    /// Internal lock protecting dedupSet & outboundQueue across MainActor and BLE queues.
    private let stateLock = NSLock()

    /// Serial queue for atomic disk persistence of `dedupSet`. Never acquires `stateLock`.
    private let persistenceQueue = DispatchQueue(
        label: "org.linkup.relay.dedup-persistence",
        qos: .utility
    )

    /// Dedup seen-set: `msg_id -> expiryUnixSec` (`created_at + ttl_sec + 300`, cap 4096).
    private var dedupSet: [Data: UInt64] = [:]

    /// Outbound queue preserving insertion order (cap 256, evicts earliest-expiring when full).
    private var outboundQueue: [QueuedFrame] = []

    public init(
        ownId: Data,
        keyStore: OrganizerKeyStore,
        eventLogger: EventLogger? = nil,
        dedupStorageURL: URL? = nil,
        initialNow: UInt64? = nil
    ) {
        self.ownId = ownId
        self.keyStore = keyStore
        self.eventLogger = eventLogger
        self.dedupStorageURL = dedupStorageURL

        if let url = dedupStorageURL {
            let (loaded, didModify) = Self.loadDedupSnapshot(from: url, now: initialNow)
            self.dedupSet = loaded
            if didModify {
                let snapshot = loaded
                persistenceQueue.async {
                    Self.writeDedupSnapshot(snapshot, to: url)
                }
            }
        }
    }

    public convenience init(
        ownUserId: Data,
        keyStore: OrganizerKeyStore,
        eventLogger: EventLogger? = nil,
        dedupStorageURL: URL? = nil,
        initialNow: UInt64? = nil
    ) {
        self.init(
            ownId: ownUserId,
            keyStore: keyStore,
            eventLogger: eventLogger,
            dedupStorageURL: dedupStorageURL,
            initialNow: initialNow
        )
    }

    deinit {
        if dedupStorageURL != nil {
            persistenceQueue.sync {}
        }
    }

    /// Blocks until any queued atomic dedup persistence writes have completed on disk.
    public func flushDedupPersistence() {
        persistenceQueue.sync {}
    }

    public var dedupCount: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return dedupSet.count
    }

    public var queuedCount: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return outboundQueue.count
    }

    public var queuedFrames: [QueuedFrame] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return outboundQueue
    }

    /// Returns whether `msgId` is currently present and unexpired in the dedup seen-set.
    public func isSeen(msgId: Data, now: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let expiry = dedupSet[msgId] else { return false }
        return now <= expiry
    }

    /// Pre-populates the dedup seen-set (useful for restoring state or running fixture tests).
    public func seedSeenMessageIds(_ ids: [Data], expiresAt: UInt64) {
        seedSeenEntries(ids.map { ($0, expiresAt) })
    }

    /// Pre-populates the dedup seen-set with per-entry expiry timestamps, persisting once.
    public func seedSeenEntries(_ entries: [(msgId: Data, expiresAt: UInt64)]) {
        stateLock.lock()
        defer { stateLock.unlock() }
        for entry in entries {
            insertDedup(msgId: entry.msgId, expiresAt: entry.expiresAt, now: 0, persist: false)
        }
        if !entries.isEmpty {
            schedulePersistDedupLocked()
        }
    }

    // MARK: - §6.1 Receive Pipeline

    /// Processes a reassembled raw frame through the complete §6.1 pipeline:
    /// 1. Validate (§5)
    /// 2. Expiry & clock skew (±300 s)
    /// 3. Dedup check WITHOUT insert
    /// 4. BCAST verification (key_id, src_id, Ed25519 signature) BEFORE dedup insert
    /// 5. Dedup insert (cap 4096, earliest-expiring eviction)
    /// 6. Deliver (and emit RECEIPT if MSG with NEEDS_RECEIPT)
    /// 7. Relay if eligible and `src_id != ownId` and `!hopTrace.contains(ownId)`
    public func receive(rawFrame: Data, now: UInt32, peerId: Data? = nil) -> ReceiveOutcome {
        receive(rawFrame: rawFrame, now: UInt64(now), peerId: peerId)
    }

    public func receive(rawFrame: Data, now: UInt64, peerId: Data? = nil) -> ReceiveOutcome {
        stateLock.lock()
        defer { stateLock.unlock() }
        // Step 1: Validate header, lengths, and payload (§5)
        let frame: LinkUpFrame
        do {
            frame = try LinkUpFrame.decode(rawFrame)
        } catch let error as FrameValidationError {
            let reason = mapValidationError(error)
            eventLogger?.logDrop(reason: reason.rawValue, frame: nil, peerId: peerId)
            return .drop(reason)
        } catch {
            eventLogger?.logDrop(reason: DropReason.lengthMismatch.rawValue, frame: nil, peerId: peerId)
            return .drop(.lengthMismatch)
        }

        // Step 2: Expiry & clock skew (§6.1 step 2)
        let createdAt = UInt64(frame.createdAt)
        let expiresAt = frame.expiresAt
        if now > expiresAt {
            eventLogger?.logDrop(reason: DropReason.expired.rawValue, frame: frame, peerId: peerId)
            return .drop(.expired)
        }
        if createdAt > now + BLEConstants.clockSkewSec {
            eventLogger?.logDrop(reason: DropReason.clockSkew.rawValue, frame: frame, peerId: peerId)
            return .drop(.clockSkew)
        }

        // Step 3: Dedup check WITHOUT inserting (§6.1 step 3)
        pruneExpiredDedup(now: now)
        if dedupSet[frame.msgId] != nil {
            eventLogger?.logDrop(reason: DropReason.duplicate.rawValue, frame: frame, peerId: peerId)
            return .drop(.duplicate)
        }

        // Step 4: BCAST verification BEFORE dedup insert (§6.1 step 4)
        if frame.type == .bcast, let kind = frame.broadcastPayload?.kind, kind.isIssueReportKind {
            // LOW-6 §2.3/§2.4: REPORT/VOTE are self-signed (key_id 0), RESOLVE uses the organizer table.
            let keyId = frame.broadcastPayload?.keyId ?? 0
            switch IssueReportCodec.decode(frame: frame, keyStore: keyStore) {
            case .success:
                eventLogger?.logBcastVerify(frame: frame, ok: true, keyId: keyId, peerId: peerId)
            case let .failure(error):
                let reason = IssueReportCodec.dropReason(for: error)
                eventLogger?.logBcastVerify(frame: frame, ok: false, keyId: keyId, peerId: peerId)
                eventLogger?.logDrop(reason: reason.rawValue, frame: frame, peerId: peerId)
                return .drop(reason)
            }
        } else if frame.type == .bcast, frame.broadcastPayload?.kind == .heatmap {
            // HEAT-0 §5.5: key_id 1..8, src_id binding, payload layout and signature in one pass (HeatmapCodec).
            // future_timestamp / expired are applied by the heatmap store, not here (SPEC §6.1 unchanged).
            let keyId = frame.broadcastPayload?.keyId ?? 0
            switch HeatmapCodec.decode(frame: frame, keyStore: keyStore) {
            case .success:
                eventLogger?.logBcastVerify(frame: frame, ok: true, keyId: keyId, peerId: peerId)
            case let .failure(error):
                let reason = HeatmapCodec.dropReason(for: error)
                eventLogger?.logBcastVerify(frame: frame, ok: false, keyId: keyId, peerId: peerId)
                eventLogger?.logDrop(reason: reason.rawValue, frame: frame, peerId: peerId)
                return .drop(reason)
            }
        } else if frame.type == .bcast {
            let keyId = frame.broadcastPayload?.keyId ?? 0
            switch keyStore.verify(frame: frame) {
            case .valid:
                eventLogger?.logBcastVerify(frame: frame, ok: true, keyId: keyId, peerId: peerId)
            case let .unknownKey(unknownKid):
                eventLogger?.logBcastVerify(frame: frame, ok: false, keyId: unknownKid, peerId: peerId)
                eventLogger?.logDrop(reason: DropReason.unknownKey.rawValue, frame: frame, peerId: peerId)
                return .drop(.unknownKey)
            case .organizerSourceMismatch:
                eventLogger?.logBcastVerify(frame: frame, ok: false, keyId: keyId, peerId: peerId)
                eventLogger?.logDrop(reason: DropReason.organizerSource.rawValue, frame: frame, peerId: peerId)
                return .drop(.organizerSource)
            case .badSignature, .notBroadcast:
                eventLogger?.logBcastVerify(frame: frame, ok: false, keyId: keyId, peerId: peerId)
                eventLogger?.logDrop(reason: DropReason.badSignature.rawValue, frame: frame, peerId: peerId)
                return .drop(.badSignature)
            }
        }

        // Step 5: Dedup insert (§6.1 step 5)
        insertDedup(msgId: frame.msgId, expiresAt: expiresAt + BLEConstants.clockSkewSec, now: now)

        // If a valid RECEIPT is seen, remove the acknowledged MSG from outbound queue (§6.2)
        if frame.type == .receipt, let ackedMsgId = frame.receiptAcknowledgedMsgId {
            removeQueuedFrameLocked(msgId: ackedMsgId)
        }

        // Step 6: Deliver (§6.1 step 6)
        let shouldDeliver = (frame.dstId == ownId) || (frame.dstId == BLEConstants.broadcastId)
        var receiptToSend: LinkUpFrame? = nil

        if shouldDeliver {
            if frame.type == .receipt {
                eventLogger?.logReceiptRx(frame: frame, peerId: peerId)
            }
            eventLogger?.logDeliver(frame: frame, peerId: peerId)
        }

        if shouldDeliver && frame.type == .msg && frame.flags.contains(.needsReceipt) {
            let receipt = LinkUpFrame(
                type: .receipt,
                flags: [],
                hopCount: 0,
                maxHops: BLEConstants.defaultMaxHops,
                msgId: Self.generateRandomMsgId(),
                createdAt: UInt32(clamping: now),
                ttlSec: BLEConstants.defaultReceiptTTLSec,
                srcId: ownId,
                dstId: frame.srcId,
                hopTrace: [],
                payload: frame.msgId,
                signature: nil
            )
            originateLocked(receipt, now: now)
            receiptToSend = receipt
        }

        // Steps 7 & 8: Relay if eligible (§6.1 steps 7–8)
        var relayedFrame: LinkUpFrame? = nil
        let canRelay = (frame.dstId != ownId)
            && (frame.hopCount < frame.maxHops)
            && (frame.srcId != ownId)
            && !frame.hopTrace.contains(ownId)

        if canRelay {
            if let relayed = try? frame.relayed(by: ownId) {
                enqueueOutbound(relayed, now: now)
                eventLogger?.logRelayEnqueue(frame: relayed, peerId: peerId)
                relayedFrame = relayed
            }
        }

        if shouldDeliver, let relayed = relayedFrame {
            return .deliverAndRelay(frame: frame, relayedFrame: relayed)
        } else if shouldDeliver {
            return .deliver(frame: frame, receiptToSend: receiptToSend)
        } else if let relayed = relayedFrame {
            return .relay(relayedFrame: relayed)
        } else {
            eventLogger?.logDrop(reason: DropReason.cannotRelay.rawValue, frame: frame, peerId: peerId)
            return .drop(.cannotRelay)
        }
    }

    // MARK: - Originating Frames (§6.1 step 5, §6.2)

    /// Records a locally originated frame in the dedup seen-set and enqueues it for outbound delivery.
    public func originate(_ frame: LinkUpFrame, now: UInt64) {
        stateLock.lock()
        defer { stateLock.unlock() }
        originateLocked(frame, now: now)
    }

    /// Creates, validates, and enqueues an outgoing `MSG` frame to a paired friend.
    public func originateMessage(
        to dstId: Data,
        text: String,
        needsReceipt: Bool = true,
        ttlSec: UInt16 = 3600,
        now: UInt32
    ) -> LinkUpFrame? {
        let payload = Data(text.utf8)
        guard payload.count >= BLEConstants.minMsgPayloadSize,
              payload.count <= BLEConstants.maxMsgPayloadSize,
              PeerIdentity.isValidUserId(dstId) else {
            return nil
        }
        let frame = LinkUpFrame(
            type: .msg,
            flags: needsReceipt ? [.needsReceipt] : [],
            hopCount: 0,
            maxHops: BLEConstants.defaultMaxHops,
            msgId: Self.generateRandomMsgId(),
            createdAt: now,
            ttlSec: ttlSec,
            srcId: ownId,
            dstId: dstId,
            hopTrace: [],
            payload: payload,
            signature: nil
        )
        originate(frame, now: UInt64(now))
        return frame
    }

    private func originateLocked(_ frame: LinkUpFrame, now: UInt64) {
        let dedupExpiry = frame.expiresAt + BLEConstants.clockSkewSec
        insertDedup(msgId: frame.msgId, expiresAt: dedupExpiry, now: now)
        enqueueOutbound(frame, now: now)
    }

    // MARK: - §6.2 Outbound Queue

    /// Returns frames eligible to send to `peerId`, ordered with `dst_id == peerId` first.
    ///
    /// Eligibility (§6.2):
    /// - `peerId` not in `sentTo`
    /// - `peerId != src_id`
    /// - `peerId` not in `hopTrace`
    /// - if `hop_count == max_hops` and not `BCAST`, `peerId == dst_id`
    public func eligibleFrames(for peerId: Data, now: UInt64) -> [LinkUpFrame] {
        stateLock.lock()
        defer { stateLock.unlock() }
        pruneExpiredQueue(now: now)

        var directFrames = [LinkUpFrame]()
        var relayFrames = [LinkUpFrame]()

        for entry in outboundQueue {
            let f = entry.frame
            guard !entry.sentTo.contains(peerId),
                  f.srcId != peerId,
                  !f.hopTrace.contains(peerId) else {
                continue
            }

            if f.hopCount == f.maxHops && f.type != .bcast && f.dstId != peerId {
                continue
            }

            if f.dstId == peerId {
                directFrames.append(f)
            } else {
                relayFrames.append(f)
            }
        }

        return directFrames + relayFrames
    }

    /// Marks a queued frame as sent to `peerId` (call when the write response for the frame's last chunk arrives).
    public func markSent(msgId: Data, to peerId: Data) {
        stateLock.lock()
        defer { stateLock.unlock() }
        for idx in outboundQueue.indices where outboundQueue[idx].frame.msgId == msgId {
            outboundQueue[idx].sentTo.insert(peerId)
        }
    }

    /// Removes a frame from the outbound queue (e.g., when a MSG's RECEIPT is seen).
    public func removeQueuedFrame(msgId: Data) {
        stateLock.lock()
        defer { stateLock.unlock() }
        removeQueuedFrameLocked(msgId: msgId)
    }

    private func removeQueuedFrameLocked(msgId: Data) {
        outboundQueue.removeAll { $0.frame.msgId == msgId }
    }

    /// Prunes expired entries from both the dedup seen-set and outbound queue.
    public func pruneExpired(now: UInt64) {
        stateLock.lock()
        defer { stateLock.unlock() }
        pruneExpiredDedup(now: now)
        pruneExpiredQueue(now: now)
    }

    // MARK: - Private Helpers

    private func insertDedup(
        msgId: Data,
        expiresAt: UInt64,
        now: UInt64,
        persist: Bool = true
    ) {
        if dedupSet[msgId] == nil && dedupSet.count >= BLEConstants.dedupCap {
            if now > 0 {
                pruneExpiredDedup(now: now, persist: false)
            }
            if dedupSet.count >= BLEConstants.dedupCap,
               let earliest = dedupSet.min(by: { $0.value < $1.value }) {
                dedupSet.removeValue(forKey: earliest.key)
            }
        }
        dedupSet[msgId] = expiresAt
        if persist {
            schedulePersistDedupLocked()
        }
    }

    private func enqueueOutbound(_ frame: LinkUpFrame, now: UInt64) {
        pruneExpiredQueue(now: now)

        // Avoid duplicate queue entries for the same msg_id
        if outboundQueue.contains(where: { $0.frame.msgId == frame.msgId }) {
            return
        }

        if outboundQueue.count >= BLEConstants.queueCap {
            if let minIndex = outboundQueue.indices.min(by: {
                outboundQueue[$0].expiresAt < outboundQueue[$1].expiresAt
            }) {
                outboundQueue.remove(at: minIndex)
            }
        }

        outboundQueue.append(QueuedFrame(frame: frame, expiresAt: frame.expiresAt))
    }

    private func pruneExpiredDedup(now: UInt64, persist: Bool = true) {
        let beforeCount = dedupSet.count
        dedupSet = dedupSet.filter { now <= $0.value }
        if persist && dedupSet.count != beforeCount {
            schedulePersistDedupLocked()
        }
    }

    private func schedulePersistDedupLocked() {
        guard let url = dedupStorageURL else { return }
        let snapshot = dedupSet
        persistenceQueue.async {
            Self.writeDedupSnapshot(snapshot, to: url)
        }
    }

    private static func loadDedupSnapshot(
        from url: URL,
        now: UInt64?
    ) -> (entries: [Data: UInt64], didModify: Bool) {
        guard let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(PersistedDedupSnapshot.self, from: data),
              snapshot.version == 1 else {
            return ([:], false)
        }

        var loaded = [Data: UInt64]()
        loaded.reserveCapacity(min(snapshot.entries.count, BLEConstants.dedupCap))
        var didModify = false

        for (hexKey, expiresAt) in snapshot.entries {
            guard let msgId = Data(hexString: hexKey),
                  msgId.count == BLEConstants.msgIdLength else {
                didModify = true
                continue
            }
            if let now, now > expiresAt {
                didModify = true
                continue
            }
            loaded[msgId] = expiresAt
        }

        // Enforce SPEC §6.1 cap (4096) by evicting earliest-expiring entries first.
        if loaded.count > BLEConstants.dedupCap {
            let sorted = loaded.sorted { lhs, rhs in
                if lhs.value != rhs.value {
                    return lhs.value > rhs.value
                }
                return lhs.key.hexString < rhs.key.hexString
            }
            loaded = Dictionary(uniqueKeysWithValues: sorted.prefix(BLEConstants.dedupCap).map { ($0.key, $0.value) })
            didModify = true
        }

        return (loaded, didModify)
    }

    private static func writeDedupSnapshot(_ snapshot: [Data: UInt64], to url: URL) {
        let hexEntries = Dictionary(uniqueKeysWithValues: snapshot.map { ($0.key.hexString, $0.value) })
        let payload = PersistedDedupSnapshot(version: 1, entries: hexEntries)
        guard let data = try? JSONEncoder().encode(payload) else { return }
        let directory = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    private func pruneExpiredQueue(now: UInt64) {
        outboundQueue.removeAll { now > $0.expiresAt }
    }

    private func mapValidationError(_ error: FrameValidationError) -> DropReason {
        switch error {
        case .oversized:
            return .oversized
        case .truncatedHeader, .lengthMismatch:
            return .lengthMismatch
        case .unknownVersion:
            return .version
        case .unknownType:
            return .type
        case .maxHopsExceeded:
            return .maxHops
        case .hopCountExceedsMaxHops:
            return .hopCount
        case .invalidTTL:
            return .ttl
        case .invalidSource:
            return .source
        case .invalidDestination:
            return .destination
        case .invalidPayloadLength, .invalidBroadcastBody:
            return .payloadLen
        case .unknownBroadcastKind:
            return .broadcastKind
        case .invalidUTF8Payload:
            return .payloadUTF8
        case .invalidFieldLength:
            return .lengthMismatch
        case .cannotRelay:
            return .cannotRelay
        }
    }

    private static func generateRandomMsgId() -> Data {
        var rng = SystemRandomNumberGenerator()
        var bytes = [UInt8](repeating: 0, count: BLEConstants.msgIdLength)
        for i in 0..<bytes.count {
            bytes[i] = UInt8.random(in: UInt8.min...UInt8.max, using: &rng)
        }
        return Data(bytes)
    }
}

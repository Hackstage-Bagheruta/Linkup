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
    #if DEBUG
    case demoObstacle = "demo_obstacle"
    #endif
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
    // TE-1 local policy state (never on the air).
    /// This phone originated the frame (`src_id == own`), including its own RECEIPTs.
    public let isOwn: Bool
    /// Unix seconds when the frame entered this queue (LOG-v1 `q_age_ms`).
    public let enqueuedAt: UInt64
    /// Duplicate receptions of this `msg_id` while queued (§4.1 suppression counter).
    public var dupCount: Int = 0
    /// Peers other than `dst_id` this frame has been handed to (§4.2 copy budget).
    public var nonDstSends: Int = 0
    /// `RelayPolicy.supersedeKey(for:)`, computed once at enqueue.
    public let supersedeKey: String?

    public init(
        frame: LinkUpFrame,
        expiresAt: UInt64,
        sentTo: Set<Data> = [],
        isOwn: Bool = false,
        enqueuedAt: UInt64 = 0,
        supersedeKey: String? = nil
    ) {
        self.frame = frame
        self.expiresAt = expiresAt
        self.sentTo = sentTo
        self.isOwn = isOwn
        self.enqueuedAt = enqueuedAt
        self.supersedeKey = supersedeKey
    }
}

/// Cumulative relay counters for the LOG-v1 `relay_stats` event (TE-0 addendum), queue side.
public struct RelayEngineStats: Equatable, Sendable {
    public var policy: String = RelayPolicy.baseline.name
    public var rxFrames: Int = 0
    public var rxDup: Int = 0
    public var queueLen: Int = 0
    public var evictedOwn: Int = 0
    public var evictedRelayed: Int = 0
    public var policyDropped: Int = 0
    public var policyRefused: Int = 0
    public var receiptPurges: Int = 0

    public init() {}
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

    /// Optional hook providing the expected 32-byte Ed25519 signer public key for `FRIEND_ACK` (`0x06`)
    /// and `FRIEND_CONFIRM` (`0x07`) so invalid signatures are dropped before dedup insertion (§6.1 step 4).
    public var pairingSignerPublicKeyProvider: ((LinkUpFrame) -> Data?)?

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

    // MARK: TE-1 local relay policy (guarded by `stateLock`)

    /// `RelayPolicy.baseline` keeps the BLE-SPEC v1.2 queue exactly; TE-1 rules apply only when the flag is on.
    private var policy: RelayPolicy = .baseline
    /// LinkUp peers nearby (from `LinkUpBLEManager`), the copy-budget density input.
    private var density: Int = 0
    private var stats = RelayEngineStats()
    /// Duplicate receptions per `msg_id` (LOG-v1 `dup_count`), bounded like the dedup set.
    private var dupReceptionsByMsgId: [Data: Int] = [:]
    /// Origination time of own MSGs awaiting a RECEIPT (LOG-v1 `rtt_ms`), bounded.
    private var ownMsgOriginatedAt: [Data: UInt64] = [:]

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
            // BUGHUNT-1 F4: coalescing must not become data loss on the way out. A change that landed while a
            // snapshot was in flight owes one trailing write; write it before draining.
            stateLock.lock()
            let owed = dedupPersistDirty
            let snapshot = dedupSet
            let url = dedupStorageURL
            dedupPersistDirty = false
            stateLock.unlock()
            if owed, let url {
                persistenceQueue.async { Self.writeDedupSnapshot(snapshot, to: url) }
            }
            persistenceQueue.sync {}
        }
    }

    /// Blocks until any queued atomic dedup persistence writes have completed on disk.
    ///
    /// BUGHUNT-1 F4: writes are coalesced now, so a change that landed while a snapshot was in flight owes one
    /// more write; this drains that too, so the file matches memory when it returns.
    public func flushDedupPersistence() {
        persistenceQueue.sync {}
        stateLock.lock()
        let owed = dedupPersistDirty
        if owed { schedulePersistDedupLocked() }
        stateLock.unlock()
        if owed { persistenceQueue.sync {} }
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

    // MARK: - TE-1 Policy API

    public var relayPolicy: RelayPolicy {
        stateLock.lock()
        defer { stateLock.unlock() }
        return policy
    }

    public func setRelayPolicy(_ newPolicy: RelayPolicy) {
        stateLock.lock()
        defer { stateLock.unlock() }
        policy = newPolicy
        stats.policy = newPolicy.name
    }

    /// Updates the density input of the copy budget (distinct LinkUp peers nearby).
    public func setLocalDensity(_ value: Int) {
        stateLock.lock()
        defer { stateLock.unlock() }
        density = max(0, value)
    }

    public func statsSnapshot() -> RelayEngineStats {
        stateLock.lock()
        defer { stateLock.unlock() }
        var snapshot = stats
        snapshot.queueLen = outboundQueue.count
        return snapshot
    }

    /// LOG-v1 `tx_done` detail for a frame just handed to `peerId` (call after `markSent`).
    public func txDoneDetail(msgId: Data, now: UInt64) -> [String: LogDetailValue] {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let entry = outboundQueue.first(where: { $0.frame.msgId == msgId }) else { return [:] }
        let ageSec = now >= entry.enqueuedAt ? now - entry.enqueuedAt : 0
        return [
            "sent_count": .int(entry.sentTo.count),
            "own": .bool(entry.isOwn),
            "q_age_ms": .int(Int(clamping: ageSec * 1000)),
        ]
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
        if frame.type == .loc {
            // LOC uses symmetric ±300 s offline clock skew (§6.1 / §7.3)
            if now > expiresAt + BLEConstants.clockSkewSec {
                eventLogger?.logDrop(reason: DropReason.expired.rawValue, frame: frame, peerId: peerId)
                return .drop(.expired)
            }
        } else if now > expiresAt {
            eventLogger?.logDrop(reason: DropReason.expired.rawValue, frame: frame, peerId: peerId)
            return .drop(.expired)
        }
        if createdAt > now + BLEConstants.clockSkewSec {
            eventLogger?.logDrop(reason: DropReason.clockSkew.rawValue, frame: frame, peerId: peerId)
            return .drop(.clockSkew)
        }

        // Step 3: Dedup check WITHOUT inserting (§6.1 step 3)
        pruneExpiredDedup(now: now)
        stats.rxFrames += 1
        if dedupSet[frame.msgId] != nil {
            let extra = recordDuplicateLocked(msgId: frame.msgId)
            eventLogger?.logDrop(reason: DropReason.duplicate.rawValue, frame: frame, peerId: peerId, extra: extra)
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
            // HEAT-GRID v2: the same kind carries payload version 2 (a ~50 m cell grid). The version byte picks the
            // decoder so v1 and v2 are never reinterpreted as each other; both verify the organizer signature here,
            // before dedup insert and relay, exactly like Android FrameCodec + RelayEngine.
            let keyId = frame.broadcastPayload?.keyId ?? 0
            let failure: DropReason?
            if HeatGridCodec.isGridPayload(frame.payload) {
                switch HeatGridCodec.decode(frame: frame, keyStore: keyStore) {
                case .success: failure = nil
                case let .failure(error): failure = HeatGridCodec.dropReason(for: error)
                }
            } else {
                switch HeatmapCodec.decode(frame: frame, keyStore: keyStore) {
                case .success: failure = nil
                case let .failure(error): failure = HeatmapCodec.dropReason(for: error)
                }
            }
            if let reason = failure {
                eventLogger?.logBcastVerify(frame: frame, ok: false, keyId: keyId, peerId: peerId)
                eventLogger?.logDrop(reason: reason.rawValue, frame: frame, peerId: peerId)
                return .drop(reason)
            }
            eventLogger?.logBcastVerify(frame: frame, ok: true, keyId: keyId, peerId: peerId)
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
        } else if frame.type == .friendReq {
            guard let reqPayload = frame.friendReqPayload,
                  PairingCrypto.verifyEd25519Signature(frame: frame, publicKeyData: reqPayload.senderIk) else {
                eventLogger?.logDrop(reason: DropReason.badSignature.rawValue, frame: frame, peerId: peerId)
                return .drop(.badSignature)
            }
        } else if frame.type == .friendAck || frame.type == .friendConfirm {
            if let expectedPk = pairingSignerPublicKeyProvider?(frame) {
                guard PairingCrypto.verifyEd25519Signature(frame: frame, publicKeyData: expectedPk) else {
                    eventLogger?.logDrop(reason: DropReason.badSignature.rawValue, frame: frame, peerId: peerId)
                    return .drop(.badSignature)
                }
            }
        }

        // Step 5: Dedup insert (§6.1 step 5)
        insertDedup(msgId: frame.msgId, expiresAt: expiresAt + BLEConstants.clockSkewSec, now: now)

        // If a valid RECEIPT is seen, remove the acknowledged MSG from outbound queue (§6.2)
        var receiptExtra: [String: LogDetailValue] = [:]
        if frame.type == .receipt, let ackedMsgId = frame.receiptAcknowledgedMsgId {
            if outboundQueue.contains(where: { $0.frame.msgId == ackedMsgId }) {
                stats.receiptPurges += 1
            }
            removeQueuedFrameLocked(msgId: ackedMsgId)
            if frame.dstId == ownId, let sentAt = ownMsgOriginatedAt.removeValue(forKey: ackedMsgId) {
                receiptExtra["rtt_ms"] = .int(Int(clamping: (now >= sentAt ? now - sentAt : 0) * 1000))
            }
        }

        // Step 6: Deliver (§6.1 step 6)
        let shouldDeliver = (frame.dstId == ownId) || (frame.dstId == BLEConstants.broadcastId)
        var receiptToSend: LinkUpFrame? = nil

        if shouldDeliver {
            if frame.type == .receipt {
                eventLogger?.logReceiptRx(frame: frame, peerId: peerId, extra: receiptExtra)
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

        // Steps 7 & 8: Relay if eligible (§6.1 steps 7–8; 0x04..0x07 are NEVER relayed)
        var relayedFrame: LinkUpFrame? = nil
        let canRelay = frame.type.isRelayable
            && (frame.dstId != ownId)
            && (frame.hopCount < frame.maxHops)
            && (frame.srcId != ownId)
            && !frame.hopTrace.contains(ownId)

        if canRelay {
            if let relayed = try? frame.relayed(by: ownId) {
                let result = enqueueOutbound(relayed, now: now)
                eventLogger?.logRelayEnqueue(frame: relayed, peerId: peerId, extra: result.logDetail)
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

    /// RADAR-3 §4: a newer own `LOC` to the same friend replaces the queued one (positions are not history).
    /// Returns how many queued own `LOC` frames to `dstId` were removed.
    @discardableResult
    public func removeQueuedOwnLoc(to dstId: Data) -> Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        let before = outboundQueue.count
        outboundQueue.removeAll { $0.frame.type == .loc && $0.frame.srcId == ownId && $0.frame.dstId == dstId }
        return before - outboundQueue.count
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
        if frame.type == .msg, frame.flags.contains(.needsReceipt) {
            if ownMsgOriginatedAt.count >= BLEConstants.queueCap * 4 {
                ownMsgOriginatedAt.removeAll()
            }
            ownMsgOriginatedAt[frame.msgId] = now
        }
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
        let applyPolicy = !policy.isBaseline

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

            // TE-1 §4.1/§4.2: duplicate suppression and copy budget (own frames and dst delivery never limited).
            if applyPolicy, !policy.mayOffer(
                frame: f,
                isOwn: entry.isOwn,
                to: peerId,
                dupCount: entry.dupCount,
                nonDstSends: entry.nonDstSends,
                density: density
            ) {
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
            let inserted = outboundQueue[idx].sentTo.insert(peerId).inserted
            if inserted && outboundQueue[idx].frame.dstId != peerId {
                outboundQueue[idx].nonDstSends += 1
            }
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

    /// What an enqueue did, for the LOG-v1 `relay_enqueue` counters.
    struct EnqueueResult {
        var queueLen: Int = 0
        var evictedOwn: Bool? = nil
        var policyDrop: String? = nil

        var logDetail: [String: LogDetailValue] {
            var detail: [String: LogDetailValue] = ["queue_len": .int(queueLen)]
            if let evictedOwn { detail["evicted_own"] = .bool(evictedOwn) }
            if let policyDrop { detail["policy_drop"] = .string(policyDrop) }
            return detail
        }
    }

    @discardableResult
    private func enqueueOutbound(_ frame: LinkUpFrame, now: UInt64) -> EnqueueResult {
        pruneExpiredQueue(now: now)
        var result = EnqueueResult()

        // Avoid duplicate queue entries for the same msg_id
        if outboundQueue.contains(where: { $0.frame.msgId == frame.msgId }) {
            result.queueLen = outboundQueue.count
            return result
        }

        let isOwn = frame.srcId == ownId
        let supersedeKey = RelayPolicy.supersedeKey(for: frame)

        // TE-1 §4.3: a newer update for the same stage replaces older queued ones; an older one is not queued.
        if policy.supersede, let key = supersedeKey {
            if outboundQueue.contains(where: { $0.supersedeKey == key && $0.frame.createdAt > frame.createdAt }) {
                stats.policyRefused += 1
                result.policyDrop = "refused"
                result.queueLen = outboundQueue.count
                return result
            }
            let before = outboundQueue.count
            outboundQueue.removeAll { $0.supersedeKey == key && $0.frame.createdAt < frame.createdAt }
            if outboundQueue.count != before {
                stats.policyDropped += before - outboundQueue.count
                result.policyDrop = "superseded"
            }
        }

        // TE-1 §4.4: per-source cap on relay copies (the soonest-expiring copy from that source makes room).
        if let cap = policy.perSourceCap, !isOwn {
            let sameSource = outboundQueue.indices.filter {
                !outboundQueue[$0].isOwn && outboundQueue[$0].frame.srcId == frame.srcId
            }
            if sameSource.count >= cap,
               let victim = sameSource.min(by: { outboundQueue[$0].expiresAt < outboundQueue[$1].expiresAt }) {
                outboundQueue.remove(at: victim)
                stats.policyDropped += 1
                result.policyDrop = result.policyDrop ?? "source_cap"
            }
        }

        if outboundQueue.count >= BLEConstants.queueCap {
            let victimIndex: Int?
            if policy.classEviction {
                victimIndex = classEvictionIndexLocked(incomingIsOwn: isOwn)
                if victimIndex == nil {
                    // Never evict an own frame for a relayed one: refuse the relayed frame instead.
                    stats.policyRefused += 1
                    result.policyDrop = "refused"
                    result.queueLen = outboundQueue.count
                    return result
                }
            } else {
                victimIndex = outboundQueue.indices.min(by: {
                    outboundQueue[$0].expiresAt < outboundQueue[$1].expiresAt
                })
            }
            if let victimIndex {
                let victim = outboundQueue.remove(at: victimIndex)
                if victim.isOwn { stats.evictedOwn += 1 } else { stats.evictedRelayed += 1 }
                result.evictedOwn = victim.isOwn
            }
        }

        outboundQueue.append(QueuedFrame(
            frame: frame,
            expiresAt: frame.expiresAt,
            isOwn: isOwn,
            enqueuedAt: now,
            supersedeKey: supersedeKey
        ))
        result.queueLen = outboundQueue.count
        return result
    }

    /// TE-1 §4.4 victim: lowest eviction class, then the source holding the most entries, then soonest expiry.
    /// Returns nil when the only candidates are own frames and the incoming frame is relayed.
    private func classEvictionIndexLocked(incomingIsOwn: Bool) -> Int? {
        var perSource: [Data: Int] = [:]
        for entry in outboundQueue where !entry.isOwn {
            perSource[entry.frame.srcId, default: 0] += 1
        }
        var best: (index: Int, cls: Int, count: Int, expiresAt: UInt64)? = nil
        for (index, entry) in outboundQueue.enumerated() {
            let cls = RelayPolicy.evictionClass(frame: entry.frame, isOwn: entry.isOwn)
            let count = entry.isOwn ? 0 : (perSource[entry.frame.srcId] ?? 0)
            if let current = best {
                if cls > current.cls { continue }
                if cls == current.cls {
                    if count < current.count { continue }
                    if count == current.count && entry.expiresAt >= current.expiresAt { continue }
                }
            }
            best = (index, cls, count, entry.expiresAt)
        }
        guard let best else { return nil }
        if best.cls == 2 && !incomingIsOwn { return nil }
        return best.index
    }

    /// Counts a duplicate reception (LOG-v1 `dup_count` / `queued`, §4.1 counter on the queued copy).
    private func recordDuplicateLocked(msgId: Data) -> [String: LogDetailValue] {
        stats.rxDup += 1
        if dupReceptionsByMsgId[msgId] == nil && dupReceptionsByMsgId.count >= BLEConstants.dedupCap {
            dupReceptionsByMsgId.removeAll()
        }
        let count = (dupReceptionsByMsgId[msgId] ?? 0) + 1
        dupReceptionsByMsgId[msgId] = count
        var queued = false
        for idx in outboundQueue.indices where outboundQueue[idx].frame.msgId == msgId {
            outboundQueue[idx].dupCount += 1
            queued = true
        }
        return ["dup_count": .int(count), "queued": .bool(queued)]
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
        // BUGHUNT-1 F4: one snapshot in flight at a time.
        //
        // `insertDedup` runs for every accepted frame, so this used to queue a full atomic rewrite of the whole
        // seen-set (up to `BLEConstants.dedupCap` = 4 096 entries, ~100 KB of JSON, plus a 4 096-entry dictionary
        // copy per queued block) per inbound frame. In a crowd that is a permanent disk write loop, and the
        // queued copies are retained until the utility queue drains, so a burst grew memory without bound.
        // Coalescing costs at most the entries added between two writes if the app is killed: the seen-set is
        // advisory (it suppresses re-delivery of an already-delivered `msg_id`), not a correctness invariant.
        guard !dedupPersistInFlight else {
            dedupPersistDirty = true
            return
        }
        dedupPersistDirty = false
        dedupPersistInFlight = true
        let snapshot = dedupSet
        persistenceQueue.async { [weak self] in
            Self.writeDedupSnapshot(snapshot, to: url)
            guard let self else { return }
            self.stateLock.lock()
            self.dedupPersistInFlight = false
            self.dedupPersistWrites += 1
            self.stateLock.unlock()
        }
    }

    /// `true` while a dedup snapshot write is queued or running (guarded by `stateLock`).
    private var dedupPersistInFlight = false
    /// A change arrived while a snapshot was in flight, so one more write is owed (guarded by `stateLock`).
    private var dedupPersistDirty = false
    /// Snapshots actually written; test seam for the coalescing above (guarded by `stateLock`).
    private var dedupPersistWrites = 0

    /// Test seam (BUGHUNT-1 F4): number of dedup snapshot writes performed so far.
    internal var dedupPersistWriteCount: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return dedupPersistWrites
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

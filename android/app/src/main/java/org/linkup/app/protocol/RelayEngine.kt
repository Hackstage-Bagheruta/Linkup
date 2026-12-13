package org.linkup.app.protocol

import java.security.SecureRandom

/**
 * §6 Store-and-forward relay engine (max 2 relays):
 * - Exact §6.1 receive pipeline (dedup check -> BCAST Ed25519 verify -> dedup insert)
 * - Seen-set cap 4096 (evicts earliest-expiring first, lifetime created_at + ttl_sec + 300)
 * - Outbound queue cap 256 (evicts earliest-expiring first)
 * - Per-frame in-memory sent_to: Set<Bytes8> preventing §3.3/§6.2 resend storms
 * - RECEIPT emission for NEEDS_RECEIPT MSG & outbound removal on RECEIPT arrival
 */
sealed class ReceiveOutcome {
    abstract val wireLabel: String

    data class Deliver(
        val frame: LinkUpFrame,
        val emittedReceipt: LinkUpFrame? = null,
        val parsedStageUpdate: StageUpdate? = null,
        val receiptRttMs: Long? = null,
    ) : ReceiveOutcome() {
        override val wireLabel: String = "deliver"
    }

    data class Relay(
        val relayedFrame: LinkUpFrame,
        val enqueueDetail: Map<String, Any> = emptyMap(),
    ) : ReceiveOutcome() {
        override val wireLabel: String = "relay"
    }

    data class DeliverAndRelay(
        val deliveredFrame: LinkUpFrame,
        val relayedFrame: LinkUpFrame,
        val parsedStageUpdate: StageUpdate? = null,
        val enqueueDetail: Map<String, Any> = emptyMap(),
        val receiptRttMs: Long? = null,
    ) : ReceiveOutcome() {
        override val wireLabel: String = "deliver_and_relay"
    }

    data class Drop(
        val reason: DropReason,
        val detail: Map<String, Any> = emptyMap(),
    ) : ReceiveOutcome() {
        override val wireLabel: String = "drop:${reason.wireName}"
    }
}

data class QueuedFrame(
    val frame: LinkUpFrame,
    val encodedBytes: ByteArray,
    val sentTo: MutableSet<Bytes8> = LinkedHashSet(),
    /** TE-1 local policy state (never on the air): true if this phone originated the frame. */
    val isOwn: Boolean = false,
    /** Unix seconds when the frame entered this queue (LOG-v1 `q_age_ms`). */
    val enqueuedAtSec: Long = 0L,
    /** Duplicate receptions of this `msg_id` while queued (§4.1 suppression counter). */
    var dupCount: Int = 0,
    /** Peers other than `dst_id` this frame has been handed to (§4.2 copy budget). */
    var nonDstSends: Int = 0,
    /** [RelayPolicy.supersedeKey], computed once at enqueue. */
    val supersedeKey: String? = null,
) {
    val msgId: Bytes8 get() = frame.msgId
    val expiresAt: Long get() = frame.expiresAt
}

/**
 * ANNOUNCE-PENDING-KEYS: what one re-verification pass did with the held announcements.
 *
 * `attempted` counts the frames taken off the waitlist (the ones not held for another `key_id`);
 * `expired` counts those refused for the age bound before any verification was attempted. `delivered` and
 * `refused` are the two honest ends of a wait, and `stillPending` is what remains for a key nobody has yet.
 */
data class PendingReverifyResult(
    val attempted: Int,
    val delivered: Int,
    val refused: Int,
    val expired: Int,
    /** Frames the pipeline parked again: their `key_id` is still unknown. */
    val stillWaiting: Int,
    val stillPending: Int,
)

interface RelayEventListener {
    fun onMessageDelivered(frame: LinkUpFrame) {}
    fun onReceiptDelivered(receiptFrame: LinkUpFrame, ackedMsgId: Bytes8, queuePruned: Boolean = false) {}
    fun onReceiptDelivered(
        receiptFrame: LinkUpFrame,
        ackedMsgId: Bytes8,
        queuePruned: Boolean,
        rttMs: Long?,
    ) {
        onReceiptDelivered(receiptFrame, ackedMsgId, queuePruned)
    }
    fun onBroadcastVerifyResult(frame: LinkUpFrame, ok: Boolean, keyId: Int, reason: DropReason? = null) {}
    fun onBroadcastDelivered(frame: LinkUpFrame, key: OrganizerKey, stageUpdate: StageUpdate?) {}
    /**
     * ANNOUNCE-PENDING-KEYS: an announcement was *held* because its `key_id` is unknown — it is not delivered,
     * not displayed and not remembered as seen. Purely diagnostic; the frame reaches
     * [RelayEventListener.onBroadcastDelivered] only after it verifies, or nowhere.
     */
    fun onAnnouncementHeld(frame: LinkUpFrame, keyId: Int, pendingCount: Int) {}
    /**
     * Direct-only frames (§5) are never relayed, but their msg_id still belongs in the dedup set
     * (PARITY-FIX-1 D6). The listener is the verifier (PairingEngine / LOC AEAD); return null after
     * it accepts the frame, or the drop reason when verification fails. A rejected frame must not
     * be inserted, otherwise an unauthenticated flood could evict legitimate dedup entries.
     */
    fun onDirectControlFrameDelivered(frame: LinkUpFrame): DropReason? = null
    fun onReportFrameDelivered(frame: LinkUpFrame) {}
    fun onFrameQueued(frame: LinkUpFrame, isOriginated: Boolean) {}
}

/**
 * BUGHUNT-2 (BH2-07): a one-shot delayed-execution seam for the deferred seen-set write.
 *
 * The engine must not own a Handler (it is pure Kotlin and unit-tested on the JVM), and the deferral has to
 * fire on the deadline itself rather than "on the next mutation" — otherwise a process kill skips both the
 * window and `onDestroy`, and the last frames' dedup state is lost. `null` keeps the historical behaviour:
 * the write stays deferred until some later mutation or an explicit [RelayEngine.flushSeenPersistence].
 */
fun interface SeenPersistDeadline {
    /** Run [action] once, approximately [delayMs] from now, off the engine monitor. */
    fun schedule(delayMs: Long, action: () -> Unit)
}

class RelayEngine(
    val ownUserId: Bytes8,
    val orgKeyStore: OrgKeyStore,
    private val clockSec: () -> Long = { System.currentTimeMillis() / 1000L },
    private val random: SecureRandom = SecureRandom(),
    private val listener: RelayEventListener? = null,
    private val seenPersistence: SeenSetPersistence? = null,
    /**
     * BUGHUNT-2 (BH2-07): minimum spacing between persisted dedup writes, in seconds.
     *
     * `0` keeps the historical behaviour (rewrite the whole seen set on every inserted msg_id), which
     * is what the durability unit tests assert. The Android service passes a non-zero value because
     * `FileSeenSetStore.save` rewrites up to 4096 lines through a temp file **while `onReceiveRaw`
     * holds the engine monitor** — the monitor the BLE client also needs on its handler thread to ask
     * `eligibleFramesFor`. Under crowd traffic that is hundreds of kilobytes of I/O per second in the
     * one place the app cannot afford to stall.
     */
    private val seenPersistMinIntervalSec: Long = 0L,
    /**
     * BUGHUNT-2 (BH2-07): fires the deferred seen-set write at the deadline, so the worst-case staleness is
     * one coalescing interval even when the process is killed without reaching `onDestroy`. `null` keeps
     * the historical "deferred until the next mutation" behaviour, which the durability tests rely on.
     */
    private val seenPersistDeadline: SeenPersistDeadline? = null,
    policy: RelayPolicy = RelayPolicy.BASELINE,
    private val densityProvider: (() -> Int)? = null,
    /**
     * ANNOUNCE-PENDING-KEYS: re-verify announcements held for an unknown `key_id` the moment [orgKeyStore]
     * reports that a key arrived (see [OrgKeyArrivalListener]).
     *
     * `true` is the only setting the app uses: it covers both routes a key takes into the table (a QR import
     * through [OrgKeyStore.addOrReplace] and, once the fetched-key table lands, its own install call). `false`
     * leaves the waitlist entirely to the lazy paths ([pendingAnnouncementCount] callers, the next
     * [onReceiveRaw], or an explicit [reverifyPendingAnnouncements]) — the engine still re-verifies, just one
     * frame later. Kept as a parameter so the lazy path can be tested on its own, which is what proves the rule
     * does not depend on anyone remembering to notify.
     */
    private val reverifyPendingOnOrgKeyArrival: Boolean = true,
) {
    // msg_id -> seenExpiryUnixSec (created_at + ttl_sec + 300)
    private val seenSet = LinkedHashMap<Bytes8, Long>()

    // msg_id -> QueuedFrame (cap 256)
    private val outboundQueue = LinkedHashMap<Bytes8, QueuedFrame>()

    // Latest stage updates keyed by stage name (§5.4: newest created_at per stage wins)
    private val latestStageUpdates = LinkedHashMap<String, StageUpdate>()

    // TE-1 local relay policy state (guarded by `@Synchronized`)
    private var activePolicy: RelayPolicy = policy
    private var localDensity: Int = 0
    private var rxFramesCount: Int = 0
    private var rxDupCount: Int = 0
    private var evictedOwnCount: Int = 0
    private var evictedRelayedCount: Int = 0
    private var policyDroppedCount: Int = 0
    private var policyRefusedCount: Int = 0
    private var receiptPurgesCount: Int = 0
    // Duplicate receptions per msg_id (LOG-v1 `dup_count`), bounded like seenSet
    private val dupReceptionsByMsgId = HashMap<Bytes8, Int>()
    // Origination time (unix sec) of own MSGs awaiting a RECEIPT (LOG-v1 `rtt_ms`), bounded
    private val ownMsgOriginatedAtSec = HashMap<Bytes8, Long>()
    // BH2-07: deferred seen-set persistence state (guarded by the engine monitor like seenSet).
    private var seenPersistDirty: Boolean = false
    private var lastSeenPersistSec: Long = Long.MIN_VALUE
    private var seenPersistDeadlinePending: Boolean = false
    // BH2-07 (re-review 8490): snapshot age, assigned under the monitor when the snapshot is taken, and one
    // ordered writer so a snapshot taken earlier can never land on disk after a newer one.
    private var seenPersistGeneration: Long = 0L
    private val seenPersistWrites = SeenPersistWriteGuard()

    // ANNOUNCE-PENDING-KEYS: announcements held for a key this phone does not have yet. Bounded in count and in
    // age; nothing on it is displayed, relayed, counted as seen, or allowed to spend hop budget (§6.1 step 7).
    private val pendingAnnouncements = PendingAnnouncementWaitlist(clockSec)
    private var pendingDrainDepth: Int = 0
    private val orgKeyArrivalListener = OrgKeyArrivalListener { onOrganizerKeyArrived() }

    init {
        require(ownUserId.isValidUserId()) { "Invalid ownUserId: $ownUserId" }
        if (reverifyPendingOnOrgKeyArrival) {
            orgKeyStore.addKeyArrivalListener(orgKeyArrivalListener)
        }
        val persisted = seenPersistence?.load(clockSec())
        if (!persisted.isNullOrEmpty()) {
            for ((id, exp) in persisted) {
                insertSeenLocked(id, exp, persist = false)
            }
        }
    }

    @Synchronized
    fun preseedSeen(msgIds: Collection<Bytes8>, expiresAtSec: Long) {
        for (id in msgIds) {
            insertSeenLocked(id, expiresAtSec, persist = false)
        }
        requestPersistSeenLocked()
    }

    /**
     * Originate a new MSG frame to a paired friend (§5.3 + §6.1 step 5 + §6.2).
     */
    @Synchronized
    fun originateMessage(
        dstUserId: Bytes8,
        text: String,
        needsReceipt: Boolean = true,
        maxHops: Int = BleSpec.DEFAULT_MAX_HOPS,
        ttlSec: Int = BleSpec.DEFAULT_MSG_TTL_SEC,
        nowSec: Long = clockSec(),
        msgId: Bytes8 = Bytes8.randomMsgId(random),
    ): LinkUpFrame {
        require(dstUserId.isValidUserId()) { "MSG dst must be a valid user_id" }
        require(maxHops in 0..BleSpec.MAX_HOPS_LIMIT) { "maxHops out of range 0..2" }
        require(ttlSec in BleSpec.MIN_TTL_SEC..BleSpec.MAX_TTL_SEC) { "ttlSec out of range" }
        val payload = text.toByteArray(Charsets.UTF_8)
        require(payload.size in BleSpec.MSG_PAYLOAD_MIN..BleSpec.MSG_PAYLOAD_MAX) {
            "MSG payload must be 1..280 UTF-8 bytes, got ${payload.size}"
        }
        val frame = LinkUpFrame(
            type = FrameType.MSG,
            flags = if (needsReceipt) BleSpec.FLAG_NEEDS_RECEIPT else 0x00,
            hopCount = 0,
            maxHops = maxHops,
            reserved = 0x00,
            msgId = msgId,
            createdAt = nowSec,
            ttlSec = ttlSec,
            srcId = ownUserId,
            dstId = dstUserId,
            hopTrace = emptyList(),
            payload = payload,
            signature = null,
        )
        insertSeenLocked(frame.msgId, frame.expiresAt + BleSpec.CLOCK_SKEW_SEC)
        if (needsReceipt) {
            recordOwnMsgOriginatedLocked(frame.msgId, nowSec)
        }
        enqueueLocked(frame, isOriginated = true, nowSec = nowSec)
        return frame
    }

    /**
     * Originate a signed organizer BCAST frame (for demo Organizer Mode / tests, §5.3 + §7.1).
     */
    @Synchronized
    fun originateSignedBroadcast(
        keyId: Int,
        seed32: ByteArray,
        kind: BcastKind,
        bodyUtf8: String,
        maxHops: Int = BleSpec.DEFAULT_MAX_HOPS,
        ttlSec: Int = BleSpec.DEFAULT_BCAST_TTL_SEC,
        nowSec: Long = clockSec(),
        msgId: Bytes8 = Bytes8.randomMsgId(random),
    ): LinkUpFrame {
        require(keyId in 0..255) { "keyId out of u8 range" }
        require(maxHops in 0..BleSpec.MAX_HOPS_LIMIT) { "maxHops out of range 0..2" }
        require(ttlSec in BleSpec.MIN_TTL_SEC..BleSpec.MAX_TTL_SEC) { "ttlSec out of range" }
        val bodyBytes = bodyUtf8.toByteArray(Charsets.UTF_8)
        val maxBody = when (kind) {
            BcastKind.ALERT -> BleSpec.BCAST_ALERT_BODY_MAX
            BcastKind.STAGE_UPDATE -> BleSpec.BCAST_STAGE_JSON_MAX
            else -> throw IllegalArgumentException("Use enqueueSignedBroadcast for $kind")
        }
        require(bodyBytes.size in 1..maxBody) { "BCAST body must be 1..$maxBody bytes" }

        val payload = ByteArray(2 + bodyBytes.size)
        payload[0] = keyId.toByte()
        payload[1] = kind.code
        System.arraycopy(bodyBytes, 0, payload, 2, bodyBytes.size)

        val pk = Ed25519Crypto.publicKeyFromSeed(seed32)
        val srcId = Ed25519Crypto.orgSrcId(pk)
        val unsigned = LinkUpFrame(
            type = FrameType.BCAST,
            flags = 0x00,
            hopCount = 0,
            maxHops = maxHops,
            reserved = 0x00,
            msgId = msgId,
            createdAt = nowSec,
            ttlSec = ttlSec,
            srcId = srcId,
            dstId = BleSpec.BROADCAST_ID,
            hopTrace = emptyList(),
            payload = payload,
            signature = ByteArray(BleSpec.SIGNATURE_SIZE),
        )
        val sig = Ed25519Crypto.sign(seed32, FrameCodec.signedBytes(unsigned))
        val signed = unsigned.copy(signature = sig)
        insertSeenLocked(signed.msgId, signed.expiresAt + BleSpec.CLOCK_SKEW_SEC)
        enqueueLocked(signed, isOriginated = true, nowSec = nowSec)
        return signed
    }

    /**
     * Enqueues a direct-only v1.3 frame (`max_hops = 0`, `hop_count = 0`: LOC / FRIEND_REQ /
     * FRIEND_ACK / FRIEND_CONFIRM / direct RECEIPT) into the outbound queue without relaying.
     */
    @Synchronized
    fun enqueueDirectFrame(frame: LinkUpFrame, nowSec: Long = clockSec()): LinkUpFrame {
        require(frame.maxHops == 0 && frame.hopCount == 0) { "Direct frame requires max_hops=0, hop_count=0" }
        require(frame.dstId.isValidUserId()) { "Direct frame requires unicast dstId" }
        insertSeenLocked(frame.msgId, frame.expiresAt + BleSpec.CLOCK_SKEW_SEC)
        enqueueLocked(frame, isOriginated = true, nowSec = nowSec)
        return frame
    }

    /**
     * Enqueues a pre-signed BCAST frame (e.g. LOW-6 REPORT/VOTE/RESOLVE) for BLE broadcast relay.
     */
    @Synchronized
    fun enqueueSignedBroadcast(signed: LinkUpFrame, nowSec: Long = clockSec()): LinkUpFrame {
        require(signed.type == FrameType.BCAST && signed.signature != null) {
            "Expected signed BCAST frame"
        }
        insertSeenLocked(signed.msgId, signed.expiresAt + BleSpec.CLOCK_SKEW_SEC)
        enqueueLocked(signed, isOriginated = true, nowSec = nowSec)
        return signed
    }

    /**
     * Originate a pre-built [LinkUpFrame] (helper for tests and TE-1 policy replays).
     */
    @Synchronized
    fun originateFrame(frame: LinkUpFrame, nowSec: Long = clockSec()): LinkUpFrame {
        insertSeenLocked(frame.msgId, frame.expiresAt + BleSpec.CLOCK_SKEW_SEC)
        if (frame.type == FrameType.MSG && frame.needsReceipt) {
            recordOwnMsgOriginatedLocked(frame.msgId, nowSec)
        }
        enqueueLocked(frame, isOriginated = true, nowSec = nowSec)
        return frame
    }

    // --- TE-1 Policy & Stats API ---

    @Synchronized
    fun relayPolicy(): RelayPolicy = activePolicy

    @Synchronized
    fun setRelayPolicy(newPolicy: RelayPolicy) {
        activePolicy = newPolicy
    }

    /** Updates the density input of the copy budget (distinct LinkUp peers nearby). */
    @Synchronized
    fun setLocalDensity(value: Int) {
        localDensity = maxOf(0, value)
    }

    @Synchronized
    fun statsSnapshot(): RelayEngineStats = RelayEngineStats(
        policy = activePolicy.name,
        rxFrames = rxFramesCount,
        rxDup = rxDupCount,
        queueLen = outboundQueue.size,
        evictedOwn = evictedOwnCount,
        evictedRelayed = evictedRelayedCount,
        policyDropped = policyDroppedCount,
        policyRefused = policyRefusedCount,
        receiptPurges = receiptPurgesCount,
    )

    @Synchronized
    fun queuedFramesSnapshot(): List<QueuedFrame> = outboundQueue.values.toList()

    /** LOG-v1 `tx_done` detail for a frame just handed to a peer (call after [markSentTo]). */
    @Synchronized
    fun txDoneDetail(msgId: Bytes8, nowSec: Long = clockSec()): Map<String, Any> {
        val entry = outboundQueue[msgId] ?: return emptyMap()
        val ageSec = if (nowSec >= entry.enqueuedAtSec) nowSec - entry.enqueuedAtSec else 0L
        return linkedMapOf(
            "sent_count" to entry.sentTo.size,
            "own" to entry.isOwn,
            "q_age_ms" to (ageSec * 1000L),
        )
    }

    /**
     * Exact §6.1 receive pipeline on raw reassembled bytes.
     */
    @Synchronized
    fun onReceiveRaw(rawFrame: ByteArray, nowSec: Long = clockSec(), locallyFetched: Boolean = false): ReceiveOutcome {
        // ANNOUNCE-PENDING-KEYS: a key can land by a route that never tells this engine (a fetched-key table that
        // has not been taught about [OrgKeyArrivalListener]). Before judging anything new, release whatever the
        // table can now resolve — the check is one map lookup per held frame with no crypto, so a busy radio pays
        // nothing for a waitlist it cannot resolve.
        reverifyResolvablePendingLocked(nowSec)

        // Step 1: Validate header and lengths (§5)
        val frame = when (val decoded = FrameCodec.decode(rawFrame)) {
            is FrameDecodeResult.Ok -> decoded.frame
            is FrameDecodeResult.Drop -> return ReceiveOutcome.Drop(decoded.reason)
        }

        // Step 2: Expiry & clock skew (§6.1)
        val expiryGrace = if (frame.type == FrameType.LOC) BleSpec.CLOCK_SKEW_SEC else 0L
        if (nowSec > frame.expiresAt + expiryGrace) {
            return ReceiveOutcome.Drop(DropReason.EXPIRED)
        }
        // PARITY-FIX-1 D4: one pipeline skew for every type, like iOS. The HEATMAP 60 s rule
        // (HEAT.md §5.5) is enforced when the snapshot is applied, not by dropping the frame, so a
        // future-dated snapshot is still relayed/deduped instead of silently disappearing.
        if (frame.createdAt > nowSec + BleSpec.CLOCK_SKEW_SEC) {
            return ReceiveOutcome.Drop(DropReason.CLOCK_SKEW)
        }

        // Direct-only v1.3 frames are NEVER relayed and MUST pass engine verification BEFORE dedup insert.
        if (frame.type.isDirectOnly) {
            if (frame.dstId != ownUserId) {
                return ReceiveOutcome.Drop(DropReason.HOP_COUNT)
            }
            pruneSeenLocked(nowSec)
            if (seenSet.containsKey(frame.msgId)) {
                return ReceiveOutcome.Drop(DropReason.DUPLICATE)
            }
            // The listener verifies before we remember the msg_id (PARITY-FIX-1 D6 / §6.1 step 5).
            val rejection = listener?.onDirectControlFrameDelivered(frame)
            if (rejection != null) {
                return ReceiveOutcome.Drop(rejection)
            }
            insertSeenLocked(frame.msgId, frame.expiresAt + BleSpec.CLOCK_SKEW_SEC)
            return ReceiveOutcome.Deliver(frame)
        }

        // Step 3: Dedup check — DO NOT insert yet (§6.1 step 3)
        pruneSeenLocked(nowSec)
        rxFramesCount += 1
        if (seenSet.containsKey(frame.msgId)) {
            val dupDetail = recordDuplicateLocked(frame.msgId)
            return ReceiveOutcome.Drop(DropReason.DUPLICATE, detail = dupDetail)
        }

        // Step 4: BCAST verify BEFORE display, relay, or dedup insert (§6.1 step 4)
        var verifiedOrgKey: OrganizerKey? = null
        if (frame.type == FrameType.BCAST) {
            val kid = frame.bcastKeyId ?: -1
            if (frame.bcastKind == BcastKind.REPORT ||
                frame.bcastKind == BcastKind.VOTE ||
                frame.bcastKind == BcastKind.RESOLVE
            ) {
                // PARITY-FIX-1 D2/D3: ONE LOW-6 decoder. ReportProtocol reproduces core's order —
                // shape, version, src_id, Ed25519, then category/bounds/ttl/vote — so the wire
                // path and the vector path can never disagree again.
                when (val decoded = ReportProtocol.decodeFrame(rawFrame, orgKeyStore.publicKeysById())) {
                    is ReportDecodeResult.Error -> {
                        val reason = reportDropReason(decoded.reason)
                        listener?.onBroadcastVerifyResult(frame, false, kid, reason)
                        return ReceiveOutcome.Drop(reason)
                    }
                    is ReportDecodeResult.Ok -> listener?.onBroadcastVerifyResult(frame, true, kid, null)
                }
            } else {
                when (val v = orgKeyStore.verifyBroadcast(frame)) {
                    is BroadcastVerifyResult.Valid -> {
                        verifiedOrgKey = v.key
                        listener?.onBroadcastVerifyResult(frame, true, kid, null)
                    }
                    is BroadcastVerifyResult.Invalid -> {
                        listener?.onBroadcastVerifyResult(frame, false, kid, v.reason)
                        // ANNOUNCE-PENDING-KEYS: an announcement whose ONLY defect is a key this phone does not
                        // have yet cannot be judged, so it is parked invisible and re-verified by this same
                        // function once the key arrives — instead of being lost. Every other refusal — bad
                        // signature, wrong src_id, unreachable key_id, non-announcement kind — still terminates
                        // here, exactly as before, and is never parked.
                        if (PendingAnnouncementWaitlist.shouldHold(v.reason, frame)) {
                            // Park it: still the same verdict (`drop:unknown_key`), but the frame is now the
                            // phone's responsibility instead of forgotten. `false` when an identical msg_id is
                            // already waiting — one wait per announcement, not one per copy.
                            if (parkPendingAnnouncementLocked(rawFrame, frame, kid, nowSec, locallyFetched)) {
                                listener?.onAnnouncementHeld(frame, kid, pendingAnnouncements.count)
                            }
                        }
                        // The canonical `unknown_key` verdict is unchanged, per §6.1 step 4 and the shared
                        // fixtures/ble-v1.json vector: what changed is that an announcement is also retained.
                        return ReceiveOutcome.Drop(v.reason)
                    }
                }
            }
        }

        // Step 5: Dedup insert — only after validation + BCAST verification pass (§6.1 step 5)
        insertSeenLocked(frame.msgId, frame.expiresAt + BleSpec.CLOCK_SKEW_SEC)

        // §6.2 + TEST_MATRIX F1-05: Any node (originator or relay) seeing a valid RECEIPT
        // prunes the acknowledged MSG from its outbound queue.
        var receiptPrunedQueue = false
        var receiptRttMs: Long? = null
        if (frame.type == FrameType.RECEIPT) {
            val ackedId = frame.receiptAckMsgId
            if (ackedId != null) {
                if (outboundQueue.remove(ackedId) != null) {
                    receiptPrunedQueue = true
                    receiptPurgesCount += 1
                }
                if (frame.dstId == ownUserId) {
                    val sentAt = ownMsgOriginatedAtSec.remove(ackedId)
                    if (sentAt != null) {
                        receiptRttMs = (if (nowSec >= sentAt) nowSec - sentAt else 0L) * 1000L
                    }
                }
            }
        }

        // Step 6: Deliver if dst_id == ownUserId (MSG/RECEIPT) or dst_id == BROADCAST_ID (BCAST)
        val isForMe = (frame.type == FrameType.BCAST && frame.dstId == BleSpec.BROADCAST_ID) ||
            (frame.type != FrameType.BCAST && frame.dstId == ownUserId)

        var emittedReceipt: LinkUpFrame? = null
        var parsedStageUpdate: StageUpdate? = null

        if (isForMe) {
            when (frame.type) {
                FrameType.MSG -> {
                    if (frame.needsReceipt) {
                        emittedReceipt = emitReceiptLocked(frame, nowSec)
                    }
                    listener?.onMessageDelivered(frame)
                }
                FrameType.RECEIPT -> {
                    val ackedId = frame.receiptAckMsgId
                    if (ackedId != null) {
                        listener?.onReceiptDelivered(frame, ackedId, receiptPrunedQueue, receiptRttMs)
                    }
                }
                FrameType.BCAST -> {
                    val bKind = frame.bcastKind
                    if (bKind != null && bKind.isReportFamily) {
                        listener?.onReportFrameDelivered(frame)
                    } else {
                        if (bKind == BcastKind.STAGE_UPDATE) {
                            val body = frame.bcastBodyText
                            if (body != null) {
                                val parsed = StageUpdateParser.parse(body, frame.createdAt)
                                if (parsed != null) {
                                    parsedStageUpdate = parsed
                                    val cur = latestStageUpdates[parsed.stage]
                                    if (cur == null || parsed.createdAt >= cur.createdAt) {
                                        latestStageUpdates[parsed.stage] = parsed
                                    }
                                }
                            }
                        }
                        listener?.onBroadcastDelivered(frame, verifiedOrgKey!!, parsedStageUpdate)
                    }
                }
                FrameType.LOC, FrameType.FRIEND_REQ, FrameType.FRIEND_ACK, FrameType.FRIEND_CONFIRM -> Unit
            }
        }

        // Step 7 & 8: Relay if dst_id != ownUserId, hop_count < max_hops, and ownUserId not in src/trace
        val canRelay = !frame.type.isDirectOnly &&
            frame.dstId != ownUserId &&
            frame.hopCount < frame.maxHops &&
            frame.srcId != ownUserId &&
            !frame.hopTrace.contains(ownUserId)

        var relayedFrame: LinkUpFrame? = null
        var enqueueDetail: Map<String, Any> = emptyMap()
        if (canRelay) {
            // Hop-0 invariant (iOS CentralPeerBinder relies on it): originators write hop 0 and only withRelayHop
            // raises it. A locallyFetched frame is re-emitted at hop 0 with someone else's src_id; that is safe for
            // the binder only because LOC is direct-only and never travels this path.
            relayedFrame = if (locallyFetched) frame else FrameCodec.withRelayHop(frame, ownUserId)
            enqueueDetail = enqueueLocked(relayedFrame, isOriginated = locallyFetched, nowSec = nowSec).toLogDetail()
        }

        return when {
            isForMe && relayedFrame != null -> ReceiveOutcome.DeliverAndRelay(
                deliveredFrame = frame,
                relayedFrame = relayedFrame,
                parsedStageUpdate = parsedStageUpdate,
                enqueueDetail = enqueueDetail,
                receiptRttMs = receiptRttMs,
            )
            isForMe -> ReceiveOutcome.Deliver(
                frame = frame,
                emittedReceipt = emittedReceipt,
                parsedStageUpdate = parsedStageUpdate,
                receiptRttMs = receiptRttMs,
            )
            relayedFrame != null -> ReceiveOutcome.Relay(relayedFrame, enqueueDetail = enqueueDetail)
            else -> ReceiveOutcome.Drop(DropReason.HOP_COUNT)
        }
    }

    // --- ANNOUNCE-PENDING-KEYS: held announcements ---

    /** How many announcements are waiting for an organizer key right now (diagnostics; never a display count). */
    @Synchronized
    fun pendingAnnouncementCount(nowSec: Long = clockSec()): Int {
        pendingAnnouncements.prune(nowSec)
        return pendingAnnouncements.count
    }

    /** The held announcements, oldest first — for the debug log and for tests. */
    @Synchronized
    fun pendingAnnouncementFrames(nowSec: Long = clockSec()): List<PendingAnnouncementWaitlist.Held> {
        pendingAnnouncements.prune(nowSec)
        return pendingAnnouncements.frames()
    }

    /**
     * Re-verifies every held announcement through the ordinary receive path.
     *
     * This is the whole answer to "an announcement that arrives before the key does": the frame was never shown
     * while its `key_id` was unknown, and it is verified — with the ordinary decoder, key table, expiry/skew and
     * dedup set — the moment the key exists. Calling it is always safe and never displays anything that would
     * not have been displayed on arrival: a frame is delivered at most once (the shared dedup set), a tampered
     * frame is refused now ([DropReason.BAD_SIGNATURE]), and a stale one is refused rather than resurrected.
     *
     * @param keyId when non-null, only frames held for that `key_id` are re-verified — the rest stay held,
     *   untimed-out, in their original order.
     */
    @Synchronized
    fun reverifyPendingAnnouncements(
        nowSec: Long = clockSec(),
        keyId: Int? = null,
    ): PendingReverifyResult = reverifyPendingLocked(nowSec, keyId)

    /**
     * Parks one announcement whose only defect is a `key_id` this phone does not have yet.
     *
     * The bytes are copied because the caller's array belongs to the BLE reassembler / HTTP row and may be reused.
     *
     * @return `true` when this is a new wait, `false` when the same `msg_id` is already waiting.
     */
    private fun parkPendingAnnouncementLocked(
        rawFrame: ByteArray,
        frame: LinkUpFrame,
        keyId: Int,
        nowSec: Long,
        locallyFetched: Boolean,
    ): Boolean = pendingAnnouncements.hold(
        PendingAnnouncementWaitlist.Held(
            rawFrame = rawFrame.copyOf(),
            keyId = keyId,
            msgId = frame.msgId,
            heldAtSec = nowSec,
            expiresAtSec = frame.expiresAt,
            locallyFetched = locallyFetched,
        )
    )

    /**
     * Called by [OrgKeyStore] for every key it accepts (and by any other table that installs one). Never throws:
     * a failed re-verification is a log line, not something that can fail a key import.
     */
    private fun onOrganizerKeyArrived() {
        try {
            synchronized(this) { reverifyPendingLocked(clockSec(), keyId = null) }
        } catch (_: RuntimeException) {
            // See above: the held frames simply stay held and the next receive/drain tries again.
        }
    }

    /**
     * Cheap pre-pass: release only the held frames whose `key_id` the key table can resolve now.
     *
     * One map lookup per held frame, no crypto, and one locked check when the waitlist is empty — so the receive
     * path pays nothing for a waitlist it cannot resolve, even with a full cap and a busy radio.
     */
    private fun reverifyResolvablePendingLocked(nowSec: Long) {
        if (pendingDrainDepth > 0 || pendingAnnouncements.isEmpty()) return
        // Stale waits are refused, never resurrected. Nothing is displayed here.
        pendingAnnouncements.prune(nowSec)
        if (pendingAnnouncements.isEmpty()) return
        val resolvable = pendingAnnouncements.frames().firstOrNull { orgKeyStore.get(it.keyId) != null }
        if (resolvable != null) {
            reverifyPendingLocked(nowSec, resolvable.keyId)
        }
    }

    private fun reverifyPendingLocked(nowSec: Long, keyId: Int?): PendingReverifyResult {
        val stale = pendingAnnouncements.prune(nowSec)
        val snapshot = pendingAnnouncements.takeAll()
        if (snapshot.isEmpty()) {
            return PendingReverifyResult(
                attempted = 0,
                delivered = 0,
                refused = 0,
                expired = stale.size,
                stillWaiting = 0,
                stillPending = pendingAnnouncements.count,
            )
        }
        var delivered = 0
        var refused = 0
        var stillWaiting = 0
        pendingDrainDepth += 1
        try {
            for (held in snapshot) {
                if (keyId != null && held.keyId != keyId) {
                    // Not this key's frame: put it back untouched, in order, still subject to the age bound.
                    pendingAnnouncements.hold(held)
                    continue
                }
                // The ordinary receive path, from the original bytes: same codec, same key table, same expiry
                // and skew rules, same dedup set. A frame that re-parks does so on its own.
                val outcome = onReceiveRaw(held.rawFrame, nowSec, locallyFetched = held.locallyFetched)
                when {
                    // Re-parked by the pipeline itself: still waiting for that key, and still invisible.
                    pendingAnnouncements.contains(held.msgId) -> stillWaiting += 1
                    outcome is ReceiveOutcome.Drop -> refused += 1
                    else -> delivered += 1 // Deliver / Relay / DeliverAndRelay: it verified
                }
            }
        } finally {
            pendingDrainDepth -= 1
        }
        return PendingReverifyResult(
            attempted = snapshot.size,
            delivered = delivered,
            refused = refused,
            expired = stale.size,
            stillWaiting = stillWaiting,
            stillPending = pendingAnnouncements.count,
        )
    }

    /**
     * §6.2 Eligible outbound frames for peer [peerId], sorted with dst_id == peerId first.
     */
    @Synchronized
    fun eligibleFramesFor(peerId: Bytes8, nowSec: Long = clockSec()): List<QueuedFrame> {
        pruneOutboundLocked(nowSec)
        val eligible = ArrayList<QueuedFrame>()
        for (entry in outboundQueue.values) {
            if (isEligibleForPeer(entry, peerId)) {
                eligible.add(entry)
            }
        }
        eligible.sortWith(compareByDescending<QueuedFrame> { it.frame.dstId == peerId })
        return eligible
    }

    @Synchronized
    fun hasEligibleFramesFor(peerId: Bytes8, nowSec: Long = clockSec()): Boolean {
        pruneOutboundLocked(nowSec)
        return outboundQueue.values.any { isEligibleForPeer(it, peerId) }
    }

    /**
     * §6.2 Called ONLY when the GATT write response for the frame's LAST chunk arrives.
     */
    @Synchronized
    fun markSentTo(msgId: Bytes8, peerId: Bytes8) {
        val entry = outboundQueue[msgId] ?: return
        val inserted = entry.sentTo.add(peerId)
        if (inserted && entry.frame.dstId != peerId) {
            entry.nonDstSends += 1
        }
    }

    /**
     * QR-PAIR-FIX (iOS `RelayEngine.removeQueuedFrame`): drops one of our own queued frames, e.g. a FRIEND_REQ
     * the user cancelled or that a crossed scan retired, so it cannot reach the peer later and open a prompt
     * nobody answers. The msg_id stays in the seen-set. Returns true when a frame was removed.
     */
    @Synchronized
    fun removeQueuedFrame(msgId: Bytes8): Boolean = outboundQueue.remove(msgId) != null

    @Synchronized
    fun outboundQueueSize(nowSec: Long = clockSec()): Int {
        pruneOutboundLocked(nowSec)
        return outboundQueue.size
    }

    @Synchronized
    fun seenSetSize(nowSec: Long = clockSec()): Int {
        pruneSeenLocked(nowSec)
        return seenSet.size
    }

    @Synchronized
    fun isSeen(msgId: Bytes8, nowSec: Long = clockSec()): Boolean {
        pruneSeenLocked(nowSec)
        return seenSet.containsKey(msgId)
    }

    @Synchronized
    fun stageUpdates(): Map<String, StageUpdate> = LinkedHashMap(latestStageUpdates)

    private fun currentDensityLocked(): Int =
        maxOf(0, densityProvider?.invoke() ?: localDensity)

    private fun isEligibleForPeer(entry: QueuedFrame, peerId: Bytes8): Boolean {
        val f = entry.frame
        if (entry.sentTo.contains(peerId)) return false
        if (f.srcId == peerId) return false
        if (f.hopTrace.contains(peerId)) return false
        if (f.hopCount >= f.maxHops && f.type != FrameType.BCAST && f.dstId != peerId) {
            return false
        }
        if (activePolicy.enabled && !activePolicy.mayOffer(
                frame = f,
                isOwn = entry.isOwn,
                toPeerId = peerId,
                dupCount = entry.dupCount,
                nonDstSends = entry.nonDstSends,
                density = currentDensityLocked(),
            )
        ) {
            return false
        }
        return true
    }

    private fun emitReceiptLocked(msg: LinkUpFrame, nowSec: Long): LinkUpFrame {
        val receipt = LinkUpFrame(
            type = FrameType.RECEIPT,
            flags = 0x00,
            hopCount = 0,
            maxHops = BleSpec.DEFAULT_MAX_HOPS,
            reserved = 0x00,
            msgId = Bytes8.randomMsgId(random),
            createdAt = nowSec,
            ttlSec = BleSpec.RECEIPT_TTL_SEC,
            srcId = ownUserId,
            dstId = msg.srcId,
            hopTrace = emptyList(),
            payload = msg.msgId.bytes,
            signature = null,
        )
        insertSeenLocked(receipt.msgId, receipt.expiresAt + BleSpec.CLOCK_SKEW_SEC)
        enqueueLocked(receipt, isOriginated = true, nowSec = nowSec)
        return receipt
    }

    private data class EnqueueResult(
        val queueLen: Int = 0,
        val evictedOwn: Boolean? = null,
        val policyDrop: String? = null,
    ) {
        fun toLogDetail(): Map<String, Any> {
            val detail = LinkedHashMap<String, Any>()
            detail["queue_len"] = queueLen
            if (evictedOwn != null) detail["evicted_own"] = evictedOwn
            if (policyDrop != null) detail["policy_drop"] = policyDrop
            return detail
        }
    }

    private fun enqueueLocked(frame: LinkUpFrame, isOriginated: Boolean, nowSec: Long): EnqueueResult {
        if (nowSec <= frame.expiresAt) {
            pruneOutboundLocked(nowSec)
        }
        if (outboundQueue.containsKey(frame.msgId)) {
            return EnqueueResult(queueLen = outboundQueue.size)
        }

        val isOwn = isOriginated || frame.srcId == ownUserId
        val supersedeKey = RelayPolicy.supersedeKey(frame)
        var policyDrop: String? = null
        var evictedOwn: Boolean? = null

        // TE-1 §4.3: a newer STAGE_UPDATE or HEATMAP replaces older queued ones; an older one is not queued.
        // HEAT-3 baseline invariant: always supersede older queued HEATMAP BCASTs even when TE-1 flag is OFF.
        if (activePolicy.supersede && supersedeKey != null) {
            val hasNewer = outboundQueue.values.any {
                it.supersedeKey == supersedeKey && it.frame.createdAt > frame.createdAt
            }
            if (hasNewer) {
                policyRefusedCount += 1
                return EnqueueResult(queueLen = outboundQueue.size, policyDrop = "refused")
            }
            var removed = 0
            val it = outboundQueue.entries.iterator()
            while (it.hasNext()) {
                val entry = it.next().value
                if (entry.supersedeKey == supersedeKey && entry.frame.createdAt < frame.createdAt) {
                    it.remove()
                    removed += 1
                }
            }
            if (removed > 0) {
                policyDroppedCount += removed
                policyDrop = "superseded"
            }
        } else if (frame.bcastKind == BcastKind.HEATMAP) {
            val existing = outboundQueue.values.filter { it.frame.bcastKind == BcastKind.HEATMAP }
            if (existing.any { it.frame.createdAt >= frame.createdAt }) {
                return EnqueueResult(queueLen = outboundQueue.size)
            }
            existing.forEach { outboundQueue.remove(it.msgId) }
        }

        // TE-1 §4.4: per-source cap on relay copies (the soonest-expiring copy from that source makes room).
        val cap = activePolicy.perSourceCap
        if (cap != null && !isOwn) {
            val sameSource = outboundQueue.values.filter { !it.isOwn && it.frame.srcId == frame.srcId }
            if (sameSource.size >= cap) {
                val victim = sameSource.minByOrNull { it.expiresAt }
                if (victim != null) {
                    outboundQueue.remove(victim.msgId)
                    policyDroppedCount += 1
                    policyDrop = policyDrop ?: "source_cap"
                }
            }
        }

        if (outboundQueue.size >= BleSpec.OUTBOUND_QUEUE_CAP) {
            val victimKey: Bytes8? = if (activePolicy.classEviction) {
                val candidate = classEvictionVictimKeyLocked(incomingIsOwn = isOwn)
                if (candidate == null) {
                    // Never evict an own frame for a relayed one: refuse the relayed frame instead.
                    policyRefusedCount += 1
                    return EnqueueResult(queueLen = outboundQueue.size, policyDrop = "refused")
                }
                candidate
            } else {
                // §6.2 baseline: when full drop the frame expiring soonest
                outboundQueue.values.minByOrNull { it.expiresAt }?.msgId
            }
            if (victimKey != null) {
                val victim = outboundQueue.remove(victimKey)
                if (victim != null) {
                    if (victim.isOwn) evictedOwnCount += 1 else evictedRelayedCount += 1
                    evictedOwn = victim.isOwn
                }
            }
        }

        val encoded = FrameCodec.encode(frame)
        outboundQueue[frame.msgId] = QueuedFrame(
            frame = frame,
            encodedBytes = encoded,
            isOwn = isOwn,
            enqueuedAtSec = nowSec,
            supersedeKey = supersedeKey,
        )
        listener?.onFrameQueued(frame, isOriginated)
        return EnqueueResult(queueLen = outboundQueue.size, evictedOwn = evictedOwn, policyDrop = policyDrop)
    }

    /**
     * TE-1 §4.4 victim: lowest eviction class, then the source holding the most entries, then soonest expiry.
     * Returns null when the only candidates are own frames and the incoming frame is relayed.
     */
    private fun classEvictionVictimKeyLocked(incomingIsOwn: Boolean): Bytes8? {
        val perSource = HashMap<Bytes8, Int>()
        for (entry in outboundQueue.values) {
            if (!entry.isOwn) {
                perSource[entry.frame.srcId] = (perSource[entry.frame.srcId] ?: 0) + 1
            }
        }
        var bestKey: Bytes8? = null
        var bestCls = Int.MAX_VALUE
        var bestCount = Int.MIN_VALUE
        var bestExpiresAt = Long.MAX_VALUE
        for ((key, entry) in outboundQueue) {
            val cls = RelayPolicy.evictionClass(entry.frame, entry.isOwn)
            val count = if (entry.isOwn) 0 else (perSource[entry.frame.srcId] ?: 0)
            val isBetter = if (bestKey == null) {
                true
            } else if (cls != bestCls) {
                cls < bestCls
            } else if (count != bestCount) {
                count > bestCount
            } else {
                entry.expiresAt < bestExpiresAt
            }
            if (isBetter) {
                bestKey = key
                bestCls = cls
                bestCount = count
                bestExpiresAt = entry.expiresAt
            }
        }
        if (bestKey == null) return null
        if (bestCls == 2 && !incomingIsOwn) return null
        return bestKey
    }

    /** Counts a duplicate reception (LOG-v1 `dup_count` / `queued`, §4.1 counter on the queued copy). */
    private fun recordDuplicateLocked(msgId: Bytes8): Map<String, Any> {
        rxDupCount += 1
        if (!dupReceptionsByMsgId.containsKey(msgId) && dupReceptionsByMsgId.size >= BleSpec.SEEN_SET_CAP) {
            dupReceptionsByMsgId.clear()
        }
        val count = (dupReceptionsByMsgId[msgId] ?: 0) + 1
        dupReceptionsByMsgId[msgId] = count
        val queuedEntry = outboundQueue[msgId]
        val queued = if (queuedEntry != null) {
            queuedEntry.dupCount += 1
            true
        } else {
            false
        }
        return linkedMapOf("dup_count" to count, "queued" to queued)
    }

    private fun recordOwnMsgOriginatedLocked(msgId: Bytes8, nowSec: Long) {
        if (ownMsgOriginatedAtSec.size >= BleSpec.OUTBOUND_QUEUE_CAP * 4) {
            ownMsgOriginatedAtSec.clear()
        }
        ownMsgOriginatedAtSec[msgId] = nowSec
    }

    /**
     * LOW-6 reason vocabulary (PARITY-FIX-1 D2/D3): the same mapping iOS uses
     * (`IssueReportCodec.dropReason(for:)`), so one malformed report has one name on both phones.
     */
    private fun reportDropReason(reason: String): DropReason = when (reason) {
        "signature" -> DropReason.BAD_SIGNATURE
        "unknown_key" -> DropReason.UNKNOWN_KEY
        "src_id" -> DropReason.ORGANIZER_SOURCE
        "src_id_reserved" -> DropReason.SOURCE
        "dst_id" -> DropReason.DESTINATION
        "length" -> DropReason.LENGTH_MISMATCH
        "not_bcast" -> DropReason.TYPE
        "unknown_kind", "key_id" -> DropReason.BROADCAST_KIND
        "ttl" -> DropReason.TTL
        else -> DropReason.PAYLOAD_LEN // payload_len, payload_version, category, out_of_bounds, vote_value
    }

    private fun insertSeenLocked(msgId: Bytes8, expiresAtSec: Long, persist: Boolean = true) {
        if (!seenSet.containsKey(msgId) && seenSet.size >= BleSpec.SEEN_SET_CAP) {
            // §6.1: cap 4096, evict earliest-expiring first
            val earliest = seenSet.entries.minByOrNull { it.value }
            if (earliest != null) {
                seenSet.remove(earliest.key)
            }
        }
        seenSet[msgId] = expiresAtSec
        if (persist) {
            requestPersistSeenLocked()
        }
    }

    private fun pruneSeenLocked(nowSec: Long) {
        var removed = false
        val it = seenSet.entries.iterator()
        while (it.hasNext()) {
            if (nowSec > it.next().value) {
                it.remove()
                removed = true
            }
        }
        if (removed) {
            requestPersistSeenLocked()
        }
    }

    /**
     * Persists the seen set, honouring [seenPersistMinIntervalSec]: with a non-zero interval a burst of
     * frames costs one file rewrite instead of one per frame. The first write after start is always
     * immediate, and [flushSeenPersistence] forces the deferred one out.
     */
    private fun requestPersistSeenLocked() {
        val store = seenPersistence ?: return
        if (seenPersistMinIntervalSec <= 0L) {
            persistSeenLocked(store)
            return
        }
        val now = clockSec()
        val last = lastSeenPersistSec
        if (last == Long.MIN_VALUE || now - last >= seenPersistMinIntervalSec || now < last) {
            persistSeenLocked(store, now)
        } else {
            seenPersistDirty = true
            armSeenPersistDeadlineLocked(now)
        }
    }

    /**
     * BH2-07: arms the flush **on the deadline itself**, not on the next mutation.
     *
     * Rares' finding: "deferred" used to mean "whenever some later frame happens to arrive", so a quiet
     * period plus a process kill lost the last window of dedup state, and a busy period could starve the
     * write indefinitely. A single outstanding deadline is deliberately **not** re-armed by new mutations —
     * re-arming on every frame would push the deadline out forever and reintroduce the unbounded case. The
     * runnable always flushes the *latest* state, so one deadline is enough.
     *
     * DO NOT "fix" this by re-arming the deadline on each mutation. The guarantee we are buying is
     * "the seen-state hits disk within ~2 s of the FIRST dirty write", not "within 2 s of the LAST one".
     * Re-arming per mutation turns a steady stream of frames into a flush that is deferred forever — a
     * starvation bug, and exactly the failure mode this whole change exists to prevent. (Ruled by the
     * human lead on review of cf75005; the same wording is pinned by
     * RelayEngineSeenPersistDeadlineTest.continuousTrafficKeepsExactlyOneOutstandingDeadline.)
     */
    private fun armSeenPersistDeadlineLocked(nowSec: Long) {
        val deadline = seenPersistDeadline ?: return
        if (seenPersistDeadlinePending) return
        // requestPersistSeenLocked only reaches here when nowSec < last + interval, so this is positive.
        val dueInSec = (lastSeenPersistSec + seenPersistMinIntervalSec) - nowSec
        val delayMs = dueInSec.coerceAtLeast(1L) * 1000L
        seenPersistDeadlinePending = true
        deadline.schedule(delayMs) { onSeenPersistDeadline() }
    }

    /**
     * BH2-07: deadline fired — snapshot under the monitor, write outside it, **ordered by snapshot age**.
     *
     * Re-review 8490: releasing the monitor before the write (which is the point of BH2-07) means the write can
     * no longer be ordered by the monitor. The generation, taken with the snapshot, is what orders it: if a
     * newer snapshot has already reached the store, this one is stale and is dropped rather than overwriting it.
     */
    private fun onSeenPersistDeadline() {
        val store = seenPersistence ?: return
        var snapshot: LinkedHashMap<Bytes8, Long>? = null
        var generation = 0L
        synchronized(this) {
            seenPersistDeadlinePending = false
            if (seenPersistDirty) {
                snapshot = LinkedHashMap(seenSet)
                generation = nextSeenPersistGenerationLocked()
                lastSeenPersistSec = clockSec()
                seenPersistDirty = false
            }
        }
        val toWrite = snapshot ?: return
        seenPersistWrites.write(generation) { store.save(toWrite) }
    }

    private fun nextSeenPersistGenerationLocked(): Long {
        seenPersistGeneration += 1
        return seenPersistGeneration
    }

    private fun persistSeenLocked(store: SeenSetPersistence, nowSec: Long = clockSec()) {
        val snapshot = LinkedHashMap(seenSet)
        val generation = nextSeenPersistGenerationLocked()
        lastSeenPersistSec = nowSec
        seenPersistDirty = false
        // Same ordered writer as the deferred path: this one runs while the monitor is held (historical
        // behaviour, left alone), so a deferred snapshot older than this one is rejected rather than winning.
        seenPersistWrites.write(generation) { store.save(snapshot) }
    }

    /**
     * BH2-07: forces a deferred seen-set write out. Call from the service's stop/destroy path so
     * dedup state survives an app kill even when the last frames landed inside the coalescing window.
     *
     * The snapshot is taken under the engine monitor (two callers cannot both see `dirty`), but the file
     * write happens **outside** it: `FileSeenSetStore.save` is up to 4096 lines through a temp file, and
     * holding the monitor for that is exactly the stall BH2-07 is about.
     *
     * Re-review 8490: writing outside the monitor is exactly why the write order is no longer the monitor
     * order, so the write goes through the shared [SeenPersistWriteGuard] and a snapshot older than one
     * already on disk is skipped instead of overwriting it.
     *
     * @return true when a write happened (false when there was nothing dirty, or when this snapshot turned out
     *         to be stale because a newer one had already been written).
     */
    fun flushSeenPersistence(): Boolean {
        val store = seenPersistence ?: return false
        var snapshot: LinkedHashMap<Bytes8, Long>? = null
        var generation = 0L
        synchronized(this) {
            if (seenPersistDirty) {
                snapshot = LinkedHashMap(seenSet)
                generation = nextSeenPersistGenerationLocked()
                lastSeenPersistSec = clockSec()
                seenPersistDirty = false
            }
        }
        val toWrite = snapshot ?: return false
        return seenPersistWrites.write(generation) { store.save(toWrite) }
    }

    private fun pruneOutboundLocked(nowSec: Long) {
        val it = outboundQueue.entries.iterator()
        while (it.hasNext()) {
            if (nowSec > it.next().value.expiresAt) {
                it.remove()
            }
        }
    }
}

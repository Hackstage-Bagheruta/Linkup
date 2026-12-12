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
    ) : ReceiveOutcome() {
        override val wireLabel: String = "deliver"
    }

    data class Relay(val relayedFrame: LinkUpFrame) : ReceiveOutcome() {
        override val wireLabel: String = "relay"
    }

    data class DeliverAndRelay(
        val deliveredFrame: LinkUpFrame,
        val relayedFrame: LinkUpFrame,
        val parsedStageUpdate: StageUpdate? = null,
    ) : ReceiveOutcome() {
        override val wireLabel: String = "deliver_and_relay"
    }

    data class Drop(val reason: DropReason) : ReceiveOutcome() {
        override val wireLabel: String = "drop:${reason.wireName}"
    }
}

data class QueuedFrame(
    val frame: LinkUpFrame,
    val encodedBytes: ByteArray,
    val sentTo: MutableSet<Bytes8> = LinkedHashSet(),
) {
    val msgId: Bytes8 get() = frame.msgId
    val expiresAt: Long get() = frame.expiresAt
}

interface RelayEventListener {
    fun onMessageDelivered(frame: LinkUpFrame) {}
    fun onReceiptDelivered(receiptFrame: LinkUpFrame, ackedMsgId: Bytes8, queuePruned: Boolean = false) {}
    fun onBroadcastVerifyResult(frame: LinkUpFrame, ok: Boolean, keyId: Int, reason: DropReason? = null) {}
    fun onBroadcastDelivered(frame: LinkUpFrame, key: OrganizerKey, stageUpdate: StageUpdate?) {}
    fun onReportFrameDelivered(frame: LinkUpFrame) {}
    fun onFrameQueued(frame: LinkUpFrame, isOriginated: Boolean) {}
}

class RelayEngine(
    val ownUserId: Bytes8,
    val orgKeyStore: OrgKeyStore,
    private val clockSec: () -> Long = { System.currentTimeMillis() / 1000L },
    private val random: SecureRandom = SecureRandom(),
    private val listener: RelayEventListener? = null,
    private val seenPersistence: SeenSetPersistence? = null,
) {
    // msg_id -> seenExpiryUnixSec (created_at + ttl_sec + 300)
    private val seenSet = LinkedHashMap<Bytes8, Long>()

    // msg_id -> QueuedFrame (cap 256)
    private val outboundQueue = LinkedHashMap<Bytes8, QueuedFrame>()

    // Latest stage updates keyed by stage name (§5.4: newest created_at per stage wins)
    private val latestStageUpdates = LinkedHashMap<String, StageUpdate>()

    init {
        require(ownUserId.isValidUserId()) { "Invalid ownUserId: $ownUserId" }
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
        persistSeenLocked()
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
        enqueueLocked(frame, isOriginated = true)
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
        enqueueLocked(signed, isOriginated = true)
        return signed
    }

    /**
     * Enqueues a pre-signed BCAST frame (e.g. LOW-6 REPORT/VOTE/RESOLVE) for BLE broadcast relay.
     */
    @Synchronized
    fun enqueueSignedBroadcast(signed: LinkUpFrame): LinkUpFrame {
        require(signed.type == FrameType.BCAST && signed.signature != null) {
            "Expected signed BCAST frame"
        }
        insertSeenLocked(signed.msgId, signed.expiresAt + BleSpec.CLOCK_SKEW_SEC)
        enqueueLocked(signed, isOriginated = true)
        return signed
    }

    /**
     * Exact §6.1 receive pipeline on raw reassembled bytes.
     */
    @Synchronized
    fun onReceiveRaw(rawFrame: ByteArray, nowSec: Long = clockSec(), locallyFetched: Boolean = false): ReceiveOutcome {
        // Step 1: Validate header and lengths (§5)
        val frame = when (val decoded = FrameCodec.decode(rawFrame)) {
            is FrameDecodeResult.Ok -> decoded.frame
            is FrameDecodeResult.Drop -> return ReceiveOutcome.Drop(decoded.reason)
        }

        // Step 2: Expiry & clock skew (§6.1)
        if (nowSec > frame.expiresAt) {
            return ReceiveOutcome.Drop(DropReason.EXPIRED)
        }
        val allowedSkew = if (frame.bcastKind == BcastKind.HEATMAP) 60L else BleSpec.CLOCK_SKEW_SEC
        if (frame.createdAt > nowSec + allowedSkew) {
            return ReceiveOutcome.Drop(DropReason.CLOCK_SKEW)
        }

        // Step 3: Dedup check — DO NOT insert yet (§6.1 step 3)
        pruneSeenLocked(nowSec)
        if (seenSet.containsKey(frame.msgId)) {
            return ReceiveOutcome.Drop(DropReason.DUPLICATE)
        }

        // Step 4: BCAST verify BEFORE display, relay, or dedup insert (§6.1 step 4)
        var verifiedOrgKey: OrganizerKey? = null
        if (frame.type == FrameType.BCAST) {
            val kid = frame.bcastKeyId ?: -1
            when (val v = orgKeyStore.verifyBroadcast(frame)) {
                is BroadcastVerifyResult.Valid -> {
                    verifiedOrgKey = v.key
                    listener?.onBroadcastVerifyResult(frame, true, kid, null)
                }
                is BroadcastVerifyResult.Invalid -> {
                    listener?.onBroadcastVerifyResult(frame, false, kid, v.reason)
                    return ReceiveOutcome.Drop(v.reason)
                }
            }
        }

        // Step 5: Dedup insert — only after validation + BCAST verification pass (§6.1 step 5)
        insertSeenLocked(frame.msgId, frame.expiresAt + BleSpec.CLOCK_SKEW_SEC)

        // §6.2 + TEST_MATRIX F1-05: Any node (originator or relay) seeing a valid RECEIPT
        // prunes the acknowledged MSG from its outbound queue.
        var receiptPrunedQueue = false
        if (frame.type == FrameType.RECEIPT) {
            receiptPrunedQueue = frame.receiptAckMsgId?.let { outboundQueue.remove(it) != null } ?: false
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
                        listener?.onReceiptDelivered(frame, ackedId, receiptPrunedQueue)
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
            }
        }

        // Step 7 & 8: Relay if dst_id != ownUserId, hop_count < max_hops, and ownUserId not in src/trace
        val canRelay = frame.dstId != ownUserId &&
            frame.hopCount < frame.maxHops &&
            frame.srcId != ownUserId &&
            !frame.hopTrace.contains(ownUserId)

        var relayedFrame: LinkUpFrame? = null
        if (canRelay) {
            relayedFrame = if (locallyFetched) frame else FrameCodec.withRelayHop(frame, ownUserId)
            enqueueLocked(relayedFrame, isOriginated = locallyFetched)
        }

        return when {
            isForMe && relayedFrame != null -> ReceiveOutcome.DeliverAndRelay(frame, relayedFrame, parsedStageUpdate)
            isForMe -> ReceiveOutcome.Deliver(frame, emittedReceipt, parsedStageUpdate)
            relayedFrame != null -> ReceiveOutcome.Relay(relayedFrame)
            else -> ReceiveOutcome.Drop(DropReason.HOP_COUNT)
        }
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
        outboundQueue[msgId]?.sentTo?.add(peerId)
    }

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

    private fun isEligibleForPeer(entry: QueuedFrame, peerId: Bytes8): Boolean {
        val f = entry.frame
        if (entry.sentTo.contains(peerId)) return false
        if (f.srcId == peerId) return false
        if (f.hopTrace.contains(peerId)) return false
        if (f.hopCount >= f.maxHops && f.type != FrameType.BCAST && f.dstId != peerId) {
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
        enqueueLocked(receipt, isOriginated = true)
        return receipt
    }

    private fun enqueueLocked(frame: LinkUpFrame, isOriginated: Boolean) {
        if (outboundQueue.containsKey(frame.msgId)) return
        if (frame.bcastKind == BcastKind.HEATMAP) {
            val existing = outboundQueue.values.filter { it.frame.bcastKind == BcastKind.HEATMAP }
            if (existing.any { it.frame.createdAt >= frame.createdAt }) return
            existing.forEach { outboundQueue.remove(it.msgId) }
        }
        if (outboundQueue.size >= BleSpec.OUTBOUND_QUEUE_CAP) {
            // §6.2: when full drop the frame expiring soonest
            val soonest = outboundQueue.values.minByOrNull { it.expiresAt }
            if (soonest != null) {
                outboundQueue.remove(soonest.msgId)
            }
        }
        val encoded = FrameCodec.encode(frame)
        outboundQueue[frame.msgId] = QueuedFrame(frame = frame, encodedBytes = encoded)
        listener?.onFrameQueued(frame, isOriginated)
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
            persistSeenLocked()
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
            persistSeenLocked()
        }
    }

    private fun persistSeenLocked() {
        seenPersistence?.save(LinkedHashMap(seenSet))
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

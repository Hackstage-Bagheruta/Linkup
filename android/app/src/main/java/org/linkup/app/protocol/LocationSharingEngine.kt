package org.linkup.app.protocol

import org.json.JSONObject
import java.security.SecureRandom

/**
 * RADAR-3 §4/§5 bookkeeping around the SPEC v1.3 `LOC` (0x04) AEAD:
 * per-key transmit/receive sequence numbers (persisted), the RAM-only received-fix cache,
 * and the `loc_tx` / `loc_rx` / `loc_drop` counters logged in `relay_stats` (§7).
 *
 * Policy (when to send) lives in [Radar3.senderDecision]; this class only does crypto,
 * sequence numbers and bookkeeping. Coordinates never touch disk or logs.
 */
class LocationSharingEngine(
    private val ownId: Bytes8,
    private val ownX25519Priv32: ByteArray,
    private val sequenceStore: SequenceStore = InMemorySequenceStore(),
    private val random: SecureRandom = SecureRandom(),
) {
    /** Per-key-fingerprint sequence persistence (tx is written BEFORE sending). */
    interface SequenceStore {
        fun loadTx(keyFingerprintHex: String): Long
        fun saveTx(keyFingerprintHex: String, seq: Long)
        fun loadRx(keyFingerprintHex: String): Long
        fun saveRx(keyFingerprintHex: String, seq: Long)
    }

    class InMemorySequenceStore : SequenceStore {
        private val tx = HashMap<String, Long>()
        private val rx = HashMap<String, Long>()
        override fun loadTx(keyFingerprintHex: String): Long = tx[keyFingerprintHex] ?: 0L
        override fun saveTx(keyFingerprintHex: String, seq: Long) {
            tx[keyFingerprintHex] = seq
        }
        override fun loadRx(keyFingerprintHex: String): Long = rx[keyFingerprintHex] ?: 0L
        override fun saveRx(keyFingerprintHex: String, seq: Long) {
            rx[keyFingerprintHex] = seq
        }
    }

    sealed class ReceiveOutcome {
        data class Accepted(val plaintext: V13Crypto.LocPlaintext) : ReceiveOutcome()
        data class Dropped(val reason: DropReason) : ReceiveOutcome()
    }

    private val entries = LinkedHashMap<Bytes8, Radar3.ReceivedEntry>()
    private val txSeq = HashMap<String, Long>()
    private val rxSeq = HashMap<String, Long>()

    var locTxCount: Int = 0
        private set
    var locRxCount: Int = 0
        private set
    var locDropCount: Int = 0
        private set

    // NET-LOC §NET counters (kept separate from BLE-only loc_tx / loc_rx / loc_drop).
    var netlocPutCount: Int = 0
        private set
    var netlocRxCount: Int = 0
        private set
    var netlocDropCount: Int = 0
        private set

    /** Builds + encrypts one LOC frame directed at [peerId]. `coords == null` => FLAG_NOFIX. */
    @Synchronized
    fun makeFrame(
        peerId: Bytes8,
        peerX25519Pub32: ByteArray,
        nowSec: Long,
        locFlags: Int,
        lat: Double? = null,
        lon: Double? = null,
        accuracyM: Double? = null,
        ttlSec: Int = BleSpec.DEFAULT_LOC_TTL_SEC,
    ): LinkUpFrame? {
        val derived = V13Crypto.deriveLocKey(ownX25519Priv32, peerX25519Pub32, ownId, peerId)
            ?: return null
        val fp = derived.keyFingerprint.toHex()
        val seq = nextTxSeq(fp)
        val hasCoords = lat != null && lon != null && accuracyM != null &&
            (locFlags and (Radar3.FLAG_STOP or Radar3.FLAG_NOFIX)) == 0
        val plaintext = V13Crypto.LocPlaintext(
            latE7 = if (hasCoords) Radar3.quantizeE7(lat!!) else 0,
            lonE7 = if (hasCoords) Radar3.quantizeE7(lon!!) else 0,
            accuracyDm = if (hasCoords) Radar3.accuracyDm(accuracyM!!) else 0,
            seq = seq,
            locFlags = locFlags,
        )
        val frame = V13Crypto.encryptLocFrame(
            srcId = ownId,
            dstId = peerId,
            msgId = Bytes8.randomMsgId(random),
            createdAtSec = nowSec,
            ttlSec = ttlSec,
            plaintext = plaintext,
            myX25519Priv32 = ownX25519Priv32,
            peerX25519Pub32 = peerX25519Pub32,
        )
        locTxCount += 1
        return frame
    }

    /** §3: one `FLAG_STOP` (no coordinates) so the friend forgets our fix immediately. */
    @Synchronized
    fun makeStopFrame(peerId: Bytes8, peerX25519Pub32: ByteArray, nowSec: Long): LinkUpFrame? =
        makeFrame(peerId, peerX25519Pub32, nowSec, Radar3.FLAG_STOP)

    /**
     * §5 receiver: every v1.3 LOC rule first (authenticated xpk, AEAD, `seq > last_rx_seq`,
     * ±300 s clock), then [Radar3.applyReceived] on the RAM cache.
     */
    @Synchronized
    fun handleIncoming(
        frame: LinkUpFrame,
        peerX25519Pub32: ByteArray,
        nowSec: Long,
    ): ReceiveOutcome {
        if (frame.type != FrameType.LOC) return drop(DropReason.TYPE)
        val derived = V13Crypto.deriveLocKey(ownX25519Priv32, peerX25519Pub32, frame.srcId, ownId)
            ?: return drop(DropReason.BAD_AEAD)
        val fp = derived.keyFingerprint.toHex()
        val lastRx = rxSeq[fp] ?: sequenceStore.loadRx(fp).also { rxSeq[fp] = it }
        when (val result = V13Crypto.decryptLocFrame(frame, ownX25519Priv32, peerX25519Pub32, nowSec, lastRx)) {
            is V13Crypto.LocDecryptResult.Ok -> {
                val next = Radar3.applyReceived(entries[frame.srcId], result.plaintext, nowSec)
                if (next.fix == null && next.reqUntil == null) {
                    entries.remove(frame.srcId)
                } else {
                    entries[frame.srcId] = next
                }
                rxSeq[fp] = result.plaintext.seq
                sequenceStore.saveRx(fp, result.plaintext.seq)
                locRxCount += 1
                return ReceiveOutcome.Accepted(result.plaintext)
            }
            is V13Crypto.LocDecryptResult.Drop -> return drop(result.reason)
        }
    }

    /**
     * NET-LOC: builds + seals one blind-mailbox PUT request using the shared per-key TX sequence.
     */
    @Synchronized
    fun makeNetPutRequest(
        peerId: Bytes8,
        peerX25519Pub32: ByteArray,
        nowSec: Long,
        locFlags: Int,
        lat: Double? = null,
        lon: Double? = null,
        accuracyM: Double? = null,
    ): NetLocProtocol.PutRequest? {
        val derived = V13Crypto.deriveLocKey(ownX25519Priv32, peerX25519Pub32, ownId, peerId) ?: return null
        val shared32 = V13Crypto.x25519SharedSecret(ownX25519Priv32, peerX25519Pub32) ?: return null
        val hasCoords = (locFlags and (NetLocProtocol.FLAG_STOP or NetLocProtocol.FLAG_NOFIX)) == 0
        if (hasCoords && (lat == null || lon == null || accuracyM == null)) return null
        val seq = nextTxSeq(derived.keyFingerprint.toHex())
        val msgId = Bytes8(ByteArray(8).also { random.nextBytes(it) })
        val mailboxKey32 = NetLocProtocol.deriveMailboxKey(shared32, ownId, peerId)
        val fields = NetLocProtocol.LocFields(
            latE7 = if (hasCoords) Radar3.quantizeE7(lat!!) else 0,
            lonE7 = if (hasCoords) Radar3.quantizeE7(lon!!) else 0,
            accuracyDm = if (hasCoords) Radar3.accuracyDm(accuracyM!!) else 0,
            seq = seq,
            flags = locFlags,
        )
        val put = NetLocProtocol.sealNet(
            locKey32 = derived.key32,
            mailboxKey32 = mailboxKey32,
            msgId = msgId,
            createdAtSec = nowSec,
            srcId = ownId,
            dstId = peerId,
            fields = fields,
        )
        netlocPutCount += 1
        return put
    }

    /** NET-LOC: builds + seals a FLAG_STOP PUT request to clear the peer's mailbox cache. */
    @Synchronized
    fun makeNetStopRequest(peerId: Bytes8, peerX25519Pub32: ByteArray, nowSec: Long): NetLocProtocol.PutRequest? =
        makeNetPutRequest(peerId, peerX25519Pub32, nowSec, NetLocProtocol.FLAG_STOP)

    /** NET-LOC: candidate `/loc/<mbox>` GET paths (current + grace epoch) for `peerId -> ownId`. */
    fun netMailboxPaths(peerId: Bytes8, peerX25519Pub32: ByteArray, nowSec: Long): List<String> {
        val shared32 = V13Crypto.x25519SharedSecret(ownX25519Priv32, peerX25519Pub32) ?: return emptyList()
        val mailboxKey32 = NetLocProtocol.deriveMailboxKey(shared32, peerId, ownId)
        return NetLocProtocol.readerEpochs(nowSec).map { epoch ->
            "/loc/${NetLocProtocol.mailboxId(mailboxKey32, epoch)}"
        }
    }

    /**
     * NET-LOC: decrypts + verifies a fetched mailbox body using the shared per-key RX sequence.
     */
    @Synchronized
    fun handleIncomingNetBody(
        peerId: Bytes8,
        peerX25519Pub32: ByteArray,
        bodyObj: JSONObject?,
        nowSec: Long,
    ): NetLocProtocol.OpenResult {
        val derived = V13Crypto.deriveLocKey(ownX25519Priv32, peerX25519Pub32, peerId, ownId)
            ?: run {
                netlocDropCount += 1
                return NetLocProtocol.OpenResult.Err("no_key")
            }
        val fp = derived.keyFingerprint.toHex()
        val res = NetLocProtocol.openNetBody(
            locKey32 = derived.key32,
            bodyObj = bodyObj,
            srcId = peerId,
            dstId = ownId,
            nowSec = nowSec,
        )
        if (res !is NetLocProtocol.OpenResult.Ok) {
            netlocDropCount += 1
            return res
        }
        val prevSeq = rxSeq[fp] ?: sequenceStore.loadRx(fp).also { rxSeq[fp] = it }
        if (res.value.seq <= prevSeq) {
            netlocDropCount += 1
            return NetLocProtocol.OpenResult.Err("replay")
        }
        rxSeq[fp] = res.value.seq
        sequenceStore.saveRx(fp, res.value.seq)
        netlocRxCount += 1
        return res
    }

    /** §5: `{fix, reqUntil}` for one friend, RAM only. */
    @Synchronized
    fun entry(peerId: Bytes8): Radar3.ReceivedEntry? = entries[peerId]

    /** §7: a LOC rejected before decryption (no paired xpk) still counts as `loc_drop`. */
    @Synchronized
    fun noteDrop() {
        locDropCount += 1
    }

    /** Drops fixes older than the 45 s receiver TTL (they are never shown anyway). */
    @Synchronized
    fun pruneExpired(nowSec: Long) {        val stale = entries.filterValues { e ->
            e.reqUntil?.let { nowSec >= it } != false &&
                (e.fix == null || nowSec - e.fix.rxAt > Radar3.CACHE_TTL_SEC)
        }.keys
        stale.forEach { entries.remove(it) }
    }

    @Synchronized
    fun forgetPeer(peerId: Bytes8) {
        entries.remove(peerId)
    }

    @Synchronized
    fun clearAllReceived() {
        entries.clear()
    }

    private fun nextTxSeq(fp: String): Long {
        val current = txSeq[fp] ?: sequenceStore.loadTx(fp).also { txSeq[fp] = it }
        val next = current + 1
        txSeq[fp] = next
        sequenceStore.saveTx(fp, next)
        return next
    }

    private fun drop(reason: DropReason): ReceiveOutcome {
        locDropCount += 1
        return ReceiveOutcome.Dropped(reason)
    }
}

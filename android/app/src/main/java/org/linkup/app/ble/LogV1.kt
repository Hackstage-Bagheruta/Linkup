package org.linkup.app.ble

import org.json.JSONArray
import org.json.JSONObject
import org.linkup.app.protocol.BleSpec
import org.linkup.app.protocol.Bytes8
import org.linkup.app.protocol.FrameType
import org.linkup.app.protocol.LinkUpFrame
import java.io.File
import java.io.FileOutputStream
import java.io.RandomAccessFile

/**
 * Canonical LOG-v1 JSONL schema shared across Android, iOS, and tools/gate2_check.py (task a3771a73).
 *
 * Line schema (UTF-8 JSONL, one object per line):
 * {"v":1,"ts_ms":<unix ms>,"dev":"<16hex>","os":"android","ev":"<event>",
 *  "msg_id":"<16hex|null>","type":"MSG|RECEIPT|BCAST|null","hop":<int|null>,
 *  "src":"<16hex|null>","dst":"<16hex|null>","peer":"<16hex|null>","detail":{...}}
 */
enum class LogV1Event(val wireName: String) {
    ADV_START("adv_start"),
    SCAN_START("scan_start"),
    PEER_SEEN("peer_seen"),
    GATT_CONNECT("gatt_connect"),
    GATT_DISCONNECT("gatt_disconnect"),
    TX_FRAME("tx_frame"),
    TX_DONE("tx_done"),
    RX_FRAME("rx_frame"),
    DROP("drop"),
    DELIVER("deliver"),
    RELAY_ENQUEUE("relay_enqueue"),
    RECEIPT_RX("receipt_rx"),
    BCAST_VERIFY("bcast_verify"),
    HLL_ESTIMATE("hll_estimate"),
    RELAY_STATS("relay_stats"),

    /**
     * PAIR-ACK (`513d0bd2`, iOS `fe31fd99`): a one-shot pairing frame (`FRIEND_ACK`, `RECEIPT`) was queued
     * for a peer, with the transport facts that decide whether it can leave. Additive per the rules in
     * `docs/spec/LOG-v1-relay-counters.md` §"New events".
     */
    PAIRING_ACK_QUEUED("pairing_ack_queued"),
    PAIRING_ACK_TX_PATH("pairing_ack_tx_path"),

    /** LOC-FAR (`6db53ab1`, LOC-FUSE §8): one r6 GPS point as buckets. Never coordinates. */
    RADAR_PLOT("radar_plot"),
}

data class LogV1Record(
    val v: Int = 1,
    val tsMs: Long,
    val dev: String,
    val os: String = "android",
    val ev: LogV1Event,
    val msgId: String? = null,
    val type: String? = null,
    val hop: Int? = null,
    val src: String? = null,
    val dst: String? = null,
    val peer: String? = null,
    val detail: Map<String, Any?> = emptyMap(),
) {
    fun toJsonObject(): JSONObject {
        val obj = JSONObject()
        obj.put("v", v)
        obj.put("ts_ms", tsMs)
        obj.put("dev", dev)
        obj.put("os", os)
        obj.put("ev", ev.wireName)
        obj.put("msg_id", msgId ?: JSONObject.NULL)
        obj.put("type", type ?: JSONObject.NULL)
        obj.put("hop", hop ?: JSONObject.NULL)
        obj.put("src", src ?: JSONObject.NULL)
        obj.put("dst", dst ?: JSONObject.NULL)
        obj.put("peer", peer ?: JSONObject.NULL)

        val detailObj = JSONObject()
        for ((k, rawVal) in detail) {
            detailObj.put(k, toJsonValue(rawVal))
        }
        obj.put("detail", detailObj)
        return obj
    }

    fun toJsonLine(): String = toJsonObject().toString()

    companion object {
        private fun toJsonValue(value: Any?): Any = when (value) {
            null -> JSONObject.NULL
            is List<*> -> JSONArray().apply { value.forEach { put(toJsonValue(it)) } }
            is Map<*, *> -> JSONObject().apply {
                for ((k, v) in value) {
                    if (k != null) put(k.toString(), toJsonValue(v))
                }
            }
            else -> value
        }
    }
}

/**
 * Thread-safe append-only UTF-8 JSONL ring file capped at [maxBytes] (default 5 MB).
 * When the cap is exceeded, trims oldest complete lines cleanly at '\n' boundaries
 * so every line remains valid JSONL.
 */
class JsonlRingLogStore(
    val logFile: File,
    val maxBytes: Long = DEFAULT_MAX_BYTES,
) {
    init {
        require(maxBytes >= 1024L) { "maxBytes must be >= 1024, got $maxBytes" }
    }

    @Synchronized
    fun appendLine(jsonLine: String) {
        logFile.parentFile?.mkdirs()
        val lineBytes = (jsonLine.replace("\r", "").replace("\n", "") + "\n").toByteArray(Charsets.UTF_8)
        if (logFile.exists() && logFile.length() + lineBytes.size > maxBytes) {
            trimToFitLocked(lineBytes.size.toLong())
        }
        FileOutputStream(logFile, true).use { fos ->
            fos.write(lineBytes)
            fos.flush()
        }
    }

    @Synchronized
    fun clear() {
        logFile.parentFile?.mkdirs()
        FileOutputStream(logFile, false).use { it.flush() }
    }

    @Synchronized
    fun ensureExists() {
        logFile.parentFile?.mkdirs()
        if (!logFile.exists()) {
            logFile.createNewFile()
        }
    }

    @Synchronized
    fun sizeBytes(): Long = if (logFile.exists()) logFile.length() else 0L

    @Synchronized
    fun readAllLines(): List<String> {
        if (!logFile.exists() || logFile.length() == 0L) return emptyList()
        return logFile.readLines(Charsets.UTF_8).filter { it.isNotBlank() }
    }

    @Synchronized
    fun lineCount(): Int = readAllLines().size

    private fun trimToFitLocked(incomingBytes: Long) {
        val len = logFile.length()
        if (len == 0L) return
        // Target retaining ~75% of maxBytes (minus incoming line) so we don't rewrite on every line
        val keepBudget = maxOf(0L, ((maxBytes * 3L) / 4L) - incomingBytes)
        if (keepBudget == 0L) {
            clear()
            return
        }
        val skipTarget = maxOf(0L, len - keepBudget)
        val tailBytes = RandomAccessFile(logFile, "r").use { raf ->
            raf.seek(skipTarget)
            val remaining = ByteArray((len - skipTarget).toInt())
            raf.readFully(remaining)
            remaining
        }
        // Advance past first newline so we never leave a partial JSON line
        val firstNl = tailBytes.indexOf('\n'.code.toByte())
        val aligned = if (skipTarget == 0L) {
            tailBytes
        } else if (firstNl >= 0 && firstNl + 1 < tailBytes.size) {
            tailBytes.copyOfRange(firstNl + 1, tailBytes.size)
        } else {
            ByteArray(0)
        }
        val tmp = File(logFile.parentFile, "${logFile.name}.tmp")
        FileOutputStream(tmp, false).use { fos ->
            fos.write(aligned)
            fos.flush()
        }
        if (!tmp.renameTo(logFile)) {
            // Windows fallback if destination exists
            FileOutputStream(logFile, false).use { fos ->
                fos.write(aligned)
                fos.flush()
            }
            tmp.delete()
        }
    }

    companion object {
        const val DEFAULT_MAX_BYTES = 5L * 1024L * 1024L // 5 MB
    }
}

/**
 * Typed LOG-v1 event emitter backed by [JsonlRingLogStore].
 *
 * AUDIT-X: [enabled] defaults to `false` so a new construction site that forgets the gate cannot
 * ship the peer log into a release build (AUDIT-5 wired the production site to
 * `enabled = BuildConfig.DEBUG`; this makes the class fail closed instead of fail open).
 */
class LogV1Logger(
    ownUserId: Bytes8,
    val store: JsonlRingLogStore,
    private val clockMs: () -> Long = { System.currentTimeMillis() },
    val enabled: Boolean = false,
) {
    private val devHex: String = ownUserId.toHex()

    private fun emit(
        ev: LogV1Event,
        msgId: Bytes8? = null,
        type: FrameType? = null,
        hop: Int? = null,
        src: Bytes8? = null,
        dst: Bytes8? = null,
        peer: Bytes8? = null,
        detail: Map<String, Any?> = emptyMap(),
    ): LogV1Record {
        val rec = LogV1Record(
            v = 1,
            tsMs = clockMs(),
            dev = devHex,
            os = "android",
            ev = ev,
            msgId = msgId?.toHex(),
            type = type?.name,
            hop = hop,
            src = src?.toHex(),
            dst = dst?.toHex(),
            peer = peer?.toHex(),
            detail = detail,
        )
        if (!enabled) return rec
        store.appendLine(rec.toJsonLine())
        return rec
    }

    fun advStart(): LogV1Record = emit(LogV1Event.ADV_START)

    fun scanStart(): LogV1Record = emit(LogV1Event.SCAN_START)

    fun peerSeen(peerId: Bytes8, rssi: Int): LogV1Record =
        emit(LogV1Event.PEER_SEEN, peer = peerId, detail = mapOf("rssi" to rssi))

    fun gattConnect(peerId: Bytes8?, mtu: Int, usableWriteSize: Int): LogV1Record =
        emit(LogV1Event.GATT_CONNECT, peer = peerId, detail = mapOf("mtu" to mtu, "w" to usableWriteSize))

    fun gattDisconnect(
        peerId: Bytes8?,
        reason: String,
        extra: Map<String, Any?> = emptyMap(),
    ): LogV1Record =
        emit(
            LogV1Event.GATT_DISCONNECT,
            peer = peerId,
            detail = mergeDetail(mapOf("reason" to reason), extra),
        )

    fun txFrame(frame: LinkUpFrame, peerId: Bytes8, chunks: Int): LogV1Record =
        emit(
            LogV1Event.TX_FRAME,
            msgId = frame.msgId,
            type = frame.type,
            hop = frame.hopCount,
            src = frame.srcId,
            dst = frame.dstId,
            peer = peerId,
            detail = mapOf("chunks" to chunks),
        )

    fun txDone(
        frame: LinkUpFrame,
        peerId: Bytes8,
        extra: Map<String, Any?> = emptyMap(),
    ): LogV1Record =
        emit(
            LogV1Event.TX_DONE,
            msgId = frame.msgId,
            type = frame.type,
            hop = frame.hopCount,
            src = frame.srcId,
            dst = frame.dstId,
            peer = peerId,
            detail = extra,
        )

    fun rxFrame(rawBytes: ByteArray, peerId: Bytes8?): LogV1Record {
        val meta = extractHeaderHints(rawBytes)
        return emit(
            LogV1Event.RX_FRAME,
            msgId = meta.msgId,
            type = meta.type,
            hop = meta.hop,
            src = meta.src,
            dst = meta.dst,
            peer = peerId,
            detail = mapOf("bytes" to rawBytes.size),
        )
    }

    fun drop(
        rawBytes: ByteArray,
        reason: String,
        peerId: Bytes8?,
        extra: Map<String, Any?> = emptyMap(),
    ): LogV1Record {
        val meta = extractHeaderHints(rawBytes)
        return emit(
            LogV1Event.DROP,
            msgId = meta.msgId,
            type = meta.type,
            hop = meta.hop,
            src = meta.src,
            dst = meta.dst,
            peer = peerId,
            detail = mergeDetail(mapOf("reason" to reason), extra),
        )
    }

    fun deliver(frame: LinkUpFrame, peerId: Bytes8?): LogV1Record =
        emit(
            LogV1Event.DELIVER,
            msgId = frame.msgId,
            type = frame.type,
            hop = frame.hopCount,
            src = frame.srcId,
            dst = frame.dstId,
            peer = peerId,
            detail = mapOf("hop_trace" to frame.hopTrace.map { it.toHex() }),
        )

    fun relayEnqueue(
        relayedFrame: LinkUpFrame,
        peerId: Bytes8?,
        extra: Map<String, Any?> = emptyMap(),
    ): LogV1Record =
        emit(
            LogV1Event.RELAY_ENQUEUE,
            msgId = relayedFrame.msgId,
            type = relayedFrame.type,
            hop = relayedFrame.hopCount,
            src = relayedFrame.srcId,
            dst = relayedFrame.dstId,
            peer = peerId,
            detail = mergeDetail(
                mapOf(
                    "hop_trace" to relayedFrame.hopTrace.map { it.toHex() },
                    "max_hops" to relayedFrame.maxHops,
                ),
                extra,
            ),
        )

    fun receiptRx(
        receiptFrame: LinkUpFrame,
        ackedMsgId: Bytes8,
        queuePruned: Boolean,
        peerId: Bytes8?,
        extra: Map<String, Any?> = emptyMap(),
    ): LogV1Record =
        emit(
            LogV1Event.RECEIPT_RX,
            msgId = receiptFrame.msgId,
            type = receiptFrame.type,
            hop = receiptFrame.hopCount,
            src = receiptFrame.srcId,
            dst = receiptFrame.dstId,
            peer = peerId,
            detail = mergeDetail(
                mapOf(
                    "acked_msg_id" to ackedMsgId.toHex(),
                    "ack_msg_id" to ackedMsgId.toHex(),
                    "queue_pruned" to queuePruned,
                    "hop_trace" to receiptFrame.hopTrace.map { it.toHex() },
                ),
                extra,
            ),
        )

    fun bcastVerify(frame: LinkUpFrame, ok: Boolean, keyId: Int, peerId: Bytes8?, reason: String? = null): LogV1Record {
        val d = LinkedHashMap<String, Any?>()
        d["ok"] = ok
        d["key_id"] = keyId
        if (reason != null) d["reason"] = reason
        return emit(
            LogV1Event.BCAST_VERIFY,
            msgId = frame.msgId,
            type = frame.type,
            hop = frame.hopCount,
            src = frame.srcId,
            dst = frame.dstId,
            peer = peerId,
            detail = d,
        )
    }

    /**
     * ORG-ANDROID (task `4971d189`): one `bcast_verify` event for an organizer **announcement**
     * whose `frame_hex` arrived over HTTPS. Reuses the existing event name and adds only detail
     * keys, so the LOG-v1 schema (`docs/spec/LOG-v1-relay-counters.md`) is unchanged: an
     * announcement is verified with the same Ed25519 + `org_keys.json` trust path as a broadcast,
     * and `ok = false` is the "unverifiable frame dropped" record with its stable `reason`.
     */
    fun announcementVerify(
        ok: Boolean,
        reason: String?,
        keyId: Int = 0,
        msgIdHex: String? = null,
    ): LogV1Record {
        val d = LinkedHashMap<String, Any?>()
        d["kind"] = "announcement"
        d["ok"] = ok
        d["key_id"] = keyId
        if (reason != null) d["reason"] = reason
        return emit(
            LogV1Event.BCAST_VERIFY,
            msgId = msgIdHex?.let { hex -> runCatching { Bytes8.fromHex(hex) }.getOrNull() },
            detail = d,
        )
    }

    fun hllEstimate(stage: String, est: Int): LogV1Record =
        emit(LogV1Event.HLL_ESTIMATE, detail = mapOf("stage" to stage, "est" to est))

    /** TE-0 addendum `relay_stats`: cumulative relay counters, written every 60 s while transport runs. */
    fun relayStats(detail: Map<String, Any?>): LogV1Record =
        emit(LogV1Event.RELAY_STATS, detail = detail)

    /** LOC-FAR `radar_plot`: [detail] from `Radar6.logDetail` (buckets + label + rssi_override only). */
    fun radarPlot(peerId: Bytes8, detail: Map<String, Any?>): LogV1Record =
        emit(LogV1Event.RADAR_PLOT, peer = peerId, detail = detail)

    /**
     * PAIR-ACK: a `FRIEND_ACK` (or `RECEIPT`) was queued. `had_identified_link == false` is the case that
     * failed in the field: nothing could connect to the initiator until it was discovered and its
     * `IDENTITY` read. `active_sessions`/`free_slots` separate that from a saturated 4-connection budget
     * and `background_scan` flags a throttled scan. Detail keys match iOS exactly.
     */
    fun pairingAckQueued(
        frame: LinkUpFrame,
        peerId: Bytes8,
        hasIdentifiedLink: Boolean,
        transportRunning: Boolean,
        backgroundScan: Boolean,
        activeSessions: Int,
        windowSec: Int,
    ): LogV1Record = emit(
        LogV1Event.PAIRING_ACK_QUEUED,
        msgId = frame.msgId,
        type = frame.type,
        hop = frame.hopCount,
        src = frame.srcId,
        dst = frame.dstId,
        peer = peerId,
        detail = linkedMapOf(
            "had_identified_link" to hasIdentifiedLink,
            "transport_running" to transportRunning,
            "background_scan" to backgroundScan,
            "active_sessions" to activeSessions,
            "free_slots" to (BleSpec.MAX_OUTBOUND_CONNECTIONS - activeSessions).coerceAtLeast(0),
            "window_s" to windowSec,
        ),
    )

    /**
     * PAIR-ACK: the pairing frame left the phone. `path` is `same-link` | `pull` | `identity-connect` (only
     * `identity-connect` is implementable on the v1 GATT profile); `ms_since_req` is queue -> last-chunk
     * write ack. An initiator that never gets the ACK leaves no `pairing_ack_tx_path` line: absence next to
     * a `pairing_ack_queued` line is itself the signal.
     */
    fun pairingAckTxPath(
        frame: LinkUpFrame,
        peerId: Bytes8,
        path: String,
        hadIdentifiedLink: Boolean,
        msSinceReq: Long,
    ): LogV1Record = emit(
        LogV1Event.PAIRING_ACK_TX_PATH,
        msgId = frame.msgId,
        type = frame.type,
        hop = frame.hopCount,
        src = frame.srcId,
        dst = frame.dstId,
        peer = peerId,
        detail = linkedMapOf(
            "path" to path,
            "had_identified_link" to hadIdentifiedLink,
            "ms_since_req" to msSinceReq,
        ),
    )

    /** Keeps all canonical keys in [base] intact while adding non-colliding keys from [extra]. */
    private fun mergeDetail(base: Map<String, Any?>, extra: Map<String, Any?>): Map<String, Any?> {
        if (extra.isEmpty()) return base
        val merged = LinkedHashMap<String, Any?>(base.size + extra.size)
        merged.putAll(base)
        for ((k, v) in extra) {
            if (!merged.containsKey(k)) {
                merged[k] = v
            }
        }
        return merged
    }

    private data class HeaderHints(
        val msgId: Bytes8? = null,
        val type: FrameType? = null,
        val hop: Int? = null,
        val src: Bytes8? = null,
        val dst: Bytes8? = null,
    )

    private fun extractHeaderHints(raw: ByteArray): HeaderHints {
        if (raw.size < 36) return HeaderHints()
        val type = FrameType.fromCode(raw[1])
        val hop = raw[3].toInt() and 0xFF
        val msgId = Bytes8(raw.copyOfRange(6, 14))
        val src = Bytes8(raw.copyOfRange(20, 28))
        val dst = Bytes8(raw.copyOfRange(28, 36))
        return HeaderHints(msgId = msgId, type = type, hop = hop, src = src, dst = dst)
    }
}

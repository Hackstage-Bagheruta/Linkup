package org.linkup.app.protocol

import org.json.JSONObject
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * NET-LOC protocol implementation (docs/spec/RADAR-3.md §NET, task 7bab3c55).
 *
 * Carries the RADAR-3 `LOC` (0x04) AEAD ciphertext through an internet blind mailbox.
 * Pure Kotlin + JCA/V13Crypto; reproduces core/netloc/traces/netloc_vectors.json byte-for-byte.
 */
object NetLocProtocol {
    const val VERSION = 1
    const val EPOCH_SEC = 900L
    const val EPOCH_GRACE_SEC = 120L
    const val HEADER_TTL_SEC = 60
    const val PUT_INTERVAL_SEC = 15L
    const val GET_INTERVAL_SEC = 15L
    const val REQ_POLL_INTERVAL_SEC = 60L
    const val REQ_WINDOW_SEC = 60L
    const val SERVER_TTL_SEC = 120L
    const val SKEW_SEC = 300L
    const val OWN_FIX_MAX_AGE_SEC = 10L
    const val NET_FIX_MAX_AGE_SEC = 60L

    const val NONCE_LEN = 12
    const val CIPHERTEXT_TAG_LEN = 32
    const val PLAINTEXT_LEN = 16
    const val PAYLOAD_LEN = 44

    const val FLAG_STOP = 0x01
    const val FLAG_REQ = 0x02
    const val FLAG_NOFIX = 0x04
    const val KNOWN_FLAGS_MASK = 0x07

    private val HKDF_INFO_PREFIX = "linkup-netloc-v1".toByteArray(Charsets.US_ASCII)
    private val MBOX_LABEL = "mbox".toByteArray(Charsets.US_ASCII)
    private val HEX_16_REGEX = Regex("^[0-9a-f]{16}$")
    private val B64U_REGEX = Regex("^[A-Za-z0-9_-]*$")
    private val MAILBOX_PATH_REGEX = Regex("^/loc/[0-9a-f]{32}$")

    private val b64uEncoder = Base64.getUrlEncoder().withoutPadding()
    private val b64uDecoder = Base64.getUrlDecoder()

    data class NetBody(
        val v: Int,
        val mid: String,
        val ts: Long,
        val n: String,
        val c: String,
    ) {
        fun toJsonObject(): JSONObject = JSONObject().apply {
            put("v", v)
            put("mid", mid)
            put("ts", ts)
            put("n", n)
            put("c", c)
        }
    }

    data class PutRequest(
        val path: String,
        val body: NetBody,
    )

    data class LocFields(
        val latE7: Int,
        val lonE7: Int,
        val accuracyDm: Int,
        val seq: Long,
        val flags: Int,
    )

    sealed class OpenResult {
        data class Ok(val value: LocFields) : OpenResult()
        data class Err(val error: String) : OpenResult()
    }

    data class OwnFix(
        val ageSec: Double,
        val accuracyM: Double,
    )

    data class PutDecision(
        val flags: Int,
        val coords: Boolean,
    )

    data class NetDecisionInput(
        val now: Long,
        val netEnabled: Boolean,
        val online: Boolean,
        val appForeground: Boolean,
        val friendHasKey: Boolean,
        val friendInBle: Boolean,
        val sharingEnabled: Boolean,
        val radarOpen: Boolean,
        val netReqUntil: Long?,
        val ownFix: OwnFix?,
        val lastPutAt: Long?,
        val lastGetAt: Long?,
    )

    data class NetDecisionOutput(
        val put: PutDecision?,
        val get: Boolean,
        val reason: String,
    )

    data class StopFriend(
        val idHex: String,
        val hasKey: Boolean,
        val lastCoordsPutAt: Long?,
    )

    data class NetFix(
        val lat: Double,
        val lon: Double,
        val accuracyM: Double,
        val createdAt: Long,
        val rxAt: Long,
    )

    data class ReceiverState(
        val netFix: NetFix? = null,
        val netReqUntil: Long? = null,
    )

    /** Directional 32-byte mailbox key for frames `src -> dst` (separate from AEAD K_send). */
    fun deriveMailboxKey(shared32: ByteArray, srcId: Bytes8, dstId: Bytes8): ByteArray {
        require(shared32.size == 32) { "X25519 shared secret must be 32 bytes" }
        val salt = V13Crypto.orderedIdPair(srcId, dstId)
        val info = V13Crypto.concat(HKDF_INFO_PREFIX, srcId.bytes, dstId.bytes)
        return V13Crypto.hkdfSha256(ikm = shared32, salt = salt, info = info, length = 32)
    }

    fun epochOf(unixSec: Long): Long = Math.floorDiv(unixSec, EPOCH_SEC)

    /** 32 lowercase hex chars = `HMAC-SHA256(mailboxKey, "mbox" || u32_be(epoch))[0..16]`. */
    fun mailboxId(mailboxKey32: ByteArray, epoch: Long): String {
        val msg = ByteBuffer.allocate(MBOX_LABEL.size + 4).order(ByteOrder.BIG_ENDIAN)
        msg.put(MBOX_LABEL)
        msg.putInt((epoch and 0xFFFFFFFFL).toInt())
        return V13Crypto.hmacSha256(mailboxKey32, msg.array()).copyOfRange(0, 16).toLowerHex()
    }

    fun readerEpochs(nowSec: Long): List<Long> {
        val e = epochOf(nowSec)
        return if (nowSec - e * EPOCH_SEC < EPOCH_GRACE_SEC) listOf(e, e - 1) else listOf(e)
    }

    fun isMailboxPath(path: String?): Boolean = path != null && MAILBOX_PATH_REGEX.matches(path)

    fun b64uEncode(bytes: ByteArray): String = b64uEncoder.encodeToString(bytes)

    fun b64uDecodeStrict(s: String?): ByteArray? {
        if (s == null || !B64U_REGEX.matches(s)) return null
        val decoded = runCatching { b64uDecoder.decode(s) }.getOrNull() ?: return null
        return if (b64uEncode(decoded) == s) decoded else null
    }

    fun validateBodyJson(obj: JSONObject?): String? {
        if (obj == null) return "body_type"
        val keys = obj.keys().asSequence().toList().sorted().joinToString(",")
        if (keys != "c,mid,n,ts,v") return "body_keys"
        val vRaw = obj.opt("v")
        if (vRaw !is Int || vRaw != VERSION) return "version"
        val midRaw = obj.opt("mid")
        if (midRaw !is String || !HEX_16_REGEX.matches(midRaw)) return "mid"
        val tsRaw = obj.opt("ts")
        if (tsRaw !is Number || tsRaw is Double || tsRaw is Float) return "ts"
        val ts = tsRaw.toLong()
        if (ts < 0L || ts > 0xFFFFFFFFL) return "ts"
        val nRaw = obj.opt("n") as? String
        val n = b64uDecodeStrict(nRaw)
        if (n == null || n.size != NONCE_LEN) return "nonce"
        val cRaw = obj.opt("c") as? String
        val c = b64uDecodeStrict(cRaw)
        if (c == null || c.size != CIPHERTEXT_TAG_LEN) return "ciphertext"
        return null
    }

    fun encodePlaintext(fields: LocFields): ByteArray {
        val buf = ByteBuffer.allocate(PLAINTEXT_LEN).order(ByteOrder.BIG_ENDIAN)
        buf.putInt(fields.latE7)
        buf.putInt(fields.lonE7)
        buf.putShort((fields.accuracyDm and 0xFFFF).toShort())
        buf.putInt((fields.seq and 0xFFFFFFFFL).toInt())
        buf.put((fields.flags and 0xFF).toByte())
        buf.put(0.toByte())
        return buf.array()
    }

    fun decodePlaintext(raw16: ByteArray): OpenResult {
        if (raw16.size != PLAINTEXT_LEN) return OpenResult.Err("plaintext_len")
        val buf = ByteBuffer.wrap(raw16).order(ByteOrder.BIG_ENDIAN)
        val latE7 = buf.int
        val lonE7 = buf.int
        val accuracyDm = buf.short.toInt() and 0xFFFF
        val seq = buf.int.toLong() and 0xFFFFFFFFL
        val flags = buf.get().toInt() and 0xFF
        // byte 15 reserved (ignored on decode, matching core/radar/radar.mjs)
        if ((flags and KNOWN_FLAGS_MASK.inv()) != 0) return OpenResult.Err("unknown_flag")
        if (seq == 0L) return OpenResult.Err("seq_range")
        val stop = (flags and FLAG_STOP) != 0
        val noFix = (flags and FLAG_NOFIX) != 0
        if (stop && flags != FLAG_STOP) return OpenResult.Err("stop_not_alone")
        if (stop || noFix) {
            if (latE7 != 0 || lonE7 != 0 || accuracyDm != 0) {
                return OpenResult.Err("coords_with_stop_or_nofix")
            }
            return OpenResult.Ok(LocFields(latE7, lonE7, accuracyDm, seq, flags))
        }
        if (latE7 < -900_000_000 || latE7 > 900_000_000) return OpenResult.Err("lat_range")
        if (lonE7 < -1_800_000_000 || lonE7 > 1_800_000_000) return OpenResult.Err("lon_range")
        if (accuracyDm == 0) return OpenResult.Err("accuracy_zero")
        return OpenResult.Ok(LocFields(latE7, lonE7, accuracyDm, seq, flags))
    }

    fun sealNet(
        locKey32: ByteArray,
        mailboxKey32: ByteArray,
        msgId: Bytes8,
        createdAtSec: Long,
        srcId: Bytes8,
        dstId: Bytes8,
        fields: LocFields,
        nonce12: ByteArray = V13Crypto.randomBytes(NONCE_LEN),
    ): PutRequest {
        require(locKey32.size == 32) { "LOC key must be 32 bytes" }
        require(nonce12.size == NONCE_LEN) { "Nonce must be 12 bytes" }
        val header = V13Crypto.buildHeaderBytes(
            type = FrameType.LOC,
            flags = 0,
            hopCount = 0,
            maxHops = 0,
            msgId = msgId,
            createdAt = createdAtSec,
            ttlSec = HEADER_TTL_SEC,
            srcId = srcId,
            dstId = dstId,
            payloadLen = PAYLOAD_LEN,
        )
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, SecretKeySpec(locKey32, "AES"), GCMParameterSpec(128, nonce12))
        cipher.updateAAD(header)
        val ctAndTag = cipher.doFinal(encodePlaintext(fields))
        val path = "/loc/${mailboxId(mailboxKey32, epochOf(createdAtSec))}"
        val body = NetBody(
            v = VERSION,
            mid = msgId.toHex(),
            ts = createdAtSec,
            n = b64uEncode(nonce12),
            c = b64uEncode(ctAndTag),
        )
        return PutRequest(path = path, body = body)
    }

    fun openNetBody(
        locKey32: ByteArray,
        bodyObj: JSONObject?,
        srcId: Bytes8,
        dstId: Bytes8,
        nowSec: Long,
    ): OpenResult {
        val shapeErr = validateBodyJson(bodyObj)
        if (shapeErr != null) return OpenResult.Err(shapeErr)
        val body = bodyObj!!
        val ts = body.getLong("ts")
        if (ts < nowSec - HEADER_TTL_SEC - SKEW_SEC || ts > nowSec + SKEW_SEC) {
            return OpenResult.Err("stale")
        }
        val msgId = Bytes8.fromHex(body.getString("mid"))
        val nonce = b64uDecodeStrict(body.getString("n")) ?: return OpenResult.Err("nonce")
        val ctAndTag = b64uDecodeStrict(body.getString("c")) ?: return OpenResult.Err("ciphertext")
        val header = V13Crypto.buildHeaderBytes(
            type = FrameType.LOC,
            flags = 0,
            hopCount = 0,
            maxHops = 0,
            msgId = msgId,
            createdAt = ts,
            ttlSec = HEADER_TTL_SEC,
            srcId = srcId,
            dstId = dstId,
            payloadLen = PAYLOAD_LEN,
        )
        val plaintext = try {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(locKey32, "AES"), GCMParameterSpec(128, nonce))
            cipher.updateAAD(header)
            cipher.doFinal(ctAndTag)
        } catch (_: Exception) {
            return OpenResult.Err("aead")
        }
        return decodePlaintext(plaintext)
    }

    fun netDecision(s: NetDecisionInput): NetDecisionOutput {
        fun none(reason: String) = NetDecisionOutput(put = null, get = false, reason = reason)
        if (!s.netEnabled) return none("net_disabled")
        if (!s.online) return none("offline")
        if (!s.appForeground) return none("background")
        if (!s.friendHasKey) return none("no_key")
        if (s.friendInBle) return none("ble_in_range")

        val requested = s.netReqUntil != null && s.now < s.netReqUntil
        val fixOk = s.ownFix != null &&
            s.ownFix.ageSec >= 0.0 &&
            s.ownFix.ageSec <= OWN_FIX_MAX_AGE_SEC.toDouble() &&
            s.ownFix.accuracyM.isFinite() &&
            s.ownFix.accuracyM > 0.0
        val putDue = s.lastPutAt == null || s.now - s.lastPutAt >= PUT_INTERVAL_SEC
        var put: PutDecision? = null
        if (putDue && (s.radarOpen || requested)) {
            val reqFlag = if (s.radarOpen) FLAG_REQ else 0
            if (s.sharingEnabled && fixOk) {
                put = PutDecision(flags = reqFlag, coords = true)
            } else if (s.radarOpen) {
                put = PutDecision(flags = reqFlag or FLAG_NOFIX, coords = false)
            }
        }
        val get = if (s.radarOpen) {
            s.lastGetAt == null || s.now - s.lastGetAt >= GET_INTERVAL_SEC
        } else if (s.sharingEnabled) {
            s.lastGetAt == null || s.now - s.lastGetAt >= REQ_POLL_INTERVAL_SEC
        } else {
            false
        }
        val reason = if (put != null || get) {
            "ok"
        } else if (s.radarOpen || requested || s.sharingEnabled) {
            "not_due"
        } else {
            "idle"
        }
        return NetDecisionOutput(put = put, get = get, reason = reason)
    }

    fun netStopTargets(nowSec: Long, friends: List<StopFriend>): List<String> =
        friends
            .filter { it.hasKey && it.lastCoordsPutAt != null && nowSec - it.lastCoordsPutAt <= SERVER_TTL_SEC }
            .map { it.idHex }

    fun applyNet(
        prev: ReceiverState?,
        p: LocFields,
        createdAtSec: Long,
        nowSec: Long,
    ): ReceiverState {
        if (p.flags == FLAG_STOP) return ReceiverState(netFix = null, netReqUntil = null)
        var netFix = prev?.netFix
        var netReqUntil = prev?.netReqUntil
        if ((p.flags and FLAG_REQ) != 0) {
            netReqUntil = nowSec + REQ_WINDOW_SEC
        }
        if ((p.flags and FLAG_NOFIX) == 0) {
            netFix = NetFix(
                lat = p.latE7 / 1e7,
                lon = p.lonE7 / 1e7,
                accuracyM = p.accuracyDm / 10.0,
                createdAt = createdAtSec,
                rxAt = nowSec,
            )
        }
        return ReceiverState(netFix = netFix, netReqUntil = netReqUntil)
    }

    fun isNetFixFresh(fix: NetFix?, nowSec: Long): Boolean {
        if (fix == null) return false
        return (nowSec - fix.createdAt <= NET_FIX_MAX_AGE_SEC) && (nowSec - fix.rxAt <= NET_FIX_MAX_AGE_SEC)
    }
}

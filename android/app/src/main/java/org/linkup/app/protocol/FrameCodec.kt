package org.linkup.app.protocol

import java.nio.ByteBuffer
import java.nio.ByteOrder

enum class FrameType(val code: Byte) {
    MSG(BleSpec.TYPE_MSG),
    RECEIPT(BleSpec.TYPE_RECEIPT),
    BCAST(BleSpec.TYPE_BCAST),
    LOC(BleSpec.TYPE_LOC),
    FRIEND_REQ(BleSpec.TYPE_FRIEND_REQ),
    FRIEND_ACK(BleSpec.TYPE_FRIEND_ACK),
    FRIEND_CONFIRM(BleSpec.TYPE_FRIEND_CONFIRM);

    val hasSignature: Boolean
        get() = this == BCAST || this == FRIEND_REQ || this == FRIEND_ACK || this == FRIEND_CONFIRM

    val isDirectOnly: Boolean
        get() = this == LOC || this == FRIEND_REQ || this == FRIEND_ACK || this == FRIEND_CONFIRM

    companion object {
        fun fromCode(code: Byte): FrameType? = entries.firstOrNull { it.code == code }
    }
}

enum class BcastKind(val code: Byte) {
    ALERT(BleSpec.BCAST_KIND_ALERT),
    STAGE_UPDATE(BleSpec.BCAST_KIND_STAGE_UPDATE),
    REPORT(BleSpec.BCAST_KIND_REPORT),
    VOTE(BleSpec.BCAST_KIND_VOTE),
    RESOLVE(BleSpec.BCAST_KIND_RESOLVE),
    HEATMAP(BleSpec.BCAST_KIND_HEATMAP);

    val isReportFamily: Boolean
        get() = this == REPORT || this == VOTE || this == RESOLVE

    companion object {
        fun fromCode(code: Byte): BcastKind? = entries.firstOrNull { it.code == code }
    }
}

enum class DropReason(val wireName: String) {
    OVERSIZED("oversized"),
    VERSION("version"),
    TYPE("type"),
    MAX_HOPS("max_hops"),
    HOP_COUNT("hop_count"),
    TTL("ttl"),
    SOURCE("source"),
    DESTINATION("destination"),
    LENGTH_MISMATCH("length_mismatch"),
    PAYLOAD_LEN("payload_len"),
    BROADCAST_KIND("broadcast_kind"),
    EXPIRED("expired"),
    CLOCK_SKEW("clock_skew"),
    DUPLICATE("duplicate"),
    UNKNOWN_KEY("unknown_key"),
    ORGANIZER_SOURCE("organizer_source"),
    BAD_SIGNATURE("bad_signature"),
    INVALID_UTF8("invalid_utf8"),
    // SPEC v1.3 (LOW-1 / LOW-2)
    BAD_AEAD("bad_aead"),
    /**
     * RADAR-3 v1.3.1 §6: the LOC plaintext decrypted fine but carries an unknown flag bit (3-7).
     * Named exactly like the uplink path (`NetLocProtocol` `OpenResult.Err("unknown_flag")`) and the
     * core (`radar.mjs` `validatePlaintextFields`), so one cause does not answer to two names
     * depending on which transport saw it.
     */
    UNKNOWN_FLAG("unknown_flag"),
    REPLAY_SEQ("replay_seq"),
    BAD_QR_PROOF("bad_qr_proof"),
    EXPIRED_TOKEN("expired_token"),
    USED_TOKEN("used_token"),
    PROMPT_BUSY("prompt_busy"),
    KEY_MISMATCH("key_mismatch"),
    BAD_ACK_PROOF("bad_ack_proof"),
    UNKNOWN_REQ("unknown_req"),
    BAD_CONFIRM_PROOF("bad_confirm_proof"),
}

data class LinkUpFrame(
    val version: Byte = BleSpec.VERSION,
    val type: FrameType,
    val flags: Byte = 0,
    val hopCount: Int = 0,
    val maxHops: Int = BleSpec.DEFAULT_MAX_HOPS,
    val reserved: Byte = 0,
    val msgId: Bytes8,
    val createdAt: Long,
    val ttlSec: Int,
    val srcId: Bytes8,
    val dstId: Bytes8,
    val hopTrace: List<Bytes8> = emptyList(),
    val payload: ByteArray,
    val signature: ByteArray? = null,
) {
    val expiresAt: Long get() = createdAt + ttlSec.toLong()

    val needsReceipt: Boolean
        get() = type == FrameType.MSG && ((flags.toInt() and BleSpec.FLAG_NEEDS_RECEIPT.toInt()) != 0)

    val bcastKeyId: Int?
        get() = if (type == FrameType.BCAST && payload.size >= 2) payload[0].toInt() and 0xFF else null

    val bcastKind: BcastKind?
        get() = if (type == FrameType.BCAST && payload.size >= 2) BcastKind.fromCode(payload[1]) else null

    val bcastBodyText: String?
        get() = if (type == FrameType.BCAST && payload.size >= 3) {
            String(payload, 2, payload.size - 2, Charsets.UTF_8)
        } else null

    val msgText: String?
        get() = if (type == FrameType.MSG) String(payload, Charsets.UTF_8) else null

    val receiptAckMsgId: Bytes8?
        get() = if (type == FrameType.RECEIPT && payload.size == BleSpec.ID_SIZE) Bytes8(payload) else null

    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is LinkUpFrame) return false
        return version == other.version &&
            type == other.type &&
            flags == other.flags &&
            hopCount == other.hopCount &&
            maxHops == other.maxHops &&
            reserved == other.reserved &&
            msgId == other.msgId &&
            createdAt == other.createdAt &&
            ttlSec == other.ttlSec &&
            srcId == other.srcId &&
            dstId == other.dstId &&
            hopTrace == other.hopTrace &&
            payload.contentEquals(other.payload) &&
            (signature == null && other.signature == null ||
                signature != null && other.signature != null && signature.contentEquals(other.signature))
    }

    override fun hashCode(): Int {
        var r = version.toInt()
        r = 31 * r + type.hashCode()
        r = 31 * r + flags.toInt()
        r = 31 * r + hopCount
        r = 31 * r + maxHops
        r = 31 * r + reserved.toInt()
        r = 31 * r + msgId.hashCode()
        r = 31 * r + createdAt.hashCode()
        r = 31 * r + ttlSec
        r = 31 * r + srcId.hashCode()
        r = 31 * r + dstId.hashCode()
        r = 31 * r + hopTrace.hashCode()
        r = 31 * r + payload.contentHashCode()
        r = 31 * r + (signature?.contentHashCode() ?: 0)
        return r
    }
}

sealed class FrameDecodeResult {
    data class Ok(val frame: LinkUpFrame) : FrameDecodeResult()
    data class Drop(val reason: DropReason) : FrameDecodeResult()
}

/**
 * §5 Big-endian frame encoder, validator, Hop Trace helper, and §7.1 signed-bytes extractor.
 */
object FrameCodec {
    fun encode(frame: LinkUpFrame): ByteArray {
        require(frame.hopTrace.size == frame.hopCount) {
            "hopTrace size (${frame.hopTrace.size}) != hopCount (${frame.hopCount})"
        }
        val sigBytes = if (frame.type.hasSignature) {
            requireNotNull(frame.signature) { "${frame.type} frame requires 64-byte signature" }
                .also { require(it.size == BleSpec.SIGNATURE_SIZE) { "Signature must be 64 bytes" } }
        } else {
            require(frame.signature == null) { "${frame.type} frames must not carry signatures" }
            ByteArray(0)
        }

        val totalSize = BleSpec.HEADER_SIZE +
            (BleSpec.ID_SIZE * frame.hopCount) +
            frame.payload.size +
            sigBytes.size
        require(totalSize <= BleSpec.MAX_FRAME_SIZE) {
            "Encoded frame $totalSize B exceeds ${BleSpec.MAX_FRAME_SIZE} B max"
        }

        val buf = ByteBuffer.allocate(totalSize).order(ByteOrder.BIG_ENDIAN)
        buf.put(frame.version)
        buf.put(frame.type.code)
        // Preserve flags and reserved verbatim so relayed frames never break §7.1 signatures;
        // originator builders enforce 0 on unused bits per §5.1.
        buf.put(frame.flags)
        buf.put(frame.hopCount.toByte())
        buf.put(frame.maxHops.toByte())
        buf.put(frame.reserved)
        buf.put(frame.msgId.bytes)
        buf.putInt((frame.createdAt and 0xFFFFFFFFL).toInt())
        buf.putShort((frame.ttlSec and 0xFFFF).toShort())
        buf.put(frame.srcId.bytes)
        buf.put(frame.dstId.bytes)
        buf.putShort((frame.payload.size and 0xFFFF).toShort())
        for (relayId in frame.hopTrace) {
            buf.put(relayId.bytes)
        }
        buf.put(frame.payload)
        if (sigBytes.isNotEmpty()) {
            buf.put(sigBytes)
        }
        return buf.array()
    }

    /**
     * Strict §5 wire validator + decoder.
     */
    fun decode(raw: ByteArray): FrameDecodeResult {
        if (raw.size > BleSpec.MAX_FRAME_SIZE) {
            return FrameDecodeResult.Drop(DropReason.OVERSIZED)
        }
        if (raw.size < BleSpec.HEADER_SIZE) {
            return FrameDecodeResult.Drop(DropReason.LENGTH_MISMATCH)
        }

        val buf = ByteBuffer.wrap(raw).order(ByteOrder.BIG_ENDIAN)
        val version = buf.get()
        if (version != BleSpec.VERSION) {
            return FrameDecodeResult.Drop(DropReason.VERSION)
        }

        val typeCode = buf.get()
        val type = FrameType.fromCode(typeCode)
            ?: return FrameDecodeResult.Drop(DropReason.TYPE)

        val flags = buf.get()
        val hopCount = buf.get().toInt() and 0xFF
        val maxHops = buf.get().toInt() and 0xFF
        val reserved = buf.get()

        if (type.isDirectOnly && maxHops != 0) {
            return FrameDecodeResult.Drop(DropReason.MAX_HOPS)
        }
        if (maxHops > BleSpec.MAX_HOPS_LIMIT) {
            return FrameDecodeResult.Drop(DropReason.MAX_HOPS)
        }
        if (hopCount > maxHops) {
            return FrameDecodeResult.Drop(DropReason.HOP_COUNT)
        }

        val msgIdBytes = ByteArray(BleSpec.ID_SIZE).also { buf.get(it) }
        val msgId = Bytes8(msgIdBytes)

        val createdAt = buf.int.toLong() and 0xFFFFFFFFL
        val ttlSec = buf.short.toInt() and 0xFFFF
        val maxAllowedTtl = when (type) {
            FrameType.LOC -> BleSpec.LOC_TTL_MAX_SEC
            FrameType.FRIEND_REQ -> BleSpec.FRIEND_REQ_TTL_MAX_SEC
            FrameType.FRIEND_ACK -> BleSpec.FRIEND_ACK_TTL_MAX_SEC
            FrameType.FRIEND_CONFIRM -> BleSpec.FRIEND_CONFIRM_TTL_MAX_SEC
            else -> BleSpec.MAX_TTL_SEC
        }
        if (ttlSec !in BleSpec.MIN_TTL_SEC..maxAllowedTtl) {
            return FrameDecodeResult.Drop(DropReason.TTL)
        }

        val srcBytes = ByteArray(BleSpec.ID_SIZE).also { buf.get(it) }
        val srcId = Bytes8(srcBytes)
        if (!srcId.isValidUserId()) {
            return FrameDecodeResult.Drop(DropReason.SOURCE)
        }

        val dstBytes = ByteArray(BleSpec.ID_SIZE).also { buf.get(it) }
        val dstId = Bytes8(dstBytes)
        if (dstId.isZero()) {
            return FrameDecodeResult.Drop(DropReason.DESTINATION)
        }
        val isBroadcastDst = dstId.isBroadcast()
        if ((type == FrameType.BCAST) != isBroadcastDst) {
            return FrameDecodeResult.Drop(DropReason.DESTINATION)
        }

        val payloadLen = buf.short.toInt() and 0xFFFF
        val sigLen = if (type.hasSignature) BleSpec.SIGNATURE_SIZE else 0
        val expectedLen = BleSpec.HEADER_SIZE + (BleSpec.ID_SIZE * hopCount) + payloadLen + sigLen
        if (raw.size != expectedLen) {
            return FrameDecodeResult.Drop(DropReason.LENGTH_MISMATCH)
        }

        val trace = ArrayList<Bytes8>(hopCount)
        for (i in 0 until hopCount) {
            val relayBytes = ByteArray(BleSpec.ID_SIZE).also { buf.get(it) }
            trace.add(Bytes8(relayBytes))
        }

        val payload = ByteArray(payloadLen).also { buf.get(it) }
        val sig = if (sigLen > 0) ByteArray(sigLen).also { buf.get(it) } else null

        // §5.3 Payload bounds, UTF-8 validity & kind checks
        when (type) {
            FrameType.MSG -> {
                if (payloadLen !in BleSpec.MSG_PAYLOAD_MIN..BleSpec.MSG_PAYLOAD_MAX) {
                    return FrameDecodeResult.Drop(DropReason.PAYLOAD_LEN)
                }
                if (IdentityCodec.decodeStrictUtf8(payload, 0, payloadLen) == null) {
                    return FrameDecodeResult.Drop(DropReason.INVALID_UTF8)
                }
            }
            FrameType.RECEIPT -> {
                if (payloadLen != BleSpec.RECEIPT_PAYLOAD_LEN) {
                    return FrameDecodeResult.Drop(DropReason.PAYLOAD_LEN)
                }
            }
            FrameType.BCAST -> {
                if (payloadLen !in BleSpec.BCAST_PAYLOAD_MIN..BleSpec.BCAST_PAYLOAD_MAX) {
                    return FrameDecodeResult.Drop(DropReason.PAYLOAD_LEN)
                }
                val keyId = payload[0].toInt() and 0xFF
                val kind = BcastKind.fromCode(payload[1])
                    ?: return FrameDecodeResult.Drop(DropReason.BROADCAST_KIND)
                val bodyLen = payloadLen - 2
                when (kind) {
                    BcastKind.ALERT -> {
                        if (keyId == ReportConstants.SELF_SIGNED_KEY_ID) {
                            return FrameDecodeResult.Drop(DropReason.UNKNOWN_KEY)
                        }
                        if (bodyLen !in BleSpec.BCAST_ALERT_BODY_MIN..BleSpec.BCAST_ALERT_BODY_MAX) {
                            return FrameDecodeResult.Drop(DropReason.PAYLOAD_LEN)
                        }
                        if (IdentityCodec.decodeStrictUtf8(payload, 2, bodyLen) == null) {
                            return FrameDecodeResult.Drop(DropReason.INVALID_UTF8)
                        }
                    }
                    BcastKind.STAGE_UPDATE -> {
                        if (keyId == ReportConstants.SELF_SIGNED_KEY_ID) {
                            return FrameDecodeResult.Drop(DropReason.UNKNOWN_KEY)
                        }
                        if (bodyLen !in BleSpec.BCAST_STAGE_JSON_MIN..BleSpec.BCAST_STAGE_JSON_MAX) {
                            return FrameDecodeResult.Drop(DropReason.PAYLOAD_LEN)
                        }
                        if (IdentityCodec.decodeStrictUtf8(payload, 2, bodyLen) == null) {
                            return FrameDecodeResult.Drop(DropReason.INVALID_UTF8)
                        }
                    }
                    BcastKind.REPORT -> {
                        if (keyId != ReportConstants.SELF_SIGNED_KEY_ID) {
                            return FrameDecodeResult.Drop(DropReason.BROADCAST_KIND)
                        }
                        if (payloadLen != ReportConstants.REPORT_PAYLOAD_LEN ||
                            payload[2] != ReportConstants.PAYLOAD_VERSION
                        ) {
                            return FrameDecodeResult.Drop(DropReason.PAYLOAD_LEN)
                        }
                        val cat = ReportCategory.fromCode(payload[3].toInt() and 0xFF)
                            ?: return FrameDecodeResult.Drop(DropReason.PAYLOAD_LEN)
                        val pBuf = ByteBuffer.wrap(payload).order(ByteOrder.BIG_ENDIAN)
                        if (!ReportProtocol.inBounds(pBuf.getInt(4), pBuf.getInt(8))) {
                            return FrameDecodeResult.Drop(DropReason.PAYLOAD_LEN)
                        }
                        if (ttlSec != cat.ttlSec) {
                            return FrameDecodeResult.Drop(DropReason.TTL)
                        }
                    }
                    BcastKind.VOTE -> {
                        if (keyId != ReportConstants.SELF_SIGNED_KEY_ID) {
                            return FrameDecodeResult.Drop(DropReason.BROADCAST_KIND)
                        }
                        if (payloadLen != ReportConstants.VOTE_PAYLOAD_LEN ||
                            payload[2] != ReportConstants.PAYLOAD_VERSION
                        ) {
                            return FrameDecodeResult.Drop(DropReason.PAYLOAD_LEN)
                        }
                        val voteVal = payload[3].toInt() and 0xFF
                        if (voteVal > 1) {
                            return FrameDecodeResult.Drop(DropReason.PAYLOAD_LEN)
                        }
                        if (ttlSec !in BleSpec.MIN_TTL_SEC..ReportConstants.MAX_VOTE_TTL_SEC) {
                            return FrameDecodeResult.Drop(DropReason.TTL)
                        }
                    }
                    BcastKind.RESOLVE -> {
                        if (keyId == ReportConstants.SELF_SIGNED_KEY_ID) {
                            return FrameDecodeResult.Drop(DropReason.UNKNOWN_KEY)
                        }
                        if (payloadLen != ReportConstants.RESOLVE_PAYLOAD_LEN ||
                            payload[2] != ReportConstants.PAYLOAD_VERSION
                        ) {
                            return FrameDecodeResult.Drop(DropReason.PAYLOAD_LEN)
                        }
                    }
                    BcastKind.HEATMAP -> {
                        if (keyId !in 1..8) return FrameDecodeResult.Drop(DropReason.BROADCAST_KIND)
                        if (ttlSec > 300) return FrameDecodeResult.Drop(DropReason.TTL)
                        if (HeatmapProtocol.decodePayload(payload, createdAt) == null) {
                            return FrameDecodeResult.Drop(DropReason.PAYLOAD_LEN)
                        }
                    }
                }
            }
            FrameType.LOC -> {
                if (payloadLen != BleSpec.LOC_PAYLOAD_LEN) {
                    return FrameDecodeResult.Drop(DropReason.PAYLOAD_LEN)
                }
            }
            FrameType.FRIEND_REQ -> {
                if (payloadLen !in BleSpec.FRIEND_REQ_PAYLOAD_MIN..BleSpec.FRIEND_REQ_PAYLOAD_MAX) {
                    return FrameDecodeResult.Drop(DropReason.PAYLOAD_LEN)
                }
                val nameLen = payload[80].toInt() and 0xFF
                if (nameLen !in IdentityCodec.MIN_NAME_BYTES..IdentityCodec.MAX_NAME_BYTES ||
                    payloadLen != 81 + nameLen
                ) {
                    return FrameDecodeResult.Drop(DropReason.PAYLOAD_LEN)
                }
                if (IdentityCodec.decodeStrictUtf8(payload, 81, nameLen) == null) {
                    return FrameDecodeResult.Drop(DropReason.INVALID_UTF8)
                }
            }
            FrameType.FRIEND_ACK -> {
                if (payloadLen != BleSpec.FRIEND_ACK_PAYLOAD_LEN) {
                    return FrameDecodeResult.Drop(DropReason.PAYLOAD_LEN)
                }
            }
            FrameType.FRIEND_CONFIRM -> {
                if (payloadLen != BleSpec.FRIEND_CONFIRM_PAYLOAD_LEN) {
                    return FrameDecodeResult.Drop(DropReason.PAYLOAD_LEN)
                }
            }
        }

        return FrameDecodeResult.Ok(
            LinkUpFrame(
                version = version,
                type = type,
                flags = flags,
                hopCount = hopCount,
                maxHops = maxHops,
                reserved = reserved,
                msgId = msgId,
                createdAt = createdAt,
                ttlSec = ttlSec,
                srcId = srcId,
                dstId = dstId,
                hopTrace = trace,
                payload = payload,
                signature = sig,
            )
        )
    }

    /**
     * §7.1 Signed bytes = 38-byte header with hop_count (offset 3) set to 0x00, followed by payload.
     * Hop Trace and signature are excluded so relays do not invalidate BCAST signatures.
     */
    fun signedBytes(frame: LinkUpFrame): ByteArray {
        val buf = ByteBuffer.allocate(BleSpec.HEADER_SIZE + frame.payload.size)
            .order(ByteOrder.BIG_ENDIAN)
        buf.put(frame.version)
        buf.put(frame.type.code)
        buf.put(frame.flags)
        buf.put(0x00.toByte()) // hop_count forced to 0
        buf.put(frame.maxHops.toByte())
        buf.put(frame.reserved)
        buf.put(frame.msgId.bytes)
        buf.putInt((frame.createdAt and 0xFFFFFFFFL).toInt())
        buf.putShort((frame.ttlSec and 0xFFFF).toShort())
        buf.put(frame.srcId.bytes)
        buf.put(frame.dstId.bytes)
        buf.putShort((frame.payload.size and 0xFFFF).toShort())
        buf.put(frame.payload)
        return buf.array()
    }

    /**
     * §6.1 Step 7: appends relayId to Hop Trace and increments hop_count without modifying
     * flags, reserved, payload, or BCAST signature.
     */
    fun withRelayHop(frame: LinkUpFrame, relayId: Bytes8): LinkUpFrame {
        require(frame.hopCount < frame.maxHops) {
            "Cannot relay: hopCount=${frame.hopCount} >= maxHops=${frame.maxHops}"
        }
        require(relayId.isValidUserId()) { "Invalid relay user_id: $relayId" }
        return frame.copy(
            hopCount = frame.hopCount + 1,
            hopTrace = frame.hopTrace + relayId,
        )
    }

    /**
     * §6.3 Hop Trace display: "src → trace[0] → trace[1] → me"
     * Resolves IDs via [resolveName], falling back to first 4 bytes in lowercase hex.
     */
    fun formatHopTrace(
        frame: LinkUpFrame,
        ownUserId: Bytes8,
        resolveName: (Bytes8) -> String?,
    ): String {
        val parts = ArrayList<String>(frame.hopTrace.size + 2)
        parts.add(resolveName(frame.srcId) ?: frame.srcId.shortHex())
        for (relayId in frame.hopTrace) {
            parts.add(resolveName(relayId) ?: relayId.shortHex())
        }
        parts.add(if (frame.dstId == ownUserId || frame.dstId == BleSpec.BROADCAST_ID) "me" else (resolveName(frame.dstId) ?: frame.dstId.shortHex()))
        return parts.joinToString(" \u2192 ")
    }
}

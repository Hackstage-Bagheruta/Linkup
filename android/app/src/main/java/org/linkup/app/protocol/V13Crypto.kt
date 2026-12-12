package org.linkup.app.protocol

import org.bouncycastle.crypto.digests.SHA256Digest
import org.bouncycastle.crypto.generators.HKDFBytesGenerator
import org.bouncycastle.crypto.params.HKDFParameters
import org.bouncycastle.math.ec.rfc7748.X25519
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.MessageDigest
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec
import kotlin.math.asin
import kotlin.math.atan2
import kotlin.math.cos
import kotlin.math.sin
import kotlin.math.sqrt

/**
 * SPEC v1.3 cryptographic primitives for LOW-2 mutual pairing (§7.4) and LOW-1 LOC AEAD (§7.3).
 *
 * Uses BouncyCastle RFC 7748 X25519 + RFC 5869 HKDF-SHA256 + RFC 8032 Ed25519 + JCA AES-256-GCM
 * / HMAC-SHA256 so every wire byte matches iOS CryptoKit and fixtures/ble-v1.3.json identically.
 */
object V13Crypto {
    private val rng = SecureRandom()

    private val DOMAIN_FREQ = "linkup-freq-v1".toByteArray(Charsets.US_ASCII)
    private val DOMAIN_FACK = "linkup-fack-v1".toByteArray(Charsets.US_ASCII)
    private val DOMAIN_FCONF = "linkup-fconf-v1".toByteArray(Charsets.US_ASCII)
    private val DOMAIN_SAS = "linkup-sas-v1".toByteArray(Charsets.US_ASCII)
    private val DOMAIN_LOC = "linkup-loc-v1".toByteArray(Charsets.US_ASCII)

    fun randomBytes(len: Int, random: SecureRandom = rng): ByteArray =
        ByteArray(len).also { random.nextBytes(it) }

    fun generateEd25519Seed(random: SecureRandom = rng): ByteArray = randomBytes(32, random)

    fun generateX25519PrivateKey(random: SecureRandom = rng): ByteArray =
        ByteArray(X25519.SCALAR_SIZE).also { X25519.generatePrivateKey(random, it) }

    fun x25519PublicFromPrivate(privateKey32: ByteArray): ByteArray {
        require(privateKey32.size == 32) { "X25519 private key must be 32 bytes" }
        val pub = ByteArray(X25519.POINT_SIZE)
        X25519.generatePublicKey(privateKey32, 0, pub, 0)
        return pub
    }

    /** RFC 7748 X25519 DH shared secret; returns null if low-order/all-zero output. */
    fun x25519SharedSecret(myPrivate32: ByteArray, peerPublic32: ByteArray): ByteArray? {
        if (myPrivate32.size != 32 || peerPublic32.size != 32) return null
        val shared = ByteArray(32)
        return try {
            X25519.scalarMult(myPrivate32, 0, peerPublic32, 0, shared, 0)
            if (shared.all { it == 0.toByte() }) null else shared
        } catch (_: RuntimeException) {
            null
        }
    }

    fun sha256(data: ByteArray): ByteArray = MessageDigest.getInstance("SHA-256").digest(data)

    /** §7.4: 8 lowercase hex chars = first 4 bytes of SHA-256(ik). */
    fun identityFingerprint8(ed25519Pub32: ByteArray): String {
        require(ed25519Pub32.size == 32) { "Ed25519 ik must be 32 bytes" }
        return sha256(ed25519Pub32).copyOfRange(0, 4).toLowerHex()
    }

    /** Lexicographically ordered concatenation `min_lex(a, b) || max_lex(a, b)` (16 bytes). */
    fun orderedIdPair(a: Bytes8, b: Bytes8): ByteArray {
        val ab = a.bytes
        val bb = b.bytes
        val cmp = compareUnsignedBytes(ab, bb)
        return if (cmp <= 0) concat(ab, bb) else concat(bb, ab)
    }

    fun hmacSha256(key: ByteArray, message: ByteArray): ByteArray {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(key, "HmacSHA256"))
        return mac.doFinal(message)
    }

    fun hkdfSha256(ikm: ByteArray, salt: ByteArray, info: ByteArray, length: Int): ByteArray {
        val hkdf = HKDFBytesGenerator(SHA256Digest())
        hkdf.init(HKDFParameters(ikm, salt, info))
        val out = ByteArray(length)
        hkdf.generateBytes(out, 0, length)
        return out
    }

    fun constantTimeEquals(a: ByteArray, b: ByteArray): Boolean = MessageDigest.isEqual(a, b)

    /** §7.4: 6-digit zero-padded Short Authentication String (SAS) bound to t, A/B keys, IDs, nonce_B. */
    fun computeSasCode(
        qrToken16: ByteArray,
        aUserId: Bytes8,
        bUserId: Bytes8,
        aIk32: ByteArray,
        bIk32: ByteArray,
        aXpk32: ByteArray,
        bXpk32: ByteArray,
        nonceB16: ByteArray,
    ): String {
        require(qrToken16.size == BleSpec.QR_TOKEN_SIZE)
        require(aIk32.size == 32 && bIk32.size == 32 && aXpk32.size == 32 && bXpk32.size == 32)
        require(nonceB16.size == 16)
        val ikm = concat(qrToken16, aIk32, bIk32, aXpk32, bXpk32, nonceB16)
        val salt = orderedIdPair(aUserId, bUserId)
        val sasBytes = hkdfSha256(ikm = ikm, salt = salt, info = DOMAIN_SAS, length = 4)
        val u32 = ByteBuffer.wrap(sasBytes).order(ByteOrder.BIG_ENDIAN).int.toLong() and 0xFFFFFFFFL
        return "%06d".format(u32 % 1_000_000L)
    }

    /** §7.4: `HMAC-SHA256(t, "linkup-freq-v1" || A.user_id || A.ik || A.xpk || req_msg_id)[0..16]`. */
    fun computeQrProof(
        qrToken16: ByteArray,
        aUserId: Bytes8,
        aIk32: ByteArray,
        aXpk32: ByteArray,
        reqMsgId: Bytes8,
    ): ByteArray = hmacSha256(
        qrToken16,
        concat(DOMAIN_FREQ, aUserId.bytes, aIk32, aXpk32, reqMsgId.bytes),
    ).copyOfRange(0, 16)

    /** §7.4: `HMAC-SHA256(t, "linkup-fack-v1" || B.user_id || A.user_id || req_msg_id || nonce_B || ack_msg_id)[0..16]`. */
    fun computeAckProof(
        qrToken16: ByteArray,
        bUserId: Bytes8,
        aUserId: Bytes8,
        reqMsgId: Bytes8,
        nonceB16: ByteArray,
        ackMsgId: Bytes8,
    ): ByteArray = hmacSha256(
        qrToken16,
        concat(DOMAIN_FACK, bUserId.bytes, aUserId.bytes, reqMsgId.bytes, nonceB16, ackMsgId.bytes),
    ).copyOfRange(0, 16)

    /** §7.4: `HMAC-SHA256(t, "linkup-fconf-v1" || A.user_id || B.user_id || req_msg_id || nonce_B || confirm_msg_id)[0..16]`. */
    fun computeConfirmProof(
        qrToken16: ByteArray,
        aUserId: Bytes8,
        bUserId: Bytes8,
        reqMsgId: Bytes8,
        nonceB16: ByteArray,
        confirmMsgId: Bytes8,
    ): ByteArray = hmacSha256(
        qrToken16,
        concat(DOMAIN_FCONF, aUserId.bytes, bUserId.bytes, reqMsgId.bytes, nonceB16, confirmMsgId.bytes),
    ).copyOfRange(0, 16)

    // --- §7.3 LOC (0x04) directional AEAD ---

    data class LocDerivedKey(
        val key32: ByteArray,
        val keyFingerprint: Bytes8,
    )

    data class LocPlaintext(
        val latE7: Int,
        val lonE7: Int,
        val accuracyDm: Int,
        val seq: Long,
        val locFlags: Int,
        val reserved: Int = 0,
    ) {
        val isStopRevoke: Boolean get() = (locFlags and 0x01) != 0
        /** RADAR-3 v1.3.1: "my radar is open". */
        val isRequest: Boolean get() = (locFlags and 0x02) != 0
        /** RADAR-3 v1.3.1: no position in this frame (request-only / sharing off). */
        val isNoFix: Boolean get() = (locFlags and 0x04) != 0

        fun encode(): ByteArray {
            val buf = ByteBuffer.allocate(16).order(ByteOrder.BIG_ENDIAN)
            buf.putInt(latE7)
            buf.putInt(lonE7)
            buf.putShort((accuracyDm and 0xFFFF).toShort())
            buf.putInt((seq and 0xFFFFFFFFL).toInt())
            buf.put((locFlags and 0xFF).toByte())
            buf.put((reserved and 0xFF).toByte())
            return buf.array()
        }

        companion object {
            fun decode(raw16: ByteArray): LocPlaintext? {
                if (raw16.size != 16) return null
                val buf = ByteBuffer.wrap(raw16).order(ByteOrder.BIG_ENDIAN)
                val latE7 = buf.int
                val lonE7 = buf.int
                val accuracyDm = buf.short.toInt() and 0xFFFF
                val seq = buf.int.toLong() and 0xFFFFFFFFL
                val flags = buf.get().toInt() and 0xFF
                val reserved = buf.get().toInt() and 0xFF
                // RADAR-3 v1.3.1: FLAG_STOP 0x01, FLAG_REQ 0x02, FLAG_NOFIX 0x04; bits 3-7 are unknown.
                if ((flags and 0x07) != flags || seq == 0L) return null
                val stop = (flags and 0x01) != 0
                val noFix = (flags and 0x04) != 0
                if (stop && flags != 0x01) return null
                if (stop || noFix) {
                    if (latE7 != 0 || lonE7 != 0 || accuracyDm != 0) return null
                    return LocPlaintext(latE7, lonE7, accuracyDm, seq, flags, reserved)
                }
                if (accuracyDm == 0) return null
                if (latE7 !in -900_000_000..900_000_000) return null
                if (lonE7 !in -1_800_000_000..1_800_000_000) return null
                return LocPlaintext(latE7, lonE7, accuracyDm, seq, flags, reserved)
            }
        }
    }

    fun deriveLocKey(
        myX25519Priv32: ByteArray,
        peerX25519Pub32: ByteArray,
        srcId: Bytes8,
        dstId: Bytes8,
    ): LocDerivedKey? {
        val shared = x25519SharedSecret(myX25519Priv32, peerX25519Pub32) ?: return null
        val salt = orderedIdPair(srcId, dstId)
        val info = concat(DOMAIN_LOC, srcId.bytes, dstId.bytes)
        val key32 = hkdfSha256(ikm = shared, salt = salt, info = info, length = 32)
        val fp = Bytes8(sha256(key32).copyOfRange(0, 8))
        return LocDerivedKey(key32, fp)
    }

    fun encryptLocFrame(
        srcId: Bytes8,
        dstId: Bytes8,
        msgId: Bytes8,
        createdAtSec: Long,
        ttlSec: Int = BleSpec.DEFAULT_LOC_TTL_SEC,
        plaintext: LocPlaintext,
        myX25519Priv32: ByteArray,
        peerX25519Pub32: ByteArray,
        nonce12: ByteArray = randomBytes(12),
    ): LinkUpFrame {
        require(nonce12.size == 12)
        require(ttlSec in BleSpec.MIN_TTL_SEC..BleSpec.LOC_TTL_MAX_SEC)
        val derived = requireNotNull(deriveLocKey(myX25519Priv32, peerX25519Pub32, srcId, dstId)) {
            "Low-order X25519 shared secret rejected"
        }
        val header = buildHeaderBytes(
            type = FrameType.LOC,
            flags = 0,
            hopCount = 0,
            maxHops = 0,
            msgId = msgId,
            createdAt = createdAtSec,
            ttlSec = ttlSec,
            srcId = srcId,
            dstId = dstId,
            payloadLen = BleSpec.LOC_PAYLOAD_LEN,
        )
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, SecretKeySpec(derived.key32, "AES"), GCMParameterSpec(128, nonce12))
        cipher.updateAAD(header)
        val ctAndTag = cipher.doFinal(plaintext.encode()) // 16 B ct + 16 B tag
        val payload = concat(nonce12, ctAndTag)
        return LinkUpFrame(
            type = FrameType.LOC,
            flags = 0,
            hopCount = 0,
            maxHops = 0,
            reserved = 0,
            msgId = msgId,
            createdAt = createdAtSec,
            ttlSec = ttlSec,
            srcId = srcId,
            dstId = dstId,
            hopTrace = emptyList(),
            payload = payload,
            signature = null,
        )
    }

    sealed class LocDecryptResult {
        data class Ok(val plaintext: LocPlaintext, val keyFingerprint: Bytes8) : LocDecryptResult()
        data class Drop(val reason: DropReason) : LocDecryptResult()
    }

    fun decryptLocFrame(
        frame: LinkUpFrame,
        myX25519Priv32: ByteArray,
        peerX25519Pub32: ByteArray,
        nowSec: Long,
        lastRxSeq: Long = 0L,
    ): LocDecryptResult {
        if (frame.type != FrameType.LOC) return LocDecryptResult.Drop(DropReason.TYPE)
        if (frame.maxHops != 0 || frame.hopCount != 0) return LocDecryptResult.Drop(DropReason.MAX_HOPS)
        if (frame.dstId.isBroadcast() || !frame.dstId.isValidUserId()) {
            return LocDecryptResult.Drop(DropReason.DESTINATION)
        }
        if (frame.ttlSec !in BleSpec.MIN_TTL_SEC..BleSpec.LOC_TTL_MAX_SEC) {
            return LocDecryptResult.Drop(DropReason.TTL)
        }
        if (nowSec > frame.expiresAt + BleSpec.CLOCK_SKEW_SEC) {
            return LocDecryptResult.Drop(DropReason.EXPIRED)
        }
        if (frame.createdAt > nowSec + BleSpec.CLOCK_SKEW_SEC) {
            return LocDecryptResult.Drop(DropReason.CLOCK_SKEW)
        }
        if (frame.payload.size != BleSpec.LOC_PAYLOAD_LEN) {
            return LocDecryptResult.Drop(DropReason.PAYLOAD_LEN)
        }
        val derived = deriveLocKey(myX25519Priv32, peerX25519Pub32, frame.srcId, frame.dstId)
            ?: return LocDecryptResult.Drop(DropReason.BAD_AEAD)
        val aad = FrameCodec.signedBytes(frame).copyOfRange(0, BleSpec.HEADER_SIZE)
        val nonce = frame.payload.copyOfRange(0, 12)
        val ctAndTag = frame.payload.copyOfRange(12, 44)
        val plainBytes = try {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(derived.key32, "AES"), GCMParameterSpec(128, nonce))
            cipher.updateAAD(aad)
            cipher.doFinal(ctAndTag)
        } catch (_: Exception) {
            return LocDecryptResult.Drop(DropReason.BAD_AEAD)
        }
        val parsed = LocPlaintext.decode(plainBytes)
            ?: return LocDecryptResult.Drop(DropReason.BAD_AEAD)
        if (parsed.seq <= lastRxSeq) {
            return LocDecryptResult.Drop(DropReason.REPLAY_SEQ)
        }
        return LocDecryptResult.Ok(parsed, derived.keyFingerprint)
    }

    // --- §7.3 Great-circle bearing & Haversine distance ---

    fun initialBearingDeg(fromLat: Double, fromLon: Double, toLat: Double, toLon: Double): Double {
        val phi1 = Math.toRadians(fromLat)
        val phi2 = Math.toRadians(toLat)
        val dLambda = Math.toRadians(toLon - fromLon)
        val y = sin(dLambda) * cos(phi2)
        val x = cos(phi1) * sin(phi2) - sin(phi1) * cos(phi2) * cos(dLambda)
        return ((Math.toDegrees(atan2(y, x)) % 360.0) + 360.0) % 360.0
    }

    fun relativeArrowDeg(bearingDeg: Double, compassHeadingDeg: Double): Double =
        (((bearingDeg - compassHeadingDeg) % 360.0) + 360.0) % 360.0

    fun haversineDistanceMeters(fromLat: Double, fromLon: Double, toLat: Double, toLon: Double): Double {
        val r = 6_371_000.0
        val dLat = Math.toRadians(toLat - fromLat)
        val dLon = Math.toRadians(toLon - fromLon)
        val phi1 = Math.toRadians(fromLat)
        val phi2 = Math.toRadians(toLat)
        val a = sin(dLat / 2.0) * sin(dLat / 2.0) +
            cos(phi1) * cos(phi2) * sin(dLon / 2.0) * sin(dLon / 2.0)
        return 2.0 * r * asin(sqrt(a.coerceIn(0.0, 1.0)))
    }

    internal fun buildHeaderBytes(
        type: FrameType,
        flags: Byte,
        hopCount: Int,
        maxHops: Int,
        msgId: Bytes8,
        createdAt: Long,
        ttlSec: Int,
        srcId: Bytes8,
        dstId: Bytes8,
        payloadLen: Int,
    ): ByteArray {
        val buf = ByteBuffer.allocate(BleSpec.HEADER_SIZE).order(ByteOrder.BIG_ENDIAN)
        buf.put(BleSpec.VERSION)
        buf.put(type.code)
        buf.put(flags)
        buf.put(hopCount.toByte())
        buf.put(maxHops.toByte())
        buf.put(0x00.toByte())
        buf.put(msgId.bytes)
        buf.putInt((createdAt and 0xFFFFFFFFL).toInt())
        buf.putShort((ttlSec and 0xFFFF).toShort())
        buf.put(srcId.bytes)
        buf.put(dstId.bytes)
        buf.putShort((payloadLen and 0xFFFF).toShort())
        return buf.array()
    }

    internal fun concat(vararg chunks: ByteArray): ByteArray {
        val out = ByteArrayOutputStream(chunks.sumOf { it.size })
        for (c in chunks) out.write(c)
        return out.toByteArray()
    }

    private fun compareUnsignedBytes(a: ByteArray, b: ByteArray): Int {
        val n = minOf(a.size, b.size)
        for (i in 0 until n) {
            val av = a[i].toInt() and 0xFF
            val bv = b[i].toInt() and 0xFF
            if (av != bv) return av - bv
        }
        return a.size - b.size
    }
}

package org.linkup.app.protocol

import org.bouncycastle.crypto.params.Ed25519PrivateKeyParameters
import org.bouncycastle.crypto.params.Ed25519PublicKeyParameters
import org.bouncycastle.crypto.signers.Ed25519Signer
import org.json.JSONArray
import java.security.MessageDigest

/**
 * §7 Organizer Ed25519 key preload table + pure RFC 8032 signature verification.
 */
data class OrganizerKey(
    val keyId: Int,
    val publicKey: ByteArray,
    val label: String,
) {
    init {
        require(keyId in 0..255) { "key_id must be u8 (0..255), got $keyId" }
        require(publicKey.size == 32) { "Ed25519 public key must be 32 bytes, got ${publicKey.size}" }
    }

    val expectedSrcId: Bytes8 by lazy { Ed25519Crypto.orgSrcId(publicKey) }

    override fun equals(other: Any?): Boolean =
        other is OrganizerKey && keyId == other.keyId &&
            publicKey.contentEquals(other.publicKey) && label == other.label

    override fun hashCode(): Int =
        31 * (31 * keyId + publicKey.contentHashCode()) + label.hashCode()
}

object Ed25519Crypto {
    /** §2: org_src_id = first 8 bytes of SHA-256(organizer_public_key). */
    fun orgSrcId(publicKey32: ByteArray): Bytes8 {
        require(publicKey32.size == 32) { "Ed25519 public key must be 32 bytes" }
        val digest = MessageDigest.getInstance("SHA-256").digest(publicKey32)
        return Bytes8(digest.copyOfRange(0, BleSpec.ID_SIZE))
    }

    /** §7.1: pure Ed25519 (RFC 8032), no prehash, no context. */
    fun verify(publicKey32: ByteArray, message: ByteArray, signature64: ByteArray): Boolean {
        if (publicKey32.size != 32 || signature64.size != BleSpec.SIGNATURE_SIZE) return false
        return try {
            val verifier = Ed25519Signer()
            verifier.init(false, Ed25519PublicKeyParameters(publicKey32, 0))
            verifier.update(message, 0, message.size)
            verifier.verifySignature(signature64)
        } catch (_: RuntimeException) {
            false
        }
    }

    /** Deterministic RFC 8032 Ed25519 signing (used for tests / demo Organizer Mode). */
    fun sign(seed32: ByteArray, message: ByteArray): ByteArray {
        require(seed32.size == 32) { "Ed25519 seed must be 32 bytes" }
        val signer = Ed25519Signer()
        signer.init(true, Ed25519PrivateKeyParameters(seed32, 0))
        signer.update(message, 0, message.size)
        return signer.generateSignature()
    }

    fun publicKeyFromSeed(seed32: ByteArray): ByteArray {
        require(seed32.size == 32) { "Ed25519 seed must be 32 bytes" }
        return Ed25519PrivateKeyParameters(seed32, 0).generatePublicKey().encoded
    }
}

sealed class BroadcastVerifyResult {
    data class Valid(val key: OrganizerKey) : BroadcastVerifyResult()
    data class Invalid(val reason: DropReason) : BroadcastVerifyResult()
}

/**
 * §7.2 Key store holding up to 8 preloaded / QR-imported organizer Ed25519 public keys.
 */
class OrgKeyStore(initialKeys: Collection<OrganizerKey> = emptyList()) {
    private val keys = LinkedHashMap<Int, OrganizerKey>()

    init {
        for (k in initialKeys) {
            addOrReplace(k)
        }
    }

    @Synchronized
    fun addOrReplace(key: OrganizerKey): Boolean {
        if (!keys.containsKey(key.keyId) && keys.size >= BleSpec.MAX_ORG_KEYS) {
            return false
        }
        keys[key.keyId] = key
        return true
    }

    @Synchronized
    fun get(keyId: Int): OrganizerKey? = keys[keyId]

    @Synchronized
    fun all(): List<OrganizerKey> = keys.values.toList()

    /** key_id -> public key, for [ReportProtocol.decodeFrame] (RESOLVE verifies against the organizer key). */
    @Synchronized
    fun publicKeysById(): Map<Int, ByteArray> = keys.mapValues { it.value.publicKey }

    /**
     * §7.1 Verification order:
     * 1. key_id exists in key table (else UNKNOWN_KEY)
     * 2. src_id == SHA-256(pk)[0..8] (else ORGANIZER_SOURCE)
     * 3. Ed25519 signature valid over signedBytes(frame) (else BAD_SIGNATURE)
     */
    fun verifyBroadcast(frame: LinkUpFrame): BroadcastVerifyResult {
        if (frame.type != FrameType.BCAST) {
            return BroadcastVerifyResult.Invalid(DropReason.TYPE)
        }
        val keyId = frame.bcastKeyId ?: return BroadcastVerifyResult.Invalid(DropReason.PAYLOAD_LEN)
        val kind = frame.bcastKind ?: return BroadcastVerifyResult.Invalid(DropReason.BROADCAST_KIND)
        val sig = frame.signature ?: return BroadcastVerifyResult.Invalid(DropReason.BAD_SIGNATURE)
        if (kind == BcastKind.REPORT || kind == BcastKind.VOTE) {
            if (keyId != ReportConstants.SELF_SIGNED_KEY_ID || frame.payload.size < 44) {
                return BroadcastVerifyResult.Invalid(DropReason.UNKNOWN_KEY)
            }
            val pk = frame.payload.copyOfRange(12, 44)
            if (frame.srcId != Ed25519Crypto.orgSrcId(pk)) {
                return BroadcastVerifyResult.Invalid(DropReason.ORGANIZER_SOURCE)
            }
            val signed = FrameCodec.signedBytes(frame)
            return if (Ed25519Crypto.verify(pk, signed, sig)) {
                BroadcastVerifyResult.Valid(OrganizerKey(ReportConstants.SELF_SIGNED_KEY_ID, pk, "Anonymous"))
            } else {
                BroadcastVerifyResult.Invalid(DropReason.BAD_SIGNATURE)
            }
        }
        if (keyId == ReportConstants.SELF_SIGNED_KEY_ID) {
            return BroadcastVerifyResult.Invalid(DropReason.UNKNOWN_KEY)
        }
        val key = get(keyId) ?: return BroadcastVerifyResult.Invalid(DropReason.UNKNOWN_KEY)
        if (frame.srcId != key.expectedSrcId) {
            return BroadcastVerifyResult.Invalid(DropReason.ORGANIZER_SOURCE)
        }
        val signed = FrameCodec.signedBytes(frame)
        return if (Ed25519Crypto.verify(key.publicKey, signed, sig)) {
            BroadcastVerifyResult.Valid(key)
        } else {
            BroadcastVerifyResult.Invalid(DropReason.BAD_SIGNATURE)
        }
    }

    companion object {
        fun fromJson(jsonText: String): OrgKeyStore {
            val arr = JSONArray(jsonText)
            val list = ArrayList<OrganizerKey>(arr.length())
            for (i in 0 until minOf(arr.length(), BleSpec.MAX_ORG_KEYS)) {
                val obj = arr.getJSONObject(i)
                val keyId = obj.getInt("key_id")
                val pk = obj.getString("pk").hexToBytes()
                val label = obj.optString("label", "Organizer #$keyId")
                list.add(OrganizerKey(keyId, pk, label))
            }
            return OrgKeyStore(list)
        }
    }
}

package org.linkup.app.protocol

import org.bouncycastle.crypto.params.Ed25519PrivateKeyParameters
import org.bouncycastle.crypto.params.Ed25519PublicKeyParameters
import org.bouncycastle.crypto.signers.Ed25519Signer
import org.json.JSONArray
import java.security.MessageDigest
import java.util.concurrent.CopyOnWriteArrayList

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
 * ANNOUNCE-PENDING-KEYS: told that a key for [keyId] is now usable, whatever installed it.
 *
 * A key can reach this table by more than one route — a QR import ([OrgKeyStore.addOrReplace]), a bundled
 * preload, or (ANNOUNCE-KEY-FETCH) an HTTPS fetch that keeps its candidates in its own table. The listener
 * does not care which: it exists so that one place ([RelayEngine]) can re-verify announcement frames that were
 * parked because this phone did not yet have the key ([PendingAnnouncementWaitlist]).
 *
 * Must be cheap and must not block. It is called **outside** the store's monitor, so a listener is free to call
 * back into [OrgKeyStore.get]/[OrgKeyStore.verifyBroadcast].
 */
fun interface OrgKeyArrivalListener {
    fun onOrganizerKeyArrived(keyId: Int)
}

/**
 * §7.2 Key store holding up to 8 preloaded / QR-imported organizer Ed25519 public keys.
 *
 * ANNOUNCE-PENDING-KEYS adds no key source and takes no position on fetched-vs-bundled precedence — that
 * decision belongs to the fetched-key table and the single-valued [publicKeysById]. What this class adds is the
 * *arrival signal*: every accepted key fires [notifyKeyArrived], and any table this class does not own is
 * expected to call [notifyKeyArrived] for the `key_id` values it installs. Re-verification of a held
 * announcement then runs through [verifyBroadcast], so a fetched key that [verifyBroadcast] can resolve is a
 * fetched key that un-parks a held frame, with no second verification rule to keep in sync.
 */
class OrgKeyStore(initialKeys: Collection<OrganizerKey> = emptyList()) {
    private val keys = LinkedHashMap<Int, OrganizerKey>()

    /** ANNOUNCE-PENDING-KEYS: key-arrival observers; copy-on-write because arrival is rare and reads are not. */
    private val arrivalListeners = CopyOnWriteArrayList<OrgKeyArrivalListener>()

    init {
        for (k in initialKeys) {
            addOrReplace(k)
        }
    }

    /**
     * Installs [key], replacing one at the same `key_id` (§7.2 cap of [BleSpec.MAX_ORG_KEYS] still applies to
     * new ids). Accepted keys notify every [OrgKeyArrivalListener] — **after** the monitor is released, so a
     * listener may read the table it was called from and no lock is held across the notification.
     */
    fun addOrReplace(key: OrganizerKey): Boolean {
        val accepted = synchronized(this) {
            if (!keys.containsKey(key.keyId) && keys.size >= BleSpec.MAX_ORG_KEYS) {
                false
            } else {
                keys[key.keyId] = key
                true
            }
        }
        if (accepted) {
            // Outside the monitor on purpose: the listener re-enters the store via verifyBroadcast, and
            // holding the store monitor while acquiring the engine monitor would invert the receive path's
            // engine -> store lock order.
            notifyKeyArrived(key.keyId)
        }
        return accepted
    }

    /** Registers [listener] to be told about every key arrival (see [OrgKeyArrivalListener]). */
    fun addKeyArrivalListener(listener: OrgKeyArrivalListener) {
        arrivalListeners.add(listener)
    }

    fun removeKeyArrivalListener(listener: OrgKeyArrivalListener) {
        arrivalListeners.remove(listener)
    }

    /**
     * Tells every observer that a key for [keyId] is now usable.
     *
     * [addOrReplace] calls this for its own keys; a second table (today: the HTTPS-fetched candidates on
     * `feat/android-announce-trust-fetch`) calls it once after installing a batch. Calling it for a `key_id`
     * this store still cannot resolve is harmless: the held frame simply stays held, because re-verification is
     * the ordinary [verifyBroadcast] verdict and nothing is trusted on the strength of this signal.
     */
    fun notifyKeyArrived(keyId: Int) {
        if (arrivalListeners.isEmpty()) return
        for (listener in arrivalListeners) {
            try {
                listener.onOrganizerKeyArrived(keyId)
            } catch (_: RuntimeException) {
                // A listener is a cache invalidation, never a failure path for installing a key.
            }
        }
    }

    /** The `key_id` values this store can resolve right now (public keys only, never a seed). */
    @Synchronized
    fun keyIds(): List<Int> = keys.keys.toList()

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

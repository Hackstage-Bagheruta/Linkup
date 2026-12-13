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

/** What one [OrgKeyStore.trustFetched] call changed, so the caller can log it honestly. */
data class FetchedTrustChange(
    val added: List<OrganizerKey>,
    val replaced: List<OrganizerKey>,
    val unchanged: List<OrganizerKey>,
    /** Keys dropped because the §7.2 cap of [BleSpec.MAX_ORG_KEYS] was already reached. */
    val refused: List<OrganizerKey>,
) {
    val changed: Boolean get() = added.isNotEmpty() || replaced.isNotEmpty()
}

/**
 * §7.2 Key store holding up to 8 preloaded / QR-imported organizer Ed25519 public keys.
 *
 * ANNOUNCE-KEY-FETCH adds a **second, strictly additive** source: keys fetched from the desk origin
 * over HTTPS ([trustFetched]). They live in their own slot-per-`key_id` table and are consulted by
 * [verifyBroadcast] *after* the bundled/imported table, never in place of it, because the live desk
 * signs with `key_id 1` and `key_id 1` is also the bundled demo key: an implicit replace would silently
 * revoke the attendee's own demo/imported trust (AUDIT-2 forbids a silent replacement — that decision
 * belongs to the confirmation dialog). Verification is the only reader, and `src_id` +
 * `SHA-256(pk)[0..8]` binds a candidate to a frame, so "try the other key with the same id" cannot make
 * a frame pass under a key it was not signed with.
 */
class OrgKeyStore(initialKeys: Collection<OrganizerKey> = emptyList()) {
    private val keys = LinkedHashMap<Int, OrganizerKey>()

    /** HTTPS-fetched candidates, at most one per `key_id`, never shadowing [keys]. */
    private val fetchedKeys = LinkedHashMap<Int, OrganizerKey>()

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

    /**
     * ANNOUNCE-KEY-FETCH: install the key set the desk published over HTTPS.
     *
     * Additive by construction — [all] (the bundled + confirmed-import table) is never modified, so a
     * fetch can never revoke a key the attendee confirmed, and a debug build keeps its demo key. A
     * rotation at the same `key_id` replaces only a previously *fetched* key, which is the one identity
     * the network is allowed to move. Each accepted key still passed `src_id == SHA-256(pk)[0..8]` in
     * the fetcher's parser; the frame check repeats it.
     *
     * Calling this with an empty list clears the fetched set (the desk published no key), which can only
     * narrow what verifies.
     */
    @Synchronized
    fun trustFetched(fetched: Collection<OrganizerKey>): FetchedTrustChange {
        val added = ArrayList<OrganizerKey>()
        val replaced = ArrayList<OrganizerKey>()
        val unchanged = ArrayList<OrganizerKey>()
        val refused = ArrayList<OrganizerKey>()
        val next = LinkedHashMap<Int, OrganizerKey>()
        for (key in fetched) {
            val existing = next[key.keyId]
            if (existing != null) {
                if (existing.publicKey.contentEquals(key.publicKey)) unchanged.add(key) else refused.add(key)
                continue
            }
            if (next.size >= BleSpec.MAX_ORG_KEYS && !next.containsKey(key.keyId)) {
                refused.add(key)
                continue
            }
            when (val old = fetchedKeys[key.keyId]) {
                null -> added.add(key)
                else -> if (old.publicKey.contentEquals(key.publicKey)) unchanged.add(key) else replaced.add(key)
            }
            next[key.keyId] = key
        }
        fetchedKeys.clear()
        fetchedKeys.putAll(next)
        return FetchedTrustChange(added, replaced, unchanged, refused)
    }

    /** The HTTPS-fetched candidates currently trusted (one per `key_id`); read-only view. */
    @Synchronized
    fun fetched(): List<OrganizerKey> = fetchedKeys.values.toList()

    /**
     * key_id -> public key, for [ReportProtocol.decodeFrame] (RESOLVE verifies against the organizer key).
     *
     * The bundled/imported table wins a `key_id` collision (a fetched key only fills a gap), because this
     * map is single-valued and the local, human-confirmed identity is the one that must keep meaning what
     * it meant. Announcement/BCAST verification does not use this map and tries both candidates.
     */
    @Synchronized
    fun publicKeysById(): Map<Int, ByteArray> {
        val out = LinkedHashMap<Int, ByteArray>()
        for ((id, key) in fetchedKeys) out[id] = key.publicKey
        for ((id, key) in keys) out[id] = key.publicKey
        return out
    }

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
        // Candidates: the bundled/imported key first (unchanged behaviour), then any HTTPS-fetched key
        // for the same id. The first candidate whose src_id binds to the frame decides — a match that
        // fails Ed25519 is BAD_SIGNATURE, exactly as before, so adding a candidate can only turn an
        // UNKNOWN_KEY / ORGANIZER_SOURCE drop into a verified frame, never the other way round.
        val primary = get(keyId)
        val alternate = synchronized(this) { fetchedKeys[keyId] }
        val candidates = ArrayList<OrganizerKey>(2).apply {
            if (primary != null) add(primary)
            if (alternate != null && (primary == null || !alternate.publicKey.contentEquals(primary.publicKey))) {
                add(alternate)
            }
        }
        if (candidates.isEmpty()) {
            return BroadcastVerifyResult.Invalid(DropReason.UNKNOWN_KEY)
        }
        val signed = FrameCodec.signedBytes(frame)
        for (key in candidates) {
            if (frame.srcId != key.expectedSrcId) continue
            return if (Ed25519Crypto.verify(key.publicKey, signed, sig)) {
                BroadcastVerifyResult.Valid(key)
            } else {
                BroadcastVerifyResult.Invalid(DropReason.BAD_SIGNATURE)
            }
        }
        return BroadcastVerifyResult.Invalid(DropReason.ORGANIZER_SOURCE)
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

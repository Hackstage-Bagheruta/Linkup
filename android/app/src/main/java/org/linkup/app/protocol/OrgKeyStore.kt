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
 * ANNOUNCE-KEY-FETCH adds a second source: keys fetched from the desk origin over HTTPS
 * ([trustFetched]). They live in their own slot-per-`key_id` table, and **a fetched key OWNS a `key_id`
 * it publishes**: for a claimed id the fetched key is the only one [verifyBroadcast] consults, so the
 * bundled/imported entry at that id is shadowed and can no longer validate a signature there. For an id
 * the fetched set does not claim, the bundled/imported entry keeps verifying normally.
 *
 * This mirrors iOS `OrganizerKeyTrustOrder` (ANNOUNCE-TRUST-FETCH R7: `fetched > imported > bundled`,
 * applied last so it takes the slot). The mechanism differs — iOS rewrites the single table and the
 * bundled key is then literally absent; Android keeps the bundled entry and shadows it, so a later
 * fetched set that stops publishing the id restores the bundled key — but the verification result is
 * the same at every moment: at a claimed id, only the fetched key can validate.
 *
 * The ordering is a security requirement, not a preference. The debug build bundles the RFC 8032 demo
 * key at `key_id 1` **whose seed is published in this repository**, and the live desk signs at
 * `key_id 1`. If the bundled key won that slot, anybody within BLE range could sign an "official"
 * announcement with a repo-known seed and a debug phone would render it. `src_id` +
 * `SHA-256(pk)[0..8]` still binds the winner to the frame, so shadowing narrows what verifies and never
 * widens it.
 * ANNOUNCE-PENDING-KEYS adds no key source and takes no position on fetched-vs-bundled precedence — that
 * decision belongs to the fetched-key table and the single-valued [publicKeysById]. What this class adds is the
 * *arrival signal*: every accepted key fires [notifyKeyArrived], and any table this class does not own is
 * expected to call [notifyKeyArrived] for the `key_id` values it installs. Re-verification of a held
 * announcement then runs through [verifyBroadcast], so a fetched key that [verifyBroadcast] can resolve is a
 * fetched key that un-parks a held frame, with no second verification rule to keep in sync.
 */
class OrgKeyStore(initialKeys: Collection<OrganizerKey> = emptyList()) {
    private val keys = LinkedHashMap<Int, OrganizerKey>()

    /** HTTPS-fetched keys, at most one per `key_id`; a claimed id is taken out of [keys]' hands. */
    private val fetchedKeys = LinkedHashMap<Int, OrganizerKey>()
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

    /**
     * ANNOUNCE-KEY-FETCH: install the key set the desk published over HTTPS.
     *
     * Two rules, both from the iOS half (ANNOUNCE-TRUST-FETCH R6/R7) so the platforms agree on the
     * result:
     *
     *  * **A fetched key owns its `key_id`.** After this call, [verifyBroadcast] consults the fetched
     *    key for a claimed id and nothing else, so a bundled/imported key at that id can no longer
     *    validate a signature there. Ids the fetched set does not claim are untouched.
     *  * **Fetching never revokes.** A shorter answer (or an empty one) does not delete trust: a key
     *    that was fetched once keeps verifying, because "the server returned fewer keys" is not a
     *    statement a phone should turn into "forget the key that signed the closing-gate
     *    announcement". Rotation is the desk republishing the same `key_id` with a new `pk`, which
     *    replaces that slot.
     */
    @Synchronized
    fun trustFetched(fetched: Collection<OrganizerKey>): FetchedTrustChange {
        val added = ArrayList<OrganizerKey>()
        val replaced = ArrayList<OrganizerKey>()
        val unchanged = ArrayList<OrganizerKey>()
        val refused = ArrayList<OrganizerKey>()
        // R6: start from what was already fetched, so an id the desk stopped publishing keeps its key.
        val next = LinkedHashMap<Int, OrganizerKey>(fetchedKeys)
        for (key in fetched) {
            when (val old = next[key.keyId]) {
                null -> {
                    if (next.size >= BleSpec.MAX_ORG_KEYS) {
                        refused.add(key)
                        continue
                    }
                    added.add(key)
                }
                else -> if (old.publicKey.contentEquals(key.publicKey)) {
                    unchanged.add(key)
                } else {
                    replaced.add(key)
                }
            }
            next[key.keyId] = key
        }
        fetchedKeys.clear()
        fetchedKeys.putAll(next)
        return FetchedTrustChange(added, replaced, unchanged, refused)
    }

    /** The HTTPS-fetched keys currently trusted (one per `key_id`); read-only view. */
    @Synchronized
    fun fetched(): List<OrganizerKey> = fetchedKeys.values.toList()

    /**
     * key_id -> public key, for [ReportProtocol.decodeFrame] (RESOLVE verifies against the organizer key).
     *
     * Same precedence as [verifyBroadcast]: a fetched key wins its slot, so this single-valued map never
     * hands the RESOLVE path a shadowed key that verification would have refused.
     */
    @Synchronized
    fun publicKeysById(): Map<Int, ByteArray> {
        val out = LinkedHashMap<Int, ByteArray>()
        for ((id, key) in keys) out[id] = key.publicKey
        for ((id, key) in fetchedKeys) out[id] = key.publicKey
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
        // Precedence (mirrors iOS OrganizerKeyTrustOrder R7: fetched > imported > bundled): a fetched key
        // OWNS the key_id it publishes, so the bundled/imported entry at that id is shadowed and cannot
        // validate a signature there. This is load-bearing at key_id 1, where the debug build bundles the
        // demo key whose seed is public in this repository while the live desk signs with its own key: if
        // the bundled key won, anyone in BLE range could forge an "official" announcement that a debug
        // phone would render. Ids the fetched set does not claim still use the bundled/imported key.
        val key = synchronized(this) { fetchedKeys[keyId] ?: keys[keyId] }
            ?: return BroadcastVerifyResult.Invalid(DropReason.UNKNOWN_KEY)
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

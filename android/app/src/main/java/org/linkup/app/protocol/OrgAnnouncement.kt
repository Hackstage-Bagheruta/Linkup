package org.linkup.app.protocol

import org.json.JSONArray
import org.json.JSONObject
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.MessageDigest

/**
 * ORG-ANDROID (task `4971d189`): organizer announcements over HTTPS, CONTRACT v0.
 *
 * `GET /device/v1/announcements?since=<created_at>` returns announcements signed by an organizer
 * key from the bundled `org_keys.json`. Verification deliberately reuses the **existing** trust
 * path rather than inventing a new one:
 *
 *  - the key table is [OrgKeyStore] (the same store BLE broadcasts and HEAT frames verify against);
 *  - `key_id` must be a real table entry (`1..8`), exactly like `OrgKeyStore.verifyBroadcast`
 *    rejects `key_id = 0` / unknown ids with `UNKNOWN_KEY`;
 *  - the signature is plain Ed25519 (RFC 8032, no prehash) over a **fixed 83-byte** preimage, the
 *    same construction style as HEAT §3.2 — a fixed-size buffer instead of canonical JS object
 *    ordering, so Node, Swift and Kotlin cannot disagree about key order or whitespace.
 *
 * There is no `src_id` in the JSON: an announcement is not a BLE frame, the server relayed it, and
 * the AAD-style binding is unnecessary because the signature already covers every field that is
 * displayed. An unverifiable item is **ignored** (never displayed, never cached) and reported to
 * the caller so it can write one LOG-v1 `bcast_verify` event.
 */
data class OrgAnnouncement(
    val id: String,
    /** 1 = normal, 2 = urgent (the only value that raises a banner). */
    val priority: Int,
    val createdAtSec: Long,
    val title: String,
    val body: String,
    val zoneId: Int?,
    val keyId: Int,
    val signature: ByteArray,
) {
    override fun equals(other: Any?): Boolean =
        other is OrgAnnouncement && id == other.id && createdAtSec == other.createdAtSec &&
            priority == other.priority && title == other.title && body == other.body &&
            zoneId == other.zoneId && keyId == other.keyId && signature.contentEquals(other.signature)

    override fun hashCode(): Int =
        ((id.hashCode() * 31 + createdAtSec.hashCode()) * 31 + priority) * 31 + keyId
}

object OrgAnnouncementContract {
    const val VERSION = 1

    /** ASCII tag of the signed preimage (`linkup-ann-v1`, 13 bytes). */
    const val PREIMAGE_PREFIX = "linkup-ann-v1"

    /** `"linkup-ann-v1"(13) + priority(1) + zone_id(1) + created_at(4) + sha256(title)(32) + sha256(body)(32)` = 83. */
    const val PREIMAGE_LEN = 13 + 1 + 1 + 4 + 32 + 32

    const val PRIORITY_NORMAL = 1

    /** Priority that raises the banner (`task 4971d189` item 2). */
    const val PRIORITY_URGENT = 2

    const val MIN_KEY_ID = 1
    const val MAX_KEY_ID = 8

    const val MAX_TITLE_CHARS = 80
    const val MAX_BODY_CHARS = 400

    /** `ZONE_NONE` marks "no zone" inside the preimage (`0xFF`, never a real `zone_id`). */
    const val ZONE_NONE = 0xFF

    /** Stable rejection reasons (wire/log safe). */
    const val REASON_UNKNOWN_KEY = "unknown_key"
    const val REASON_BAD_SIGNATURE = "bad_signature"
    const val REASON_SHAPE = "invalid_shape"
    const val REASON_STALE = "stale"

    /**
     * The exact bytes an organizer signs. Titles and bodies are hashed to fixed-width fields so a
     * long body cannot overflow the preimage and no field can be shifted into another.
     */
    fun signedBytes(
        priority: Int,
        zoneId: Int?,
        createdAtSec: Long,
        title: String,
        body: String,
    ): ByteArray {
        require(priority in 0..255) { "priority must be u8" }
        require(createdAtSec in 0..0xFFFFFFFFL) { "created_at must be u32" }
        val zone = zoneId ?: ZONE_NONE
        require(zone in 0..255) { "zone_id must be u8" }
        return ByteBuffer.allocate(PREIMAGE_LEN).order(ByteOrder.BIG_ENDIAN)
            .put(PREIMAGE_PREFIX.toByteArray(Charsets.US_ASCII))
            .put(priority.toByte())
            .put(zone.toByte())
            .putInt(createdAtSec.toInt())
            .put(sha256(title.toByteArray(Charsets.UTF_8)))
            .put(sha256(body.toByteArray(Charsets.UTF_8)))
            .array()
    }

    /** Parses one announcement object; null when the shape is unusable (never throws). */
    fun parse(obj: JSONObject?): OrgAnnouncement? {
        if (obj == null) return null
        val id = obj.optString("id", "")
        if (id.isEmpty() || id.length > 64) return null
        val priority = obj.optInt("priority", -1)
        if (priority < PRIORITY_NORMAL || priority > PRIORITY_URGENT) return null
        val createdAt = obj.optLong("created_at", -1L)
        if (createdAt <= 0L || createdAt > 0xFFFFFFFFL) return null
        val title = obj.optString("title", "")
        val body = obj.optString("body", "")
        if (title.isEmpty() || title.length > MAX_TITLE_CHARS) return null
        if (body.isEmpty() || body.length > MAX_BODY_CHARS) return null
        val zone = if (obj.has("zone_id") && !obj.isNull("zone_id")) obj.optInt("zone_id", -1) else null
        if (zone != null && (zone < 0 || zone > 63)) return null
        val keyId = obj.optInt("key_id", 0)
        if (keyId < MIN_KEY_ID || keyId > MAX_KEY_ID) return null
        val sigHex = obj.optString("sig", "")
        if (sigHex.length != 128) return null
        val sig = runCatching { sigHex.hexToBytes() }.getOrNull() ?: return null
        if (sig.size != 64) return null
        return OrgAnnouncement(
            id = id,
            priority = priority,
            createdAtSec = createdAt,
            title = title,
            body = body,
            zoneId = zone,
            keyId = keyId,
            signature = sig,
        )
    }

    /** Verification outcome: the organizer key that signed it, or a stable rejection reason. */
    sealed class Verify {
        data class Valid(val announcement: OrgAnnouncement, val key: OrganizerKey) : Verify()
        data class Invalid(val reason: String) : Verify()
    }

    /**
     * Verifies [announcement] against the bundled organizer key table. Same order as
     * `OrgKeyStore.verifyBroadcast`: key id first (cheap), then the Ed25519 signature.
     */
    fun verify(announcement: OrgAnnouncement, keys: OrgKeyStore): Verify {
        if (announcement.keyId < MIN_KEY_ID || announcement.keyId > MAX_KEY_ID) {
            return Verify.Invalid(REASON_UNKNOWN_KEY)
        }
        val key = keys.get(announcement.keyId) ?: return Verify.Invalid(REASON_UNKNOWN_KEY)
        val signed = signedBytes(
            priority = announcement.priority,
            zoneId = announcement.zoneId,
            createdAtSec = announcement.createdAtSec,
            title = announcement.title,
            body = announcement.body,
        )
        return if (Ed25519Crypto.verify(key.publicKey, signed, announcement.signature)) {
            Verify.Valid(announcement, key)
        } else {
            Verify.Invalid(REASON_BAD_SIGNATURE)
        }
    }

    /**
     * One page from `GET /device/v1/announcements`.
     *
     * [announcements] holds only **verified, fresh, not-yet-seen** items, ordered by `created_at`.
     * [nextSinceSec] is the largest `created_at` seen in this page (verified or not) so a repeated
     * poll cannot loop; [rejected] lists one reason per ignored item for the LOG-v1 event.
     */
    data class Page(
        val announcements: List<OrgAnnouncement>,
        val nextSinceSec: Long,
        val rejected: List<String>,
        val responded: Boolean,
    )

    fun decodePage(
        body: JSONObject?,
        keys: OrgKeyStore,
        sinceSec: Long,
        seenIds: Set<String> = emptySet(),
    ): Page {
        if (body == null) return Page(emptyList(), sinceSec, emptyList(), responded = false)
        val array = body.optJSONArray("announcements") ?: JSONArray()
        val verified = ArrayList<OrgAnnouncement>(array.length())
        val rejected = ArrayList<String>()
        var nextSince = sinceSec
        val seen = HashSet(seenIds)
        for (i in 0 until array.length()) {
            val parsed = parse(array.optJSONObject(i))
            if (parsed == null) {
                rejected.add(REASON_SHAPE)
                continue
            }
            if (parsed.createdAtSec > nextSince) nextSince = parsed.createdAtSec
            if (parsed.createdAtSec <= sinceSec) {
                rejected.add(REASON_STALE)
                continue
            }
            if (!seen.add(parsed.id)) continue
            when (val result = verify(parsed, keys)) {
                is Verify.Valid -> verified.add(result.announcement)
                is Verify.Invalid -> rejected.add(result.reason)
            }
        }
        return Page(
            announcements = verified.sortedBy { it.createdAtSec },
            nextSinceSec = nextSince,
            rejected = rejected,
            responded = true,
        )
    }

    /** `priority >= 2` is the only case the UI raises a banner for. */
    fun wantsBanner(announcement: OrgAnnouncement): Boolean = announcement.priority >= PRIORITY_URGENT

    private fun sha256(bytes: ByteArray): ByteArray =
        MessageDigest.getInstance("SHA-256").digest(bytes)
}

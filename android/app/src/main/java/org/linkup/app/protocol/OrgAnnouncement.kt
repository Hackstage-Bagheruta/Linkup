package org.linkup.app.protocol

import org.json.JSONArray
import org.json.JSONObject

/**
 * ORG-ANDROID (task `4971d189`): organizer announcements fetched over HTTPS, frozen by
 * `docs/ops/ORGANIZER-PLATFORM.md` §5.3 @ d67ef9d.
 *
 * `GET /device/v1/announcements?since=` returns items that carry the **exact signed BCAST frame**
 * (`frame_hex`). An announcement is therefore not a new wire object: it is a BLE `0x03` BCAST of
 * kind `0x01` (alert) or `0x02` (stage update), and the phone verifies it with
 *
 *  1. [FrameCodec.decode] — the same header/length/`src_id`/`dst_id` checks the BLE path runs;
 *  2. [OrgKeyStore.verifyBroadcast] — the same key table (`org_keys.json`) and the same Ed25519
 *     rules a broadcast from the air is held to (`key_id` 1..8, `src_id == SHA-256(pk)[0..8]`,
 *     signature over `header || payload` with `hop_count` forced to 0);
 *  3. the §6.1 expiry / clock-skew window, so a replayed old announcement cannot come back to life.
 *
 * An item that fails any of those is **dropped**: never displayed, never cached, never injected into
 * the BLE queue. The caller writes exactly one LOG-v1 `bcast_verify` event per rejection.
 *
 * `priority` (0..2) is the one field that lives outside the frame — the desk keeps it and the
 * platform carries it end to end (§6.1: "it is not in the frame and cannot be pushed to phones").
 * It only decides UI emphasis: `2` raises a banner. An absent or out-of-range value is treated as
 * `0`, because a banner is never raised on a value we could not parse.
 *
 * Unknown JSON keys are tolerated; `kind`/`key_id`/`created_at`/`ttl_sec` are convenience mirrors of
 * bytes that are authoritative *inside* the frame, so the frame wins whenever they disagree.
 */
data class OrgAnnouncement(
    /** The frame's `msg_id` (16 lowercase hex) — the announcement id. */
    val msgId: String,
    /** Organizer `key_id` 1..8 that signed the frame. */
    val keyId: Int,
    /** Payload kind: [BcastKind.ALERT] or [BcastKind.STAGE_UPDATE]. */
    val kind: BcastKind,
    val createdAtSec: Long,
    val ttlSec: Int,
    val expiresAtSec: Long,
    /** Desk-side ordering, 0..2 ([MAX_PRIORITY] raises a banner). */
    val priority: Int,
    /** Alert text, or the SPEC §5.4 stage JSON for a stage update. */
    val text: String,
    /** The exact signed frame, lowercase hex (relayable, re-verifiable). */
    val frameHex: String,
    /** Label of the signing organizer key from the local key table. */
    val organizerLabel: String,
) {
    val wantsBanner: Boolean get() = priority >= OrgAnnouncementFeed.MAX_PRIORITY
}

object OrgAnnouncementFeed {
    /** Priority range of the frozen contract: 0 normal, 1 elevated, 2 banner. */
    const val MIN_PRIORITY = 0
    const val MAX_PRIORITY = 2

    /** Stable rejection reasons (wire/log safe; never free text). */
    const val REASON_INVALID_SHAPE = "invalid_shape"
    const val REASON_STALE = "stale"
    const val REASON_DUPLICATE = "duplicate"
    const val REASON_FRAME_HEX_INVALID = "frame_hex_invalid"
    const val REASON_NOT_ANNOUNCEMENT = "not_announcement"

    /** One dropped item: a stable reason plus the id when the item at least had a usable one. */
    data class Rejection(val reason: String, val msgId: String?)

    /**
     * One page of the feed. [announcements] holds only **verified, fresh, not-yet-seen** items
     * ordered by `created_at`; [rejections] carries one entry per dropped item; [nextSinceSec] is
     * the newest `created_at` seen in the page (verified or not) so a repeated poll cannot loop.
     */
    data class Page(
        val announcements: List<OrgAnnouncement>,
        val nextSinceSec: Long,
        val rejections: List<Rejection>,
        val responded: Boolean,
    )

    /**
     * Parses, verifies and de-duplicates one page of `GET /device/v1/announcements`.
     *
     * @param body the parsed response, or null when the request never landed
     * @param keys the bundled organizer key table (`org_keys.json`)
     * @param sinceSec the `?since=` cursor of the previous poll
     * @param seenIds ids already rendered (bounded by the caller)
     * @param nowSec the phone clock, used for the §6.1 expiry / skew window
     */
    fun decodePage(
        body: JSONObject?,
        keys: OrgKeyStore,
        sinceSec: Long,
        seenIds: Set<String> = emptySet(),
        nowSec: Long = 0L,
    ): Page {
        if (body == null) return Page(emptyList(), sinceSec, emptyList(), responded = false)
        val array = body.optJSONArray(OrgDeviceJson.KEY_ANNOUNCEMENTS) ?: JSONArray()
        val verified = ArrayList<OrgAnnouncement>(array.length())
        val rejections = ArrayList<Rejection>()
        val seen = HashSet(seenIds)
        var nextSince = sinceSec
        for (i in 0 until array.length()) {
            val obj = array.optJSONObject(i)
            val rawCreated = obj?.optLong(OrgDeviceJson.KEY_CREATED_AT, 0L) ?: 0L
            when (val parsed = parseAndVerify(obj, keys, nowSec)) {
                is Parse.Verified -> {
                    val announcement = parsed.announcement
                    if (announcement.createdAtSec > nextSince) nextSince = announcement.createdAtSec
                    if (announcement.createdAtSec <= sinceSec) {
                        rejections.add(Rejection(REASON_STALE, announcement.msgId))
                        continue
                    }
                    if (!seen.add(announcement.msgId)) {
                        rejections.add(Rejection(REASON_DUPLICATE, announcement.msgId))
                        continue
                    }
                    verified.add(announcement)
                }
                is Parse.Rejected -> {
                    if (rawCreated > nextSince) nextSince = rawCreated
                    rejections.add(Rejection(parsed.reason, parsed.msgId))
                }
            }
        }
        return Page(
            announcements = verified.sortedWith(compareBy({ it.createdAtSec }, { it.msgId })),
            nextSinceSec = nextSince,
            rejections = rejections,
            responded = true,
        )
    }

    private sealed class Parse {
        data class Verified(val announcement: OrgAnnouncement) : Parse()
        data class Rejected(val reason: String, val msgId: String?) : Parse()
    }

    /** Shape check, frame decode, organizer verification and expiry for one feed item. */
    private fun parseAndVerify(obj: JSONObject?, keys: OrgKeyStore, nowSec: Long): Parse {
        if (obj == null) return Parse.Rejected(REASON_INVALID_SHAPE, null)
        val msgId = obj.optString(OrgDeviceJson.KEY_MSG_ID, "")
        val id = msgId.takeIf { isHex16(it) }
        val frameHex = obj.optString(OrgDeviceJson.KEY_FRAME_HEX, "")
        if (frameHex.isEmpty() || frameHex.length % 2 != 0) {
            return Parse.Rejected(REASON_FRAME_HEX_INVALID, id)
        }
        val raw = OrgDeviceJson.hexOrNull(frameHex)
            ?: return Parse.Rejected(REASON_FRAME_HEX_INVALID, id)
        if (raw.size > BleSpec.MAX_FRAME_SIZE) {
            return Parse.Rejected(DropReason.OVERSIZED.wireName, id)
        }

        // 1. The same decode path a BLE frame takes.
        val frame = when (val decoded = FrameCodec.decode(raw)) {
            is FrameDecodeResult.Ok -> decoded.frame
            is FrameDecodeResult.Drop -> return Parse.Rejected(decoded.reason.wireName, id)
        }
        if (frame.type != FrameType.BCAST) return Parse.Rejected(DropReason.TYPE.wireName, id)
        val kind = frame.bcastKind
        if (kind != BcastKind.ALERT && kind != BcastKind.STAGE_UPDATE) {
            return Parse.Rejected(REASON_NOT_ANNOUNCEMENT, id)
        }
        val keyId = frame.bcastKeyId ?: 0

        // 2. The same organizer trust decision a broadcast from the air takes.
        when (val verdict = keys.verifyBroadcast(frame)) {
            is BroadcastVerifyResult.Valid -> Unit
            is BroadcastVerifyResult.Invalid -> return Parse.Rejected(verdict.reason.wireName, id)
        }

        // 3. §6.1 expiry / clock skew.
        if (nowSec > 0L) {
            if (nowSec > frame.expiresAt) return Parse.Rejected(DropReason.EXPIRED.wireName, id)
            if (frame.createdAt > nowSec + BleSpec.CLOCK_SKEW_SEC) {
                return Parse.Rejected(DropReason.CLOCK_SKEW.wireName, id)
            }
        }

        val expectedId = frame.msgId.toHex()
        if (id != null && id != expectedId) return Parse.Rejected(REASON_INVALID_SHAPE, id)
        val label = keys.get(keyId)?.label ?: "Organizer #$keyId"
        return Parse.Verified(
            OrgAnnouncement(
                msgId = expectedId,
                keyId = keyId,
                kind = kind,
                createdAtSec = frame.createdAt,
                ttlSec = frame.ttlSec,
                expiresAtSec = frame.expiresAt,
                priority = sanitizePriority(obj.optInt(OrgDeviceJson.KEY_PRIORITY, MIN_PRIORITY)),
                text = frame.bcastBodyText ?: "",
                frameHex = raw.toLowerHex(),
                organizerLabel = label,
            )
        )
    }

    /**
     * Priority as the UI is allowed to use it: `0..2`, and **junk fails to the least alarming state**.
     *
     * Review N1 (ruling): a value above [MAX_PRIORITY] becomes `0` — never the maximum — and anything
     * below [MIN_PRIORITY] is coerced up to `0`. So `255`, `3` and `-7` all lose their emphasis,
     * while a legitimately parsed `0..2` keeps it.
     *
     * Why it matters: priority decides **emphasis only** — nothing rendered, trusted or displayed is
     * taken from this field (what an announcement *says* comes from the signed frame). Clamping a
     * junk byte upward to the maximum is precisely how a malformed or hostile announcement ends up
     * shouting at a crowd, so an unparseable value must fail to the least alarming state, never to
     * the most. The only cost is a missed banner on a value the desk never legitimately produces.
     */
    fun sanitizePriority(raw: Int): Int =
        if (raw > MAX_PRIORITY) MIN_PRIORITY else raw.coerceIn(MIN_PRIORITY, MAX_PRIORITY)

    private fun isHex16(value: String): Boolean =
        value.length == 16 && value.all { it.isDigit() || it in 'a'..'f' }
}

package org.linkup.app.protocol

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * ORG-ANDROID (task `4971d189`): announcements are **signed BCAST frames**, verified through the
 * same decode path as BLE (`docs/ops/ORGANIZER-PLATFORM.md` §5.3 + §7 @ d67ef9d).
 *
 * What is pinned here:
 * - a frame signed by a bundled organizer key is accepted, and its text/kind/key come from the
 *   frame, never from the JSON mirrors;
 * - a tampered payload, an unknown `key_id`, a non-announcement kind, an expired frame or an
 *   unusable `frame_hex` is **dropped** with a stable reason (the caller writes one LOG-v1 event);
 * - `?since=` and `msg_id` dedup mean an announcement is surfaced exactly once;
 * - `priority` 0..2 travels end to end and only `2` asks for a banner.
 */
class OrgAnnouncementTest {

    private val orgSeed = ByteArray(32) { (0x40 + it).toByte() }
    private val otherSeed = ByteArray(32) { (0x80 + it).toByte() }
    private val orgPub = Ed25519Crypto.publicKeyFromSeed(orgSeed)
    private val orgStore = OrgKeyStore(listOf(OrganizerKey(1, orgPub, "Organizer #1")))

    private val createdAt = 1_797_099_900L

    private fun announce(
        body: String = "Gate 3 is closed, use Gate 4",
        kind: BcastKind = BcastKind.ALERT,
        seed: ByteArray = orgSeed,
        keyId: Int = 1,
        at: Long = createdAt,
        ttlSec: Int = 1_800,
        msgIdHex: String = "a1b2c3d4e5f60708",
    ): LinkUpFrame {
        val engine = RelayEngine(
            ownUserId = Bytes8.fromHex("d4d4d4d4d4d4d4d4"),
            orgKeyStore = orgStore,
            clockSec = { at },
        )
        return engine.originateSignedBroadcast(
            keyId = keyId,
            seed32 = seed,
            kind = kind,
            bodyUtf8 = body,
            ttlSec = ttlSec,
            nowSec = at,
            msgId = Bytes8.fromHex(msgIdHex),
        )
    }

    private fun item(
        frame: LinkUpFrame,
        priority: Int? = null,
        msgIdOverride: String? = null,
        frameHexOverride: String? = null,
    ): JSONObject {
        val obj = JSONObject()
            .put("msg_id", msgIdOverride ?: frame.msgId.toHex())
            .put("kind", if (frame.bcastKind == BcastKind.STAGE_UPDATE) "stage_update" else "alert")
            .put("key_id", frame.bcastKeyId ?: 0)
            .put("created_at", frame.createdAt)
            .put("ttl_sec", frame.ttlSec)
            .put("frame_hex", frameHexOverride ?: FrameCodec.encode(frame).toLowerHex())
        if (priority != null) obj.put("priority", priority)
        return obj
    }

    private fun page(items: List<JSONObject>, sinceSec: Long = 0L, seen: Set<String> = emptySet(), nowSec: Long = 0L) =
        OrgAnnouncementFeed.decodePage(
            body = JSONObject().put("server_time", createdAt).put("announcements", JSONArray(items)),
            keys = orgStore,
            sinceSec = sinceSec,
            seenIds = seen,
            nowSec = nowSec,
        )

    @Test
    fun signedAnnouncementFrameIsAccepted() {
        val frame = announce()
        val page = page(listOf(item(frame, priority = 1), item(frame, priority = 0, msgIdOverride = null)
            .put("audience", JSONObject().put("kind", "all").put("zone_ids", JSONArray()))
            .put("title", "unknown key, tolerated")))
        // Two identical msg_ids: the second one is a duplicate, so exactly one announcement.
        assertEquals(1, page.announcements.size)
        assertTrue(page.responded)
        val announcement = page.announcements[0]
        assertEquals("a1b2c3d4e5f60708", announcement.msgId)
        assertEquals(1, announcement.keyId)
        assertEquals(BcastKind.ALERT, announcement.kind)
        assertEquals("Gate 3 is closed, use Gate 4", announcement.text)
        assertEquals(createdAt, announcement.createdAtSec)
        assertEquals(1_800, announcement.ttlSec)
        assertEquals(createdAt + 1_800, announcement.expiresAtSec)
        assertEquals("Organizer #1", announcement.organizerLabel)
        assertEquals(1, announcement.priority)
        assertEquals(createdAt, page.nextSinceSec)
        assertTrue(page.rejections.any { it.reason == OrgAnnouncementFeed.REASON_DUPLICATE })
    }

    @Test
    fun stageUpdateAnnouncementKeepsItsJsonBody() {
        val body = """{"stage":"Main","act":"Band","next":"Other","queue_min":12,"crowd":3}"""
        val frame = announce(body = body, kind = BcastKind.STAGE_UPDATE)
        val page = page(listOf(item(frame)))
        assertEquals(1, page.announcements.size)
        assertEquals(BcastKind.STAGE_UPDATE, page.announcements[0].kind)
        assertEquals(body, page.announcements[0].text)
    }

    /** A tampered payload keeps `src_id` but breaks the signature: dropped, never displayed. */
    @Test
    fun tamperedSignatureIsRejected() {
        val raw = FrameCodec.encode(announce())
        raw[BleSpec.HEADER_SIZE + 3] = (raw[BleSpec.HEADER_SIZE + 3] + 1).toByte()
        val page = page(listOf(item(announce(), frameHexOverride = raw.toLowerHex())))
        assertTrue(page.announcements.isEmpty())
        assertEquals(1, page.rejections.size)
        assertEquals(DropReason.BAD_SIGNATURE.wireName, page.rejections[0].reason)
    }

    @Test
    fun unknownOrganizerKeyIsRejected() {
        val frame = announce(keyId = 2)
        val page = page(listOf(item(frame)))
        assertTrue(page.announcements.isEmpty())
        assertEquals(DropReason.UNKNOWN_KEY.wireName, page.rejections[0].reason)
    }

    /** A frame signed by a key we do not have (src_id mismatch) is rejected too. */
    @Test
    fun frameFromAnUnregisteredSeedIsRejected() {
        val frame = announce(seed = otherSeed, keyId = 1)
        val page = page(listOf(item(frame)))
        assertTrue(page.announcements.isEmpty())
        assertEquals(DropReason.ORGANIZER_SOURCE.wireName, page.rejections[0].reason)
    }

    /** Only ALERT / STAGE_UPDATE are announcements: a REPORT frame is not one. */
    @Test
    fun nonAnnouncementFrameIsRejected() {
        val report = ReportProtocol.buildReportFrame(
            seed32 = orgSeed,
            msgId = Bytes8.fromHex("0011223344556677"),
            createdAt = createdAt,
            category = ReportCategory.MEDICAL,
            lat = 43.971234,
            lon = 28.633210,
        )
        val page = page(listOf(item(report)))
        assertTrue(page.announcements.isEmpty())
        assertEquals(OrgAnnouncementFeed.REASON_NOT_ANNOUNCEMENT, page.rejections[0].reason)
    }

    @Test
    fun expiredAndFutureFramesAreRejected() {
        val frame = announce(ttlSec = 300)
        val expired = page(listOf(item(frame)), nowSec = createdAt + 301L)
        assertTrue(expired.announcements.isEmpty())
        assertEquals(DropReason.EXPIRED.wireName, expired.rejections[0].reason)

        val skewed = page(listOf(item(frame)), nowSec = createdAt - (BleSpec.CLOCK_SKEW_SEC + 1L))
        assertTrue(skewed.announcements.isEmpty())
        assertEquals(DropReason.CLOCK_SKEW.wireName, skewed.rejections[0].reason)

        val fresh = page(listOf(item(frame)), nowSec = createdAt + 1L)
        assertEquals(1, fresh.announcements.size)
    }

    /** `?since=` dedup: the same page polled again yields nothing new. */
    @Test
    fun sinceCursorDedupsRepeatedPolls() {
        val frame = announce()
        val first = page(listOf(item(frame)), sinceSec = 0L)
        assertEquals(1, first.announcements.size)

        val second = page(listOf(item(frame)), sinceSec = first.nextSinceSec)
        assertTrue(second.announcements.isEmpty())
        assertEquals(OrgAnnouncementFeed.REASON_STALE, second.rejections[0].reason)
        // The cursor never goes backwards, so a stale page cannot loop.
        assertEquals(first.nextSinceSec, second.nextSinceSec)

        val third = page(listOf(item(frame)), sinceSec = 0L, seen = setOf("a1b2c3d4e5f60708"))
        assertTrue(third.announcements.isEmpty())
        assertEquals(OrgAnnouncementFeed.REASON_DUPLICATE, third.rejections[0].reason)
    }

    @Test
    fun brokenItemsAreRejectedWithStableReasons() {
        val frame = announce()
        val invalidHex = page(listOf(item(frame, frameHexOverride = "zz11")))
        assertEquals(OrgAnnouncementFeed.REASON_FRAME_HEX_INVALID, invalidHex.rejections[0].reason)

        val missingFrame = page(listOf(JSONObject().put("msg_id", "a1b2c3d4e5f60708")))
        assertEquals(OrgAnnouncementFeed.REASON_FRAME_HEX_INVALID, missingFrame.rejections[0].reason)

        val mismatchedId = page(listOf(item(frame, msgIdOverride = "ffffffffffffffff")))
        assertEquals(OrgAnnouncementFeed.REASON_INVALID_SHAPE, mismatchedId.rejections[0].reason)

        val notJson = OrgAnnouncementFeed.decodePage(null, orgStore, 0L)
        assertFalse(notJson.responded)
        assertTrue(notJson.announcements.isEmpty())
    }

    /** `priority` 0..2 travels end to end; only 2 raises a banner; junk is treated as 0. */
    @Test
    fun priorityZeroToTwoDecidesTheBanner() {
        val frame = announce()
        assertEquals(0, page(listOf(item(frame))).announcements[0].priority)
        assertEquals(0, page(listOf(item(frame, priority = 0))).announcements[0].priority)
        assertEquals(1, page(listOf(item(frame, priority = 1))).announcements[0].priority)
        val urgent = page(listOf(item(frame, priority = 2))).announcements[0]
        assertEquals(2, urgent.priority)
        assertTrue(urgent.wantsBanner)
        assertFalse(page(listOf(item(frame, priority = 1))).announcements[0].wantsBanner)

        // Review N1 (ruling): junk priority must fail to the LEAST alarming state, never the most.
        // 255 / 9 / 3 all become 0 (no banner) and -1 / -7 clamp up to 0; only a legitimate 0..2
        // keeps its emphasis. Nothing rendered is taken from this field — it is emphasis only.
        assertEquals(0, page(listOf(item(frame, priority = 9))).announcements[0].priority)
        assertEquals(0, page(listOf(item(frame, priority = 255))).announcements[0].priority)
        assertEquals(0, page(listOf(item(frame, priority = 3))).announcements[0].priority)
        assertEquals(0, page(listOf(item(frame, priority = -1))).announcements[0].priority)
        assertEquals(0, OrgAnnouncementFeed.sanitizePriority(255))
        assertEquals(0, OrgAnnouncementFeed.sanitizePriority(3))
        assertEquals(0, OrgAnnouncementFeed.sanitizePriority(Int.MAX_VALUE))
        assertEquals(0, OrgAnnouncementFeed.sanitizePriority(-7))
        assertEquals(0, OrgAnnouncementFeed.sanitizePriority(Int.MIN_VALUE))
        // …and a legitimate value keeps exactly what the desk sent.
        assertEquals(2, OrgAnnouncementFeed.sanitizePriority(2))
        assertEquals(1, OrgAnnouncementFeed.sanitizePriority(1))
        assertEquals(0, OrgAnnouncementFeed.sanitizePriority(0))
        assertEquals(OrgAnnouncementFeed.MAX_PRIORITY, 2)
    }

    /** The JSON mirrors are convenience only: the frame is the authoritative value. */
    @Test
    fun frameWinsOverTheJsonMirrors() {
        val frame = announce()
        val lying = item(frame)
            .put("kind", "stage_update")
            .put("key_id", 7)
            .put("created_at", createdAt + 5_000L)
            .put("ttl_sec", 60)
        val page = page(listOf(lying))
        val announcement = page.announcements.single()
        assertEquals(BcastKind.ALERT, announcement.kind)
        assertEquals(1, announcement.keyId)
        assertEquals(createdAt, announcement.createdAtSec)
        assertEquals(1_800, announcement.ttlSec)
    }
}

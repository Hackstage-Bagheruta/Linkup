package org.linkup.app.protocol

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * ORG-ANDROID (task `4971d189`): the JSON contract of the frozen `/device/v1` routes
 * (`docs/ops/ORGANIZER-PLATFORM.md` §5 @ d67ef9d), pinned key by key.
 *
 * The point of these tests is that the *wire shape* cannot drift: a field rename, a float coordinate,
 * a severity/note/photo field or a category outside `0..9` fails here rather than on the desk.
 */
class OrgDeviceJsonTest {

    private val reportRow = JSONObject()
        .put("report_id", "0123456789abcdef")
        .put("category", 1)
        .put("lat", "43.971234")
        .put("lon", "28.633210")
        .put("created_at", 1_797_099_800L)
        .put("expires_at", 1_797_101_600L)
        .put("yes", 4)
        .put("no", 0)
        .put("status", "escalated")

    /** `POST /device/v1/frames` answers `{accepted, msg_id}`; nothing else is required. */
    @Test
    fun postFrameResponseUsesAcceptedAndMsgIdKeys() {
        val ok = OrgDeviceJson.parsePostFrameResponse("""{"accepted":true,"msg_id":"aabbccddeeff0011"}""")
        assertTrue(ok.accepted)
        assertEquals("aabbccddeeff0011", ok.msgId)
        assertNull(ok.reason)

        val rejected = OrgDeviceJson.parsePostFrameResponse("""{"accepted":false,"reason":"bad_signature"}""")
        assertFalse(rejected.accepted)
        assertEquals("bad_signature", rejected.reason)

        // Unknown keys are tolerated end to end (§5 "tolerate unknown keys").
        val withExtra = OrgDeviceJson.parsePostFrameResponse(
            """{"accepted":true,"msg_id":"aabbccddeeff0011","server_time":1,"trace_id":"x"}"""
        )
        assertTrue(withExtra.accepted)
        assertEquals("aabbccddeeff0011", withExtra.msgId)

        assertEquals("invalid_json", OrgDeviceJson.parsePostFrameResponse("<html>").reason)
    }

    /** The request body is exactly `{"frame":"<hex>"}` — the signed bytes, verbatim. */
    @Test
    fun postFrameRequestBodyIsOnlyTheFrameHex() {
        val frame = ByteArray(6) { 0xAB.toByte() }
        val body = JSONObject(OrgDeviceJson.encodePostFrame(frame))
        assertEquals(1, body.length())
        assertEquals("abababababab", body.getString(OrgDeviceJson.KEY_FRAME))
        assertEquals("/device/v1/frames", OrgDeviceJson.PATH_FRAMES)
    }

    @Test
    fun activeReportsUsesTheFrozenKeysAndSixDecimalStrings() {
        val root = JSONObject()
            .put("server_time", 1_797_100_000L)
            .put("reports", org.json.JSONArray().put(reportRow))
            .put("frames", org.json.JSONArray().put("00"))
        // A frame shorter than a header is not a frame: skipped, not fatal.
        val view = OrgDeviceJson.parseActiveReports(root)
        assertEquals(1_797_100_000L, view.serverTime)
        assertEquals(1, view.reports.size)
        val row = view.reports[0]
        assertEquals("0123456789abcdef", row.reportId)
        assertEquals(1, row.category)
        assertEquals("43.971234", row.lat)
        assertEquals("28.633210", row.lon)
        assertEquals(1_797_099_800L, row.createdAt)
        assertEquals(1_797_101_600L, row.expiresAt)
        assertEquals(4, row.yes)
        assertEquals(0, row.no)
        assertEquals("escalated", row.status)
        assertTrue(view.frames.isEmpty())
    }

    /** LOW-6 §3: `category` is an integer 0..9. 10..255 (and anything non-numeric) is dropped. */
    @Test
    fun categoriesOutsideZeroToNineAreDropped() {
        for (code in 10..255) {
            val row = JSONObject(reportRow.toString()).put("category", code)
            assertNull("category $code must be dropped", OrgDeviceJson.parseServerReport(row))
        }
        for (code in 0..9) {
            val row = JSONObject(reportRow.toString()).put("category", code)
            assertNotNull("category $code must be kept", OrgDeviceJson.parseServerReport(row))
            assertEquals(code, OrgDeviceJson.parseServerReport(row)!!.category)
        }
        // A string category is not the frozen shape either (no id strings on the wire).
        val stringy = JSONObject(reportRow.toString()).put("category", "medical")
        assertNull(OrgDeviceJson.parseServerReport(stringy))
    }

    /** Coordinates are 6-decimal strings; a float or a different precision drifts and is refused. */
    @Test
    fun coordinatesMustBeSixDecimalStrings() {
        assertTrue(OrgDeviceJson.isSixDecimalCoordinate("43.971234"))
        assertTrue(OrgDeviceJson.isSixDecimalCoordinate("28.633210"))
        assertFalse(OrgDeviceJson.isSixDecimalCoordinate("43.9712"))
        assertFalse(OrgDeviceJson.isSixDecimalCoordinate("43.9712345"))
        assertFalse(OrgDeviceJson.isSixDecimalCoordinate(""))
        assertFalse(OrgDeviceJson.isSixDecimalCoordinate("north"))

        val floatRow = JSONObject(reportRow.toString()).put("lat", 43.971234)
        assertNull(OrgDeviceJson.parseServerReport(floatRow))
    }

    /** A row that is missing a mandatory field or is unparsable cannot poison the feed. */
    @Test
    fun brokenRowsAreSkippedAndUnknownKeysTolerated() {
        val good = JSONObject(reportRow.toString()).put("desk_note", "ignored").put("extra", true)
        val badId = JSONObject(reportRow.toString()).put("report_id", "short")
        val noCreated = JSONObject(reportRow.toString()).apply { remove("created_at") }
        val rows = org.json.JSONArray().put(badId).put(noCreated).put(good)
        val view = OrgDeviceJson.parseActiveReports(JSONObject().put("reports", rows))
        assertEquals(1, view.reports.size)
        assertEquals("0123456789abcdef", view.reports[0].reportId)
    }

    /** The outbound `?since=` cursor is a non-negative unix second count. */
    @Test
    fun sinceQueryClampsNegativeCursors() {
        assertEquals("0", OrgDeviceJson.sinceQuery(-5L))
        assertEquals("1797100000", OrgDeviceJson.sinceQuery(1_797_100_000L))
    }

    /** The frame `msg_id` is the idempotency key, read at the header offsets. */
    @Test
    fun frameMsgIdComesFromTheHeader() {
        val raw = ByteArray(40)
        for (i in 6..13) raw[i] = (i - 5).toByte()
        assertEquals("0102030405060708", OrgDeviceJson.frameMsgIdHex(raw))
        assertNull(OrgDeviceJson.frameMsgIdHex(ByteArray(4)))
    }
}

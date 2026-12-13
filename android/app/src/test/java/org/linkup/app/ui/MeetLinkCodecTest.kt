package org.linkup.app.ui

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import org.linkup.app.ble.NotificationPolicy
import org.linkup.app.ble.PairedFriendRecord
import org.linkup.app.map.MeetPreviewMapData
import org.linkup.app.protocol.Bytes8
import java.io.File

/**
 * MEET-1 (3fa322a9): replays every shared vector from `core/meet/traces/meet_link_vectors.json`
 * byte-for-byte, plus PoiMeetingDraftController & nibiru.geojson preview cache tests.
 */
class MeetLinkCodecTest {

    private fun loadRepoFile(relativePath: String): File {
        val candidates = listOf(
            File("../$relativePath"),
            File("../../$relativePath"),
            File(relativePath),
        )
        return candidates.firstOrNull { it.exists() }
            ?: error("Could not locate $relativePath from ${File(".").absolutePath}")
    }

    private fun loadVectors(): JSONObject =
        JSONObject(loadRepoFile("core/meet/traces/meet_link_vectors.json").readText(Charsets.UTF_8))

    @Test
    fun constantsMatchSharedContract() {
        val c = loadVectors().getJSONObject("constants")
        assertEquals(c.getString("scheme"), MeetLinkConstants.SCHEME)
        assertEquals(c.getInt("max_message_bytes"), MeetLinkConstants.MAX_MESSAGE_BYTES)
        assertEquals(c.getString("ellipsis"), MeetLinkConstants.ELLIPSIS)
        assertEquals(c.getInt("max_poi_id_bytes"), MeetLinkConstants.MAX_POI_ID_BYTES)
        val bbox = c.getJSONObject("bbox")
        assertEquals(bbox.getDouble("minLat"), MeetLinkConstants.MIN_LAT, 0.0)
        assertEquals(bbox.getDouble("maxLat"), MeetLinkConstants.MAX_LAT, 0.0)
        assertEquals(bbox.getDouble("minLon"), MeetLinkConstants.MIN_LON, 0.0)
        assertEquals(bbox.getDouble("maxLon"), MeetLinkConstants.MAX_LON, 0.0)
    }

    @Test
    fun formatVectorsMatchByteForByte() {
        val vectors = loadVectors().getJSONArray("format")
        assertEquals(9, vectors.length())
        for (i in 0 until vectors.length()) {
            val v = vectors.getJSONObject(i)
            val id = v.getString("id")
            val inp = v.getJSONObject("input")
            val exp = v.getJSONObject("expected")
            val out = MeetLinkCodec.formatMessage(
                sentence = inp.getString("sentence"),
                poiId = inp.getString("poi"),
                lat = inp.getDouble("lat"),
                lon = inp.getDouble("lon"),
            )
            assertEquals("$id: message", exp.getString("message"), out.message)
            assertEquals("$id: bytes", exp.getInt("bytes"), out.bytes)
            assertEquals("$id: truncated", exp.getBoolean("truncated"), out.truncated)
            assertTrue("$id: <= 280 B", out.bytes <= MeetLinkConstants.MAX_MESSAGE_BYTES)
        }
    }

    @Test
    fun formatErrorVectorsRejectInvalidInputs() {
        val vectors = loadVectors().getJSONArray("format_errors")
        assertEquals(4, vectors.length())
        for (i in 0 until vectors.length()) {
            val v = vectors.getJSONObject(i)
            val id = v.getString("id")
            val inp = v.getJSONObject("input")
            val expectedError = v.getJSONObject("expected").getString("error")
            try {
                MeetLinkCodec.formatMessage(
                    sentence = inp.getString("sentence"),
                    poiId = inp.getString("poi"),
                    lat = inp.getDouble("lat"),
                    lon = inp.getDouble("lon"),
                )
                fail("$id: expected MeetLinkException($expectedError)")
            } catch (e: MeetLinkException) {
                assertEquals("$id: error code", expectedError, e.code)
            }
        }
    }

    @Test
    fun parseVectorsMatchByteForByte() {
        val vectors = loadVectors().getJSONArray("parse")
        assertEquals(15, vectors.length())
        for (i in 0 until vectors.length()) {
            val v = vectors.getJSONObject(i)
            val id = v.getString("id")
            val text = v.getString("text")
            val exp = v.getJSONObject("expected")
            val parsed = MeetLinkCodec.parseMessage(text)
            if (exp.getBoolean("card")) {
                assertNotNull("$id: expected card", parsed)
                assertEquals("$id: sentence", exp.getString("sentence"), parsed!!.sentence)
                assertEquals("$id: poiId", exp.getString("poiId"), parsed.poiId)
                assertEquals("$id: lat", exp.getString("lat"), parsed.lat)
                assertEquals("$id: lon", exp.getString("lon"), parsed.lon)
            } else {
                assertNull("$id: expected plain text", parsed)
            }
        }
    }

    @Test
    fun composerAppendsMeetLinkAndHandlesOutOfBoundsFallback() {
        val friend = PairedFriendRecord(Bytes8.fromHex("0102030405060708"), "Ana", 1000L)
        val friends = listOf(friend)
        val target = PoiMeetingTarget("stage-main", "Main Stage", 43.96585, 28.64305)
        val controller = PoiMeetingDraftController("Main Stage", target)
        controller.selectedFriendId = friend.userId
        assertTrue(controller.requestConfirmation(friends))

        var sentText: String? = null
        assertTrue(
            controller.confirmAndSend(friends) { _, text ->
                sentText = text
                true
            },
        )
        assertEquals(
            "Meet at Main Stage?\nlinkup://meet?poi=stage-main&lat=43.965850&lon=28.643050",
            sentText,
        )

        // Out-of-bounds target falls back cleanly to plain sentence (no link appended)
        val badTarget = PoiMeetingTarget("stage-main", "Main Stage", 44.4268, 26.1025)
        val fallbackCtrl = PoiMeetingDraftController("Main Stage", badTarget)
        fallbackCtrl.selectedFriendId = friend.userId
        assertTrue(fallbackCtrl.requestConfirmation(friends))
        var fallbackSent: String? = null
        assertTrue(
            fallbackCtrl.confirmAndSend(friends) { _, text ->
                fallbackSent = text
                true
            },
        )
        assertEquals("Meet at Main Stage?", fallbackSent)
        assertFalse(fallbackSent!!.contains("linkup://meet?"))
    }

    @Test
    fun previewMapDataLoadsNibiruGeoJsonAndFindsStagePoi() {
        val raw = loadRepoFile("fixtures/map/nibiru.geojson").readText(Charsets.UTF_8)
        val data = MeetPreviewMapData.fromGeoJson(raw)
        assertTrue(data.polygons.isNotEmpty())
        assertTrue(data.lines.isNotEmpty())
        assertEquals("Main Stage", data.labelForPoi("stage-main"))
        assertEquals("Garden Stage", data.labelForPoi("stage-garden"))
    }

    @Test
    fun notificationPreviewHidesMeetLinkAndShowsMeetingPointForLinkOnly() {
        val withSentence = "Meet at Main Stage?\nlinkup://meet?poi=stage-main&lat=43.965850&lon=28.643050"
        assertEquals("Meet at Main Stage?", NotificationPolicy.formatMessagePreview(withSentence, hidePreview = false))
        assertEquals("New message", NotificationPolicy.formatMessagePreview(withSentence, hidePreview = true))

        val linkOnly = "linkup://meet?poi=stage-main&lat=43.965850&lon=28.643050"
        assertEquals("Meeting point", NotificationPolicy.formatMessagePreview(linkOnly, hidePreview = false))
    }
}

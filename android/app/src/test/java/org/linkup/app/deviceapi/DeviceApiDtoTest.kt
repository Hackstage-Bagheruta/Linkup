package org.linkup.app.deviceapi

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * DEVICE-API: the DTOs must be the server's shapes, not the client's opinion of them.
 *
 * The oracle here is `fixtures/reports/report_vectors.json`'s `server` section, which is the same file
 * `server/org/server.test.mjs` and `core/reports/report.test.mjs` replay, plus the literal bodies in
 * `server/org/server.mjs`. If a field name drifts, these tests fail before a phone ever posts.
 */
class DeviceApiDtoTest {

    private fun vectors(): JSONObject {
        val stream = javaClass.classLoader!!.getResourceAsStream("report_vectors.json")
            ?: error("Missing test resource report_vectors.json")
        return JSONObject(stream.bufferedReader(Charsets.UTF_8).use { it.readText() })
    }

    @Test
    fun getActiveVectorBodyParsesFieldForField() {
        val server = vectors().getJSONObject("server")
        val expected = server.getJSONObject("get_active_response")
        val parsed = DeviceApiJson.readActiveReports(expected.toString())
        assertNotNull("the GET /device/v1/reports/active body must parse verbatim", parsed)
        parsed!!

        assertEquals(expected.getLong("server_time"), parsed.serverTime)
        assertEquals(expected.getJSONArray("reports").length(), parsed.reports.size)
        assertEquals(expected.getJSONArray("frames").length(), parsed.frames.size)

        val wantRow = expected.getJSONArray("reports").getJSONObject(0)
        val gotRow = parsed.reports[0]
        assertEquals(wantRow.getString("report_id"), gotRow.reportId)
        assertEquals(wantRow.getInt("category"), gotRow.category)
        // §6: lat/lon are 6-decimal STRINGS on the wire and are never re-rounded on the phone.
        assertEquals(wantRow.getString("lat"), gotRow.lat)
        assertEquals(wantRow.getString("lon"), gotRow.lon)
        assertEquals("43.965850", gotRow.lat)
        assertEquals("28.643050", gotRow.lon)
        assertEquals(wantRow.getLong("created_at"), gotRow.createdAt)
        assertEquals(wantRow.getLong("expires_at"), gotRow.expiresAt)
        assertEquals(wantRow.getInt("yes"), gotRow.yes)
        assertEquals(wantRow.getInt("no"), gotRow.no)
        assertEquals("active", gotRow.status)

        val firstFrameHex = expected.getJSONArray("frames").getString(0)
        assertEquals(firstFrameHex, parsed.frames[0].toLowerHexForTest())
    }

    @Test
    fun getActiveRejectsAnUnknownLifecycleWordAndKeepsDocumentedOnes() {
        // The device route's `status` is the LOW-6 lifecycle; anything else is not that contract.
        for (word in listOf("active", "escalated", "resolved", "expired")) {
            val body = activeBody(status = word)
            assertNotNull("$word is a documented lifecycle word", DeviceApiJson.readActiveReports(body))
        }
        for (word in listOf("dismissed", "new", "ack", "ACTIVE", "")) {
            // `dismissed`/`new`/`ack` belong to the DESK workflow field, not to the device route.
            assertNull("$word is not a device-route lifecycle word", DeviceApiJson.readActiveReports(activeBody(word)))
        }
    }

    private fun activeBody(status: String): String = """
        {"server_time": 1797100120, "reports": [{
          "report_id": "bf01a55f0f3e164a", "category": 1,
          "lat": "43.965850", "lon": "28.643050",
          "created_at": 1797100000, "expires_at": 1797101800,
          "yes": 1, "no": 0, "status": "$status"
        }], "frames": []}
    """.trimIndent()

    @Test
    fun postFrameVectorsParseAsAccepts() {
        val server = vectors().getJSONObject("server")
        val accepted = DeviceApiJson.readFrameAccepted(server.getJSONObject("post_frame_response").toString())
        assertNotNull(accepted)
        assertEquals("bf01a55f0f3e164a", accepted!!.msgId)
        assertFalse(accepted.duplicate)
        assertFalse(accepted.pending)

        // server.mjs report branch: a re-post is an idempotent accept with duplicate:true.
        val dup = DeviceApiJson.readFrameAccepted("""{"accepted": true, "msg_id": "bf01a55f0f3e164a", "duplicate": true}""")
        assertTrue(dup!!.duplicate)

        // vote branch, unknown report yet -> pending
        val pending = DeviceApiJson.readFrameAccepted("""{"accepted": true, "msg_id": "0011223344556677", "pending": true}""")
        assertTrue(pending!!.pending)

        // vote branch, known report -> counted tally
        val counted = DeviceApiJson.readFrameAccepted(
            """{"accepted": true, "msg_id": "0011223344556677", "yes": 4, "no": 1, "status": "escalated", "counted": true}"""
        )!!
        assertEquals(4, counted.yes)
        assertEquals(1, counted.no)
        assertEquals("escalated", counted.status)
        assertEquals(true, counted.counted)

        // "a refusal is not an accept", whatever else the body says
        assertNull(DeviceApiJson.readFrameAccepted("""{"accepted": false, "reason": "signature"}"""))
        assertNull(DeviceApiJson.readFrameAccepted("not json at all"))
    }

    @Test
    fun enrollRequestIsTheDocumented56ByteTimedPreimage() {
        val pubkey = ByteArray(32) { it.toByte() }
        val ts = 1797100000L
        val preimage = DeviceEnrollment.timedSignedBytes(ts, pubkey)

        assertEquals(56, preimage.size)
        assertEquals(
            "linkup-org-enroll-v1",
            String(preimage.copyOfRange(0, 20), Charsets.US_ASCII),
        )
        // u32 BE at offset 20, exactly as server.mjs writes it with `writeUInt32BE(ts >>> 0)`.
        assertEquals(ts, readUInt32Be(preimage, 20))
        assertEquals(pubkey.toList(), preimage.copyOfRange(24, 56).toList())

        // The body carries those three fields and nothing else.
        val json = DeviceEnrollRequest("ab".repeat(32), ts, "cd".repeat(64)).toJson()
        assertEquals(setOf("install_pubkey", "ts", "sig"), json.keys().asSequence().toSet())
        assertEquals(ts, json.getLong("ts"))
        assertEquals(32 * 2, json.getString("install_pubkey").length)
        assertEquals(64 * 2, json.getString("sig").length)
    }

    @Test
    fun enrollResponseNeverMintsAnOpaqueToken() {
        val pk = "ab".repeat(32)
        val parsed = DeviceEnrollResponse.parse(
            """{"enrolled": true, "install_pubkey": "$pk", "device_token": "$pk", "token_kind": "install_pubkey"}"""
        )
        assertNotNull(parsed)
        assertTrue(parsed!!.enrolled)
        assertTrue("the bearer IS the install pubkey", parsed.bearerIsInstallPubkey)
        assertEquals(pk, parsed.deviceTokenHex)

        // `token_kind` may only claim what it is; a token-shaped credential is not this contract.
        val opaque = DeviceEnrollResponse.parse(
            """{"enrolled": true, "install_pubkey": "$pk", "device_token": "${"ff".repeat(32)}", "token_kind": "opaque"}"""
        )
        assertFalse(opaque!!.bearerIsInstallPubkey)

        // A refusal has no install_pubkey, so there is nothing to parse.
        assertNull(DeviceEnrollResponse.parse("""{"error": "bad_signature"}"""))
        assertNull(DeviceEnrollResponse.parse("""{"error": "ts_out_of_range"}"""))
        assertNull(DeviceEnrollResponse.parse(""))
    }

    @Test
    fun announcementsParseOnlyTheServerFieldsAndKeepTheSignedFrame() {
        val body = """
            {"server_time": 1797100120, "announcements": [{
              "id": "aabbccddeeff0011", "msg_id": "aabbccddeeff0011", "kind": "announcement",
              "key_id": 1, "created_at": 1797100000, "ttl_sec": 1800, "expires_ts": 1797101800,
              "title": "Gate 3 closed", "body": "Use gate 4", "priority": 2,
              "audience": {"kind": "all", "zone_ids": []},
              "frame_hex": "0103aa", "signed_frame_b64": "AQOq"
            }]}
        """.trimIndent()
        val parsed = DeviceApiJson.readAnnouncements(body)
        assertNotNull(parsed)
        val a = parsed!!.announcements.single()
        assertEquals("aabbccddeeff0011", a.msgIdHex)
        assertEquals(1, a.keyId)
        assertEquals(1797101800L, a.expiresAtSec)
        assertEquals("0103aa", a.frameHex)
        assertEquals(2, a.priority)

        // An announcement without a verifiable frame is skipped: the app never renders server text.
        val noFrame = """{"server_time": 1, "announcements": [{"msg_id": "x", "title": "hi", "body": "there"}]}"""
        assertTrue(DeviceApiJson.readAnnouncements(noFrame)!!.announcements.isEmpty())
    }

    /**
     * `ORGANIZER-PLATFORM-CONFORMANCE.md` §8.3 records that the DEPLOYED server omits `server_time` on
     * `GET /device/v1/announcements`. §5.3 pins it, but it is cosmetic on this route: dropping the whole
     * feed over a missing clock would lose announcements that verify perfectly, which is exactly the bug
     * ANNOUNCE-ANDROID exists to fix. Missing clock must degrade to 0, not to "no announcements".
     */
    @Test
    fun announcementsSurviveAMissingServerClock() {
        val body = """
            {"announcements": [{
              "msg_id": "00112233aabbccdd", "kind": "alert", "key_id": 1,
              "created_at": 1797100000, "expires_ts": 1797101800,
              "title": "Gate 3 closed", "body": "Use gate 4",
              "frame_hex": "0103aa"
            }]}
        """.trimIndent()
        val parsed = DeviceApiJson.readAnnouncements(body)
        assertNotNull("a missing cosmetic server_time must not discard the feed", parsed)
        assertEquals(0L, parsed!!.serverTime)
        assertEquals("0103aa", parsed.announcements.single().frameHex)
    }

    /** `priority` is an integer `0..2` in the server's rows, and null when the server omits it. */
    @Test
    fun announcementPriorityIsTheServersIntegerOrNull() {
        val withPriority = """{"server_time": 1, "announcements": [{"msg_id": "a", "priority": 0, "frame_hex": "0103aa"}]}"""
        assertEquals(0, DeviceApiJson.readAnnouncements(withPriority)!!.announcements.single().priority)

        val without = """{"server_time": 1, "announcements": [{"msg_id": "a", "frame_hex": "0103aa"}]}"""
        assertNull(DeviceApiJson.readAnnouncements(without)!!.announcements.single().priority)
    }

    @Test
    fun pathsAreTheServersOwnRouteNames() {
        assertEquals("/device/v1/enroll", DeviceApiPaths.ENROLL)
        assertEquals("/device/v1/frames", DeviceApiPaths.FRAMES)
        assertEquals("/device/v1/reports/active", DeviceApiPaths.REPORTS_ACTIVE)
        assertEquals("/device/v1/reports/active?since=0", DeviceApiPaths.reportsActiveSince(0))
        assertEquals("/device/v1/reports/active?since=1797100000", DeviceApiPaths.reportsActiveSince(1797100000))
        assertEquals("/device/v1/reports/active?since=0", DeviceApiPaths.reportsActiveSince(-5))
    }

    @Test
    fun errorVocabularyIsReadVerbatimAndNeverInvented() {
        assertEquals("signature", DeviceApiJson.errorCode("""{"error": "signature"}"""))
        assertEquals("frame_hex_invalid", DeviceApiJson.errorCode("""{"error": "frame_hex_invalid", "reason": "length"}"""))
        assertEquals("rate_limited", DeviceApiJson.errorCode("""{"error": "rate_limited"}"""))
        assertEquals("unauthorized", DeviceApiJson.errorCode("""{"error": "unauthorized"}"""))
        assertEquals("own_report", DeviceApiJson.errorCode("""{"error": "own_report", "msg_id": "bf01a55f0f3e164a"}"""))
        assertNull(DeviceApiJson.errorCode("""{"accepted": true, "msg_id": "bf01a55f0f3e164a"}"""))
        assertNull(DeviceApiJson.errorCode("<html>502</html>"))
        assertNotEquals("", DeviceApiJson.errorCode("""{"error": "expired"}"""))
    }

    private fun readUInt32Be(bytes: ByteArray, off: Int): Long =
        ((bytes[off].toLong() and 0xff) shl 24) or
            ((bytes[off + 1].toLong() and 0xff) shl 16) or
            ((bytes[off + 2].toLong() and 0xff) shl 8) or
            (bytes[off + 3].toLong() and 0xff)

    private fun ByteArray.toLowerHexForTest(): String =
        joinToString("") { "%02x".format(it) }
}

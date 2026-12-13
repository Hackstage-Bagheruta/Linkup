package org.linkup.app.protocol

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * ORG-ANDROID (task `4971d189`): the report surface's numeric contract and its GPS gate.
 *
 * Two invariants are pinned here, both from LOW-6 §3/§2.2 and restated by
 * `docs/ops/ORGANIZER-PLATFORM.md` §8.2 @ d67ef9d:
 *
 * 1. **exactly ten categories, integer codes `0..9`**, in the frozen order; `10..255` is dropped
 *    everywhere (frame decode, server row, UI list). The id strings are UI labels, never a wire value.
 * 2. **the position is the phone's own GPS fix at 1e-6 inside the festival bbox**
 *    `lat 43.945..43.985`, `lon 28.610..28.665` (inclusive), and it must be fresh (<= 2 min). There
 *    is no severity, no note, no photo and no coarse/opt-in position: nothing else is accepted.
 */
class OrgReportSurfaceTest {

    private val expectedOrder = listOf(
        0 to "overcrowding",
        1 to "medical",
        2 to "fight",
        3 to "lost_person",
        4 to "fire_smoke",
        5 to "blocked_exit",
        6 to "toilets_unusable",
        7 to "no_water",
        8 to "spill_flooding",
        9 to "long_queue",
    )

    @Test
    fun exactlyTenCategoriesInFrozenOrder() {
        assertEquals(10, ReportCategory.entries.size)
        for ((code, id) in expectedOrder) {
            val category = ReportCategory.fromCode(code)
            assertNotNull("missing category $code", category)
            assertEquals(id, category!!.id)
            // Threshold + TTL are LOW-6 §3 values, not a client choice.
            assertTrue(category.threshold > 0)
            assertTrue(category.ttlSec > 0)
        }
    }

    @Test
    fun codesTenTo255AreRejectedEverywhere() {
        for (code in 10..255) {
            assertNull("category $code must not map", ReportCategory.fromCode(code))
            val row = JSONObject()
                .put("report_id", "0123456789abcdef")
                .put("category", code)
                .put("lat", "43.971234")
                .put("lon", "28.633210")
                .put("created_at", 1_797_099_800L)
                .put("expires_at", 1_797_101_600L)
                .put("yes", 1)
                .put("no", 0)
                .put("status", "active")
            assertNull("server row with category $code must be dropped", OrgDeviceJson.parseServerReport(row))
        }
    }

    /** The bbox gate is inclusive on all four edges and absolute outside them. */
    @Test
    fun bboxGateIsInclusiveOnTheEdges() {
        assertEquals(43.945, ReportConstants.MIN_LAT, 0.0)
        assertEquals(43.985, ReportConstants.MAX_LAT, 0.0)
        assertEquals(28.610, ReportConstants.MIN_LON, 0.0)
        assertEquals(28.665, ReportConstants.MAX_LON, 0.0)

        assertTrue(ReportProtocol.inBounds(43.945, 28.610))
        assertTrue(ReportProtocol.inBounds(43.985, 28.665))
        assertTrue(ReportProtocol.inBounds(43.971234, 28.633210))

        assertFalse(ReportProtocol.inBounds(43.944999, 28.633210))
        assertFalse(ReportProtocol.inBounds(43.985001, 28.633210))
        assertFalse(ReportProtocol.inBounds(43.971234, 28.609999))
        assertFalse(ReportProtocol.inBounds(43.971234, 28.665001))
        // Microdegrees are half-away-from-zero, matching core/reports/report.mjs.
        assertEquals(43_971_234, ReportProtocol.toMicro(43.971234))
        assertEquals(-28_633_210, ReportProtocol.toMicro(-28.633210))
    }

    /** The surface is disabled with a specific reason — never silently absent, never guessy. */
    @Test
    fun fixStateExplainsWhyTheSurfaceIsDisabled() {
        val now = 1_797_100_000_000L
        assertEquals(
            ReportProtocol.ReportFixState.NO_PERMISSION,
            ReportProtocol.classifyReportFix(false, 43.971234, 28.633210, now - 1_000L, now),
        )
        assertEquals(
            ReportProtocol.ReportFixState.WAITING_FOR_GPS,
            ReportProtocol.classifyReportFix(true, null, null, null, now),
        )
        // Stale (older than the 2-minute window) counts as no fix.
        assertEquals(
            ReportProtocol.ReportFixState.WAITING_FOR_GPS,
            ReportProtocol.classifyReportFix(
                true, 43.971234, 28.633210, now - (ReportConstants.FRESH_GPS_MAX_AGE_MS + 1_000L), now,
            ),
        )
        assertEquals(
            ReportProtocol.ReportFixState.OUTSIDE_VENUE,
            ReportProtocol.classifyReportFix(true, 44.500000, 26.100000, now - 1_000L, now),
        )
        assertEquals(
            ReportProtocol.ReportFixState.OK,
            ReportProtocol.classifyReportFix(true, 43.971234, 28.633210, now - 1_000L, now),
        )
    }

    /** A REPORT frame is category + own fix only: the encoder refuses a position outside the bbox. */
    @Test
    fun reportFrameEncodesOnlyCategoryAndFix() {
        val seed = ByteArray(32) { it.toByte() }
        val msgId = Bytes8.fromHex("0011223344556677")
        val frame = ReportProtocol.buildReportFrame(
            seed32 = seed,
            msgId = msgId,
            createdAt = 1_797_099_800L,
            category = ReportCategory.MEDICAL,
            lat = 43.971234,
            lon = 28.633210,
        )
        assertEquals(44, frame.payload.size)
        assertEquals(0, frame.payload[0].toInt() and 0xFF)                 // key_id 0 = self-signed
        assertEquals(ReportConstants.KIND_REPORT.toInt(), frame.payload[1].toInt())
        assertEquals(ReportConstants.PAYLOAD_VERSION.toInt(), frame.payload[2].toInt())
        assertEquals(ReportCategory.MEDICAL.code, frame.payload[3].toInt() and 0xFF)
        assertEquals(ReportCategory.MEDICAL.ttlSec, frame.ttlSec)

        var threw = false
        try {
            ReportProtocol.buildReportFrame(seed, msgId, 1_797_099_800L, ReportCategory.MEDICAL, 44.5, 26.1)
        } catch (_: IllegalArgumentException) {
            threw = true
        }
        assertTrue("outside-bbox report must be refused", threw)
    }

    /** Only the three LOW-6 report frames are sync frames; an ALERT is not one. */
    @Test
    fun onlyReportVoteResolveAreSyncFrames() {
        val seed = ByteArray(32) { (it + 1).toByte() }
        val report = ReportProtocol.buildReportFrame(
            seed, Bytes8.fromHex("0011223344556677"), 1_797_099_800L,
            ReportCategory.FIGHT, 43.971234, 28.633210,
        )
        assertTrue(ReportProtocol.isReportSyncFrame(FrameCodec.encode(report)))
        assertEquals(
            ReportConstants.KIND_REPORT,
            ReportProtocol.frameKindByte(FrameCodec.encode(report)),
        )

        val orgStore = OrgKeyStore(listOf(OrganizerKey(1, Ed25519Crypto.publicKeyFromSeed(seed), "Org")))
        val alert = RelayEngine(ownUserId = Bytes8.fromHex("d4d4d4d4d4d4d4d4"), orgKeyStore = orgStore)
            .originateSignedBroadcast(1, seed, BcastKind.ALERT, "Gate 3 is closed")
        assertFalse(ReportProtocol.isReportSyncFrame(FrameCodec.encode(alert)))
    }

    /** Status names are the LOW-6 §4.4 wire names, and they round-trip from the server feed. */
    @Test
    fun reportStatusUsesLow6WireNames() {
        assertEquals("active", ReportStatus.ACTIVE.wireName)
        assertEquals("escalated", ReportStatus.ESCALATED.wireName)
        assertEquals("expired", ReportStatus.EXPIRED.wireName)
        assertEquals("resolved", ReportStatus.RESOLVED.wireName)
        for (status in ReportStatus.entries) {
            assertEquals(status, ReportStatus.fromWire(status.wireName))
        }
        assertNull(ReportStatus.fromWire("confirmed"))
        assertNull(ReportStatus.fromWire(null))
    }
}

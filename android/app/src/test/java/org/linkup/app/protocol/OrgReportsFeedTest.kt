package org.linkup.app.protocol

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * ORG-ANDROID (task `4971d189`): the `GET /device/v1/reports/active?since=` feed, end to end from
 * JSON to what the map and the report detail sheet render.
 *
 * The server's view is the convergence point of §6: exact `yes`/`no` (so the UI drops the "~"),
 * the LOW-6 §4.4 `status` (so `resolved` and `expired` reports **leave the map**, which is the
 * resolve/dismiss transition), and rows this phone never heard over BLE at all.
 */
class OrgReportsFeedTest {

    private fun row(
        reportId: String = "0123456789abcdef",
        category: Int = 1,
        lat: String = "43.971234",
        lon: String = "28.633210",
        createdAt: Long = 1_797_099_800L,
        expiresAt: Long = 1_797_101_600L,
        yes: Int = 4,
        no: Int = 0,
        status: String = "escalated",
    ): JSONObject = JSONObject()
        .put("report_id", reportId)
        .put("category", category)
        .put("lat", lat)
        .put("lon", lon)
        .put("created_at", createdAt)
        .put("expires_at", expiresAt)
        .put("yes", yes)
        .put("no", no)
        .put("status", status)

    private fun view(vararg rows: JSONObject, frames: List<String> = emptyList()): ActiveReportsResponse =
        OrgDeviceJson.parseActiveReports(
            JSONObject()
                .put("server_time", 1_797_100_000L)
                .put("reports", JSONArray().also { arr -> rows.forEach { arr.put(it) } })
                .put("frames", JSONArray().also { arr -> frames.forEach { arr.put(it) } })
        )

    private val now = 1_797_100_000L

    @Test
    fun serverCountsAreExactAndCarryTheStatus() {
        val store = ReportStore()
        assertEquals(1, store.applyServerReports(view(row()).reports))

        val snapshot = store.snapshot("0123456789abcdef", now)!!
        assertEquals(4, snapshot.yes)
        assertEquals(0, snapshot.no)
        assertEquals(ReportStatus.ESCALATED, snapshot.status)
        assertEquals(ReportCategory.MEDICAL, snapshot.category)
        // 6-decimal strings -> microdegrees, exactly the encoder's scale.
        assertEquals(43_971_234, snapshot.latE6)
        assertEquals(28_633_210, snapshot.lonE6)
        assertTrue(store.isServerExact("0123456789abcdef"))
        assertTrue(snapshot.isServerExact)
        // No "~" once the count is authoritative.
        assertFalse(snapshot.countLabel().startsWith("~"))
        assertEquals("4/3", snapshot.countLabel())
        assertEquals("Confirmed \u00B7 4/3", snapshot.statusBadgeText())
    }

    @Test
    fun bleCountsStayApproximateUntilTheServerAnswers() {
        val store = ReportStore()
        val seed = ByteArray(32) { (0x21 + it).toByte() }
        val frame = ReportProtocol.buildReportFrame(
            seed32 = seed,
            msgId = Bytes8.fromHex("0123456789abcdef"),
            createdAt = 1_797_099_800L,
            category = ReportCategory.MEDICAL,
            lat = 43.971234,
            lon = 28.633210,
        )
        val event = ReportProtocol.extractVerifiedEvent(frame)!!
        assertEquals("accepted", store.apply(event))
        val local = store.snapshot("0123456789abcdef", now)!!
        assertFalse(local.isServerExact)
        assertTrue(local.countLabel().startsWith("~"))
        assertEquals(ReportStatus.ACTIVE, local.status)

        // The feed arrives: same report, authoritative numbers, no new row.
        store.applyServerReports(view(row(yes = 2, no = 1, status = "active")).reports)
        val exact = store.snapshot("0123456789abcdef", now)!!
        assertEquals(2, exact.yes)
        assertEquals(1, exact.no)
        assertTrue(exact.isServerExact)
        assertEquals(1, store.visibleReports(now).size)

        // Turning the online transport off restores the local approximation.
        store.forgetServerViews()
        assertFalse(store.isServerExact("0123456789abcdef"))
        assertTrue(store.snapshot("0123456789abcdef", now)!!.countLabel().startsWith("~"))
    }

    /**
     * Review **F2**: an HTTPS `status` string must never latch a resolution.
     *
     * The server claiming `resolved` may only make us re-fetch (so the signed RESOLVE frame can
     * arrive through `frames[]`); the pin stays on the map until that frame verifies. Same rule as
     * iOS: an unsigned JSON field cannot hide a report.
     */
    @Test
    fun serverResolvedClaimNeverLatchesAndOnlyAsksForARefetch() {
        val store = ReportStore()
        store.applyServerReports(view(row(status = "active", yes = 1)).reports)
        assertEquals(ReportStatus.ACTIVE, store.snapshot("0123456789abcdef", now)!!.status)
        assertTrue(store.visibleReports(now).isNotEmpty())
        assertTrue(store.drainResolutionClaims().isEmpty())

        // The unsigned claim: counts are taken, status is NOT.
        store.applyServerReports(view(row(status = "resolved", yes = 1)).reports)
        val stillVisible = store.snapshot("0123456789abcdef", now)!!
        assertEquals("an unsigned status must not resolve", ReportStatus.ACTIVE, stillVisible.status)
        assertEquals(1, store.visibleReports(now).size)
        assertTrue(store.isServerExact("0123456789abcdef"))

        // …it is reported as a hint exactly once, so the caller can reset its ?since= cursor.
        assertEquals(listOf("0123456789abcdef"), store.drainResolutionClaims())
        assertTrue("each claim is asked for once", store.drainResolutionClaims().isEmpty())
        store.applyServerReports(view(row(status = "resolved", yes = 1)).reports)
        assertTrue("a persistent unbacked claim cannot loop", store.drainResolutionClaims().isEmpty())
        assertEquals(ReportStatus.ACTIVE, store.snapshot("0123456789abcdef", now)!!.status)
    }

    /** …and the one thing that *does* resolve is a signed RESOLVE frame that verified. */
    @Test
    fun onlyAVerifiedResolveFrameResolvesTheReport() {
        val store = ReportStore()
        store.applyServerReports(view(row(status = "resolved", yes = 1)).reports)
        assertEquals(ReportStatus.ACTIVE, store.snapshot("0123456789abcdef", now)!!.status)

        val orgSeed = ByteArray(32) { (0x33 + it).toByte() }
        val resolve = ReportProtocol.buildResolveFrame(
            orgSeed32 = orgSeed,
            keyId = 1,
            msgId = Bytes8.fromHex("fedcba9876543210"),
            createdAt = now,
            reportId = Bytes8.fromHex("0123456789abcdef"),
        )
        val event = ReportProtocol.extractVerifiedEvent(resolve)!!
        assertEquals("resolved", store.apply(event))

        assertEquals(ReportStatus.RESOLVED, store.snapshot("0123456789abcdef", now)!!.status)
        assertEquals("Resolved", store.snapshot("0123456789abcdef", now)!!.statusBadgeText())
        assertTrue("resolved leaves the map", store.visibleReports(now).isEmpty())
    }

    /** Expiry is derived from signed data (TTL / no > yes + 1), never from the JSON status. */
    @Test
    fun expiryComesFromSignedDataNotFromTheServerStatus() {
        val store = ReportStore()
        // Server says expired, but the signed TTL is still in the future and there are no No votes.
        store.applyServerReports(view(row(status = "expired", yes = 1)).reports)
        assertEquals(ReportStatus.ACTIVE, store.snapshot("0123456789abcdef", now)!!.status)
        assertEquals(1, store.visibleReports(now).size)

        // Past the frame's own created_at + category TTL it expires without any help from the server.
        assertEquals(ReportStatus.EXPIRED, store.snapshot("0123456789abcdef", now + 2_000L)!!.status)
        assertTrue(store.visibleReports(now + 2_000L).isEmpty())

        // And `no > yes + 1` over the exact counts expires it too.
        store.applyServerReports(view(row(status = "active", yes = 0, no = 3)).reports)
        assertEquals(ReportStatus.EXPIRED, store.snapshot("0123456789abcdef", now)!!.status)
    }

    /** A report this phone never heard over BLE still appears (server-only row, no reporter id). */
    @Test
    fun serverOnlyRowsAppearWithoutAReporterIdentity() {
        val store = ReportStore()
        store.applyServerReports(view(row(reportId = "2222222222222222", category = 8, status = "active")).reports)
        val visible = store.visibleReports(now)
        assertEquals(1, visible.size)
        assertEquals("", visible[0].reporterSrcId)
        assertFalse(store.hasVoted("2222222222222222", "deadbeefdeadbeef"))
    }

    /** Defence in depth: `applyServerReports` drops a category the JSON layer should not have passed. */
    @Test
    fun applyServerReportsIgnoresOutOfRangeCategoriesAndBadCoordinates() {
        val store = ReportStore()
        val rows = listOf(
            ServerReportItem("0123456789abcdef", 10, "43.971234", "28.633210", 1_797_099_800L, 0L, 1, 0, "active"),
            ServerReportItem("1123456789abcdef", 255, "43.971234", "28.633210", 1_797_099_800L, 0L, 1, 0, "active"),
            ServerReportItem("2123456789abcdef", 1, "north", "28.633210", 1_797_099_800L, 0L, 1, 0, "active"),
            ServerReportItem("shortid", 1, "43.971234", "28.633210", 1_797_099_800L, 0L, 1, 0, "active"),
            ServerReportItem("3123456789abcdef", 1, "43.971234", "28.633210", 0L, 0L, 1, 0, "active"),
        )
        assertEquals(0, store.applyServerReports(rows))
        assertTrue(store.visibleReports(now).isEmpty())
        assertNull(store.snapshot("0123456789abcdef", now))
    }

    /** Whatever the status string is — known, unknown or future — the local §4.4 rules decide. */
    @Test
    fun noServerStatusStringIsEverRendered() {
        for (wire in listOf("confirmed", "active", "escalated", "resolved", "expired", "whatever-next" )) {
            val store = ReportStore()
            store.applyServerReports(view(row(status = wire)).reports)
            // yes=4 >= MEDICAL threshold 3, TTL not reached, no signed RESOLVE -> Escalated.
            assertEquals("status '$wire' must not be rendered", ReportStatus.ESCALATED, store.snapshot("0123456789abcdef", now)!!.status)
            assertEquals(1, store.visibleReports(now).size)
        }
    }

    /** Frames returned by the feed are the convergence mechanism and keep their bytes. */
    @Test
    fun framesArrayCarriesRelayableSignedBytes() {
        val seed = ByteArray(32) { (0x21 + it).toByte() }
        val frame = ReportProtocol.buildReportFrame(
            seed32 = seed,
            msgId = Bytes8.fromHex("0123456789abcdef"),
            createdAt = 1_797_099_800L,
            category = ReportCategory.MEDICAL,
            lat = 43.971234,
            lon = 28.633210,
        )
        val raw = FrameCodec.encode(frame)
        val parsed = view(row(), frames = listOf(raw.toLowerHex(), "00", "zz"))
        assertEquals(1, parsed.frames.size)
        assertTrue(parsed.frames[0].contentEquals(raw))
        // …and they decode exactly like a frame that arrived over the air.
        val engine = RelayEngine(
            ownUserId = Bytes8.fromHex("d4d4d4d4d4d4d4d4"),
            orgKeyStore = OrgKeyStore(),
            clockSec = { 1_797_099_810L },
        )
        val outcome = engine.onReceiveRaw(parsed.frames[0], 1_797_099_810L, locallyFetched = true)
        assertTrue("expected delivery, got $outcome", outcome is ReceiveOutcome.DeliverAndRelay)
    }
}

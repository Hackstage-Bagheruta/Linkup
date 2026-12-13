package org.linkup.app.protocol

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import kotlin.math.roundToInt

/**
 * 850023c5 FIELD-REPORT Android end-to-end BLE flow + SPEC_CHANGE #7415 multi-venue bbox tests:
 * - Phone A originates signed REPORT -> RelayEngine outbox -> wire encode/decode ->
 *   Phone B RelayEngine verifies self-signed BCAST -> onReportFrameDelivered -> ReportStore ->
 *   Phone B sends VOTE (yes=true) -> Phone A receives VOTE -> count increments.
 * - Sala Halo (venues.json selection_bbox) accepted on send & receive; between-venues & outside_bbox rejected.
 * - ReportFixState cleanly separates NO_PERMISSION, WAITING_FOR_GPS, OUTSIDE_VENUE, OK.
 */
class FieldReportEndToEndTest {

    @Test
    fun reportAndVoteFlowEndToEndOverBleRelayAtSalaHalo() {
        val nowSec = 1_700_000_000L
        val phoneAId = Bytes8.fromHex("a1a1a1a1a1a1a1a1")
        val phoneBId = Bytes8.fromHex("b2b2b2b2b2b2b2b2")
        val seedA = ByteArray(32) { (0x10 + it).toByte() }
        val seedB = ByteArray(32) { (0x40 + it).toByte() }

        val storeA = ReportStore()
        val storeB = ReportStore()

        val deliveredA = mutableListOf<LinkUpFrame>()
        val deliveredB = mutableListOf<LinkUpFrame>()

        // Empty OrgKeyStore (Release-safe): REPORT/VOTE are self-signed (key_id=0).
        val relayA = RelayEngine(
            ownUserId = phoneAId,
            orgKeyStore = OrgKeyStore(emptyList()),
            clockSec = { nowSec },
            listener = object : RelayEventListener {
                override fun onReportFrameDelivered(frame: LinkUpFrame) {
                    deliveredA.add(frame)
                    ReportProtocol.extractVerifiedEvent(frame)?.let { storeA.apply(it) }
                }
            },
        )
        val relayB = RelayEngine(
            ownUserId = phoneBId,
            orgKeyStore = OrgKeyStore(emptyList()),
            clockSec = { nowSec },
            listener = object : RelayEventListener {
                override fun onReportFrameDelivered(frame: LinkUpFrame) {
                    deliveredB.add(frame)
                    ReportProtocol.extractVerifiedEvent(frame)?.let { storeB.apply(it) }
                }
            },
        )

        // 1. Phone A taps Report at Sala Halo (44.4752, 26.069) -> enqueues signed REPORT
        val reportId = Bytes8.fromHex("1122334455667788")
        val reportFrame = ReportProtocol.buildReportFrame(
            seed32 = seedA,
            msgId = reportId,
            createdAt = nowSec,
            category = ReportCategory.MEDICAL,
            lat = 44.4752,
            lon = 26.069,
        )
        val localEvent = requireNotNull(ReportProtocol.extractVerifiedEvent(reportFrame))
        storeA.apply(localEvent)
        relayA.enqueueSignedBroadcast(reportFrame, nowSec = nowSec)

        // Verify frame is queued in Phone A's BLE outbox for Phone B
        val outboxA = relayA.eligibleFramesFor(phoneBId, nowSec = nowSec)
        assertEquals(1, outboxA.size)
        assertEquals(reportId, outboxA.single().frame.msgId)

        // 2. Wire transfer Phone A -> Phone B
        val wireReport = FrameCodec.encode(outboxA.single().frame)
        val rxOutcomeB = relayB.onReceiveRaw(wireReport, nowSec + 2)
        assertTrue("Phone B must accept self-signed REPORT at Sala Halo, got $rxOutcomeB", rxOutcomeB is ReceiveOutcome.DeliverAndRelay)
        assertEquals(1, deliveredB.size)

        val visibleOnB = storeB.visibleReports(nowSec + 2)
        assertEquals(1, visibleOnB.size)
        assertEquals(ReportCategory.MEDICAL, visibleOnB.single().category)
        assertEquals(0, visibleOnB.single().yes)

        // 3. Phone B taps "Yes, still valid" -> enqueues signed VOTE -> transfers to Phone A
        val snapB = requireNotNull(storeB.snapshot(reportId.toHex(), nowSec + 5))
        val voteFrame = ReportProtocol.buildVoteFrame(
            seed32 = seedB,
            msgId = Bytes8.fromHex("9988776655443322"),
            createdAt = nowSec + 5,
            ttlSec = ReportProtocol.voteTtlSec(snapB.expiresAt, nowSec + 5),
            reportId = reportId,
            yes = true,
        )
        ReportProtocol.extractVerifiedEvent(voteFrame)?.let { storeB.apply(it) }
        relayB.enqueueSignedBroadcast(voteFrame, nowSec = nowSec + 5)

        val outboxB = relayB.eligibleFramesFor(phoneAId, nowSec = nowSec + 5)
        val voteQueued = outboxB.firstOrNull { it.frame.bcastKind == BcastKind.VOTE }
        assertNotNull("VOTE frame must be in Phone B outbox", voteQueued)

        val wireVote = FrameCodec.encode(voteQueued!!.frame)
        val rxOutcomeA = relayA.onReceiveRaw(wireVote, nowSec + 7)
        assertTrue("Phone A must accept VOTE, got $rxOutcomeA", rxOutcomeA is ReceiveOutcome.DeliverAndRelay)
        assertEquals(1, deliveredA.size)

        // Both phones now show 1 confirmation for the MEDICAL report
        assertEquals(1, storeA.snapshot(reportId.toHex(), nowSec + 7)?.yes)
        assertEquals(1, storeB.snapshot(reportId.toHex(), nowSec + 7)?.yes)
    }

    @Test
    fun inBoundsAcceptsNibiruAndHaloAndRejectsOutsideOrBetweenVenues() {
        // Nibiru center
        assertTrue(ReportProtocol.inBounds(43.964269, 28.642998))
        // Sala Halo center
        assertTrue(ReportProtocol.inBounds(44.4752, 26.069))
        // Between venues
        assertFalse(ReportProtocol.inBounds(44.20, 27.30))
        // report_outside_bbox vector (central Bucharest)
        assertFalse(ReportProtocol.inBounds(44.426800, 26.102500))
    }

    @Test
    fun classifyReportFixSeparatesPermissionWaitingAndOutsideVenue() {
        val nowMs = 1_700_000_000_000L
        assertEquals(
            ReportProtocol.ReportFixState.NO_PERMISSION,
            ReportProtocol.classifyReportFix(false, 44.4752, 26.069, nowMs - 1_000L, nowMs),
        )
        assertEquals(
            ReportProtocol.ReportFixState.WAITING_FOR_GPS,
            ReportProtocol.classifyReportFix(true, null, null, null, nowMs),
        )
        assertEquals(
            ReportProtocol.ReportFixState.WAITING_FOR_GPS,
            ReportProtocol.classifyReportFix(true, 44.4752, 26.069, nowMs - 180_000L, nowMs),
        )
        assertEquals(
            ReportProtocol.ReportFixState.OUTSIDE_VENUE,
            ReportProtocol.classifyReportFix(true, 44.4268, 26.1025, nowMs - 1_000L, nowMs),
        )
        assertEquals(
            ReportProtocol.ReportFixState.OK,
            ReportProtocol.classifyReportFix(true, 44.4752, 26.069, nowMs - 1_000L, nowMs),
        )
    }

    @Test
    fun venueBoundsMatchFixturesVenuesJsonSelectionBboxes() {
        val candidates = listOf(
            File("../../fixtures/map/venues.json"),
            File("../fixtures/map/venues.json"),
            File("fixtures/map/venues.json"),
        )
        val venuesFile = candidates.firstOrNull { it.exists() }
            ?: error("Could not locate fixtures/map/venues.json in ${candidates.map { it.path }}")
        val root = JSONObject(venuesFile.readText(Charsets.UTF_8))
        val venues = root.getJSONArray("venues")
        val expected = (0 until venues.length()).map { i ->
            val venueObj = venues.getJSONObject(i)
            val bbox = venueObj.getJSONArray("selection_bbox")
            ReportConstants.VenueBoundsE6(
                id = venueObj.getString("id"),
                minLatE6 = (bbox.getDouble(1) * 1_000_000.0).roundToInt(),
                maxLatE6 = (bbox.getDouble(3) * 1_000_000.0).roundToInt(),
                minLonE6 = (bbox.getDouble(0) * 1_000_000.0).roundToInt(),
                maxLonE6 = (bbox.getDouble(2) * 1_000_000.0).roundToInt(),
            )
        }
        assertEquals(
            "ReportConstants.VENUE_BOUNDS drifted from fixtures/map/venues.json selection_bbox",
            expected,
            ReportConstants.VENUE_BOUNDS,
        )
    }

    @Test
    fun reportAndVoteFlowEndToEndForEveryConfiguredVenueAndDynamicThreeVenueJson() {
        val candidates = listOf(
            File("../../fixtures/map/venues.json"),
            File("../fixtures/map/venues.json"),
            File("fixtures/map/venues.json"),
        )
        val venuesFile = candidates.firstOrNull { it.exists() }
            ?: error("Could not locate fixtures/map/venues.json")
        val root = JSONObject(venuesFile.readText(Charsets.UTF_8))
        val venues = root.getJSONArray("venues")

        // Verify full Report -> BLE relay -> Receive -> VOTE flow for EVERY venue in fixtures/map/venues.json
        for (i in 0 until venues.length()) {
            val v = venues.getJSONObject(i)
            val center = v.getJSONArray("center")
            assertSingleVenueReportAndVote(
                venueId = v.getString("id"),
                lat = center.getDouble(1),
                lon = center.getDouble(0),
            )
        }

        // Verify dynamic venues.json loading with a 3rd venue (beach_please) without hardcoded literals
        val threeVenuesJson = """
            {
              "venues_v": 1,
              "venues": [
                { "id": "nibiru", "selection_bbox": [28.61, 43.945, 28.665, 43.985] },
                { "id": "halo", "selection_bbox": [26.062339, 44.47052, 26.075661, 44.47988] },
                { "id": "beach_please", "selection_bbox": [28.62, 43.93, 28.65, 43.95] }
              ]
            }
        """.trimIndent()
        try {
            val loaded = ReportConstants.loadVenueBoundsFromJson(threeVenuesJson)
            assertEquals(listOf("nibiru", "halo", "beach_please"), loaded.map { it.id })
            assertSingleVenueReportAndVote("beach_please", lat = 43.94, lon = 28.635)
            // Outside all 3 venues -> rejected
            assertFalse(ReportProtocol.inBounds(44.4268, 26.1025))
            assertEquals(
                ReportProtocol.ReportFixState.OUTSIDE_VENUE,
                ReportProtocol.classifyReportFix(true, 44.4268, 26.1025, 1_700_000_000_000L, 1_700_000_001_000L),
            )
        } finally {
            ReportConstants.resetVenueBounds()
        }
    }

    private fun assertSingleVenueReportAndVote(venueId: String, lat: Double, lon: Double) {
        val nowSec = 1_700_000_000L
        val phoneAId = Bytes8.fromHex("a1a1a1a1a1a1a1a1")
        val phoneBId = Bytes8.fromHex("b2b2b2b2b2b2b2b2")
        val seedA = ByteArray(32) { (0x10 + it).toByte() }
        val seedB = ByteArray(32) { (0x40 + it).toByte() }
        val storeA = ReportStore()
        val storeB = ReportStore()
        val relayA = RelayEngine(
            ownUserId = phoneAId,
            orgKeyStore = OrgKeyStore(emptyList()),
            clockSec = { nowSec },
            listener = object : RelayEventListener {
                override fun onReportFrameDelivered(frame: LinkUpFrame) {
                    ReportProtocol.extractVerifiedEvent(frame)?.let { storeA.apply(it) }
                }
            },
        )
        val relayB = RelayEngine(
            ownUserId = phoneBId,
            orgKeyStore = OrgKeyStore(emptyList()),
            clockSec = { nowSec },
            listener = object : RelayEventListener {
                override fun onReportFrameDelivered(frame: LinkUpFrame) {
                    ReportProtocol.extractVerifiedEvent(frame)?.let { storeB.apply(it) }
                }
            },
        )
        assertTrue("Venue $venueId center ($lat, $lon) must be inBounds", ReportProtocol.inBounds(lat, lon))
        val reportId = Bytes8.fromHex("2233445566778899")
        val reportFrame = ReportProtocol.buildReportFrame(
            seed32 = seedA,
            msgId = reportId,
            createdAt = nowSec,
            category = ReportCategory.OVERCROWDING,
            lat = lat,
            lon = lon,
        )
        storeA.apply(requireNotNull(ReportProtocol.extractVerifiedEvent(reportFrame)))
        relayA.enqueueSignedBroadcast(reportFrame, nowSec = nowSec)
        val wireReport = FrameCodec.encode(relayA.eligibleFramesFor(phoneBId, nowSec).single().frame)
        assertTrue(
            "Venue $venueId REPORT must deliver on Phone B",
            relayB.onReceiveRaw(wireReport, nowSec + 2) is ReceiveOutcome.DeliverAndRelay,
        )
        val snapB = requireNotNull(storeB.snapshot(reportId.toHex(), nowSec + 5))
        val voteFrame = ReportProtocol.buildVoteFrame(
            seed32 = seedB,
            msgId = Bytes8.fromHex("8877665544332211"),
            createdAt = nowSec + 5,
            ttlSec = ReportProtocol.voteTtlSec(snapB.expiresAt, nowSec + 5),
            reportId = reportId,
            yes = true,
        )
        storeB.apply(requireNotNull(ReportProtocol.extractVerifiedEvent(voteFrame)))
        relayB.enqueueSignedBroadcast(voteFrame, nowSec = nowSec + 5)
        val voteQueued = relayB.eligibleFramesFor(phoneAId, nowSec + 5).first { it.frame.bcastKind == BcastKind.VOTE }
        assertTrue(
            "Venue $venueId VOTE must deliver on Phone A",
            relayA.onReceiveRaw(FrameCodec.encode(voteQueued.frame), nowSec + 7) is ReceiveOutcome.DeliverAndRelay,
        )
        assertEquals(1, storeA.snapshot(reportId.toHex(), nowSec + 7)?.yes)
        assertEquals(1, storeB.snapshot(reportId.toHex(), nowSec + 7)?.yes)
    }
}

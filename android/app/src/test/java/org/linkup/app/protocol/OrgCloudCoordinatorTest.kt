package org.linkup.app.protocol

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * ORG-ANDROID (task `4971d189`) item 3: the sync coordinator — idempotent resend, backoff on a
 * dead network, exact-count fetch, verified-vs-unverified announcements — with a fake transport.
 */
class OrgCloudCoordinatorTest {

    private val reportSeed = ByteArray(32) { 11 }
    private val orgSeed = ByteArray(32) { 42 }
    private val orgPub = Ed25519Crypto.publicKeyFromSeed(orgSeed)
    private val keys = OrgKeyStore(listOf(OrganizerKey(3, orgPub, "Desk")))

    private fun reportFrame(msgIdHex: String = "a1b2c3d4e5f60718"): ByteArray =
        FrameCodec.encode(
            ReportProtocol.buildReportFrame(
                seed32 = reportSeed,
                msgId = Bytes8.fromHex(msgIdHex),
                createdAt = 1_797_100_000L,
                category = ReportCategory.FIRE_SMOKE,
                lat = 43.96585,
                lon = 28.64305,
            ),
        )

    /** Fake transport: scriptable verdicts, no sockets. */
    private class FakeService(
        var verdicts: MutableList<PostFrameResponse> = mutableListOf(),
        var view: ActiveReportsResponse = ActiveReportsResponse(0L, emptyList(), emptyList()),
    ) : ReportSyncService, AnnouncementApi {
        val posted = ArrayList<String>()
        var fetchCount = 0
        var announcementBody: JSONObject? = null
        var announcementSince: Long = -1L

        override fun postFrame(frame: ByteArray): PostFrameResponse {
            posted.add(frame.toLowerHex())
            return if (verdicts.isEmpty()) PostFrameResponse(true, msgId = null) else verdicts.removeAt(0)
        }

        override fun fetchActive(sinceUnixSec: Long): ActiveReportsResponse {
            fetchCount += 1
            return view
        }

        override fun getAnnouncements(sinceSec: Long): AnnouncementResponse {
            announcementSince = sinceSec
            val body = announcementBody
            return if (body == null) {
                AnnouncementResponse(responded = false, status = -1, body = null)
            } else {
                AnnouncementResponse(responded = true, status = 200, body = body)
            }
        }
    }

    private fun coordinator(
        service: FakeService,
        clock: () -> Long = { 1_000L },
        queue: RetryQueue = RetryQueue(),
        verified: MutableList<OrgAnnouncement> = mutableListOf(),
        rejected: MutableList<String> = mutableListOf(),
        views: MutableList<ActiveReportsResponse> = mutableListOf(),
    ) = OrgCloudCoordinator(
        service = service,
        announcements = service,
        orgKeys = { keys },
        nowSec = clock,
        queue = queue,
        onServerView = { views.add(it) },
        onVerifiedAnnouncements = { verified.addAll(it) },
        onAnnouncementRejected = { rejected.add(it) },
    )

    @Test
    fun uploadedFrameIsTheUnchangedLow6EnvelopeAndIsIdempotent() {
        val service = FakeService()
        val cloud = coordinator(service)
        val frame = reportFrame()

        assertEquals("a1b2c3d4e5f60718", cloud.offerFrame(frame))
        cloud.tick()
        assertEquals(1, service.posted.size)
        assertEquals(frame.toLowerHex(), service.posted.single())
        assertEquals(1, cloud.uploadedCount)
        assertEquals(0, cloud.pendingUploads)

        // The same frame offered again is a resend, not a second report: the id is the msg_id.
        cloud.offerFrame(frame)
        assertEquals(1, cloud.pendingUploads)
        cloud.tick()
        assertEquals(2, service.posted.size)
        assertEquals(service.posted[0], service.posted[1])
    }

    @Test
    fun nonReportFramesAreNeverUploaded() {
        val service = FakeService()
        val cloud = coordinator(service)
        assertNull(cloud.offerFrame(ByteArray(64)))
        cloud.tick()
        assertTrue(service.posted.isEmpty())
    }

    @Test
    fun transportFailureKeepsTheFrameAndBacksOff() {
        var now = 1_000L
        val service = FakeService(
            verdicts = mutableListOf(PostFrameResponse(false, reason = OrgCloudCoordinator.TRANSPORT_ERROR)),
        )
        val queue = RetryQueue(baseDelaySec = 30, maxDelaySec = 900)
        val cloud = coordinator(service, clock = { now }, queue = queue)
        cloud.offerFrame(reportFrame())

        cloud.tick()
        assertEquals(1, service.posted.size)
        assertEquals(1, cloud.pendingUploads)
        assertEquals(1, queue.snapshot().single().attempts)

        // Inside the backoff window nothing is retried...
        now += 10
        cloud.tick()
        assertEquals(1, service.posted.size)
        // ... and after it, the frame is posted again.
        now += 25
        cloud.tick()
        assertEquals(2, service.posted.size)
        assertEquals(0, cloud.pendingUploads)
        assertEquals(1, cloud.uploadedCount)
    }

    @Test
    fun serverVerdictIsFinalAndTheFrameLeavesTheQueue() {
        val service = FakeService(
            verdicts = mutableListOf(PostFrameResponse(false, reason = "rate_limited")),
        )
        val cloud = coordinator(service)
        cloud.offerFrame(reportFrame())
        cloud.tick()
        assertEquals(0, cloud.pendingUploads)
        assertEquals(1, cloud.rejectedByServerCount)
        assertEquals(0, cloud.uploadedCount)
    }

    @Test
    fun exactCountsComeFromTheServerAndTheCursorAdvances() {
        val service = FakeService(
            view = ActiveReportsResponse(
                serverTime = 1_797_100_300L,
                reports = listOf(
                    ServerReportItem(
                        reportId = "a1b2c3d4e5f60718",
                        category = 4,
                        lat = "43.965850",
                        lon = "28.643050",
                        createdAt = 1_797_100_000L,
                        expiresAt = 1_797_101_800L,
                        yes = 7,
                        no = 0,
                        status = "escalated",
                    ),
                ),
                frames = emptyList(),
            ),
        )
        val views = mutableListOf<ActiveReportsResponse>()
        val cloud = coordinator(service, views = views)
        cloud.tick()
        assertEquals(1, views.size)
        assertEquals(1_797_100_000L, cloud.reportSinceSec)

        // Interval-gated: a second tick within 30 s does not hit the network again.
        cloud.tick()
        assertEquals(1, service.fetchCount)
    }

    @Test
    fun verifiedAnnouncementsAreDeliveredUnverifiedOnesAreReported() {
        val goodPreimage = OrgAnnouncementContract.signedBytes(2, 5, 1_797_100_100L, "Fire drill", "Leave by gate B")
        val good = JSONObject()
            .put("id", "ann-1")
            .put("priority", 2)
            .put("zone_id", 5)
            .put("created_at", 1_797_100_100L)
            .put("title", "Fire drill")
            .put("body", "Leave by gate B")
            .put("key_id", 3)
            .put("sig", Ed25519Crypto.sign(orgSeed, goodPreimage).toLowerHex())
        val forged = JSONObject(good.toString()).put("id", "ann-2").put("body", "All clear")
        val service = FakeService().also {
            it.announcementBody = JSONObject().put("announcements", JSONArray().put(good).put(forged))
        }
        val verified = mutableListOf<OrgAnnouncement>()
        val rejected = mutableListOf<String>()
        var now = 1_000L
        val cloud = coordinator(service, clock = { now }, verified = verified, rejected = rejected)

        cloud.tick()
        assertEquals(1, verified.size)
        assertEquals("ann-1", verified.single().id)
        assertEquals(listOf(OrgAnnouncementContract.REASON_BAD_SIGNATURE), rejected)
        assertEquals(1_797_100_100L, cloud.announcementSinceSec)
        assertEquals(1, cloud.verifiedAnnouncementCount)
        assertEquals(1, cloud.rejectedAnnouncementCount)

        // The next poll (after the interval) asks with the advanced cursor.
        now += OrgCloudCoordinator.DEFAULT_ANNOUNCEMENT_INTERVAL_SEC
        cloud.tick()
        assertEquals(1_797_100_100L, service.announcementSince)
    }

    @Test
    fun restoreStateKeepsCursorsAndSeenIds() {
        val service = FakeService()
        val cloud = coordinator(service)
        cloud.restoreState(reportSince = 1_797_100_000L, announcementSince = 1_797_100_050L, seenIds = listOf("ann-1"))
        assertEquals(1_797_100_000L, cloud.reportSinceSec)
        assertEquals(1_797_100_050L, cloud.announcementSinceSec)
        assertEquals(listOf("ann-1"), cloud.seenAnnouncementSnapshot())
        assertNotNull(cloud.offerFrame(reportFrame()))
    }
}

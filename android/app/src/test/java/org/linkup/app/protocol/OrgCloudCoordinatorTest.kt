package org.linkup.app.protocol

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * ORG-ANDROID (task `4971d189`): the device-side coordinator of LOW-6 §6 frame sync.
 *
 * One tick = enroll (once) → upload at most one due frame → `reports/active?since=` → `announcements?since=`.
 * The tests pin the behaviours the platform contract makes promises about:
 * transport failures back off and keep the frame, server verdicts are final, `?since=` cursors only
 * move forward, nothing is re-announced after a restart, and every rejection is reported once so the
 * service can log it.
 */
class OrgCloudCoordinatorTest {

    private val orgSeed = ByteArray(32) { (0x11 + it).toByte() }
    private val orgStore = OrgKeyStore(listOf(OrganizerKey(1, Ed25519Crypto.publicKeyFromSeed(orgSeed), "Organizer #1")))
    private val reportSeed = ByteArray(32) { (0x60 + it).toByte() }

    /** Records every posted frame and answers with a settable verdict. */
    private class FakeSync : ReportSyncService {
        val posted = ArrayList<ByteArray>()
        var response: PostFrameResponse = PostFrameResponse(accepted = true, msgId = "aabbccddeeff0011")
        var active: ActiveReportsResponse = ActiveReportsResponse(0L, emptyList(), emptyList())
        var activeCalls = ArrayList<Long>()

        override fun postFrame(frame: ByteArray): PostFrameResponse {
            posted.add(frame.copyOf())
            return response
        }

        override fun fetchActive(sinceUnixSec: Long): ActiveReportsResponse {
            activeCalls.add(sinceUnixSec)
            return active
        }
    }

    private class FakeAnnouncements : AnnouncementApi {
        var body: JSONObject? = null
        var responded = true
        val sinceCalls = ArrayList<Long>()
        override fun getAnnouncements(sinceSec: Long): AnnouncementResponse {
            sinceCalls.add(sinceSec)
            return AnnouncementResponse(responded = responded, status = if (responded) 200 else -1, body = body)
        }
    }

    private class FakeEnroll(private val result: Boolean = true) : EnrollApi {
        var calls = 0
        override fun enroll(): Boolean {
            calls++
            return result
        }
    }

    private class FakeState : OrgSyncStatePersistence {
        var state = OrgSyncState()
        override fun load(): OrgSyncState = state
        override fun save(state: OrgSyncState) {
            this.state = state
        }
    }

    private fun reportFrame(at: Long = 1_797_099_800L, msgId: String = "0011223344556677"): ByteArray =
        FrameCodec.encode(
            ReportProtocol.buildReportFrame(
                seed32 = reportSeed,
                msgId = Bytes8.fromHex(msgId),
                createdAt = at,
                category = ReportCategory.MEDICAL,
                lat = 43.971234,
                lon = 28.633210,
            )
        )

    private fun announcementFrame(at: Long = 1_797_099_900L, msgId: String = "a1b2c3d4e5f60708"): LinkUpFrame =
        RelayEngine(
            ownUserId = Bytes8.fromHex("d4d4d4d4d4d4d4d4"),
            orgKeyStore = orgStore,
            clockSec = { at },
        ).originateSignedBroadcast(
            keyId = 1,
            seed32 = orgSeed,
            kind = BcastKind.ALERT,
            bodyUtf8 = "Gate 3 is closed, use Gate 4",
            nowSec = at,
            msgId = Bytes8.fromHex(msgId),
        )

    private fun announcementBody(frame: LinkUpFrame, priority: Int? = null): JSONObject {
        val obj = JSONObject()
            .put("msg_id", frame.msgId.toHex())
            .put("kind", "alert")
            .put("key_id", frame.bcastKeyId ?: 0)
            .put("created_at", frame.createdAt)
            .put("ttl_sec", frame.ttlSec)
            .put("frame_hex", FrameCodec.encode(frame).toLowerHex())
        if (priority != null) obj.put("priority", priority)
        return JSONObject().put("server_time", frame.createdAt).put("announcements", JSONArray().put(obj))
    }

    @Test
    fun onlyReportFamilyFramesAreQueuedForUpload() {
        val outbox = OrgOutbox()
        val coordinator = OrgCloudCoordinator(
            service = FakeSync(),
            nowSec = { 1_000L },
            outbox = outbox,
        )
        assertEquals("0011223344556677", coordinator.offerFrame(reportFrame()))
        assertEquals(1, coordinator.pendingUploads)

        val alert = FrameCodec.encode(announcementFrame())
        assertEquals(null, coordinator.offerFrame(alert))
        assertEquals(1, coordinator.pendingUploads)
        assertEquals(null, coordinator.offerFrame(ByteArray(3)))
    }

    @Test
    fun enrollHappensOnceBeforeTheFirstUpload() {
        val sync = FakeSync()
        val enroll = FakeEnroll(result = false)
        var now = 1_797_099_800L
        val outbox = OrgOutbox()
        outbox.enqueue("0011223344556677", reportFrame().toLowerHex(), nowSec = now)
        val coordinator = OrgCloudCoordinator(
            service = sync,
            enroll = enroll,
            nowSec = { now },
            outbox = outbox,
        )

        // §5.0: not enrolled yet => no frame is posted, but the queue is kept.
        coordinator.tick()
        assertEquals(1, enroll.calls)
        assertTrue(sync.posted.isEmpty())
        assertEquals(1, outbox.size)

        // A failed enroll retries on its own schedule, not on every tick.
        now += 10L
        coordinator.tick()
        assertEquals(1, enroll.calls)

        // Once the server accepts the 55-byte preimage signature, the frame goes out.
        val ok = FakeEnroll(result = true)
        val outbox2 = OrgOutbox()
        outbox2.enqueue("0011223344556677", reportFrame().toLowerHex(), nowSec = now)
        val enrolled = OrgCloudCoordinator(
            service = sync,
            enroll = ok,
            nowSec = { now },
            outbox = outbox2,
        )
        enrolled.tick()
        assertEquals(1, ok.calls)
        assertTrue(enrolled.isEnrolled)
        assertEquals(1, sync.posted.size)
        assertTrue(outbox2.isEmpty())
        assertEquals(1, enrolled.uploadedCount)
    }

    @Test
    fun transportErrorKeepsTheFrameAndBacksOff() {
        val sync = FakeSync()
        sync.response = PostFrameResponse(accepted = false, reason = OrgCloudCoordinator.TRANSPORT_ERROR)
        val outbox = OrgOutbox()
        var now = 1_000L
        outbox.enqueue("0011223344556677", reportFrame().toLowerHex(), nowSec = now)
        val coordinator = OrgCloudCoordinator(service = sync, nowSec = { now }, outbox = outbox)

        coordinator.tick()
        assertEquals(1, outbox.size)
        assertEquals(1, outbox.snapshot().single().attempts)
        assertEquals(1_030L, outbox.snapshot().single().nextAttemptAtSec)
        assertEquals(-1, coordinator.lastUploadStatus)

        // Not due yet: no second attempt.
        now += 10L
        coordinator.tick()
        assertEquals(1, sync.posted.size)

        now += 30L
        coordinator.tick()
        assertEquals(2, sync.posted.size)
        assertEquals(1, outbox.size)
    }

    @Test
    fun serverVerdictIsFinal() {
        val sync = FakeSync()
        sync.response = PostFrameResponse(accepted = false, reason = "bad_signature")
        val outbox = OrgOutbox()
        outbox.enqueue("0011223344556677", reportFrame().toLowerHex(), nowSec = 1_000L)
        val coordinator = OrgCloudCoordinator(service = sync, nowSec = { 1_000L }, outbox = outbox)

        coordinator.tick()
        assertTrue(outbox.isEmpty())
        assertEquals(1, coordinator.rejectedByServerCount)
        coordinator.tick()
        assertEquals(1, sync.posted.size)
    }

    @Test
    fun reportsActiveIsIntervalGatedAndAdvancesTheSinceCursor() {
        val sync = FakeSync()
        var now = 1_797_100_000L
        val row = ServerReportItem(
            reportId = "0123456789abcdef",
            category = 1,
            lat = "43.971234",
            lon = "28.633210",
            createdAt = 1_797_099_800L,
            expiresAt = 1_797_101_600L,
            yes = 4,
            no = 0,
            status = "escalated",
        )
        sync.active = ActiveReportsResponse(now, listOf(row), emptyList())
        var views = 0
        val coordinator = OrgCloudCoordinator(
            service = sync,
            nowSec = { now },
            onServerView = { views++ },
        )

        coordinator.tick()
        assertEquals(1, views)
        assertEquals(listOf(0L), sync.activeCalls)
        assertEquals(1_797_099_800L, coordinator.reportSinceSec)

        // Half a minute later the feed is fetched again with the new cursor.
        now += OrgCloudCoordinator.DEFAULT_REPORT_SYNC_INTERVAL_SEC
        coordinator.tick()
        assertEquals(2, views)
        assertEquals(listOf(0L, 1_797_099_800L), sync.activeCalls)

        now += 1L
        coordinator.tick()
        assertEquals(2, views)
    }

    @Test
    fun announcementsAreVerifiedOnceAndRejectionsAreReported() {
        val sync = FakeSync()
        val feed = FakeAnnouncements()
        val frame = announcementFrame()
        feed.body = announcementBody(frame, priority = 2)
        val rejected = ArrayList<String>()
        var delivered = 0
        var now = 1_797_100_000L
        val coordinator = OrgCloudCoordinator(
            service = sync,
            announcements = feed,
            orgKeys = { orgStore },
            nowSec = { now },
            onVerifiedAnnouncements = { delivered += it.size },
            onAnnouncementRejected = { reason, _ -> rejected.add(reason) },
        )

        coordinator.tick()
        assertEquals(1, delivered)
        assertEquals(1, coordinator.verifiedAnnouncementCount)
        assertEquals(frame.createdAt, coordinator.announcementSinceSec)
        assertTrue(rejected.isEmpty())

        // Next poll with the advanced cursor: the same page is stale, nothing is re-announced.
        now += OrgCloudCoordinator.DEFAULT_ANNOUNCEMENT_INTERVAL_SEC
        coordinator.tick()
        assertEquals(1, delivered)
        assertEquals(listOf(OrgAnnouncementFeed.REASON_STALE), rejected)
        assertEquals(1, coordinator.rejectedAnnouncementCount)

        // A page with a bad signature is reported, not delivered.
        val tampered = FrameCodec.encode(announcementFrame(msgId = "a1b2c3d4e5f60709"))
        tampered[BleSpec.HEADER_SIZE + 3] = (tampered[BleSpec.HEADER_SIZE + 3] + 1).toByte()
        feed.body = JSONObject()
            .put("server_time", now)
            .put(
                "announcements",
                JSONArray().put(
                    JSONObject()
                        .put("msg_id", "a1b2c3d4e5f60709")
                        .put("created_at", now)
                        .put("frame_hex", tampered.toLowerHex())
                )
            )
        now += OrgCloudCoordinator.DEFAULT_ANNOUNCEMENT_INTERVAL_SEC
        coordinator.tick()
        assertEquals(1, delivered)
        assertEquals(DropReason.BAD_SIGNATURE.wireName, rejected.last())
    }

    /** Restart: cursors, seen ids and the enrolled flag come back, so nothing repeats. */
    @Test
    fun stateSurvivesARestart() {
        val sync = FakeSync()
        val feed = FakeAnnouncements()
        val frame = announcementFrame()
        feed.body = announcementBody(frame)
        val state = FakeState()
        var now = 1_797_100_000L
        val first = OrgCloudCoordinator(
            service = sync,
            announcements = feed,
            orgKeys = { orgStore },
            nowSec = { now },
            statePersistence = state,
            onVerifiedAnnouncements = { },
        )
        first.tick()
        assertTrue(state.state.announcementSinceSec > 0L)
        assertTrue(state.state.seenAnnouncementIds.contains(frame.msgId.toHex()))

        // Fresh process, same document: the announcement is not surfaced twice.
        var delivered = 0
        val second = OrgCloudCoordinator(
            service = sync,
            announcements = feed,
            orgKeys = { orgStore },
            nowSec = { now },
            statePersistence = state,
            onVerifiedAnnouncements = { delivered += it.size },
        )
        assertEquals(first.announcementSinceSec, second.announcementSinceSec)
        second.tick()
        assertEquals(0, delivered)
        assertEquals(2, sync.activeCalls.size)
    }

    @Test
    fun stateCodecRoundTripsAndDegrades() {
        val state = OrgSyncState(
            reportSinceSec = 1_797_099_800L,
            announcementSinceSec = 1_797_099_900L,
            seenAnnouncementIds = listOf("a1b2c3d4e5f60708"),
            enrolled = true,
        )
        assertEquals(state, OrgSyncStateCodec.decode(OrgSyncStateCodec.encode(state)))
        assertEquals(OrgSyncState(), OrgSyncStateCodec.decode(null))
        assertEquals(OrgSyncState(), OrgSyncStateCodec.decode("{broken"))
        assertFalse(OrgSyncStateCodec.decode(OrgSyncStateCodec.encode(state)).seenAnnouncementIds.isEmpty())
    }
}

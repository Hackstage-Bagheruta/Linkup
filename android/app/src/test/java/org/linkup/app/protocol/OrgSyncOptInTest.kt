package org.linkup.app.protocol

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * ORG-ANDROID (task `4971d189`, review **F1**): `shareIssueReportsOnline` is OFF on a fresh install
 * and, until the user turns it on in Settings, the organizer sync makes **zero** cloud calls.
 *
 * This suite is the evidence for that promise. It drives the exact seam the service uses
 * ([OrgSyncScheduler] — `LinkUpBleService.runOrgCloudTick` calls `orgSync.tick()` and
 * `offerOrgUpload` calls `orgSync.offer()`) against a fully instrumented fake transport, so "no
 * call" means every entry point counted zero: `enroll`, `POST /device/v1/frames`,
 * `GET /device/v1/reports/active` and `GET /device/v1/announcements`.
 */
class OrgSyncOptInTest {

    private class CountingSync : ReportSyncService {
        val posted = ArrayList<ByteArray>()
        val activeCalls = ArrayList<Long>()
        var active: ActiveReportsResponse = ActiveReportsResponse(0L, emptyList(), emptyList())

        override fun postFrame(frame: ByteArray): PostFrameResponse {
            posted.add(frame.copyOf())
            return PostFrameResponse(accepted = true, msgId = OrgDeviceJson.frameMsgIdHex(frame))
        }

        override fun fetchActive(sinceUnixSec: Long): ActiveReportsResponse {
            activeCalls.add(sinceUnixSec)
            return active
        }
    }

    private class CountingAnnouncements : AnnouncementApi {
        val sinceCalls = ArrayList<Long>()
        override fun getAnnouncements(sinceSec: Long): AnnouncementResponse {
            sinceCalls.add(sinceSec)
            return AnnouncementResponse(responded = true, status = 200, body = JSONObject().put("announcements", JSONArray()))
        }
    }

    private class CountingEnroll : EnrollApi {
        var calls = 0
        override fun enroll(): Boolean {
            calls++
            return true
        }
    }

    private val reportSeed = ByteArray(32) { (0x50 + it).toByte() }
    private val orgKeys = OrgKeyStore()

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

    private class Rig(val sync: CountingSync, val feed: CountingAnnouncements, val enroll: CountingEnroll, val scheduler: OrgSyncScheduler)

    private fun rig(nowSec: Long = 1_797_100_000L, optedIn: () -> Boolean, foreground: () -> Boolean = { true }, online: () -> Boolean = { true }, transport: () -> Boolean = { true }, dispatcher: (() -> Unit) -> Boolean = { it(); true }): Rig {
        val sync = CountingSync()
        val feed = CountingAnnouncements()
        val enroll = CountingEnroll()
        val coordinator = OrgCloudCoordinator(
            service = sync,
            announcements = feed,
            enroll = enroll,
            orgKeys = { orgKeys },
            nowSec = { nowSec },
            outbox = OrgOutbox(),
        )
        val scheduler = OrgSyncScheduler(
            coordinator = coordinator,
            optedIn = optedIn,
            foreground = foreground,
            online = online,
            transportRunning = transport,
            dispatch = dispatcher,
        )
        return Rig(sync, feed, enroll, scheduler)
    }

    /** The headline evidence: flag OFF => every counter stays at zero, tick after tick. */
    @Test
    fun flagOffMakesZeroCloudCalls() {
        val rig = rig(optedIn = { false })

        // Nothing is even queued: switching the feature on later cannot flush a backlog.
        assertNull(rig.scheduler.offer(reportFrame(), nowSec = 1_797_100_000L))
        assertEquals(0, rig.scheduler.pendingUploads)
        assertEquals("the offer was refused, not queued", 1, rig.scheduler.refusedOffers)

        repeat(10) { assertFalse("tick $it must not run", rig.scheduler.tick()) }

        assertEquals("no enroll", 0, rig.enroll.calls)
        assertEquals("no POST /device/v1/frames", 0, rig.sync.posted.size)
        assertEquals("no GET /device/v1/reports/active", 0, rig.sync.activeCalls.size)
        assertEquals("no GET /device/v1/announcements", 0, rig.feed.sinceCalls.size)
        assertEquals(0, rig.scheduler.tickCount)
        assertEquals(10, rig.scheduler.optedOutSkips)
        assertEquals(OrgSyncScheduler.Skip.OPTED_OUT, rig.scheduler.lastSkip)
        assertFalse(rig.scheduler.isOptedIn())
    }

    /** …and the moment the user opts in, the same rig does talk (so the test proves the gate). */
    @Test
    fun flagOnAllowsTheSameSurface() {
        var optedIn = false
        val rig = rig(optedIn = { optedIn })
        repeat(3) { rig.scheduler.tick() }
        assertEquals(0, rig.sync.posted.size)
        assertEquals(0, rig.enroll.calls)

        optedIn = true
        // Same clock as the coordinator, so the frame is immediately due.
        assertEquals("0011223344556677", rig.scheduler.offer(reportFrame(), nowSec = 1_797_100_000L))
        assertEquals(1, rig.scheduler.pendingUploads)
        assertTrue(rig.scheduler.tick())

        assertEquals(1, rig.enroll.calls)
        assertEquals(1, rig.sync.posted.size)
        assertEquals(1, rig.sync.activeCalls.size)
        assertEquals(1, rig.feed.sinceCalls.size)
        assertEquals(1, rig.scheduler.tickCount)
        assertNull(rig.scheduler.lastSkip)
    }

    /** The gate is a conjunction: any false condition means "no call", never "call anyway". */
    @Test
    fun backgroundOfflineAndStoppedTransportAlsoFailClosed() {
        val background = rig(optedIn = { true }, foreground = { false })
        val offline = rig(optedIn = { true }, online = { false })
        val stopped = rig(optedIn = { true }, transport = { false })

        assertFalse(background.scheduler.tick())
        assertEquals(OrgSyncScheduler.Skip.BACKGROUND, background.scheduler.lastSkip)
        assertEquals(0, background.sync.activeCalls.size)

        assertFalse(offline.scheduler.tick())
        assertEquals(OrgSyncScheduler.Skip.OFFLINE, offline.scheduler.lastSkip)
        assertEquals(0, offline.sync.activeCalls.size)

        assertFalse(stopped.scheduler.tick())
        assertEquals(OrgSyncScheduler.Skip.TRANSPORT_STOPPED, stopped.scheduler.lastSkip)
        assertEquals(0, stopped.sync.activeCalls.size)

        for (r in listOf(background, offline, stopped)) {
            assertEquals(0, r.enroll.calls)
            assertEquals(0, r.sync.posted.size)
            assertEquals(0, r.feed.sinceCalls.size)
        }
    }

    /** A worker that refuses the task (executor shut down) is not a licence to call inline. */
    @Test
    fun rejectedDispatchDoesNotCallTheTransport() {
        val rig = rig(optedIn = { true }, dispatcher = { false })
        assertFalse(rig.scheduler.tick())
        assertEquals(OrgSyncScheduler.Skip.DISPATCH_REJECTED, rig.scheduler.lastSkip)
        assertEquals(0, rig.sync.activeCalls.size)
        assertEquals(0, rig.enroll.calls)
    }

    /** A build with no usable HTTPS origin binds nothing, so the switch cannot create traffic. */
    @Test
    fun noConfiguredOriginMeansNoCoordinatorAndNoCalls() {
        val scheduler = OrgSyncScheduler(
            coordinator = null,
            optedIn = { true },
            foreground = { true },
            online = { true },
        )
        assertFalse(scheduler.tick())
        assertEquals(OrgSyncScheduler.Skip.NOT_CONFIGURED, scheduler.lastSkip)
        assertNull(scheduler.offer(reportFrame()))
        assertEquals(0, scheduler.pendingUploads)
    }
}

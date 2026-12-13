package org.linkup.app.deviceapi

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test
import org.linkup.app.protocol.Bytes8
import org.linkup.app.protocol.Ed25519Crypto
import org.linkup.app.protocol.ReportCategory
import org.linkup.app.protocol.ReportProtocol
import org.linkup.app.protocol.V13Crypto
import org.linkup.app.protocol.FrameCodec
import org.linkup.app.protocol.toLowerHex

/**
 * DEVICE-API live rehearsal: one REAL round trip through the shipped client against a running
 * `server/org`, with no mocks and no curl.
 *
 * Opt-in by environment variable, so an offline CI run never touches the network and the normal unit
 * suites stay hermetic:
 *
 * ```
 * ~/.cache/linkup-gradlew ./gradlew --offline :app:testDebugUnitTest \
 *   -PLINKUP_DEVICEAPI_LIVE=https://linkup.zuik.us.to --tests '*DeviceApiLiveRoundTripTest*'
 * ```
 *
 * It enrolls a fixed test install, signs a real LOW-6 REPORT frame with that install's anonymous report
 * key, posts it to `POST /device/v1/frames`, then reads `GET /device/v1/reports/active` back and asserts
 * the server's row for that exact `report_id`. The frame is the same object the BLE path would send, so
 * a pass here is the proof that a phone report can reach the desk.
 */
class DeviceApiLiveRoundTripTest {

    /**
     * A fixed rehearsal install: 32 bytes derived from a domain string, never a real user's key and never
     * a random one, so re-running the rehearsal is idempotent on the server's `devices` table (the same
     * `src_id` each time) and the report rate limit behaves the way a real phone's would.
     */
    private val seed: ByteArray = V13Crypto.sha256("linkup-deviceapi-live-rehearsal-v1".toByteArray(Charsets.US_ASCII))

    @Test
    fun aRealReportRoundTripsThroughTheLiveServer() {
        val base = (System.getProperty("linkup.deviceapi.live") ?: System.getenv("LINKUP_DEVICEAPI_LIVE")).orEmpty().trim()
        assumeTrue(
            "LINKUP_DEVICEAPI_LIVE is not set: live rehearsal skipped (hermetic unit run)",
            base.startsWith("https://"),
        )

        val client = DeviceApiClient(baseUrl = base, seedProvider = { seed })
        assertTrue("the build must see a usable HTTPS origin", client.configured)

        // 1. Enroll: the bearer is this install's pubkey, minted by the server, nothing persisted.
        val enrolled = client.enroll(force = true)
        assertNotNull("POST /device/v1/enroll must answer 201", enrolled)
        assertTrue(enrolled!!.enrolled)
        assertTrue(enrolled.bearerIsInstallPubkey)
        println("[live] enrolled install=${enrolled.installPubkeyHex} token_kind=${enrolled.tokenKind}")

        // 2. Build the frame the phone would send over BLE: category 9 (Long queue), GPS inside the venue.
        val nowSec = System.currentTimeMillis() / 1000L
        val msgId = Bytes8.randomMsgId()
        val lat = 43.965850
        val lon = 28.643050
        val frame = ReportProtocol.buildReportFrame(
            seed32 = seed,
            msgId = msgId,
            createdAt = nowSec,
            category = ReportCategory.LONG_QUEUE,
            lat = lat,
            lon = lon,
        )
        val frameBytes = FrameCodec.encode(frame)
        println("[live] frame=${frameBytes.toLowerHex()}")

        // 3. POST /device/v1/frames: the same bytes the radio path would carry.
        val posted = client.postFrameDetailed(frameBytes)
        assertTrue("the server must accept the frame: $posted", posted is FramePostOutcome.Accepted)
        val accepted = posted as FramePostOutcome.Accepted
        assertEquals(msgId.toHex(), accepted.response.msgId)
        println("[live] accepted msg_id=${accepted.response.msgId} duplicate=${accepted.response.duplicate}")

        // 4. Re-posting the same frame is an idempotent accept, never a 409 (the queue retries blindly).
        val again = client.postFrameDetailed(frameBytes)
        assertTrue(again is FramePostOutcome.Accepted)
        assertTrue((again as FramePostOutcome.Accepted).response.duplicate)

        // 5. GET /device/v1/reports/active: the desk's own source of truth, as the phone reads it.
        val feed = client.fetchActiveDetailed(0L)
        assertTrue("the feed must answer: $feed", feed is ActiveFetchOutcome.Ok)
        val response = (feed as ActiveFetchOutcome.Ok).response
        val row = response.reports.firstOrNull { it.reportId == msgId.toHex() }
        assertNotNull("the report must be in the server's active feed", row)
        assertEquals(ReportCategory.LONG_QUEUE.code, row!!.category)
        assertEquals(String.format(java.util.Locale.US, "%.6f", lat), row.lat)
        assertEquals(String.format(java.util.Locale.US, "%.6f", lon), row.lon)
        assertEquals(nowSec, row.createdAt)
        assertEquals(nowSec + ReportCategory.LONG_QUEUE.ttlSec, row.expiresAt)
        assertEquals(0, row.yes)
        assertEquals(0, row.no)
        assertEquals("active", row.status)
        assertTrue("the frame we posted is echoed back for offline phones", response.frames.any { it.contentEquals(frameBytes) })
        println("[live] server_time=${response.serverTime} row=${JSONObject().put("report_id", row.reportId)
            .put("category", row.category).put("lat", row.lat).put("lon", row.lon)
            .put("created_at", row.createdAt).put("expires_at", row.expiresAt)
            .put("yes", row.yes).put("no", row.no).put("status", row.status)}")
        println("[live] active reports=${response.reports.size} frames=${response.frames.size}")

        // 6. The install identity the server bound the frame to is the anonymous report key.
        assertEquals(Ed25519Crypto.orgSrcId(Ed25519Crypto.publicKeyFromSeed(seed)).toHex(), frame.srcId.toHex())
    }
}

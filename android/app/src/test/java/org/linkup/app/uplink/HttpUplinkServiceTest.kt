package org.linkup.app.uplink

import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.protocol.CrowdUplink
import org.linkup.app.protocol.HeatmapSyncCoordinator
import org.linkup.app.protocol.HeatmapSyncService
import org.linkup.app.protocol.HeatmapUplink

/**
 * UPLINK-ANDROID: the offline / unavailable / hostile-network behaviour of the HEAT cloud path.
 *
 * These are the guarantees the BLE transport relies on: every failure is a `false` / `null` value,
 * never an exception and never a hang beyond the configured timeout.
 */
class HttpUplinkServiceTest {

    private fun uplink(): CrowdUplink =
        HeatmapUplink.sign(zoneId = 3, level = 2, bucket = 1, windowEnd = 1_797_100_000L, seed = ByteArray(32) { 7 })

    @Test
    fun nonHttpsBaseUrlDisablesTheServiceWithoutOpeningASocket() {
        for (bad in listOf("", "http://127.0.0.1:8080", "linkup.zuik.us.to", "https://host/crowd")) {
            val svc = HttpUplinkService(baseUrl = bad)
            assertFalse("'$bad' must be rejected", svc.enabled)
            assertFalse("POST must short-circuit for '$bad'", svc.postCrowd(uplink(), 1_797_100_000L))
            assertNull("GET must short-circuit for '$bad'", svc.fetchHeatmap())
        }
    }

    @Test
    fun buildConfiguredServiceIsEnabledAndHttps() {
        val svc = HttpUplinkService()
        assertTrue(UplinkConfig.isConfigured)
        assertTrue(svc.enabled)
    }

    @Test
    fun offlineNetworkFailsSoftInsteadOfThrowing() {
        // Port 1 on loopback: connection refused immediately, no route off the device needed.
        val svc = HttpUplinkService(baseUrl = "https://127.0.0.1:1", timeoutMs = 400)
        val startedAt = System.nanoTime()
        assertFalse(svc.postCrowd(uplink(), 1_797_100_000L))
        assertNull(svc.fetchHeatmap())
        val elapsedMs = (System.nanoTime() - startedAt) / 1_000_000
        assertTrue("must fail fast, took ${elapsedMs}ms", elapsedMs < 10_000)
    }

    @Test
    fun unreachableHostTimesOutAndReturnsRatherThanHanging() {
        // RFC 5737 TEST-NET-1: never routed on a real network, so the request can only fail or
        // time out. The short timeout keeps the suite fast and proves the timeout path is wired.
        val svc = HttpUplinkService(baseUrl = "https://192.0.2.1", timeoutMs = 250)
        assertTrue(svc.enabled)
        val startedAt = System.nanoTime()
        assertFalse(svc.postCrowd(uplink(), 1_797_100_000L))
        assertNull(svc.fetchHeatmap())
        val elapsedMs = (System.nanoTime() - startedAt) / 1_000_000
        assertTrue("must give up quickly, took ${elapsedMs}ms", elapsedMs < 20_000)
    }

    @Test
    fun coordinatorSurvivesAServiceThatThrowsOnEveryCall() {
        class Exploding : HeatmapSyncService {
            var posts = 0
            var fetches = 0
            override fun postCrowd(uplink: CrowdUplink, nowSec: Long): Boolean {
                posts++
                throw IllegalStateException("network died")
            }

            override fun fetchHeatmap(): ByteArray? {
                fetches++
                throw IllegalStateException("network died")
            }
        }

        val exploding = Exploding()
        val coordinator = HeatmapSyncCoordinator(exploding)
        var frames = 0
        // Must not throw, and must keep scheduling later attempts (throttles are per 60 s / 90 s).
        coordinator.run(nowSec = 100, sharingEnabled = true, uplink = uplink()) { frames++ }
        coordinator.run(nowSec = 200, sharingEnabled = true, uplink = uplink()) { frames++ }
        assertEquals(0, frames)
        assertTrue(exploding.posts >= 1)
        assertTrue(exploding.fetches >= 1)
    }

    @Test
    fun decodesFrameHexAndFrameB64AndRejectsJunk() {
        val frame = ByteArray(140) { (it and 0xff).toByte() }

        assertArrayEquals(frame, decodeHeatmapFetchBody(JSONObject().put("frame_hex", frame.toHex())))

        val b64 = java.util.Base64.getEncoder().encodeToString(frame)
        assertArrayEquals(frame, decodeHeatmapFetchBody(JSONObject().put("frame_b64", b64)))

        // frame_hex wins when both are present (HEAT §6 makes it authoritative).
        assertArrayEquals(
            frame,
            decodeHeatmapFetchBody(JSONObject().put("frame_hex", frame.toHex()).put("frame_b64", b64)),
        )

        assertNull("nothing to decode", decodeHeatmapFetchBody(JSONObject()))
        assertNull("odd hex length", decodeHeatmapFetchBody(JSONObject().put("frame_hex", "abc")))
        assertNull("non-hex characters", decodeHeatmapFetchBody(JSONObject().put("frame_hex", "zzzz")))
        assertNull("bad base64", decodeHeatmapFetchBody(JSONObject().put("frame_b64", "!!!not base64!!!")))
        // A body shorter than the 38-byte BCAST header cannot be a HEATMAP frame.
        assertNull("truncated frame", decodeHeatmapFetchBody(JSONObject().put("frame_hex", "0011223344")))
    }

    private fun ByteArray.toHex(): String = joinToString("") { "%02x".format(it) }
}

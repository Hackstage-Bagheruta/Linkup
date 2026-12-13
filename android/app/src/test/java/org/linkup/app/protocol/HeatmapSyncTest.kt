package org.linkup.app.protocol

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.io.File

class HeatmapSyncTest {
    @Test fun signedUplinkMatchesReferenceAndMockEnforcesThrottle() {
        val vectors = JSONObject(File("../../core/heatmap/traces/heatmap_vectors.json").readText())
        val example = vectors.getJSONArray("uplink_verification").getJSONObject(0)
        val expected = example.getJSONObject("uplink")
        val seed = vectors.getJSONObject("test_keys").getJSONArray("install_keys").getJSONObject(0).getString("seed_hex").hexToBytes()
        val uplink = HeatmapUplink.sign(expected.getInt("zone_id"), expected.getInt("level"),
            expected.getInt("people_range_bucket"), expected.getLong("window_end"), seed)
        assertEquals(expected.getString("install_pubkey"), uplink.publicKey.toLowerHex())
        assertEquals(expected.getString("sig"), uplink.signature.toLowerHex())
        val mock = MockHeatmapSyncService()
        val now = example.getLong("now_sec")
        assertTrue(mock.postCrowd(uplink, now))
        assertFalse(mock.postCrowd(uplink, now + 1))
        assertTrue(mock.postCrowd(uplink, now + 60))
    }

    @Test fun gatingAndClosedRingAreConservative() {
        assertFalse(HeatmapUplink.canUpload(false, 40.0, 10, 5.0, 5.0, null, 100))
        assertFalse(HeatmapUplink.canUpload(true, 40.0, 10, 5.0, 0.0, null, 100))
        assertTrue(HeatmapUplink.canUpload(true, 30.0, 5, 120.0, 30.0, null, 100))
        val ring = listOf(0.0 to 0.0, 1.0 to 0.0, 1.0 to 1.0, 0.0 to 1.0, 0.0 to 0.0)
        assertTrue(HeatZoneGeometry.contains(listOf(ring), 0.5, 0.5))
        assertTrue(HeatZoneGeometry.contains(listOf(ring), 1.0, 0.5))
        assertFalse(HeatZoneGeometry.contains(listOf(ring), 2.0, 2.0))
    }

    @Test fun zoneAttributionMatchesSharedVectors() {
        val zoneArray = JSONObject(File("../../fixtures/map/heat_zones.json").readText()).getJSONArray("zones")
        val zones = (0 until zoneArray.length()).map { i ->
            val polygon = zoneArray.getJSONObject(i).getJSONArray("polygon")
            (0 until polygon.length()).map { r ->
                val ring = polygon.getJSONArray(r)
                (0 until ring.length()).map { p -> ring.getJSONArray(p).let { it.getDouble(0) to it.getDouble(1) } }
            }
        }
        val vectors = JSONObject(File("../../core/heatmap/traces/heatmap_vectors.json").readText()).getJSONArray("zone_attribution")
        for (i in 0 until vectors.length()) {
            val vector = vectors.getJSONObject(i); val fix = vector.getJSONObject("fix")
            val expected = vector.getJSONObject("expected")
            val result = HeatZoneGeometry.attribute(zones, fix.getDouble("lon"), fix.getDouble("lat"), fix.getDouble("accuracyM"), fix.getDouble("fixTimestampSec"), vector.getDouble("now_sec"))
            assertEquals(vector.getString("name"), if (expected.isNull("zoneId")) null else expected.getInt("zoneId"), result)
        }
    }

    @Test fun uplinkValidationMatchesSharedCases() {
        val cases = JSONObject(File("../../core/heatmap/traces/heatmap_vectors.json").readText()).getJSONArray("uplink_verification")
        for (i in 0 until cases.length()) {
            val v = cases.getJSONObject(i); val u = v.getJSONObject("uplink")
            val request = CrowdUplink(u.getInt("zone_id"), u.getInt("level"), u.getInt("people_range_bucket"),
                u.getLong("window_end"), u.getString("install_pubkey").hexToBytes(), u.getString("sig").hexToBytes())
            assertEquals(v.getString("name"), v.getJSONObject("expected").getBoolean("ok"), MockHeatmapSyncService().postCrowd(request, v.getLong("now_sec")))
        }
    }

    @Test fun syncIsOptInForUplinkAndFetchIsThrottled() {
        class Fake : HeatmapSyncService {
            var posts = 0; var fetches = 0
            override fun postCrowd(uplink: CrowdUplink, nowSec: Long): Boolean { posts++; return true }
            override fun fetchHeatmap(): ByteArray { fetches++; return byteArrayOf(1) }
        }
        val fake = Fake(); val sync = HeatmapSyncCoordinator(fake)
        val uplink = HeatmapUplink.sign(0, 1, 1, 100, ByteArray(32) { 1 })
        var frames = 0
        sync.run(100, false, uplink) { frames++ }
        sync.run(101, true, uplink) { frames++ }
        sync.run(102, true, uplink) { frames++ }
        sync.run(190, true, null) { frames++ }
        assertEquals(1, fake.posts); assertEquals(2, fake.fetches); assertEquals(2, frames)
        HeatmapSyncCoordinator(null).run(100, true, uplink) { fail("disabled sync fetched") }
    }
}

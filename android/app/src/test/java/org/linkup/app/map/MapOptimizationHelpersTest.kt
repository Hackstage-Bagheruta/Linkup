package org.linkup.app.map

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.protocol.HeatmapSnapshot
import java.io.File

class MapOptimizationHelpersTest {

    @Test
    fun locationThrottlerEmitsFirstFixImmediatelyThenEnforcesIntervalAndDistance() {
        val throttler = MapLocationUpdateThrottler(minIntervalMs = 1_000L, minDistanceM = 0.5)
        // First fix always passes
        assertTrue(throttler.shouldEmit(1_000L, 44.475000, 26.069000))
        // Rapid burst within 1 s is skipped even if moved > 5 m
        assertFalse(throttler.shouldEmit(1_250L, 44.475100, 26.069000))
        assertFalse(throttler.shouldEmit(1_999L, 44.475200, 26.069000))
        // After >= 1 s, sub-0.5 m GPS jitter is still skipped
        assertFalse(throttler.shouldEmit(2_100L, 44.475001, 26.069000))
        // After >= 1 s and moved >= 0.5 m (~11 m north) -> emits
        assertTrue(throttler.shouldEmit(2_100L, 44.475100, 26.069000))
        assertEquals(2L, throttler.emittedCount)
        assertEquals(3L, throttler.skippedCount)

        // Reset allows immediate re-emit at same coordinates (e.g. style reload)
        throttler.reset()
        assertTrue(throttler.shouldEmit(2_200L, 44.475100, 26.069000))
    }

    @Test
    fun locationThrottlerReducesHighFrequencyBurstByOver85Percent() {
        // Simulate 10 Hz GPS callbacks over 10 s while walking (~1 m/s): 100 raw fixes -> <= 11 GeoJSON uploads.
        val throttler = MapLocationUpdateThrottler(minIntervalMs = 1_000L, minDistanceM = 0.5)
        for (i in 0 until 100) {
            val tMs = 10_000L + i * 100L
            val lat = 44.475000 + i * 0.000001 // ~0.11 m per 100 ms -> ~1.1 m/s
            throttler.shouldEmit(tMs, lat, 26.069000)
        }
        assertEquals(10L, throttler.emittedCount)
        assertEquals(90L, throttler.skippedCount)
    }

    @Test
    fun venueDocumentCacheLoadsOncePerKey() {
        MapVenueDocumentCache.clearForTests()
        var loads = 0
        val assetFile = listOf(
            File("../../fixtures/map/nibiru.geojson"),
            File("../fixtures/map/nibiru.geojson"),
            File("fixtures/map/nibiru.geojson"),
        ).first { it.exists() }
        val raw = assetFile.readText(Charsets.UTF_8)
        val first = MapVenueDocumentCache.getOrLoad("nibiru:map/nibiru.geojson") {
            loads += 1
            MapV1Parser.parseAndValidate(raw)
        }
        val second = MapVenueDocumentCache.getOrLoad("nibiru:map/nibiru.geojson") {
            loads += 1
            MapV1Parser.parseAndValidate(raw)
        }
        assertEquals(1, loads)
        assertSame(first, second)
        MapVenueDocumentCache.clearForTests()
    }

    @Test
    fun heatmapRenderKeyDeduplicatesHiddenAndUnchangedSnapshots() {
        val snap1 = HeatmapSnapshot(timestamp = 1_700_000_000L, levels = listOf(0, 1, 2, 3))
        val snap2 = HeatmapSnapshot(timestamp = 1_700_000_030L, levels = listOf(0, 1, 2, 3))
        val hiddenA = MapHeatmapRenderKey.of(visible = false, venueHasHeatmap = true, snapshot = snap1)
        val hiddenB = MapHeatmapRenderKey.of(visible = false, venueHasHeatmap = true, snapshot = snap2)
        assertEquals("Hidden heatmap ticks must share the same render key", hiddenA, hiddenB)

        val shown1 = MapHeatmapRenderKey.of(visible = true, venueHasHeatmap = true, snapshot = snap1)
        val shown1Dup = MapHeatmapRenderKey.of(visible = true, venueHasHeatmap = true, snapshot = snap1)
        val shown2 = MapHeatmapRenderKey.of(visible = true, venueHasHeatmap = true, snapshot = snap2)
        assertEquals(shown1, shown1Dup)
        assertNotEquals(shown1, shown2)
        assertNotEquals(hiddenA, shown1)
    }
}

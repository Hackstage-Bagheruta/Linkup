package org.linkup.app.map

import org.linkup.app.protocol.HeatmapSnapshot
import org.linkup.app.protocol.Radar3
import java.util.concurrent.ConcurrentHashMap

/**
 * FIELD-MAP (`4e3dc1fd`): throttles own-location GeoJSON updates to at most once per
 * [minIntervalMs] (default 1000 ms) and skips micro-jitter smaller than [minDistanceM] (default 0.5 m)
 * so high-frequency GPS callbacks do not trigger redundant MapLibre source re-parses and redraws.
 *
 * The very first valid fix always passes immediately so the blue dot appears with zero startup lag.
 */
class MapLocationUpdateThrottler(
    private val minIntervalMs: Long = 1_000L,
    private val minDistanceM: Double = 0.5,
) {
    private var lastEmitMs: Long? = null
    private var lastLat: Double? = null
    private var lastLon: Double? = null

    var emittedCount: Long = 0L
        private set
    var skippedCount: Long = 0L
        private set

    fun shouldEmit(nowMs: Long, lat: Double, lon: Double): Boolean {
        if (!lat.isFinite() || !lon.isFinite()) {
            skippedCount += 1L
            return false
        }
        val prevMs = lastEmitMs
        val prevLat = lastLat
        val prevLon = lastLon
        if (prevMs == null || prevLat == null || prevLon == null) {
            lastEmitMs = nowMs
            lastLat = lat
            lastLon = lon
            emittedCount += 1L
            return true
        }
        val elapsedMs = nowMs - prevMs
        if (elapsedMs in 0L until minIntervalMs) {
            skippedCount += 1L
            return false
        }
        val movedM = Radar3.haversineMeters(prevLat, prevLon, lat, lon)
        if (movedM < minDistanceM) {
            skippedCount += 1L
            return false
        }
        lastEmitMs = nowMs
        lastLat = lat
        lastLon = lon
        emittedCount += 1L
        return true
    }

    fun reset() {
        lastEmitMs = null
        lastLat = null
        lastLon = null
    }
}

/**
 * FIELD-MAP (`4e3dc1fd`): process-level cache for parsed [MapV1Document] venue GeoJSON assets so
 * switching venues or re-opening the Stages map never re-reads and re-parses large GeoJSON files
 * synchronously on the UI thread.
 */
object MapVenueDocumentCache {
    private val cache = ConcurrentHashMap<String, MapV1Document>()

    fun getOrLoad(cacheKey: String, loader: () -> MapV1Document?): MapV1Document? {
        cache[cacheKey]?.let { return it }
        val loaded = loader() ?: return null
        cache.putIfAbsent(cacheKey, loaded)?.let { return it }
        return loaded
    }

    fun clearForTests() {
        cache.clear()
    }
}

/**
 * FIELD-MAP (`4e3dc1fd`): value key for heatmap GeoJSON rendering so the 30 s refresh tick skips
 * rebuilding and uploading the 32-zone FeatureCollection when the heatmap is hidden or unchanged.
 */
data class MapHeatmapRenderKey(
    val visible: Boolean,
    val venueHasHeatmap: Boolean,
    val snapshotTimestamp: Long?,
    val levels: List<Int?>,
) {
    companion object {
        fun of(visible: Boolean, venueHasHeatmap: Boolean, snapshot: HeatmapSnapshot?): MapHeatmapRenderKey =
            if (!visible || !venueHasHeatmap || snapshot == null) {
                MapHeatmapRenderKey(
                    visible = false,
                    venueHasHeatmap = venueHasHeatmap,
                    snapshotTimestamp = null,
                    levels = emptyList(),
                )
            } else {
                MapHeatmapRenderKey(
                    visible = true,
                    venueHasHeatmap = true,
                    snapshotTimestamp = snapshot.timestamp,
                    levels = snapshot.levels.toList(),
                )
            }
    }
}

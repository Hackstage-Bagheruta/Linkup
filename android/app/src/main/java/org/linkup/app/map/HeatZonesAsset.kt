package org.linkup.app.map

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject

/**
 * AUDIT-7: `map/heat_zones.json` was read from assets and parsed again on every heatmap sync tick in
 * `LinkUpBleService` and on every construction of `FestivalMapView`. The asset is immutable, so parse
 * it once per process and let each caller map it into the shape it needs.
 */
object HeatZonesAsset {
    private const val ASSET = "map/heat_zones.json"

    @Volatile
    private var cached: JSONArray? = null

    /** The raw `zones` array, or null when the asset is missing or malformed. */
    fun zones(context: Context): JSONArray? {
        cached?.let { return it }
        return synchronized(this) {
            cached ?: runCatching {
                JSONObject(readAsset(context)).getJSONArray("zones")
            }.getOrNull()?.also { cached = it }
        }
    }

    /** Zones as `[ring][point] = (lon, lat)`, the shape `HeatZoneGeometry.attribute` expects. */
    fun polygons(context: Context): List<List<List<Pair<Double, Double>>>>? =
        zones(context)?.let { array ->
            (0 until array.length()).map { i ->
                val polygon = array.getJSONObject(i).getJSONArray("polygon")
                (0 until polygon.length()).map { r ->
                    val ring = polygon.getJSONArray(r)
                    (0 until ring.length()).map { p ->
                        ring.getJSONArray(p).let { it.getDouble(0) to it.getDouble(1) }
                    }
                }
            }
        }

    private fun readAsset(context: Context): String =
        context.applicationContext.assets.open(ASSET).bufferedReader().use { it.readText() }
}

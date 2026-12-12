package org.linkup.app.map

import org.json.JSONObject

/** Local georeferenced image metadata. No URI or remote source is accepted. */
data class SatelliteMap(val image: String, val corners: List<Pair<Double, Double>>, val attribution: String) {
    companion object {
        const val ASSET_DIRECTORY = "map/satellite/"
        fun parse(json: String): SatelliteMap? = runCatching {
            val obj = JSONObject(json)
            require(obj.getInt("sat_v") == 1 && obj.getString("projection") == "EPSG:3857")
            val image = obj.getString("image")
            require(image.matches(Regex("[A-Za-z0-9_.-]+\\.jpg")) && !image.contains(".."))
            val a = obj.getJSONArray("coordinates")
            require(a.length() == 4)
            val corners = (0 until 4).map { i ->
                val point = a.getJSONArray(i)
                val lon = point.getDouble(0); val lat = point.getDouble(1)
                require(lon.isFinite() && lon in -180.0..180.0 && lat.isFinite() && lat in -85.0..85.0)
                lat to lon
            }
            val attribution = obj.getString("attribution").trim()
            require(attribution.isNotEmpty())
            SatelliteMap(image, corners, attribution)
        }.getOrNull()
    }
}

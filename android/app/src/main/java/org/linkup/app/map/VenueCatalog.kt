package org.linkup.app.map

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject
import org.linkup.app.signal.GeoMath

/**
 * VENUE-HALO (923ef7dc): shared multi-venue catalog and selection model (Nibiru + Sala Halo).
 * Pure Kotlin parity with `core/map/venues.mjs` and `ios/LinkUp/Map/VenueCatalog.swift`.
 */
data class VenueEntry(
    val id: String,
    val name: String,
    val displayName: String,
    val geojson: String,
    val centerLon: Double,
    val centerLat: Double,
    val defaultZoom: Double,
    val bearingDeg: Double,
    val bbox: List<Double>,
    val selectionBbox: List<Double>,
    val stages: List<String>,
    val hasHeatmap: Boolean,
    val heatZones: String?,
    val isPlaceholderLocation: Boolean,
) {
    val assetPath: String
        get() = if (geojson.startsWith("map/")) geojson else "map/$geojson"
}

data class VenueCatalogDocument(
    val venuesVersion: Int,
    val defaultVenueId: String,
    val venues: List<VenueEntry>,
) {
    companion object {
        const val ASSET_PATH = "map/venues.json"

        fun parse(json: String): VenueCatalogDocument {
            val root = JSONObject(json)
            val venuesVersion = root.optInt("venues_v", 1)
            val defaultVenueId = root.optString("default_venue_id", "nibiru").trim().ifEmpty { "nibiru" }
            val venuesArr = root.optJSONArray("venues")
                ?: throw IllegalArgumentException("Missing 'venues' array in venues.json")

            val parsedVenues = ArrayList<VenueEntry>(venuesArr.length())
            for (i in 0 until venuesArr.length()) {
                val obj = venuesArr.getJSONObject(i)
                val id = obj.getString("id").trim()
                require(id.isNotEmpty()) { "Venue[$i] missing non-empty id" }
                val name = obj.optString("name", id).trim().ifEmpty { id }
                val displayName = obj.optString("display_name", name).trim().ifEmpty { name }
                val geojson = obj.getString("geojson").trim()
                require(geojson.isNotEmpty()) { "Venue '$id' missing geojson filename" }

                val centerArr = obj.optJSONArray("center")
                    ?: throw IllegalArgumentException("Venue '$id' missing center")
                require(centerArr.length() >= 2) { "Venue '$id' center must be [lon, lat]" }
                val centerLon = centerArr.getDouble(0)
                val centerLat = centerArr.getDouble(1)

                val defaultZoom = obj.optDouble("default_zoom", 16.5)
                val bearingDeg = obj.optDouble("bearing_deg", 0.0)
                val bbox = readDoubleList(obj.optJSONArray("bbox"))
                val selectionBbox = readDoubleList(obj.optJSONArray("selection_bbox"))
                val stages = readStringList(obj.optJSONArray("stages"))
                val hasHeatmap = obj.optBoolean("has_heatmap", false)
                val heatZones = if (obj.isNull("heat_zones")) {
                    null
                } else {
                    obj.optString("heat_zones").trim().ifEmpty { null }
                }
                val isPlaceholderLocation = obj.optBoolean("is_placeholder_location", false)

                parsedVenues.add(
                    VenueEntry(
                        id = id,
                        name = name,
                        displayName = displayName,
                        geojson = geojson,
                        centerLon = centerLon,
                        centerLat = centerLat,
                        defaultZoom = defaultZoom,
                        bearingDeg = bearingDeg,
                        bbox = bbox,
                        selectionBbox = selectionBbox,
                        stages = stages,
                        hasHeatmap = hasHeatmap,
                        heatZones = heatZones,
                        isPlaceholderLocation = isPlaceholderLocation,
                    )
                )
            }
            require(parsedVenues.isNotEmpty()) { "venues.json must contain at least one venue" }

            return VenueCatalogDocument(
                venuesVersion = venuesVersion,
                defaultVenueId = defaultVenueId,
                venues = parsedVenues,
            )
        }

        fun loadFromAssets(context: Context): VenueCatalogDocument {
            val candidates = listOf(ASSET_PATH, "venues.json")
            for (path in candidates) {
                val parsed = runCatching {
                    context.assets.open(path).bufferedReader(Charsets.UTF_8).use { it.readText() }
                }.mapCatching { parse(it) }.getOrNull()
                if (parsed != null && parsed.venues.isNotEmpty()) {
                    return parsed
                }
            }
            return fallbackDefault()
        }

        fun fallbackDefault(): VenueCatalogDocument = VenueCatalogDocument(
            venuesVersion = 1,
            defaultVenueId = "nibiru",
            venues = listOf(
                VenueEntry(
                    id = "nibiru",
                    name = "Nibiru",
                    displayName = "NIBIRU (Costinesti-Tuzla, Constanta)",
                    geojson = "nibiru.geojson",
                    centerLon = 28.642998,
                    centerLat = 43.964269,
                    defaultZoom = 16.5,
                    bearingDeg = 0.0,
                    bbox = listOf(28.616575, 43.951519, 28.65606, 43.976042),
                    selectionBbox = listOf(28.61, 43.945, 28.665, 43.985),
                    stages = listOf("Garden Stage", "Main Stage"),
                    hasHeatmap = true,
                    heatZones = "heat_zones.json",
                    isPlaceholderLocation = false,
                ),
                VenueEntry(
                    id = "halo",
                    name = "Sala Halo",
                    displayName = "Sala Halo",
                    geojson = "halo.geojson",
                    centerLon = 26.062843,
                    centerLat = 44.476798,
                    defaultZoom = 19.0,
                    bearingDeg = 0.0,
                    bbox = listOf(26.062466, 44.476618, 26.06322, 44.476978),
                    selectionBbox = listOf(26.056182, 44.472118, 26.069504, 44.481478),
                    stages = listOf("Main Stage"),
                    hasHeatmap = false,
                    heatZones = null,
                    isPlaceholderLocation = true,
                ),
                // 79c8c709: every venue in fixtures/map/venues.json must be here. This list is what the
                // app runs on when map/venues.json is missing or unreadable, and a venue missing from it
                // cannot be selected and has no box to admit a report in — at Beach Please the report
                // was therefore rejected in the field with nothing an organizer could do from the app.
                // Values are the fixture's (center, bbox and its derived selection_bbox), identical to
                // iOS `VenueCatalog.fallbackDefault`, so the two ports cannot drift.
                VenueEntry(
                    id = "beach_please",
                    name = "Beach Please",
                    displayName = "BEACH PLEASE (Costinesti, Constanta)",
                    geojson = "nibiru.geojson",
                    centerLon = 28.647915,
                    centerLat = 43.961921,
                    defaultZoom = 17.5,
                    bearingDeg = 0.0,
                    bbox = listOf(28.646355, 43.960626, 28.649761, 43.963819),
                    selectionBbox = listOf(28.645732, 43.960176, 28.650384, 43.964269),
                    stages = listOf("Garden Stage", "Main Stage"),
                    hasHeatmap = false,
                    heatZones = null,
                    isPlaceholderLocation = false,
                ),
            ),
        )

        private fun readDoubleList(arr: JSONArray?): List<Double> {
            if (arr == null) return emptyList()
            val out = ArrayList<Double>(arr.length())
            for (i in 0 until arr.length()) {
                out.add(arr.getDouble(i))
            }
            return out
        }

        private fun readStringList(arr: JSONArray?): List<String> {
            if (arr == null) return emptyList()
            val out = ArrayList<String>(arr.length())
            for (i in 0 until arr.length()) {
                out.add(arr.getString(i))
            }
            return out
        }
    }
}

enum class VenueSelectionMode(val wireValue: String) {
    MANUAL("manual"),
    AUTO_GPS("auto_gps"),
    DEFAULT("default"),
}

data class VenueSelection(
    val venue: VenueEntry,
    val venueId: String,
    val mode: VenueSelectionMode,
    val hasHeatmap: Boolean,
    val stages: List<String>,
) {
    constructor(venue: VenueEntry, mode: VenueSelectionMode) : this(
        venue = venue,
        venueId = venue.id,
        mode = mode,
        hasHeatmap = venue.hasHeatmap,
        stages = venue.stages,
    )
}

object VenueSelector {
    /** AUDIT-7: the single great-circle helper lives in [org.linkup.app.signal.GeoMath]. */
    const val EARTH_RADIUS_M: Double = GeoMath.EARTH_RADIUS_M

    /** AUDIT-7: delegates to [GeoMath.distanceMeters]; same radius, same haversine, one implementation. */
    fun haversineMeters(lat1: Double, lon1: Double, lat2: Double, lon2: Double): Double =
        GeoMath.distanceMeters(lat1, lon1, lat2, lon2)

    fun inBbox(lon: Double, lat: Double, bbox: List<Double>): Boolean {
        if (bbox.size != 4) return false
        val west = bbox[0]
        val south = bbox[1]
        val east = bbox[2]
        val north = bbox[3]
        return lon >= west && lon <= east && lat >= south && lat <= north
    }

    /** Area in deg^2 of a `[west, south, east, north]` selection_bbox (for DECISION C tightest-box selection). */
    fun selectionAreaDeg2(bbox: List<Double>): Double {
        if (bbox.size != 4) return Double.POSITIVE_INFINITY
        return (bbox[2] - bbox[0]) * (bbox[3] - bbox[1])
    }

    fun selectVenue(
        doc: VenueCatalogDocument,
        gpsLat: Double? = null,
        gpsLon: Double? = null,
        manualVenueId: String? = null,
    ): VenueSelection {
        val venues = doc.venues.ifEmpty { VenueCatalogDocument.fallbackDefault().venues }

        // 1. Explicit manual picker selection wins
        if (!manualVenueId.isNullOrEmpty()) {
            val manual = venues.firstOrNull { it.id == manualVenueId }
            if (manual != null) {
                return VenueSelection(venue = manual, mode = VenueSelectionMode.MANUAL)
            }
        }

        // 2. Automatic selection by GPS (4a5e5911 DECISION C): tightest containing selectionBbox wins;
        //    strict '<' preserves venues.json row order on equal-area ties.
        if (gpsLat != null && gpsLon != null && gpsLat.isFinite() && gpsLon.isFinite()) {
            var best: VenueEntry? = null
            var bestArea = Double.POSITIVE_INFINITY
            for (v in venues) {
                if (!inBbox(gpsLon, gpsLat, v.selectionBbox)) continue
                val area = selectionAreaDeg2(v.selectionBbox)
                if (area < bestArea) {
                    bestArea = area
                    best = v
                }
            }
            if (best != null) {
                return VenueSelection(venue = best, mode = VenueSelectionMode.AUTO_GPS)
            }
        }

        // 3. Default fallback
        val fallback = venues.firstOrNull { it.id == doc.defaultVenueId } ?: venues.first()
        return VenueSelection(venue = fallback, mode = VenueSelectionMode.DEFAULT)
    }
}

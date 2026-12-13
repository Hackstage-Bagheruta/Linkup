package org.linkup.app.map

import org.json.JSONArray
import org.json.JSONObject

/**
 * Builds the 100% offline MapLibre Style JSON in code (zero tiles, zero sprites, zero glyphs, zero network).
 */
object MapStyleBuilder {
    const val SOURCE_FESTIVAL = "linkup-festival-source"
    const val SOURCE_ANCHORS = "linkup-anchors-source"
    const val SOURCE_OWN_LOCATION = "linkup-own-location-source"

    const val LAYER_BACKGROUND = "linkup-bg"
    const val LAYER_AREA_FILL = "linkup-area-fill"
    const val LAYER_PATH_LINE = "linkup-path-line"
    const val LAYER_FENCE_LINE = "linkup-fence-line"
    const val LAYER_BUILDINGS_3D = "linkup-buildings-3d"
    const val LAYER_POI_BADGES = "linkup-poi-badges"
    const val LAYER_LABELS = "linkup-labels"
    /** Stage labels only: the layer that sets icon-allow-overlap = true (MAP-LABELS 4b18ff82). */
    const val LAYER_LABELS_STAGE = "linkup-labels-stage"
    const val LAYER_OWN_LOCATION_HALO = "linkup-own-loc-halo"
    const val LAYER_OWN_LOCATION_DOT = "linkup-own-loc-dot"

    val INTERACTIVE_LAYERS: Array<String> = arrayOf(
        LAYER_BUILDINGS_3D,
        LAYER_POI_BADGES,
        LAYER_LABELS,
        LAYER_LABELS_STAGE,
        LAYER_AREA_FILL,
    )

    /**
     * Minimal blank MapLibre GL Style v8 JSON containing ONLY a local background layer.
     * Deliberately omits "glyphs" and "sprite" URLs so MapLibre never initiates any HTTP request.
     */
    fun buildOfflineBaseStyleJson(darkMode: Boolean): String {
        val bgPaint = JSONObject().put("background-color", MapPalette.backgroundHex(darkMode))
        val bgLayer = JSONObject()
            .put("id", LAYER_BACKGROUND)
            .put("type", "background")
            .put("paint", bgPaint)

        val root = JSONObject()
            .put("version", 8)
            .put("name", "LinkUp Offline MAP-v1")
            .put("sources", JSONObject())
            .put("layers", JSONArray().put(bgLayer))
        return root.toString()
    }

    /** Builds a single-Point GeoJSON FeatureCollection for the user's own GPS dot (or empty if null). */
    fun buildOwnLocationGeoJson(lon: Double?, lat: Double?): String {
        val features = JSONArray()
        if (lon != null && lat != null) {
            val geom = JSONObject()
                .put("type", "Point")
                .put("coordinates", JSONArray().put(lon).put(lat))
            val feat = JSONObject()
                .put("type", "Feature")
                .put("properties", JSONObject())
                .put("geometry", geom)
            features.put(feat)
        }
        return JSONObject()
            .put("type", "FeatureCollection")
            .put("features", features)
            .toString()
    }
}

package org.linkup.app.map

import org.json.JSONArray
import org.json.JSONObject

/**
 * Pure Kotlin MAP-v1 GeoJSON parser, validator, and anchor-point generator.
 * Matches frozen MAP-v1 contract in task MAP-2 (dc534be4).
 */
data class MapV1Metadata(
    val mapV: Int,
    val venue: String,
    val centerLon: Double,
    val centerLat: Double,
    val bearingDeg: Double,
    val defaultZoom: Double,
    val attribution: String,
    val generatedFrom: String,
    val layout: String? = null,
)

data class MapV1Feature(
    val id: String,
    val kind: String,
    val name: String?,
    val stage: String?,
    val heightM: Double,
    val geometryType: String,
    val anchorLon: Double,
    val anchorLat: Double,
)

data class MapV1Document(
    val metadata: MapV1Metadata,
    val features: List<MapV1Feature>,
    val normalizedGeoJson: String,
    val anchorPointsGeoJson: String,
)

object MapV1Parser {
    const val ASSET_PATH = "map/nibiru.geojson"
    const val MAX_GEOJSON_BYTES = 300 * 1024

    val ALLOWED_KINDS: Set<String> = setOf(
        "stage", "tent", "bar", "food", "wc", "medical", "info",
        "entrance", "exit", "charging", "water", "camping", "area", "fence", "path",
    )

    val POINT_BADGE_KINDS: Set<String> = setOf(
        "wc", "medical", "info", "entrance", "exit", "charging", "water",
    )

    val FLAT_POLYGON_KINDS: Set<String> = setOf("area", "camping")

    fun defaultHeightM(kind: String): Double = when (kind) {
        "stage" -> 8.0
        "tent" -> 4.0
        "bar", "food" -> 3.0
        "wc", "medical", "info", "charging" -> 2.5
        else -> 0.0
    }

    /**
     * Parses and validates a MAP-v1 GeoJSON string.
     * Throws [IllegalArgumentException] on any contract violation.
     */
    fun parseAndValidate(rawJson: String): MapV1Document {
        val rawBytes = rawJson.toByteArray(Charsets.UTF_8)
        require(rawBytes.size <= MAX_GEOJSON_BYTES) {
            "MAP-v1 GeoJSON exceeds 300 KB cap (${rawBytes.size} bytes)"
        }

        val root = JSONObject(rawJson)
        require(root.optString("type") == "FeatureCollection") {
            "Expected GeoJSON FeatureCollection"
        }

        val metaObj = root.optJSONObject("metadata")
            ?: throw IllegalArgumentException("Missing top-level 'metadata' object")
        val mapV = metaObj.optInt("map_v", -1)
        require(mapV == 1) { "Unsupported map_v=$mapV (expected 1)" }

        val venue = metaObj.optString("venue").trim()
        require(venue.isNotEmpty()) { "Missing metadata.venue" }

        val centerArr = metaObj.optJSONArray("center")
            ?: throw IllegalArgumentException("Missing metadata.center")
        require(centerArr.length() == 2) { "metadata.center must be [lon, lat]" }
        val centerLon = centerArr.getDouble(0)
        val centerLat = centerArr.getDouble(1)
        require(centerLon in -180.0..180.0 && centerLat in -90.0..90.0) {
            "metadata.center out of WGS84 bounds: [$centerLon, $centerLat]"
        }

        val bearingDeg = metaObj.optDouble("bearing_deg", 0.0)
        require(!bearingDeg.isNaN() && bearingDeg >= 0.0 && bearingDeg <= 360.0) {
            "metadata.bearing_deg out of 0..360: $bearingDeg"
        }

        val defaultZoom = metaObj.optDouble("default_zoom", Double.NaN)
        require(!defaultZoom.isNaN() && defaultZoom in 1.0..22.0) {
            "metadata.default_zoom invalid: $defaultZoom"
        }

        val attribution = metaObj.optString("attribution").trim()
        require(attribution.isNotEmpty()) { "Missing metadata.attribution" }

        val generatedFrom = metaObj.optString("generated_from").trim()
        val layout = if (metaObj.isNull("layout")) null else metaObj.optString("layout").ifBlank { null }

        val metadata = MapV1Metadata(
            mapV = mapV,
            venue = venue,
            centerLon = centerLon,
            centerLat = centerLat,
            bearingDeg = bearingDeg,
            defaultZoom = defaultZoom,
            attribution = attribution,
            generatedFrom = generatedFrom,
            layout = layout,
        )

        val rawFeatures = root.optJSONArray("features")
            ?: throw IllegalArgumentException("Missing 'features' array")

        val seenIds = HashSet<String>(rawFeatures.length())
        val parsedFeatures = ArrayList<MapV1Feature>(rawFeatures.length())
        val normalizedFeatures = JSONArray()
        val anchorFeatures = JSONArray()

        for (i in 0 until rawFeatures.length()) {
            val feat = rawFeatures.getJSONObject(i)
            require(feat.optString("type") == "Feature") { "Feature[$i] type != Feature" }

            val props = feat.optJSONObject("properties")
                ?: throw IllegalArgumentException("Feature[$i] missing properties")
            val id = props.optString("id").trim()
            require(id.isNotEmpty()) { "Feature[$i] missing non-empty id" }
            require(seenIds.add(id)) { "Duplicate feature id: $id" }

            val kind = props.optString("kind").trim()
            require(kind in ALLOWED_KINDS) { "Feature '$id' invalid kind: '$kind'" }

            val name = if (props.isNull("name")) null else props.optString("name").trim().ifEmpty { null }
            val stage = if (props.isNull("stage")) null else props.optString("stage").trim().ifEmpty { null }
            if (kind == "stage") {
                require(!stage.isNullOrEmpty()) { "Stage feature '$id' missing 'stage' prop" }
            }

            val heightM = if (props.has("height_m") && !props.isNull("height_m")) {
                props.getDouble("height_m")
            } else {
                defaultHeightM(kind)
            }
            require(!heightM.isNaN() && heightM >= 0.0) { "Feature '$id' invalid height_m=$heightM" }

            val geom = feat.optJSONObject("geometry")
                ?: throw IllegalArgumentException("Feature '$id' missing geometry")
            val geomType = geom.optString("type")
            val (anchorLon, anchorLat) = validateGeometryAndAnchor(id, geomType, geom)

            parsedFeatures.add(
                MapV1Feature(
                    id = id,
                    kind = kind,
                    name = name,
                    stage = stage,
                    heightM = heightM,
                    geometryType = geomType,
                    anchorLon = anchorLon,
                    anchorLat = anchorLat,
                )
            )

            // Normalized feature copy guarantees explicit numeric height_m for MapLibre expressions
            val normProps = JSONObject(props.toString())
            normProps.put("height_m", heightM)
            val normFeat = JSONObject()
            normFeat.put("type", "Feature")
            normFeat.put("properties", normProps)
            normFeat.put("geometry", geom)
            normalizedFeatures.put(normFeat)

            // Anchor point feature used for offline POI icons + pill label bitmaps
            val needsBadge = geomType == "Point" || kind in POINT_BADGE_KINDS
            val needsLabel = !name.isNullOrEmpty() && kind != "area" && kind != "fence" && kind != "path"
            if (needsBadge || needsLabel) {
                val anchorProps = JSONObject()
                anchorProps.put("id", id)
                anchorProps.put("kind", kind)
                anchorProps.put("name", name ?: JSONObject.NULL)
                if (stage != null) anchorProps.put("stage", stage)
                anchorProps.put("is_point", geomType == "Point")
                anchorProps.put("has_badge", needsBadge)
                anchorProps.put("has_label", needsLabel)
                anchorProps.put("icon_id", "poi_$kind")
                anchorProps.put("label_id", "lbl_$id")
                anchorProps.put("is_stage", kind == "stage")

                val anchorGeom = JSONObject()
                anchorGeom.put("type", "Point")
                anchorGeom.put("coordinates", JSONArray().put(anchorLon).put(anchorLat))

                val anchorFeat = JSONObject()
                anchorFeat.put("type", "Feature")
                anchorFeat.put("properties", anchorProps)
                anchorFeat.put("geometry", anchorGeom)
                anchorFeatures.put(anchorFeat)
            }
        }

        val normRoot = JSONObject()
        normRoot.put("type", "FeatureCollection")
        normRoot.put("features", normalizedFeatures)

        val anchorRoot = JSONObject()
        anchorRoot.put("type", "FeatureCollection")
        anchorRoot.put("features", anchorFeatures)

        return MapV1Document(
            metadata = metadata,
            features = parsedFeatures,
            normalizedGeoJson = normRoot.toString(),
            anchorPointsGeoJson = anchorRoot.toString(),
        )
    }

    /** Extracts valid stage names from fixtures/widget-seed.json content. */
    fun parseWidgetSeedStageNames(widgetSeedJson: String): Set<String> {
        val root = JSONObject(widgetSeedJson)
        val arr = root.optJSONArray("stages") ?: return emptySet()
        val names = LinkedHashSet<String>()
        for (i in 0 until arr.length()) {
            val s = arr.getJSONObject(i).optString("stage").trim()
            if (s.isNotEmpty()) names.add(s)
        }
        return names
    }

    private fun validateGeometryAndAnchor(
        id: String,
        geomType: String,
        geom: JSONObject,
    ): Pair<Double, Double> {
        val coords = geom.optJSONArray("coordinates")
            ?: throw IllegalArgumentException("Feature '$id' missing coordinates")
        return when (geomType) {
            "Point" -> {
                val (lon, lat) = readPoint(id, coords)
                lon to lat
            }
            "LineString" -> {
                require(coords.length() >= 2) { "LineString '$id' needs >= 2 coords" }
                var sumLon = 0.0
                var sumLat = 0.0
                for (i in 0 until coords.length()) {
                    val (lon, lat) = readPoint(id, coords.getJSONArray(i))
                    sumLon += lon
                    sumLat += lat
                }
                (sumLon / coords.length()) to (sumLat / coords.length())
            }
            "Polygon" -> {
                require(coords.length() >= 1) { "Polygon '$id' needs >= 1 ring" }
                var outerCentroid: Pair<Double, Double>? = null
                for (r in 0 until coords.length()) {
                    val ring = coords.getJSONArray(r)
                    val c = validateClosedRingAndCentroid(id, ring)
                    if (r == 0) outerCentroid = c
                }
                outerCentroid!!
            }
            "MultiPolygon" -> {
                require(coords.length() >= 1) { "MultiPolygon '$id' empty" }
                var firstCentroid: Pair<Double, Double>? = null
                for (p in 0 until coords.length()) {
                    val poly = coords.getJSONArray(p)
                    require(poly.length() >= 1) { "MultiPolygon '$id'[$p] empty" }
                    for (r in 0 until poly.length()) {
                        val c = validateClosedRingAndCentroid(id, poly.getJSONArray(r))
                        if (p == 0 && r == 0) firstCentroid = c
                    }
                }
                firstCentroid!!
            }
            "MultiLineString" -> {
                require(coords.length() >= 1) { "MultiLineString '$id' empty" }
                val firstLine = coords.getJSONArray(0)
                require(firstLine.length() >= 2) { "MultiLineString '$id'[0] needs >= 2 coords" }
                readPoint(id, firstLine.getJSONArray(firstLine.length() / 2))
            }
            else -> throw IllegalArgumentException("Feature '$id' unsupported geometry type: $geomType")
        }
    }

    private fun validateClosedRingAndCentroid(id: String, ring: JSONArray): Pair<Double, Double> {
        require(ring.length() >= 4) { "Polygon '$id' ring needs >= 4 vertices (got ${ring.length()})" }
        val first = readPoint(id, ring.getJSONArray(0))
        val last = readPoint(id, ring.getJSONArray(ring.length() - 1))
        require(first.first == last.first && first.second == last.second) {
            "Polygon '$id' ring is not closed (first=$first, last=$last)"
        }
        val uniqueCount = ring.length() - 1
        var sumLon = 0.0
        var sumLat = 0.0
        for (i in 0 until uniqueCount) {
            val (lon, lat) = readPoint(id, ring.getJSONArray(i))
            sumLon += lon
            sumLat += lat
        }
        return (sumLon / uniqueCount) to (sumLat / uniqueCount)
    }

    private fun readPoint(id: String, arr: JSONArray): Pair<Double, Double> {
        require(arr.length() >= 2) { "Feature '$id' coordinate pair invalid" }
        val lon = arr.getDouble(0)
        val lat = arr.getDouble(1)
        require(lon in -180.0..180.0 && lat in -90.0..90.0) {
            "Feature '$id' coordinate out of WGS84 bounds: [$lon, $lat]"
        }
        return lon to lat
    }
}

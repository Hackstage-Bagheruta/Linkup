package org.linkup.app.map

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.File

/**
 * Verifies MAP-4 / MAP-v1 offline GeoJSON contract against bundled asset + fixtures/widget-seed.json,
 * zero-network MapLibre Style JSON, own-location GeoJSON builder, and validation error guards.
 */
class MapV1ContractTest {

    private fun resolveMapAssetFile(): File {
        val candidates = listOf(
            File("build/generated/mapAssets/map/nibiru.geojson"),
            File("app/build/generated/mapAssets/map/nibiru.geojson"),
            File("../../fixtures/map/nibiru.geojson"),
            File("../fixtures/map/nibiru.geojson"),
            File("src/main/map_sample/nibiru_sample.geojson"),
            File("app/src/main/map_sample/nibiru_sample.geojson"),
        )
        return candidates.firstOrNull { it.exists() }
            ?: error("Could not locate MAP-v1 GeoJSON asset in ${candidates.map { it.path }}")
    }

    private fun resolveWidgetSeedFile(): File {
        val candidates = listOf(
            File("../../fixtures/widget-seed.json"),
            File("../fixtures/widget-seed.json"),
            File("fixtures/widget-seed.json"),
        )
        return candidates.firstOrNull { it.exists() }
            ?: error("Could not locate fixtures/widget-seed.json")
    }

    @Test
    fun bundledAssetsGeoJsonConformsToMapV1AndMatchesWidgetSeedStages() {
        val mapFile = resolveMapAssetFile()
        val rawMap = mapFile.readText(Charsets.UTF_8)
        assertTrue(
            "MAP-v1 GeoJSON must stay <= 300 KB (got ${rawMap.toByteArray(Charsets.UTF_8).size})",
            rawMap.toByteArray(Charsets.UTF_8).size <= MapV1Parser.MAX_GEOJSON_BYTES,
        )

        val doc = MapV1Parser.parseAndValidate(rawMap)
        assertEquals(1, doc.metadata.mapV)
        assertTrue(doc.metadata.venue.isNotBlank())
        assertTrue(
            "ODbL attribution must credit OpenStreetMap",
            doc.metadata.attribution.contains("OpenStreetMap"),
        )
        assertTrue(doc.features.isNotEmpty())

        // Unique IDs already checked by parser; assert explicitly
        val ids = doc.features.map { it.id }
        assertEquals(ids.size, ids.toSet().size)

        // Every kind=stage feature MUST exist in fixtures/widget-seed.json
        val widgetStages = MapV1Parser.parseWidgetSeedStageNames(resolveWidgetSeedFile().readText(Charsets.UTF_8))
        assertTrue("widget-seed.json must declare stages", widgetStages.isNotEmpty())
        val mapStages = doc.features.filter { it.kind == "stage" }.mapNotNull { it.stage }.toSet()
        assertTrue("Map must include at least one stage", mapStages.isNotEmpty())
        for (stageName in mapStages) {
            assertTrue(
                "Map stage '$stageName' not found in widget-seed.json ($widgetStages)",
                stageName in widgetStages,
            )
        }
        // Also check all widget-seed stages are represented on the map
        assertEquals(widgetStages, mapStages)
    }

    @Test
    fun offlineStyleJsonContainsZeroNetworkUrlsAndMatchesSharedPalette() {
        for (dark in listOf(true, false)) {
            val styleJson = MapStyleBuilder.buildOfflineBaseStyleJson(dark)
            assertFalse("Offline style must never reference http://", styleJson.contains("http://"))
            assertFalse("Offline style must never reference https://", styleJson.contains("https://"))
            assertFalse("Offline style must omit remote glyphs", styleJson.contains("\"glyphs\""))
            assertFalse("Offline style must omit remote sprite", styleJson.contains("\"sprite\""))
            assertTrue(styleJson.contains(MapPalette.backgroundHex(dark)))
        }
        assertEquals("#0A84FF", MapPalette.hexForKind("stage"))
        assertEquals(55.0, MapPalette.DEFAULT_PITCH_DEG, 0.0)
        assertEquals(0.88f, MapPalette.EXTRUSION_OPACITY, 0.001f)
    }

    @Test
    fun ownLocationGeoJsonBuilderHandlesNullAndValidCoordinates() {
        val empty = MapStyleBuilder.buildOwnLocationGeoJson(null, null)
        assertTrue(empty.contains("\"features\":[]"))

        val active = MapStyleBuilder.buildOwnLocationGeoJson(28.6095, 43.9245)
        assertTrue(active.contains("28.6095"))
        assertTrue(active.contains("43.9245"))
        assertTrue(active.contains("\"Point\""))
    }

    @Test
    fun defaultHeightsAndContractValidationGuardsWork() {
        assertEquals(8.0, MapV1Parser.defaultHeightM("stage"), 0.0)
        assertEquals(4.0, MapV1Parser.defaultHeightM("tent"), 0.0)
        assertEquals(3.0, MapV1Parser.defaultHeightM("bar"), 0.0)
        assertEquals(3.0, MapV1Parser.defaultHeightM("food"), 0.0)
        assertEquals(2.5, MapV1Parser.defaultHeightM("wc"), 0.0)
        assertEquals(2.5, MapV1Parser.defaultHeightM("medical"), 0.0)
        assertEquals(2.5, MapV1Parser.defaultHeightM("info"), 0.0)
        assertEquals(2.5, MapV1Parser.defaultHeightM("charging"), 0.0)
        assertEquals(0.0, MapV1Parser.defaultHeightM("path"), 0.0)

        // Reject map_v != 1
        assertRejects(
            """{"type":"FeatureCollection","metadata":{"map_v":2,"venue":"X","center":[28.6,43.9],"bearing_deg":0,"default_zoom":16,"attribution":"© OpenStreetMap contributors","generated_from":"t"},"features":[]}"""
        )

        // Reject duplicate ID
        assertRejects(
            """{"type":"FeatureCollection","metadata":{"map_v":1,"venue":"X","center":[28.6,43.9],"bearing_deg":0,"default_zoom":16,"attribution":"© OpenStreetMap contributors","generated_from":"t"},"features":[
                {"type":"Feature","properties":{"id":"dup","kind":"wc","name":"WC1"},"geometry":{"type":"Point","coordinates":[28.6,43.9]}},
                {"type":"Feature","properties":{"id":"dup","kind":"wc","name":"WC2"},"geometry":{"type":"Point","coordinates":[28.601,43.901]}}
            ]}"""
        )

        // Reject unclosed polygon ring
        assertRejects(
            """{"type":"FeatureCollection","metadata":{"map_v":1,"venue":"X","center":[28.6,43.9],"bearing_deg":0,"default_zoom":16,"attribution":"© OpenStreetMap contributors","generated_from":"t"},"features":[
                {"type":"Feature","properties":{"id":"p1","kind":"tent","name":"T"},"geometry":{"type":"Polygon","coordinates":[[[28.6,43.9],[28.61,43.9],[28.61,43.91],[28.6,43.91]]]}}
            ]}"""
        )

        // Reject unknown kind
        assertRejects(
            """{"type":"FeatureCollection","metadata":{"map_v":1,"venue":"X","center":[28.6,43.9],"bearing_deg":0,"default_zoom":16,"attribution":"© OpenStreetMap contributors","generated_from":"t"},"features":[
                {"type":"Feature","properties":{"id":"u1","kind":"rollercoaster","name":"R"},"geometry":{"type":"Point","coordinates":[28.6,43.9]}}
            ]}"""
        )

        // Default height_m filled when omitted
        val minimal = MapV1Parser.parseAndValidate(
            """{"type":"FeatureCollection","metadata":{"map_v":1,"venue":"X","center":[28.6,43.9],"bearing_deg":0,"default_zoom":16,"attribution":"© OpenStreetMap contributors","generated_from":"t"},"features":[
                {"type":"Feature","properties":{"id":"b1","kind":"bar","name":"Bar"},"geometry":{"type":"Polygon","coordinates":[[[28.6,43.9],[28.601,43.9],[28.601,43.901],[28.6,43.9]]]}}
            ]}"""
        )
        assertNotNull(minimal.features.singleOrNull())
        assertEquals(3.0, minimal.features[0].heightM, 0.0)
    }

    private fun assertRejects(json: String) {
        try {
            MapV1Parser.parseAndValidate(json)
            fail("Expected IllegalArgumentException for invalid MAP-v1 payload")
        } catch (_: IllegalArgumentException) {
            // expected
        }
    }
}

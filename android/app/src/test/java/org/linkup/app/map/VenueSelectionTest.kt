package org.linkup.app.map

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * VENUE-HALO (923ef7dc): replays all golden vectors from `core/map/traces/venue_selection_vectors.json`
 * against `fixtures/map/venues.json` and validates both `nibiru.geojson` and `halo.geojson` via [MapV1Parser].
 */
class VenueSelectionTest {

    private fun resolveRepoFile(relativePath: String): File {
        val candidates = listOf(
            File("../../$relativePath"),
            File("../$relativePath"),
            File(relativePath),
        )
        return candidates.firstOrNull { it.exists() }
            ?: error("Could not locate $relativePath in ${candidates.map { it.path }}")
    }

    @Test
    fun replaysAllVenueSelectionGoldenVectors() {
        val venuesJson = resolveRepoFile("fixtures/map/venues.json").readText(Charsets.UTF_8)
        val catalog = VenueCatalogDocument.parse(venuesJson)
        assertEquals(1, catalog.venuesVersion)
        assertEquals("nibiru", catalog.defaultVenueId)
        assertEquals(3, catalog.venues.size)
        assertTrue(catalog.venues.any { it.id == "beach_please" })

        // 4a5e5911 DECISION C: tightest containing selection_bbox wins (Beach Please nested in Nibiru)
        val onBeach = VenueSelector.selectVenue(catalog, gpsLat = 43.961921, gpsLon = 28.647915)
        assertEquals("beach_please", onBeach.venue.id)
        assertEquals(VenueSelectionMode.AUTO_GPS, onBeach.mode)
        // Even at NW corner of Beach Please (closer to Nibiru center), tightest box selects beach_please
        val onBeachNw = VenueSelector.selectVenue(catalog, gpsLat = 43.9642, gpsLon = 28.6458)
        assertEquals("beach_please", onBeachNw.venue.id)

        val vectorsJson = resolveRepoFile("core/map/traces/venue_selection_vectors.json").readText(Charsets.UTF_8)
        val vectorsRoot = JSONObject(vectorsJson)
        val cases = vectorsRoot.getJSONArray("cases")
        assertEquals("Expected 8 golden venue selection cases", 8, cases.length())

        for (i in 0 until cases.length()) {
            val c = cases.getJSONObject(i)
            val caseName = c.getString("name")
            val input = c.getJSONObject("input")
            val expected = c.getJSONObject("expected")

            val gpsFixObj = if (input.isNull("gpsFix")) null else input.optJSONObject("gpsFix")
            val gpsLat = gpsFixObj?.getDouble("lat")
            val gpsLon = gpsFixObj?.getDouble("lon")
            val manualVenueId = if (input.isNull("manualVenueId")) null else input.optString("manualVenueId")

            val actual = VenueSelector.selectVenue(
                doc = catalog,
                gpsLat = gpsLat,
                gpsLon = gpsLon,
                manualVenueId = manualVenueId,
            )

            val expectedVenueId = expected.getString("venueId")
            val expectedMode = expected.getString("mode")
            val expectedHasHeatmap = expected.getBoolean("hasHeatmap")
            val expectedStagesArr = expected.getJSONArray("stages")
            val expectedStages = ArrayList<String>(expectedStagesArr.length())
            for (s in 0 until expectedStagesArr.length()) {
                expectedStages.add(expectedStagesArr.getString(s))
            }

            assertEquals("[$caseName] venueId mismatch", expectedVenueId, actual.venueId)
            assertEquals("[$caseName] mode mismatch", expectedMode, actual.mode.wireValue)
            assertEquals("[$caseName] hasHeatmap mismatch", expectedHasHeatmap, actual.hasHeatmap)
            assertEquals("[$caseName] stages mismatch", expectedStages, actual.stages)
        }
    }

    @Test
    fun bothNibiruAndSalaHaloGeoJsonParseAndValidate() {
        val nibiruRaw = resolveRepoFile("fixtures/map/nibiru.geojson").readText(Charsets.UTF_8)
        val nibiruDoc = MapV1Parser.parseAndValidate(nibiruRaw)
        assertEquals(1, nibiruDoc.metadata.mapV)
        assertTrue(nibiruDoc.features.isNotEmpty())
        val nibiruStages = nibiruDoc.features
            .filter { it.kind == "stage" }
            .mapNotNull { it.stage }
            .toSet()
        assertEquals(setOf("Garden Stage", "Main Stage"), nibiruStages)

        val haloRaw = resolveRepoFile("fixtures/map/halo.geojson").readText(Charsets.UTF_8)
        val haloDoc = MapV1Parser.parseAndValidate(haloRaw)
        assertEquals(1, haloDoc.metadata.mapV)
        assertEquals("Sala Halo", haloDoc.metadata.venue)
        assertEquals(19.0, haloDoc.metadata.defaultZoom, 0.001)
        assertTrue(haloDoc.features.isNotEmpty())

        val haloKinds = haloDoc.features.map { it.kind }.toSet()
        for (requiredKind in listOf("stage", "bar", "entrance", "wc", "info", "exit")) {
            assertTrue(
                "Sala Halo GeoJSON missing required POI kind '$requiredKind' (found $haloKinds)",
                requiredKind in haloKinds,
            )
        }
        val haloStages = haloDoc.features
            .filter { it.kind == "stage" }
            .mapNotNull { it.stage }
            .toSet()
        assertEquals(setOf("Main Stage"), haloStages)
    }

    @Test
    fun selectorGuardsNonFiniteGpsAndInvalidBbox() {
        val fallback = VenueCatalogDocument.fallbackDefault()
        // Derived from the fixture, not a remembered list: the fallback is what the app runs on when
        // the asset is missing, so it must declare exactly the fixture's venues in fixture order.
        val fixtureIds = JSONObject(resolveRepoFile("fixtures/map/venues.json").readText(Charsets.UTF_8))
            .getJSONArray("venues")
            .let { arr -> (0 until arr.length()).map { arr.getJSONObject(it).getString("id") } }
        assertEquals(fixtureIds, fallback.venues.map { it.id })
        assertTrue(fallback.venues[0].hasHeatmap)
        assertFalse(fallback.venues[1].hasHeatmap)

        assertFalse(VenueSelector.inBbox(26.069, 44.4752, listOf(26.0, 44.0)))
        assertEquals(0.0, VenueSelector.haversineMeters(44.4752, 26.069, 44.4752, 26.069), 0.001)
        assertTrue(VenueSelector.haversineMeters(43.964269, 28.642998, 44.4752, 26.069) > 200_000.0)

        val nanSelection = VenueSelector.selectVenue(
            doc = fallback,
            gpsLat = Double.NaN,
            gpsLon = 26.069,
            manualVenueId = null,
        )
        assertEquals("nibiru", nanSelection.venueId)
        assertEquals(VenueSelectionMode.DEFAULT, nanSelection.mode)
    }
}

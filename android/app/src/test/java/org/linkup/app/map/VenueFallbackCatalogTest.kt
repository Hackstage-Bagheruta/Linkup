package org.linkup.app.map

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.protocol.ReportConstants
import org.linkup.app.protocol.ReportProtocol
import java.io.File

/**
 * ANDROID-VENUE-FALLBACK-BEACH-PLEASE (79c8c709).
 *
 * `VenueCatalogDocument.fallbackDefault()` is the catalog the app runs on when the `map/venues.json`
 * asset is missing or unreadable. It declared nibiru and halo but not beach_please, so at Beach Please
 * the venue could not be selected and admission — a union over the catalog's `selection_bbox` boxes —
 * had no box for it: the report was rejected in the field with nothing an organizer could do in the app.
 *
 * The durable assertions here are DERIVED FROM `fixtures/map/venues.json`, never from a remembered
 * list, so the next venue added to the fixture fails this test until it is in the fallback catalog:
 *  - the fallback declares every venue the fixture declares (and invents none);
 *  - every hardcoded number matches the fixture (center, bbox, derived selection_bbox);
 *  - **a report seated anywhere inside every fixture venue's own bbox is admitted**, and the tightest
 *    containing selection box is that venue itself (REPORT-3VENUES DECISION C, Beach Please nested
 *    inside Nibiru).
 *
 * The iOS port (`ios/LinkUp/Map/VenueCatalog.swift`, `fallbackDefault`) already declared all three;
 * `tools/venue_fallbacks.test.mjs` now checks presence on both sides, so the ports cannot drift.
 *
 * JVM only: no Robolectric and no asset, because the asset-missing path IS the fallback object.
 */
class VenueFallbackCatalogTest {

    private fun resolveRepoFile(relativePath: String): File {
        val candidates = listOf(
            File("../../$relativePath"),
            File("../$relativePath"),
            File(relativePath),
        )
        return candidates.firstOrNull { it.exists() }
            ?: error("Could not locate $relativePath in ${candidates.map { it.path }}")
    }

    /** The fixture, id -> entry, in fixture order. Both ports copy these numbers by hand. */
    private fun fixtureVenues(): Map<String, JSONObject> {
        val root = JSONObject(resolveRepoFile("fixtures/map/venues.json").readText(Charsets.UTF_8))
        val venues = root.getJSONArray("venues")
        val out = LinkedHashMap<String, JSONObject>(venues.length())
        for (i in 0 until venues.length()) {
            val venue = venues.getJSONObject(i)
            out[venue.getString("id")] = venue
        }
        return out
    }

    private fun doubles(obj: JSONObject, key: String): List<Double> {
        val arr = obj.getJSONArray(key)
        return (0 until arr.length()).map { arr.getDouble(it) }
    }

    @Test
    fun fallbackDeclaresEveryFixtureVenueAndInventsNone() {
        val fixture = fixtureVenues()
        val fallback = VenueCatalogDocument.fallbackDefault().venues.map { it.id }
        assertEquals(
            "the asset-missing fallback catalog must declare every venue in fixtures/map/venues.json " +
                "(missing=${fixture.keys.filter { it !in fallback }}, " +
                "invented=${fallback.filter { it !in fixture.keys }})",
            fixture.keys.toList(),
            fallback,
        )
        // Guard the guard: an empty fixture would make the comparison above vacuous.
        assertTrue("fixtures/map/venues.json declares no venues", fixture.size >= 3)
    }

    @Test
    fun fallbackHardcodesTheFixtureCoordinates() {
        val fixture = fixtureVenues()
        val byId = VenueCatalogDocument.fallbackDefault().venues.associateBy { it.id }
        for ((id, want) in fixture) {
            val got = byId.getValue(id)
            assertEquals("$id center", doubles(want, "center"), listOf(got.centerLon, got.centerLat))
            assertEquals("$id bbox", doubles(want, "bbox"), got.bbox)
            assertEquals("$id selection_bbox", doubles(want, "selection_bbox"), got.selectionBbox)
            assertEquals("$id default_zoom", want.getDouble("default_zoom"), got.defaultZoom, 0.0)
            assertEquals("$id bearing_deg", want.getDouble("bearing_deg"), got.bearingDeg, 0.0)
            assertEquals("$id has_heatmap", want.getBoolean("has_heatmap"), got.hasHeatmap)
            assertEquals("$id geojson", want.getString("geojson"), got.geojson)
        }
    }

    /**
     * The consequence that matters in the field: with only the fallback catalog, a fix inside a venue's
     * own bbox must be ADMITTED, i.e. contained by at least one `selection_bbox` in the catalog. Checked
     * through the production bounds type ([ReportConstants.VenueBoundsE6.contains]) with the same
     * microdegree conversion admission uses ([ReportProtocol.toMicro]), sampled at the bbox centre and
     * at points near each edge so a box that is merely close is not enough.
     */
    @Test
    fun fallbackAdmitsAReportInsideEveryFixtureVenueBbox() {
        val fixture = fixtureVenues()
        val boxes = VenueCatalogDocument.fallbackDefault().venues.map { venue ->
            val b = venue.selectionBbox
            ReportConstants.VenueBoundsE6(
                id = venue.id,
                minLatE6 = ReportProtocol.toMicro(b[1]),
                maxLatE6 = ReportProtocol.toMicro(b[3]),
                minLonE6 = ReportProtocol.toMicro(b[0]),
                maxLonE6 = ReportProtocol.toMicro(b[2]),
            )
        }
        assertTrue("fallback catalog produced no admission boxes", boxes.isNotEmpty())

        for ((id, venue) in fixture) {
            val bbox = doubles(venue, "bbox")
            val minLon = bbox[0]
            val minLat = bbox[1]
            val maxLon = bbox[2]
            val maxLat = bbox[3]
            // Centre, plus a point 1 % inside each corner: a box that only covers the centre is not
            // an admission box for a venue.
            val latStep = (maxLat - minLat) * 0.01
            val lonStep = (maxLon - minLon) * 0.01
            val seats = listOf(
                (minLat + maxLat) / 2.0 to (minLon + maxLon) / 2.0,
                (minLat + latStep) to (minLon + lonStep),
                (minLat + latStep) to (maxLon - lonStep),
                (maxLat - latStep) to (minLon + lonStep),
                (maxLat - latStep) to (maxLon - lonStep),
            )
            for ((lat, lon) in seats) {
                val latE6 = ReportProtocol.toMicro(lat)
                val lonE6 = ReportProtocol.toMicro(lon)
                assertTrue(
                    "a report at $lat,$lon (inside the $id bbox) is NOT admitted by the fallback " +
                        "catalog: no selection_bbox of ${boxes.map { it.id }} contains it. That is the " +
                        "field bug this test exists for.",
                    boxes.any { it.contains(latE6, lonE6) },
                )
                val tightest = VenueSelector.selectVenue(
                    doc = VenueCatalogDocument.fallbackDefault(),
                    gpsLat = lat,
                    gpsLon = lon,
                    manualVenueId = null,
                )
                assertEquals(
                    "the tightest containing venue at $lat,$lon must be $id (DECISION C: Beach Please " +
                        "is nested inside Nibiru, so the bigger box must not win)",
                    id,
                    tightest.venueId,
                )
            }
        }
    }

    /** The named case from the task: a report at Beach Please is admitted with only the fallback. */
    @Test
    fun beachPleaseCentreIsAdmittedByTheFallbackAlone() {
        val doc = VenueCatalogDocument.fallbackDefault()
        val beach = doc.venues.firstOrNull { it.id == "beach_please" }
            ?: error("fallback catalog has no beach_please: reports at Beach Please cannot be admitted")
        val lat = 43.961921
        val lon = 28.647915
        assertEquals(listOf(lon, lat), listOf(beach.centerLon, beach.centerLat))

        val b = beach.selectionBbox
        val box = ReportConstants.VenueBoundsE6(
            id = beach.id,
            minLatE6 = ReportProtocol.toMicro(b[1]),
            maxLatE6 = ReportProtocol.toMicro(b[3]),
            minLonE6 = ReportProtocol.toMicro(b[0]),
            maxLonE6 = ReportProtocol.toMicro(b[2]),
        )
        assertTrue(
            "an organizer standing at the Beach Please centre is not admitted by the fallback catalog",
            box.contains(ReportProtocol.toMicro(lat), ReportProtocol.toMicro(lon)),
        )
        assertEquals(
            "beach_please",
            VenueSelector.selectVenue(doc, lat, lon, manualVenueId = null).venueId,
        )
    }
}

package org.linkup.app.map

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.protocol.ReportConstants
import org.linkup.app.protocol.ReportProtocol
import java.io.File

/**
 * ANDROID-VENUE-FALLBACK-BEACH-PLEASE (79c8c709): `VenueCatalogDocument.fallbackDefault()` is the catalog
 * the app runs on when the `map/venues.json` asset is missing or unreadable, and it is the list that
 * `VenueSelector` admits a GPS fix into. It hardcoded nibiru and halo but not beach_please, so at Beach
 * Please the venue could not be selected at all and admission had no selection box to accept the report:
 * the organizer got a rejection with no way to fix it from the app.
 *
 * These tests keep the fallback catalog and `fixtures/map/venues.json` in step, and pin the consequence
 * that matters in the field — a report inside every venue's box is admitted. Kotlin/JVM only, no
 * Robolectric, no device: the asset-missing path is exactly the fallback object.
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

    /** `fixtures/map/venues.json` as id -> entry, the source of truth both ports copy by hand. */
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

    /** The selection box admission uses, derived from the fallback catalog entry (same mapping as
     * `ReportConstants.parseVenueBounds`: selection_bbox is `[west, south, east, north]`). */
    private fun admissionBounds(venue: VenueEntry): ReportConstants.VenueBoundsE6 {
        val box = venue.selectionBbox
        return ReportConstants.VenueBoundsE6(
            id = venue.id,
            minLatE6 = ReportProtocol.toMicro(box[1]),
            maxLatE6 = ReportProtocol.toMicro(box[3]),
            minLonE6 = ReportProtocol.toMicro(box[0]),
            maxLonE6 = ReportProtocol.toMicro(box[2]),
        )
    }

    @Test
    fun fallbackCatalogDeclaresEveryFixtureVenue() {
        val fixture = fixtureVenues()
        val fallback = VenueCatalogDocument.fallbackDefault()
        assertEquals(
            "fallback catalog must declare every venue in fixtures/map/venues.json (79c8c709)",
            fixture.keys.toList().sorted(),
            fallback.venues.map { it.id }.sorted(),
        )
        assertTrue(
            "beach_please must be in the asset-missing catalog, not only in the fixture",
            fallback.venues.any { it.id == "beach_please" },
        )
    }

    @Test
    fun fallbackCatalogHardcodesTheFixtureCoordinates() {
        val fixture = fixtureVenues()
        for (venue in VenueCatalogDocument.fallbackDefault().venues) {
            val want = fixture[venue.id] ?: error("fallback declares ${venue.id}, the fixture does not")
            val center = doubles(want, "center")
            assertEquals("${venue.id} centerLon", center[0], venue.centerLon, 1e-9)
            assertEquals("${venue.id} centerLat", center[1], venue.centerLat, 1e-9)
            assertEquals("${venue.id} bbox", doubles(want, "bbox"), venue.bbox)
            assertEquals("${venue.id} selection_bbox", doubles(want, "selection_bbox"), venue.selectionBbox)
            assertEquals("${venue.id} display_name", want.getString("display_name"), venue.displayName)
            assertEquals("${venue.id} geojson", want.getString("geojson"), venue.geojson)
            assertEquals("${venue.id} default_zoom", want.getDouble("default_zoom"), venue.defaultZoom, 1e-9)
            assertEquals("${venue.id} has_heatmap", want.getBoolean("has_heatmap"), venue.hasHeatmap)
        }
    }

    @Test
    fun fallbackCatalogAdmitsAReportInsideEveryFixtureVenue() {
        val fallback = VenueCatalogDocument.fallbackDefault()
        val bounds = fallback.venues.map { admissionBounds(it) }
        for ((id, venue) in fixtureVenues()) {
            val center = doubles(venue, "center")
            val centerLatE6 = ReportProtocol.toMicro(center[1])
            val centerLonE6 = ReportProtocol.toMicro(center[0])
            val containing = bounds.filter { it.contains(centerLatE6, centerLonE6) }
            assertTrue(
                "no fallback selection box admits a report at the $id centre (${center[1]}, ${center[0]}) — " +
                    "on a device without map/venues.json the report is rejected there",
                containing.isNotEmpty(),
            )
            // DECISION C parity with VenueSelector: the tightest containing box is the venue itself.
            val tightest = containing.minByOrNull {
                (it.maxLonE6.toLong() - it.minLonE6.toLong()) * (it.maxLatE6.toLong() - it.minLatE6.toLong())
            }
            assertEquals(
                "tightest fallback selection box at the $id centre must be $id (found ${tightest?.id} " +
                    "among ${containing.map { it.id }})",
                id,
                tightest?.id,
            )
            // And the selector agrees, which is what the map/report UI reads.
            val selection = VenueSelector.selectVenue(fallback, gpsLat = center[1], gpsLon = center[0])
            assertEquals("VenueSelector must pick $id at its own centre", id, selection.venueId)
            assertEquals(
                "a GPS pick is not a default fallback",
                VenueSelectionMode.AUTO_GPS,
                selection.mode,
            )
        }
    }

    @Test
    fun beachPleaseReportIsAdmittedByTheAssetMissingCatalog() {
        // The named regression: Beach Please centre, fixture coordinates 28.647915 / 43.961921.
        val bounds = VenueCatalogDocument.fallbackDefault().venues.map { admissionBounds(it) }
        val latE6 = ReportProtocol.toMicro(43.961921)
        val lonE6 = ReportProtocol.toMicro(28.647915)
        assertTrue(
            "the asset-missing fallback catalog must admit a report at Beach Please",
            bounds.any { it.contains(latE6, lonE6) },
        )
        assertTrue(
            "Beach Please must be its own admission box, not swallowed by the bigger Nibiru box",
            bounds.any { it.id == "beach_please" && it.contains(latE6, lonE6) },
        )
    }
}

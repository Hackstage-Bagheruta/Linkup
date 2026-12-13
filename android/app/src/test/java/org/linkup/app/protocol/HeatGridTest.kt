package org.linkup.app.protocol

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * HEAT-GRID v2 (b14b6cd9): replays every client-side group of `core/heatmap/traces/heatgrid_vectors.json`.
 *
 * The `aggregation` group is deliberately not replayed here: `aggregateCells` is a SERVER function (the
 * phone never aggregates crowd reports), and the task's port surface is geometry + payload. The server suite
 * (`server/org/server.test.mjs` + conformance) and the heat-grid server tests own that group.
 */
class HeatGridTest {
    private fun loadVectors(): JSONObject {
        val candidates = listOf(
            File("../../core/heatmap/traces/heatgrid_vectors.json"),
            File("../core/heatmap/traces/heatgrid_vectors.json"),
            File("core/heatmap/traces/heatgrid_vectors.json"),
        )
        val file = candidates.firstOrNull { it.exists() }
            ?: error("Could not locate heatgrid_vectors.json from ${File(".").absolutePath}")
        return JSONObject(file.readText(Charsets.UTF_8))
    }

    @Test
    fun constantsMatchTheSharedContract() {
        val c = loadVectors().getJSONObject("constants")
        assertEquals(c.getInt("payloadVersion"), HeatGrid.PAYLOAD_VERSION)
        assertEquals(c.getLong("microDegPerCell"), HeatGrid.MICRO_DEG_PER_CELL)
        assertEquals(c.getLong("latCellMin"), HeatGrid.LAT_CELL_MIN)
        assertEquals(c.getLong("latCellMax"), HeatGrid.LAT_CELL_MAX)
        assertEquals(c.getLong("lonCellMin"), HeatGrid.LON_CELL_MIN)
        assertEquals(c.getLong("lonCellMax"), HeatGrid.LON_CELL_MAX)
        assertEquals(c.getLong("lonSpan"), HeatGrid.LON_SPAN)
        assertEquals(c.getInt("cellIdScheme"), HeatGrid.CELL_ID_SCHEME)
        assertEquals(c.getInt("minReporters"), HeatGrid.MIN_REPORTERS)
        assertEquals(c.getLong("windowSec"), HeatGrid.WINDOW_SEC)
        assertEquals(c.getLong("organizerFreshSec"), HeatGrid.ORGANIZER_FRESH_SEC)
        assertEquals(c.getLong("organizerFutureSkewSec"), HeatGrid.ORGANIZER_FUTURE_SKEW_SEC)
        assertEquals(c.getInt("maxCellsPerPayload"), HeatGrid.MAX_CELLS_PER_PAYLOAD)
        assertEquals(c.getInt("payloadHeaderLen"), HeatGrid.PAYLOAD_HEADER_LEN)
        assertEquals(c.getInt("cellRecordLen"), HeatGrid.CELL_RECORD_LEN)
        val buckets = c.getJSONArray("reporterBuckets")
        assertEquals((0 until buckets.length()).map { buckets.getInt(it) }, HeatGrid.REPORTER_BUCKETS)
    }

    @Test
    fun cellSizeMatchesAtTheVenueLatitude() {
        val cellSize = loadVectors().getJSONObject("cellSize")
        for (key in listOf("at_0_deg", "at_44_5_deg")) {
            val v = cellSize.getJSONObject(key)
            val latDeg = if (key == "at_0_deg") 0.0 else 44.5
            val got = HeatGrid.cellSizeMetersAt(latDeg)
            assertEquals("$key latM", v.getDouble("latM"), got.latM, 1e-6)
            assertEquals("$key lonM", v.getDouble("lonM"), got.lonM, 1e-6)
        }
    }

    @Test
    fun cellVectorsReplayExactly() {
        val cells = loadVectors().getJSONArray("cells")
        assertTrue(cells.length() >= 20)
        for (i in 0 until cells.length()) {
            val v = cells.getJSONObject(i)
            val exp = v.getJSONObject("expected")
            val got = HeatGrid.cellOf(v.getLong("latE6"), v.getLong("lonE6"))
            assertEquals("${v.getString("id")} latCell", exp.getLong("latCell"), got.latCell)
            assertEquals("${v.getString("id")} lonCell", exp.getLong("lonCell"), got.lonCell)
            assertEquals("${v.getString("id")} cellId", exp.getLong("cellId"), got.cellId)
            assertEquals("${v.getString("id")} cellIdOf", exp.getLong("cellId"), HeatGrid.cellIdOf(v.getLong("latE6"), v.getLong("lonE6")))
        }
    }

    @Test
    fun outOfDomainFixesAreRefused() {
        val cases = loadVectors().getJSONArray("outOfDomain")
        assertEquals(6, cases.length())
        for (i in 0 until cases.length()) {
            val v = cases.getJSONObject(i)
            // The Kotlin API is Long: a non-integer / NaN fix cannot even be expressed, while the JS port
            // must throw for it. Those two vectors are satisfied by the type system, not a runtime check.
            val rawLat = v.get("latE6")
            val integral = rawLat is Number && rawLat.toDouble().isFinite() &&
                rawLat.toDouble() % 1.0 == 0.0
            if (!integral) {
                assertFalse("${v.getString("id")}: expected a non-integral/NaN latitude", integral)
                continue
            }
            val error = runCatching { HeatGrid.cellOf(v.getLong("latE6"), v.getLong("lonE6")) }.exceptionOrNull()
            assertTrue("${v.getString("id")}: expected a refusal", error is IllegalArgumentException)
            assertEquals("${v.getString("id")} message", v.getString("error"), error!!.message)
        }
    }

    @Test
    fun edgeEpsilonMatchesTheHalfOpenRule() {
        val cases = loadVectors().getJSONArray("edgeEpsilon")
        for (i in 0 until cases.length()) {
            val v = cases.getJSONObject(i)
            val a = v.getJSONObject("a")
            val b = v.getJSONObject("b")
            assertEquals("${v.getString("id")} a", a.getLong("cellId"), HeatGrid.cellIdOf(a.getLong("latE6"), a.getLong("lonE6")))
            assertEquals("${v.getString("id")} b", b.getLong("cellId"), HeatGrid.cellIdOf(b.getLong("latE6"), b.getLong("lonE6")))
            assertEquals(v.getString("id"), v.getBoolean("sameCell"), a.getLong("cellId") == b.getLong("cellId"))
        }
    }

    @Test
    fun bboxesAreHalfOpenAndUseTheRealVenueCentre() {
        val cases = loadVectors().getJSONArray("bboxes")
        for (i in 0 until cases.length()) {
            val v = cases.getJSONObject(i)
            val exp = v.getJSONObject("expected")
            val got = HeatGrid.cellBbox(v.getLong("cellId"))
            assertEquals("${v.getString("id")} minLat", exp.getLong("minLatE6"), got.minLatE6)
            assertEquals("${v.getString("id")} maxLat", exp.getLong("maxLatE6"), got.maxLatE6)
            assertEquals("${v.getString("id")} minLon", exp.getLong("minLonE6"), got.minLonE6)
            assertEquals("${v.getString("id")} maxLon", exp.getLong("maxLonE6"), got.maxLonE6)
            assertEquals("${v.getString("id")} centerLat", exp.getDouble("centerLat"), got.centerLat, 1e-9)
            assertEquals("${v.getString("id")} centerLon", exp.getDouble("centerLon"), got.centerLon, 1e-9)
            // The max corner belongs to the next cell / the excluded edge, never to this box.
            assertEquals("${v.getString("id")} minCornerInside", exp.getBoolean("minCornerInside"), true)
            assertTrue("${v.getString("id")} halfOpen", exp.getBoolean("halfOpen"))
            assertEquals("${v.getString("id")} latEdge", exp.getString("latEdge"), if (got.maxLatE6 == 90_000_000L) "edge_of_world" else "next_cell")
            assertEquals("${v.getString("id")} lonEdge", exp.getString("lonEdge"), if (got.maxLonE6 == 180_000_000L) "edge_of_world" else "next_cell")
        }
    }

    @Test
    fun payloadsEncodeAndDecodeByteForByte() {
        val payloads = loadVectors().getJSONArray("payloads")
        for (i in 0 until payloads.length()) {
            val v = payloads.getJSONObject(i)
            val input = v.getJSONObject("input")
            val cellsJson = input.getJSONArray("cells")
            val cells = (0 until cellsJson.length()).map { j ->
                val c = cellsJson.getJSONObject(j)
                HeatGrid.PayloadCell(c.getLong("cellId"), c.getInt("level"), c.getInt("reporterBucket"))
            }
            val encoded = HeatGrid.encodeGridPayload(cells, input.getInt("keyId"), input.getLong("snapshotAt"))
            val exp = v.getJSONObject("expected")
            assertEquals("${v.getString("id")} hex", exp.getString("hex"), encoded.toLowerHex())
            assertEquals("${v.getString("id")} length", exp.getInt("byteLength"), encoded.size)

            val decoded = HeatGrid.decodeGridPayload(encoded) as HeatGrid.DecodeResult.Ok
            val expDecoded = exp.getJSONObject("decoded")
            assertEquals("${v.getString("id")} keyId", expDecoded.getInt("keyId"), decoded.keyId)
            assertEquals("${v.getString("id")} snapshotAt", expDecoded.getLong("snapshotAt"), decoded.snapshotAt)
            val expCells = expDecoded.getJSONArray("cells")
            assertEquals(expCells.length(), decoded.cells.size)
            for (j in 0 until expCells.length()) {
                val e = expCells.getJSONObject(j)
                assertEquals(e.getLong("cellId"), decoded.cells[j].cellId)
                assertEquals(e.getInt("level"), decoded.cells[j].level)
                assertEquals(e.getInt("reporterBucket"), decoded.cells[j].reporterBucket)
            }
        }
    }

    @Test
    fun payloadRejectsAreNamedExactly() {
        val cases = loadVectors().getJSONArray("payloadRejects")
        assertEquals(12, cases.length())
        for (i in 0 until cases.length()) {
            val v = cases.getJSONObject(i)
            val got = HeatGrid.decodeGridPayload(v.getString("payloadHex").hexToBytes())
            val reason = (got as HeatGrid.DecodeResult.Error).reason
            assertEquals(v.getString("id"), v.getJSONObject("expected").getString("reason"), reason)
        }
    }

    @Test
    fun encodeRejectsRefuseInsteadOfInventingAByte() {
        val cases = loadVectors().getJSONArray("encodeRejects")
        for (i in 0 until cases.length()) {
            val v = cases.getJSONObject(i)
            val input = v.getJSONObject("input")
            val cellsJson = input.getJSONArray("cells")
            val cells = (0 until cellsJson.length()).map { j ->
                val c = cellsJson.getJSONObject(j)
                val level = if (c.isNull("level")) null else c.getInt("level")
                HeatGrid.PayloadCell(c.getLong("cellId"), level, c.getInt("reporterBucket"))
            }
            val error = runCatching {
                HeatGrid.encodeGridPayload(cells, input.getInt("keyId"), input.getLong("snapshotAt"))
            }.exceptionOrNull()
            assertTrue("${v.getString("id")}: expected a refusal", error is IllegalArgumentException)
            assertEquals(v.getString("id"), v.getString("error"), error!!.message)
        }
    }

    @Test
    fun lookupCellKeepsTheThreeWayDistinction() {
        val cases = loadVectors().getJSONArray("lookup")
        for (i in 0 until cases.length()) {
            val v = cases.getJSONObject(i)
            val aggJson = v.getJSONObject("aggregation").getJSONArray("cells")
            val cells = (0 until aggJson.length()).map { j ->
                val c = aggJson.getJSONObject(j)
                HeatGrid.AggregatedCell(
                    cellId = c.getLong("cellId"),
                    status = c.getString("status"),
                    level = if (c.isNull("level")) null else c.getInt("level"),
                    reporters = c.getInt("reporters"),
                    reporterBucket = if (c.isNull("reporterBucket")) null else c.getInt("reporterBucket"),
                )
            }
            val got = HeatGrid.lookupCell(HeatGrid.Aggregation(cells), v.getLong("cellId"))
            val exp = v.getJSONObject("expected")
            assertEquals("${v.getString("id")} status", exp.getString("status"), got.status)
            assertEquals("${v.getString("id")} level", if (exp.isNull("level")) null else exp.getInt("level"), got.level)
            assertEquals("${v.getString("id")} reporters", exp.getInt("reporters"), got.reporters)
            assertEquals(
                "${v.getString("id")} bucket",
                if (exp.isNull("reporterBucket")) null else exp.getInt("reporterBucket"),
                got.reporterBucket,
            )
        }
    }

    @Test
    fun v1PayloadIsRejectedByTheV2Reader() {
        // The two layouts never reinterpret each other: v2 refuses version 1, v1 refuses version 2.
        val v1 = byteArrayOf(1, HeatGrid.KIND_HEATMAP.toByte(), 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0)
        assertEquals("wrong_version", (HeatGrid.decodeGridPayload(v1) as HeatGrid.DecodeResult.Error).reason)
        assertFalse(HeatGrid.decodeGridPayload(HeatGrid.encodeGridPayload(
            listOf(HeatGrid.PayloadCell(160000400000L, 1, 0)),
        )) is HeatGrid.DecodeResult.Error)
    }
}

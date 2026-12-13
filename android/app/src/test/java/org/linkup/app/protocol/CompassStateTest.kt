package org.linkup.app.protocol

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * FIND-COMPASS Android: replays **every** case and sequence from
 * `core/radar/traces/compass_vectors.json` through [FindCompass]. The vectors are generated from
 * the reference `core/radar/compass.mjs`, so this test is the port's contract, not a second opinion.
 */
class CompassStateTest {

    private fun loadVectors(): JSONObject {
        val candidates = listOf(
            File("../../core/radar/traces/compass_vectors.json"),
            File("../core/radar/traces/compass_vectors.json"),
            File("core/radar/traces/compass_vectors.json"),
        )
        val file = candidates.firstOrNull { it.isFile }
            ?: error("Could not locate compass_vectors.json from ${File(".").absolutePath}")
        return JSONObject(file.readText(Charsets.UTF_8))
    }

    private fun tol(vectors: JSONObject): Double = vectors.getDouble("float_tolerance")

    private fun optDouble(obj: JSONObject, key: String): Double? =
        if (!obj.has(key) || obj.isNull(key)) null else obj.getDouble(key)

    private fun optLong(obj: JSONObject, key: String): Long? =
        if (!obj.has(key) || obj.isNull(key)) null else obj.getLong(key)

    private fun parsePlot(raw: JSONObject?): CompassPlot? {
        if (raw == null) return null
        return when (raw.getString("kind")) {
            "point" -> CompassPlot.Point(
                bearingDeg = raw.getDouble("bearingDeg"),
                bearingKnown = raw.getBoolean("bearingKnown"),
                haloM = raw.getDouble("haloM"),
                label = raw.getString("label"),
                rssiOverride = raw.optBoolean("rssiOverride", false),
                trueDistanceM = optDouble(raw, "trueDistanceM"),
            )
            "list" -> CompassPlot.ListRow(
                distanceM = optDouble(raw, "distanceM"),
                label = raw.getString("label"),
            )
            else -> error("unknown plot kind ${raw.getString("kind")}")
        }
    }

    private fun parseState(raw: JSONObject?): CompassState {
        if (raw == null) return FindCompass.newState()
        return CompassState(
            mode = CompassMode.fromWire(raw.optString("mode", "no_data")) ?: CompassMode.NO_DATA,
            knownStreak = raw.optInt("knownStreak", 0),
            lastKnownAt = optLong(raw, "lastKnownAt"),
            lastBearingDeg = optDouble(raw, "lastBearingDeg"),
        )
    }

    private fun assertState(expected: JSONObject, actual: CompassState, tol: Double, where: String) {
        assertEquals("$where state.mode", expected.getString("mode"), actual.mode.wire)
        assertEquals("$where state.knownStreak", expected.getInt("knownStreak"), actual.knownStreak)
        val lastAt = optLong(expected, "lastKnownAt")
        assertEquals("$where state.lastKnownAt", lastAt, actual.lastKnownAt)
        val lastBearing = optDouble(expected, "lastBearingDeg")
        if (lastBearing == null) {
            assertNull("$where state.lastBearingDeg", actual.lastBearingDeg)
        } else {
            assertNotNull("$where state.lastBearingDeg", actual.lastBearingDeg)
            assertEquals("$where state.lastBearingDeg", lastBearing, actual.lastBearingDeg!!, tol)
        }
    }

    private fun assertResult(expected: JSONObject, actual: CompassResult, tol: Double, where: String, checkState: Boolean) {
        assertEquals("$where mode", expected.getString("mode"), actual.mode.wire)
        val arrow = optDouble(expected, "arrowDeg")
        if (arrow == null) {
            assertNull("$where arrowDeg", actual.arrowDeg)
        } else {
            assertNotNull("$where arrowDeg", actual.arrowDeg)
            assertEquals("$where arrowDeg", arrow, actual.arrowDeg!!, tol)
        }
        val label = if (!expected.has("label") || expected.isNull("label")) null else expected.getString("label")
        assertEquals("$where label", label, actual.label)
        val precision = optDouble(expected, "precisionM")
        if (precision == null) {
            assertNull("$where precisionM", actual.precisionM)
        } else {
            assertNotNull("$where precisionM", actual.precisionM)
            assertEquals("$where precisionM", precision, actual.precisionM!!, tol)
        }
        val distText = if (!expected.has("distanceText") || expected.isNull("distanceText")) null else expected.getString("distanceText")
        assertEquals("$where distanceText", distText, actual.distanceText)
        val wedge = optDouble(expected, "wedgeDeg")
        if (wedge == null) {
            assertNull("$where wedgeDeg", actual.wedgeDeg)
        } else {
            assertNotNull("$where wedgeDeg", actual.wedgeDeg)
            assertEquals("$where wedgeDeg", wedge, actual.wedgeDeg!!, tol)
        }
        assertTrue("$where mode/state.mode agree", actual.mode == actual.state.mode)
        if (checkState) assertState(expected.getJSONObject("state"), actual.state, tol, where)
    }

    @Test
    fun constantsMatchTheReference() {
        val vectors = loadVectors()
        val constants = vectors.getJSONObject("constants")
        assertEquals(constants.getInt("arrowEnterTicks"), FindCompass.ARROW_ENTER_TICKS)
        assertEquals(constants.getLong("arrowExitSec"), FindCompass.ARROW_EXIT_SEC)
        assertEquals(constants.getDouble("maxHeadingAccuracyDeg"), FindCompass.MAX_HEADING_ACCURACY_DEG, 0.0)
        assertEquals(constants.getDouble("maxWedgeDeg"), FindCompass.MAX_WEDGE_DEG, 0.0)
        assertEquals(constants.getDouble("bandRightHereM"), FindCompass.BAND_RIGHT_HERE_M, 0.0)
        assertEquals(constants.getDouble("bandNearbyM"), FindCompass.BAND_NEARBY_M, 0.0)
        assertEquals(constants.getDouble("bandSameAreaM"), FindCompass.BAND_SAME_AREA_M, 0.0)
        assertEquals(constants.getDouble("poorHaloM"), FindCompass.POOR_HALO_M, 0.0)
    }

    @Test
    fun bandsGroupMatchesTheCoreVectors() {
        val vectors = loadVectors()
        val tol = tol(vectors)
        val bands = vectors.getJSONObject("bands")
        val text = bands.getJSONArray("text")
        val ticks = bands.getJSONArray("ticks")
        assertEquals(9, text.length())
        assertEquals(3, ticks.length())
        for (i in 0 until text.length()) {
            val c = text.getJSONObject(i)
            val id = c.getString("id")
            val input = c.getJSONObject("input")
            val want = c.getJSONObject("expected")
            val p = parsePlot(if (!input.has("plot") || input.isNull("plot")) null else input.getJSONObject("plot"))
            val expText = if (!want.has("distanceText") || want.isNull("distanceText")) null else want.getString("distanceText")
            val gotText = FindCompass.distanceText(p)
            assertEquals("$id distanceText", expText, gotText)
            if (p is CompassPlot.Point) assertNotEquals(id, "close by", gotText)
            val expWedge = optDouble(want, "wedgeDeg")
            val gotWedge = FindCompass.wedgeDeg(p)
            if (expWedge == null) {
                assertNull("$id wedgeDeg", gotWedge)
            } else {
                assertNotNull("$id wedgeDeg", gotWedge)
                assertEquals("$id wedgeDeg", expWedge, gotWedge!!, tol)
            }
        }
        for (i in 0 until ticks.length()) {
            val c = ticks.getJSONObject(i)
            val id = c.getString("id")
            val input = c.getJSONObject("input")
            val expected = c.getJSONObject("expected")
            val plot = parsePlot(if (!input.has("plot") || input.isNull("plot")) null else input.getJSONObject("plot"))
            val result = FindCompass.tick(
                plot = plot,
                headingDeg = optDouble(input, "headingDeg"),
                headingAccuracyDeg = optDouble(input, "headingAccuracyDeg"),
                prevState = parseState(if (!input.has("prevState") || input.isNull("prevState")) null else input.getJSONObject("prevState")),
                now = optLong(input, "now") ?: 0L,
            )
            assertEquals("$id mode", expected.getString("mode"), result.mode.wire)
            val arrow = optDouble(expected, "arrowDeg")
            if (arrow == null) assertNull("$id arrowDeg", result.arrowDeg)
            else {
                assertNotNull("$id arrowDeg", result.arrowDeg)
                assertEquals("$id arrowDeg", arrow, result.arrowDeg!!, tol)
            }
            val distText = if (!expected.has("distanceText") || expected.isNull("distanceText")) null else expected.getString("distanceText")
            assertEquals("$id distanceText", distText, result.distanceText)
            val wedge = optDouble(expected, "wedgeDeg")
            if (wedge == null) assertNull("$id wedgeDeg", result.wedgeDeg)
            else {
                assertNotNull("$id wedgeDeg", result.wedgeDeg)
                assertEquals("$id wedgeDeg", wedge, result.wedgeDeg!!, tol)
            }
        }
    }

    @Test
    fun everyCaseMatchesTheCoreVectors() {
        val vectors = loadVectors()
        val tol = tol(vectors)
        val cases = vectors.getJSONArray("cases")
        assertTrue("expected vectors", cases.length() > 0)
        for (i in 0 until cases.length()) {
            val case = cases.getJSONObject(i)
            val input = case.getJSONObject("input")
            val plot = parsePlot(if (!input.has("plot") || input.isNull("plot")) null else input.getJSONObject("plot"))
            val result = FindCompass.tick(
                plot = plot,
                headingDeg = optDouble(input, "headingDeg"),
                headingAccuracyDeg = optDouble(input, "headingAccuracyDeg"),
                prevState = parseState(if (!input.has("prevState") || input.isNull("prevState")) null else input.getJSONObject("prevState")),
                now = optLong(input, "now") ?: 0L,
            )
            assertResult(case.getJSONObject("expected"), result, tol, case.getString("id"), checkState = true)
        }
    }

    @Test
    fun everySequenceThreadsStateAndMatchesTheCoreVectors() {
        val vectors = loadVectors()
        val tol = tol(vectors)
        val sequences = vectors.getJSONArray("sequences")
        assertTrue("expected sequences", sequences.length() > 0)
        for (s in 0 until sequences.length()) {
            val sequence = sequences.getJSONObject(s)
            var state = FindCompass.newState()
            val ticks = sequence.getJSONArray("ticks")
            for (i in 0 until ticks.length()) {
                val tick = ticks.getJSONObject(i)
                val input = tick.getJSONObject("input")
                val plot = parsePlot(if (!input.has("plot") || input.isNull("plot")) null else input.getJSONObject("plot"))
                val result = FindCompass.tick(
                    plot = plot,
                    headingDeg = optDouble(input, "headingDeg"),
                    headingAccuracyDeg = optDouble(input, "headingAccuracyDeg"),
                    prevState = state,
                    now = optLong(input, "now") ?: 0L,
                )
                state = result.state
                assertResult(
                    tick.getJSONObject("expected"),
                    result,
                    tol,
                    "${sequence.getString("id")} tick $i",
                    checkState = tick.getJSONObject("expected").has("state"),
                )
            }
        }
    }
}

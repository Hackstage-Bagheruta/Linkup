package org.linkup.app.protocol

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import kotlin.math.abs

/**
 * FIND-WARMTH (d4b9c76f) Android: replays every shared vector from
 * `core/radar/traces/warmth_vectors.json` (levels 38, median 8, trend 7, best_distance 6,
 * sequences 10 = 69 vector cases) and mirrors `core/radar/warmth.mjs` for the boundaries,
 * one-sided hysteresis, 2 s median, best-distance source order, the secondary 3 dB / 4 s trend
 * with a 6 s warm-up, `startedAt`, and the restart that starts a new Find session.
 *
 * The shared verdicts are float-rounded to 1e-6, so every numeric assertion uses the vector's own
 * `float_tolerance`. Pure Kotlin + JUnit4, no Android types.
 */
class FindWarmthTest {

    private fun loadVectors(): JSONObject {
        val candidates = listOf(
            File("../../core/radar/traces/warmth_vectors.json"),
            File("../core/radar/traces/warmth_vectors.json"),
            File("core/radar/traces/warmth_vectors.json"),
        )
        val file = candidates.firstOrNull { it.exists() }
            ?: error("Could not locate warmth_vectors.json from ${File(".").absolutePath}")
        return JSONObject(file.readText(Charsets.UTF_8))
    }

    private fun tol(vectors: JSONObject): Double = vectors.getDouble("float_tolerance")

    private fun assertNear(expected: Double?, actual: Double?, message: String, tolerance: Double) {
        if (expected == null) {
            assertNull(message, actual)
            return
        }
        assertNotNull(message, actual)
        assertTrue("$message: $actual != $expected (tol $tolerance)", abs(expected - actual!!) <= tolerance)
    }

    private fun levelFromIndex(index: Int?): WarmthLevel? = index?.let { WarmthLevel.values()[it] }

    private fun trendFromWire(wire: String?): Trend = when (wire) {
        "closer" -> Trend.CLOSER
        "farther" -> Trend.FARTHER
        else -> Trend.NONE
    }

    private fun optDouble(obj: JSONObject, key: String): Double? =
        if (obj.isNull(key)) null else obj.getDouble(key)

    private fun doubles(array: JSONArray): List<Double> =
        (0 until array.length()).map { array.getDouble(it) }

    private fun strings(array: JSONArray): List<String> =
        (0 until array.length()).map { array.getString(it) }

    private fun distanceSamples(array: JSONArray): List<WarmthDistanceSample> =
        (0 until array.length()).map { i ->
            val sample = array.getJSONObject(i)
            WarmthDistanceSample(sample.getDouble("t"), sample.getDouble("d"))
        }

    private fun rssiSamples(array: JSONArray): List<WarmthRssiSample> =
        (0 until array.length()).map { i ->
            val sample = array.getJSONObject(i)
            WarmthRssiSample(sample.getDouble("t"), sample.getDouble("rssi"))
        }

    private fun findSequence(vectors: JSONObject, id: String): JSONObject {
        val sequences = vectors.getJSONArray("sequences")
        for (i in 0 until sequences.length()) {
            val sequence = sequences.getJSONObject(i)
            if (sequence.getString("id") == id) return sequence
        }
        error("missing sequence $id")
    }

    // --- shared contract ---------------------------------------------------------------------

    @Test
    fun constantsMatchTheSharedContract() {
        val constants = loadVectors().getJSONObject("constants")
        assertEquals(strings(constants.getJSONArray("levels")), FindWarmth.LEVEL_NAMES)
        assertEquals(doubles(constants.getJSONArray("boundariesM")), FindWarmth.BOUNDARIES_M)
        assertEquals(doubles(constants.getJSONArray("hysteresisM")), FindWarmth.HYSTERESIS_M)
        assertEquals(constants.getDouble("medianWindowSec"), FindWarmth.MEDIAN_WINDOW_SEC, 0.0)
        assertEquals(constants.getDouble("trendMinSpanSec"), FindWarmth.TREND_MIN_SPAN_SEC, 0.0)
        assertEquals(constants.getDouble("trendMinDeltaDb"), FindWarmth.TREND_MIN_DELTA_DB, 0.0)
        assertEquals(constants.getDouble("trendWarmupSec"), FindWarmth.TREND_WARMUP_SEC, 0.0)
        assertEquals(constants.getDouble("trendKeepSec"), FindWarmth.TREND_KEEP_SEC, 0.0)
        assertEquals(listOf(2.0, 10.0, 20.0, 50.0), FindWarmth.BOUNDARIES_M)
        assertEquals(listOf(1.0, 1.0, 3.0, 3.0), FindWarmth.HYSTERESIS_M)
    }

    // --- vector groups -----------------------------------------------------------------------

    @Test
    fun levelVectorsReplayExactly() {
        val cases = loadVectors().getJSONArray("level")
        for (i in 0 until cases.length()) {
            val c = cases.getJSONObject(i)
            val input = c.getJSONObject("input")
            val distance = optDouble(input, "distanceM")
            val previous = if (input.isNull("prevLevel")) null else levelFromIndex(input.getInt("prevLevel"))
            val expected = if (c.isNull("expected")) null else levelFromIndex(c.getInt("expected"))
            assertEquals("level[$i] $input", expected, FindWarmth.levelFor(distance, previous))
        }
    }

    @Test
    fun medianVectorsReplayExactly() {
        val vectors = loadVectors()
        val tolerance = tol(vectors)
        val cases = vectors.getJSONArray("median")
        for (i in 0 until cases.length()) {
            val c = cases.getJSONObject(i)
            val input = c.getJSONObject("input")
            val expected = if (c.isNull("expected")) null else c.getDouble("expected")
            val actual = FindWarmth.medianDistanceM(
                distanceSamples(input.getJSONArray("samples")),
                input.getDouble("now"),
            )
            assertNear(expected, actual, c.getString("id"), tolerance)
        }
    }

    @Test
    fun trendVectorsReplayExactly() {
        val cases = loadVectors().getJSONArray("trend")
        for (i in 0 until cases.length()) {
            val c = cases.getJSONObject(i)
            val expected = if (c.isNull("expected")) Trend.NONE else trendFromWire(c.getString("expected"))
            val actual = FindWarmth.trendFor(rssiSamples(c.getJSONObject("input").getJSONArray("samples")))
            assertEquals(c.getString("id"), expected, actual)
        }
    }

    @Test
    fun bestDistanceVectorsReplayExactly() {
        val vectors = loadVectors()
        val tolerance = tol(vectors)
        val cases = vectors.getJSONArray("best_distance")
        for (i in 0 until cases.length()) {
            val c = cases.getJSONObject(i)
            val id = c.getString("id")
            val input = c.getJSONObject("input")
            val estimate = FindWarmth.findDistanceM(
                uwbM = optDouble(input, "uwbM"),
                gpsDistanceM = optDouble(input, "gpsDistanceM"),
                gpsHaloM = optDouble(input, "gpsHaloM"),
                rssiDistanceM = optDouble(input, "rssiDistanceM"),
            )
            if (c.isNull("expected")) {
                assertNull(id, estimate)
                continue
            }
            val expected = c.getJSONObject("expected")
            assertNotNull(id, estimate)
            assertEquals("$id distance", expected.getDouble("distanceM"), estimate!!.distanceM, tolerance)
            assertEquals("$id source", expected.getString("source"), estimate.source.name.lowercase())
        }
    }

    @Test
    fun sequenceVectorsReplayStepByStep() {
        val vectors = loadVectors()
        val tolerance = tol(vectors)
        val sequences = vectors.getJSONArray("sequences")
        for (s in 0 until sequences.length()) {
            val sequence = sequences.getJSONObject(s)
            val sequenceId = sequence.getString("id")
            val find = FindWarmth()
            val steps = sequence.getJSONArray("steps")
            for (i in 0 until steps.length()) {
                val step = steps.getJSONObject(i)
                val input = step.getJSONObject("input")
                val expected = step.getJSONObject("expected")
                // A restart is a NEW Find session: fresh tracker before this step.
                if (input.optBoolean("restart", false)) find.reset()
                val out = find.update(
                    nowSec = input.getDouble("now"),
                    distanceM = optDouble(input, "distanceM"),
                    rssiDbm = optDouble(input, "rssi"),
                )
                val where = "$sequenceId[$i]"
                val expectedLevel = if (expected.isNull("level")) null else levelFromIndex(expected.getInt("level"))
                val expectedLevelName = if (expected.isNull("levelName")) null else expected.getString("levelName")
                val expectedTrend = if (expected.isNull("trend")) Trend.NONE else trendFromWire(expected.getString("trend"))
                val expectedMedian = if (expected.isNull("medianM")) null else expected.getDouble("medianM")

                assertEquals("$where level", expectedLevel, out.level)
                assertEquals("$where levelName", expectedLevelName, out.level?.name?.lowercase())
                assertNear(expectedMedian, out.distanceM, "$where median", tolerance)
                assertEquals("$where trend", expectedTrend, out.trend)
                assertEquals("$where changed", expected.getBoolean("changed"), out.changed)
                assertEquals("$where startedAt", expected.getDouble("startedAt"), out.startedAt, tolerance)
            }
        }
    }

    // --- regression / field-bug guarantees ---------------------------------------------------

    @Test
    fun fieldBugNoiseAtVeryHotStaysVeryHot() {
        val sequence = findSequence(loadVectors(), "noise_pm4db_at_1p5m")
        val steps = sequence.getJSONArray("steps")
        assertTrue("the field-bug replay is long", steps.length() > 100)
        for (i in 0 until steps.length()) {
            val expected = steps.getJSONObject(i).getJSONObject("expected")
            assertEquals("step $i level", "very_hot", expected.getString("levelName"))
            assertTrue("step $i has no trend arrow", expected.isNull("trend"))
        }
        assertTrue(
            "the old +-1 dB/3 s model did say Colder",
            sequence.getJSONObject("regression").getInt("old_rssiTrend_colder_steps") > 0,
        )
    }

    @Test
    fun noFlickerAroundAnyBoundary() {
        val vectors = loadVectors()
        for (id in listOf("flicker_2m", "flicker_10m", "flicker_20m", "flicker_50m")) {
            val steps = findSequence(vectors, id).getJSONArray("steps")
            var changes = 0
            for (i in 0 until steps.length()) {
                if (steps.getJSONObject(i).getJSONObject("expected").getBoolean("changed")) changes += 1
            }
            assertEquals("$id must not flicker", 0, changes)
        }
    }

    @Test
    fun walkAwayAndBackChangesOncePerBoundary() {
        val steps = findSequence(loadVectors(), "walk_away_and_back").getJSONArray("steps")
        val changes = ArrayList<String>()
        for (i in 0 until steps.length()) {
            val expected = steps.getJSONObject(i).getJSONObject("expected")
            if (expected.getBoolean("changed")) changes.add(expected.getString("levelName"))
        }
        assertEquals(listOf("hot", "warm", "cool", "cold", "cool", "warm", "hot", "very_hot"), changes)
    }

    @Test
    fun noTrendDuringTheFirstSixSecondsThenThreeDecibelsOverFour() {
        val find = FindWarmth()
        val trends = ArrayList<Trend>()
        for (i in 0..16) {
            val out = find.update(nowSec = 100.0 + i * 0.5, distanceM = 15.0, rssiDbm = -80.0 + i)
            trends.add(out.trend)
        }
        assertTrue("t <= 106 s has no arrow", trends.subList(0, 13).all { it == Trend.NONE })
        assertTrue("after warm-up the >= 3 dB / >= 4 s arrow appears", trends.subList(13, trends.size).all { it == Trend.CLOSER })
    }

    @Test
    fun approachShowsTheCloserArrowOnlyAfterTheWarmUp() {
        val sequence = findSequence(loadVectors(), "trend_closer_secondary")
        val steps = sequence.getJSONArray("steps")
        val firstNow = steps.getJSONObject(0).getJSONObject("input").getDouble("now")
        var closer = 0
        for (i in 0 until steps.length()) {
            val input = steps.getJSONObject(i).getJSONObject("input")
            val expected = steps.getJSONObject(i).getJSONObject("expected")
            assertFalse("level is always present", expected.isNull("levelName"))
            if (!expected.isNull("trend") && expected.getString("trend") == "closer") {
                closer += 1
                assertTrue("arrow only after the 6 s warm-up", input.getDouble("now") - firstNow > 6.0)
            }
        }
        assertTrue(closer > 0)
    }

    @Test
    fun restartResetsWarmUpAndStartsANewSession() {
        val vectors = loadVectors()
        val tolerance = tol(vectors)
        val steps = findSequence(vectors, "restart_resets_warmup").getJSONArray("steps")

        val restartIndex = (0 until steps.length()).first {
            steps.getJSONObject(it).getJSONObject("input").optBoolean("restart", false)
        }
        assertTrue("there is a restart step", restartIndex > 0)
        assertEquals(
            "session 1 already had the arrow before the restart",
            "closer",
            steps.getJSONObject(restartIndex - 1).getJSONObject("expected").getString("trend"),
        )

        val t0 = steps.getJSONObject(restartIndex).getJSONObject("input").getDouble("now")
        for (i in restartIndex until steps.length()) {
            val input = steps.getJSONObject(i).getJSONObject("input")
            val expected = steps.getJSONObject(i).getJSONObject("expected")
            assertEquals("step $i startedAt", t0, expected.getDouble("startedAt"), tolerance)
            if (input.getDouble("now") - t0 <= FindWarmth.TREND_WARMUP_SEC) {
                assertTrue("step $i has no arrow inside the warm-up", expected.isNull("trend"))
            }
        }
        assertFalse(
            "the first level of a new session is not a change",
            steps.getJSONObject(restartIndex).getJSONObject("expected").getBoolean("changed"),
        )

        fun trendAt(dt: Double): String? {
            for (i in restartIndex until steps.length()) {
                val input = steps.getJSONObject(i).getJSONObject("input")
                if (abs(input.getDouble("now") - t0 - dt) < 1e-6) {
                    val expected = steps.getJSONObject(i).getJSONObject("expected")
                    return if (expected.isNull("trend")) null else expected.getString("trend")
                }
            }
            error("no restart step at +$dt s")
        }
        assertNull("+5.9 s is still warm-up", trendAt(5.9))
        assertNull("+6.0 s is still warm-up (inclusive)", trendAt(6.0))
        assertEquals("+6.1 s shows the arrow again", "closer", trendAt(6.1))
    }

    // --- boundary / hysteresis / noise (hand-written, beyond the vectors) --------------------

    @Test
    fun exactBoundariesWithoutHistory() {
        assertEquals(WarmthLevel.VERY_HOT, FindWarmth.levelFor(1.99, null))
        assertEquals(WarmthLevel.VERY_HOT, FindWarmth.levelFor(2.0, null))
        assertEquals(WarmthLevel.HOT, FindWarmth.levelFor(2.01, null))

        assertEquals(WarmthLevel.HOT, FindWarmth.levelFor(9.99, null))
        assertEquals(WarmthLevel.HOT, FindWarmth.levelFor(10.0, null))
        assertEquals(WarmthLevel.WARM, FindWarmth.levelFor(10.01, null))

        assertEquals(WarmthLevel.WARM, FindWarmth.levelFor(19.99, null))
        assertEquals(WarmthLevel.WARM, FindWarmth.levelFor(20.0, null))
        assertEquals(WarmthLevel.COOL, FindWarmth.levelFor(20.01, null))

        assertEquals(WarmthLevel.COOL, FindWarmth.levelFor(49.99, null))
        assertEquals(WarmthLevel.COOL, FindWarmth.levelFor(50.0, null))
        assertEquals(WarmthLevel.COLD, FindWarmth.levelFor(50.01, null))

        assertEquals(WarmthLevel.VERY_HOT, FindWarmth.levelFor(0.0, null))
        assertEquals(WarmthLevel.COLD, FindWarmth.levelFor(1_000.0, null))
        assertEquals(WarmthLevel.VERY_HOT, FindWarmth.levelFor(-1.0, null))
    }

    @Test
    fun hysteresisIsOneSided() {
        // Very hot -> Hot only above 2 + 1 = 3 m; Hot -> Very hot at the nominal 2 m.
        assertEquals(WarmthLevel.VERY_HOT, FindWarmth.levelFor(2.01, WarmthLevel.VERY_HOT))
        assertEquals(WarmthLevel.VERY_HOT, FindWarmth.levelFor(3.0, WarmthLevel.VERY_HOT))
        assertEquals(WarmthLevel.HOT, FindWarmth.levelFor(3.01, WarmthLevel.VERY_HOT))
        assertEquals(WarmthLevel.HOT, FindWarmth.levelFor(2.01, WarmthLevel.HOT))
        assertEquals(WarmthLevel.VERY_HOT, FindWarmth.levelFor(2.0, WarmthLevel.HOT))
        assertEquals(WarmthLevel.VERY_HOT, FindWarmth.levelFor(1.0, WarmthLevel.HOT))

        // Hot -> Warm only above 10 + 1 = 11 m; Warm -> Hot at the nominal 10 m.
        assertEquals(WarmthLevel.HOT, FindWarmth.levelFor(10.5, WarmthLevel.HOT))
        assertEquals(WarmthLevel.HOT, FindWarmth.levelFor(11.0, WarmthLevel.HOT))
        assertEquals(WarmthLevel.WARM, FindWarmth.levelFor(11.01, WarmthLevel.HOT))
        assertEquals(WarmthLevel.WARM, FindWarmth.levelFor(10.01, WarmthLevel.WARM))
        assertEquals(WarmthLevel.HOT, FindWarmth.levelFor(10.0, WarmthLevel.WARM))
        assertEquals(WarmthLevel.HOT, FindWarmth.levelFor(9.0, WarmthLevel.WARM))

        // Warm -> Cool only above 20 + 3 = 23 m; Cool -> Warm at the nominal 20 m.
        assertEquals(WarmthLevel.WARM, FindWarmth.levelFor(21.0, WarmthLevel.WARM))
        assertEquals(WarmthLevel.WARM, FindWarmth.levelFor(23.0, WarmthLevel.WARM))
        assertEquals(WarmthLevel.COOL, FindWarmth.levelFor(23.01, WarmthLevel.WARM))
        assertEquals(WarmthLevel.COOL, FindWarmth.levelFor(20.01, WarmthLevel.COOL))
        assertEquals(WarmthLevel.WARM, FindWarmth.levelFor(20.0, WarmthLevel.COOL))
        assertEquals(WarmthLevel.WARM, FindWarmth.levelFor(19.0, WarmthLevel.COOL))

        // Cool -> Cold only above 50 + 3 = 53 m; Cold -> Cool at the nominal 50 m.
        assertEquals(WarmthLevel.COOL, FindWarmth.levelFor(52.0, WarmthLevel.COOL))
        assertEquals(WarmthLevel.COOL, FindWarmth.levelFor(53.0, WarmthLevel.COOL))
        assertEquals(WarmthLevel.COLD, FindWarmth.levelFor(53.01, WarmthLevel.COOL))
        assertEquals(WarmthLevel.COLD, FindWarmth.levelFor(50.01, WarmthLevel.COLD))
        assertEquals(WarmthLevel.COOL, FindWarmth.levelFor(50.0, WarmthLevel.COLD))
        assertEquals(WarmthLevel.COOL, FindWarmth.levelFor(49.0, WarmthLevel.COLD))

        // Multi-boundary jumps are allowed in both directions.
        assertEquals(WarmthLevel.COLD, FindWarmth.levelFor(60.0, WarmthLevel.VERY_HOT))
        assertEquals(WarmthLevel.VERY_HOT, FindWarmth.levelFor(1.0, WarmthLevel.COLD))
        assertEquals(WarmthLevel.WARM, FindWarmth.levelFor(12.0, WarmthLevel.VERY_HOT))
        assertEquals(WarmthLevel.COOL, FindWarmth.levelFor(25.0, WarmthLevel.HOT))
    }

    @Test
    fun medianIgnoresASingleSpike() {
        val find = FindWarmth()
        find.update(0.0, 1.5)
        find.update(1.0, 1.5)
        assertEquals(WarmthLevel.VERY_HOT, find.update(2.0, 1.5).level)

        val spike = find.update(2.5, 40.0)
        assertEquals("a single 40 m spike must not move the level", WarmthLevel.VERY_HOT, spike.level)
        assertEquals(1.5, spike.distanceM!!, 1e-9)
    }

    @Test
    fun fourDecibelRssiNoiseAtVeryHotStaysVeryHot() {
        val find = FindWarmth()
        val noise = doubleArrayOf(-70.0, -66.0, -74.0, -68.0, -72.0, -66.0, -74.0, -70.0)
        for ((second, rssi) in noise.withIndex()) {
            val state = find.update(second.toDouble(), 1.5, rssi)
            assertEquals("sample $second", WarmthLevel.VERY_HOT, state.level)
            assertEquals(1.5, state.distanceM!!, 1e-6)
        }
    }

    @Test
    fun nullDistancePolicy() {
        // No estimate yet: level is null, not a false COLD.
        val empty = FindWarmth().update(0.0, null)
        assertNull(empty.level)
        assertNull(empty.distanceM)
        assertFalse(empty.changed)

        // A recent sample keeps the level and the median while it is still inside the 2 s window.
        val find = FindWarmth()
        find.update(0.0, 1.0)
        val kept = find.update(1.0, null)
        assertEquals(WarmthLevel.VERY_HOT, kept.level)
        assertEquals(1.0, kept.distanceM!!, 1e-6)
        assertFalse(kept.changed)

        // After the window empties the median is null but the last level is kept.
        val emptied = find.update(3.1, null)
        assertEquals(WarmthLevel.VERY_HOT, emptied.level)
        assertNull(emptied.distanceM)
        assertFalse(emptied.changed)

        assertNull(FindWarmth.levelFor(null, null))
        assertEquals(WarmthLevel.HOT, FindWarmth.levelFor(null, WarmthLevel.HOT))
        assertEquals(WarmthLevel.HOT, FindWarmth.levelFor(Double.NaN, WarmthLevel.HOT))
    }

    @Test
    fun invalidDistancesBeforeAnyEstimateKeepTheLevelNull() {
        val find = FindWarmth()
        assertNull(find.update(0.0, Double.NaN).level)
        assertNull(find.update(1.0, -1.0).level)
        assertNull(find.update(2.0, Double.POSITIVE_INFINITY).level)
    }

    @Test
    fun changedOnlyWhenTheLevelActuallyChanges() {
        val find = FindWarmth(medianWindowSec = 0.0)
        assertFalse("first tick establishes the level", find.update(0.0, 1.0).changed)
        assertFalse(find.update(1.0, 1.2).changed)
        assertTrue("VERY_HOT -> HOT", find.update(2.0, 5.0).changed)
        assertFalse(find.update(3.0, 5.0).changed)
    }

    @Test
    fun resetForgetsHistoryLevelTrendAndWarmup() {
        val find = FindWarmth(medianWindowSec = 0.0)
        find.update(0.0, 1.0, -70.0)
        find.reset()

        val cold = find.update(10.0, 60.0)
        assertEquals(WarmthLevel.COLD, cold.level)
        assertFalse("first tick after reset establishes, not changes", cold.changed)
        assertEquals(Trend.NONE, find.update(11.0, 60.0, -60.0).trend)
    }

    @Test
    fun hapticPerLevelIsDistinctAndShrinksWithDistance() {
        assertEquals(120L, FindWarmth.hapticFor(WarmthLevel.VERY_HOT))
        assertEquals(80L, FindWarmth.hapticFor(WarmthLevel.HOT))
        assertEquals(50L, FindWarmth.hapticFor(WarmthLevel.WARM))
        assertEquals(25L, FindWarmth.hapticFor(WarmthLevel.COOL))
        assertEquals(0L, FindWarmth.hapticFor(WarmthLevel.COLD))

        val byLevel = WarmthLevel.values().map { FindWarmth.hapticFor(it) }
        assertEquals("distinct buzz per level", byLevel.size, byLevel.toSet().size)
        assertEquals("hotter must buzz at least as long", byLevel.sortedDescending(), byLevel)
    }
}

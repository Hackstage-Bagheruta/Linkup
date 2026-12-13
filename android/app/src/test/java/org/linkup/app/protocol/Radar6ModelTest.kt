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
 * RADAR-6 Android: replays every shared vector from core/radar/traces/radar6_vectors.json.
 * Mirrors core/radar/radar6.test.mjs for constants, TTL-aware smoothing with the
 * correlated-accuracy floor, range zoom, plot (point + halo, list, clamp) and the r6 invariants
 * (never a ring; halo < own_acc + peer_acc; clamped at the rim).
 *
 * The shared verdicts come from main (`feat/radar6-core @ 6acf1af` merged as b101ef8) and are
 * float-rounded to 1e-6, so every numeric assertion uses the vector's own float_tolerance.
 * Vector counts: 11 smooth, 16 range (one NaN/null input), 32 plot. The 8 `find_cadence`
 * vectors are NOT replayed here: their consumer (`senderDecision` `lastReqAt` wiring) lives in
 * LinkUpBleService and is Phase 2.
 */
class Radar6ModelTest {
    private fun loadVectors(): JSONObject {
        val candidates = listOf(
            File("../../core/radar/traces/radar6_vectors.json"),
            File("../core/radar/traces/radar6_vectors.json"),
            File("core/radar/traces/radar6_vectors.json"),
        )
        val file = candidates.firstOrNull { it.exists() }
            ?: error("Could not locate radar6_vectors.json from ${File(".").absolutePath}")
        return JSONObject(file.readText(Charsets.UTF_8))
    }

    private fun tol(vectors: JSONObject): Double = vectors.getDouble("float_tolerance")

    private fun assertNear(expected: Double, actual: Double?, message: String, tol: Double) {
        assertNotNull(message, actual)
        assertTrue("$message: $actual != $expected (tol $tol)", abs(expected - actual!!) <= tol)
    }

    private fun fixes(array: JSONArray?): List<Radar6.Fix> {
        if (array == null) return emptyList()
        return (0 until array.length()).map { i ->
            val f = array.getJSONObject(i)
            Radar6.Fix(
                lat = f.getDouble("lat"),
                lon = f.getDouble("lon"),
                accuracyM = f.getDouble("accuracyM"),
                at = f.getLong("at"),
            )
        }
    }

    private fun plotFor(input: JSONObject): Radar6Plot = Radar6.plotR6(
        now = input.getLong("now"),
        own = input.optJSONObject("own")?.let {
            Radar6.OwnFix(
                lat = it.getDouble("lat"),
                lon = it.getDouble("lon"),
                accuracyM = it.getDouble("accuracyM"),
                age = it.getLong("age"),
            )
        },
        peer = input.optJSONObject("peer")?.let {
            Radar6.PeerFix(
                lat = it.getDouble("lat"),
                lon = it.getDouble("lon"),
                accuracyM = it.getDouble("accuracyM"),
                rxAt = if (it.isNull("rxAt")) null else it.getLong("rxAt"),
            )
        },
        ownHistory = fixes(input.optJSONArray("ownHistory")),
        peerHistory = fixes(input.optJSONArray("peerHistory")),
        rssiDistanceM = if (input.isNull("rssiDistanceM")) null else input.getDouble("rssiDistanceM"),
        rangeM = if (input.isNull("rangeM")) null else input.getInt("rangeM"),
        peerMaxAgeSec = if (input.has("peerMaxAgeSec")) {
            input.getLong("peerMaxAgeSec")
        } else {
            Radar6.PEER_FIX_TTL_SEC
        },
        rssiDbm = if (input.isNull("rssiDbm")) null else input.getDouble("rssiDbm"),
        rssiAgeSec = if (input.isNull("rssiAgeSec")) null else input.getDouble("rssiAgeSec"),
        rssiContradicted = if (input.has("rssiContradicted") && !input.isNull("rssiContradicted")) {
            input.getBoolean("rssiContradicted")
        } else {
            null
        },
        headingAccuracyDeg = if (input.has("headingAccuracyDeg") && !input.isNull("headingAccuracyDeg")) {
            input.getDouble("headingAccuracyDeg")
        } else {
            null
        },
    )

    @Test
    fun constantsMatchTheSharedContract() {
        val constants = loadVectors().getJSONObject("constants")
        // The shared contract is core/radar/radar.mjs RADAR6; the vectors carry it verbatim. Both
        // directions are checked: a key the vectors carry and Kotlin lacks is a missing rule, a
        // Kotlin constant the vectors do not carry is an invented one (the 8d6f4fed regression).
        val actual: Map<String, Double> = mapOf(
            "smoothWindowSec" to Radar6.SMOOTH_WINDOW_SEC.toDouble(),
            "resetJumpFactor" to Radar6.RESET_JUMP_FACTOR,
            "peerFixTtlSec" to Radar6.PEER_FIX_TTL_SEC.toDouble(),
            "findReqMaxAgeSec" to Radar6.FIND_REQ_MAX_AGE_SEC.toDouble(),
            "findMinTxIntervalSec" to Radar6.FIND_MIN_TX_INTERVAL_SEC.toDouble(),
            "closeRssiMaxAgeSec" to Radar6.CLOSE_RSSI_MAX_AGE_SEC,
            "rssiBoundTxDbm" to Radar6.RSSI_BOUND_TX_DBM,
            "rssiBoundNMin" to Radar6.RSSI_BOUND_N_MIN,
            "rssiBoundMarginDb" to Radar6.RSSI_BOUND_MARGIN_DB,
            "contradictEnterTicks" to Radar6.CONTRADICT_ENTER_TICKS.toDouble(),
            "contradictExitSec" to Radar6.CONTRADICT_EXIT_SEC,
            "bearingMaxAccuracyM" to Radar6.BEARING_MAX_ACCURACY_M,
            "compassMaxAccuracyDeg" to Radar6.COMPASS_MAX_ACCURACY_DEG,
            "rssiNumberMinM" to Radar6.RSSI_NUMBER_MIN_M,
        )
        val ranges = constants.getJSONArray("rangesM")
        assertEquals((0 until ranges.length()).map { ranges.getInt(it) }, Radar6.RANGES_M)
        for (key in constants.keys()) {
            if (key == "rangesM") continue
            val expected = actual[key] ?: error("radar6_vectors.json carries constants.$key and Radar6 has no such constant")
            assertEquals("constants.$key", constants.getDouble(key), expected, 0.0)
        }
        val vectorKeys = constants.keys().asSequence().toSet()
        for (key in actual.keys) {
            assertTrue("Radar6 constant $key is not in radar6_vectors.json (never invent a contract key)", key in vectorKeys)
        }
    }

    /** RADAR-PRECISION F1 (5151407c): RSSI as a physical upper bound + the hysteresis sequence. */
    @Test
    fun rssiBoundAndContradictionVectors() {
        val v = loadVectors()
        val bound = v.getJSONArray("rssi_bound")
        for (i in 0 until bound.length()) {
            val c = bound.getJSONObject(i)
            assertNear(
                c.getDouble("boundM"),
                Radar6.rssiUpperBoundM(c.getDouble("rssiDbm")),
                "bound for ${c.getDouble("rssiDbm")} dBm",
                1e-6,
            )
        }
        var state: Radar6.RssiContradictionState? = null
        val seq = v.getJSONArray("contradiction_seq")
        for (i in 0 until seq.length()) {
            val c = seq.getJSONObject(i)
            val input = c.getJSONObject("input")
            val exp = c.getJSONObject("expected")
            val contradicted = Radar6.rssiContradictsGps(
                input.getDouble("gpsDistanceM"),
                input.getDouble("rssiDbm"),
                input.getDouble("rssiAgeSec"),
            )
            assertEquals("seq[$i] contradicted", exp.getBoolean("contradicted"), contradicted)
            state = Radar6.rssiContradictionStep(state, input.getLong("now"), contradicted)
            val got = state!!
            assertEquals("seq[$i] active", exp.getBoolean("active"), got.active)
            assertEquals("seq[$i] streak", exp.getInt("streak"), got.streak)
            assertEquals(
                "seq[$i] lastAt",
                if (exp.isNull("lastAt")) null else exp.getLong("lastAt"),
                got.lastAt,
            )
        }
    }

    /** LOC-FAR (6db53ab1) + F1: the Sala Halo field bug — phones ~2 m apart, indoor GPS 180 m off. */
    @Test
    fun locFarStrongRssiContradictsFarIndoorGps() {
        val cases = loadVectors().getJSONArray("plot")
        val byId = (0 until cases.length()).associate { cases.getJSONObject(it).getString("id") to cases.getJSONObject(it) }
        // Contradicted -> a point at the RSSI distance, never at the rim, no bearing (F2); the label
        // comes from the RSSI distance (F3): "close by" under 5 m, "~N m" above, never the halo.
        for (id in listOf(
            "indoor_poor_gps_close_rssi", "indoor_poor_gps_rssi_age_10s_override",
            "rssi_m65_gps_180_contradicted", "rssi_bound_m75_gps_150_contradicted",
        )) {
            val case = byId.getValue(id)
            val exp = case.getJSONObject("expected")
            val p = plotFor(case.getJSONObject("input")) as Radar6Plot.Point
            assertTrue("$id override", p.rssiOverride)
            assertFalse("$id no bearing", p.bearingKnown)
            assertEquals("$id label", exp.getString("label"), p.label)
            assertEquals("$id labelKind", exp.getString("labelKind"), p.labelKind)
            assertTrue("$id near", p.distanceM < 30.0 && p.trueDistanceM > 100.0)
        }
        // A strong RSSI next to a near GPS keeps the GPS: the bound is an upper bound, not an estimate.
        for (id in listOf(
            "near_gps_8m_strong_rssi_contradicted", "rssi_bound_m75_gps_20_kept", "rssi_m85_gps_80_kept",
            "indoor_poor_gps_rssi_stale_11s_no_override",
        )) {
            val p = plotFor(byId.getValue(id).getJSONObject("input")) as Radar6Plot.Point
            val expected = byId.getValue(id).getJSONObject("expected").getBoolean("rssiOverride")
            assertEquals("$id override", expected, p.rssiOverride)
        }
        // The bound replaced LOC-FAR's -65 dBm cut: -70 dBm bounds the distance at ~11.5 m, so a 180 m
        // indoor GPS is contradicted there too (the cut handed control back to the wrong GPS).
        assertEquals(11.5, Radar6.rssiUpperBoundM(-70.0), 0.1)
        assertTrue("bound, not a cut", Radar6.rssiContradictsGps(180.0, -70.0, 1.0))
        assertFalse("fresh only", Radar6.rssiContradictsGps(180.0, -59.0, 11.0))
        assertFalse("no RSSI", Radar6.rssiContradictsGps(180.0, null, 1.0))
    }

    @Test
    fun radarPlotLogBucketVectors() {
        val v = loadVectors()
        val lb = v.getJSONObject("log_buckets")
        val meters = lb.getJSONArray("meters")
        for (i in 0 until meters.length()) {
            val c = meters.getJSONObject(i)
            val m = if (c.isNull("m")) null else c.getDouble("m")
            assertEquals("m=$m", c.getString("bucket"), Radar6.meterBucket(m))
        }
        val rssi = lb.getJSONArray("rssi")
        for (i in 0 until rssi.length()) {
            val c = rssi.getJSONObject(i)
            val d = if (c.isNull("dbm")) null else c.getDouble("dbm")
            assertEquals("dbm=$d", c.getString("bucket"), Radar6.rssiBucket(d))
        }
        val cases = v.getJSONArray("plot")
        val byId = (0 until cases.length()).associate { cases.getJSONObject(it).getString("id") to cases.getJSONObject(it) }
        val plots = lb.getJSONArray("plots")
        assertTrue(plots.length() >= 6)
        for (i in 0 until plots.length()) {
            val c = plots.getJSONObject(i)
            val id = c.getString("id")
            val input = byId.getValue(id).getJSONObject("input")
            val point = plotFor(input) as Radar6Plot.Point
            val fresh = if (input.getDouble("rssiAgeSec") <= Radar6.CLOSE_RSSI_MAX_AGE_SEC) input.getDouble("rssiDbm") else null
            val got = Radar6.logDetail(point, fresh)
            val exp = c.getJSONObject("detail")
            for (key in listOf("halo_b", "gps_dist_b", "rssi_b", "label")) {
                assertEquals("$id $key", exp.getString(key), got[key])
            }
            assertEquals("$id rssi_override", exp.getBoolean("rssi_override"), got["rssi_override"])
            assertEquals("$id bearing", exp.getBoolean("bearing"), got["bearing"])
        }
    }

    @Test
    fun smoothFixesVectorsReplayExactly() {
        val vectors = loadVectors()
        val tolerance = tol(vectors)
        val cases = vectors.getJSONArray("smooth")
        for (i in 0 until cases.length()) {
            val c = cases.getJSONObject(i)
            val id = c.getString("id")
            val input = c.getJSONObject("input")
            val got = Radar6.smoothFixes(fixes(input.getJSONArray("fixes")), input.getLong("now"))
            if (c.isNull("expected")) {
                assertNull(id, got)
                continue
            }
            assertNotNull("$id: expected a fix", got)
            val exp = c.getJSONObject("expected")
            assertNear(exp.getDouble("lat"), got!!.lat, "$id lat", tolerance)
            assertNear(exp.getDouble("lon"), got.lon, "$id lon", tolerance)
            assertNear(exp.getDouble("accuracyM"), got.accuracyM, "$id accuracy", tolerance)
            assertEquals("$id samples", exp.getInt("samples"), got.samples)
            assertEquals("$id reset", exp.getBoolean("reset"), got.reset)
        }
    }

    @Test
    fun newestFixCountsWithinTtlAndAccuracyNeverBeatsIt() {
        val vectors = loadVectors()
        val tolerance = tol(vectors)
        val byId = HashMap<String, JSONObject>()
        val cases = vectors.getJSONArray("smooth")
        for (i in 0 until cases.length()) {
            val c = cases.getJSONObject(i)
            byId[c.getString("id")] = c
        }

        // The 10 s window is history-only: a 30 s proximity-cadence fix is still smoothed while
        // it is inside the 45 s BLE TTL, and it disappears only after 46 s.
        val within = byId.getValue("newest_30s_old_within_ttl").getJSONObject("input")
        assertNotNull(
            "30 s-old fix must survive the 45 s peer TTL",
            Radar6.smoothFixes(fixes(within.getJSONArray("fixes")), within.getLong("now")),
        )
        val outside = byId.getValue("newest_46s_old_outside_ttl").getJSONObject("input")
        assertNull(
            "46 s-old fix must be outside the 45 s peer TTL",
            Radar6.smoothFixes(fixes(outside.getJSONArray("fixes")), outside.getLong("now")),
        )

        val plotById = HashMap<String, JSONObject>()
        val plots = vectors.getJSONArray("plot")
        for (i in 0 until plots.length()) {
            val c = plots.getJSONObject(i)
            plotById[c.getString("id")] = c
        }
        assertEquals(
            "peer 30 s old is still a point",
            "point",
            kindOf(plotFor(plotById.getValue("peer_30s_old_single_fix_point").getJSONObject("input"))),
        )
        assertEquals(
            "peer 46 s old is a list entry",
            "list",
            kindOf(plotFor(plotById.getValue("peer_46s_old_list").getJSONObject("input"))),
        )
        assertEquals(
            "NET peer 50 s old is a point with peerMaxAgeSec = 60",
            "point",
            kindOf(plotFor(plotById.getValue("net_peer_50s_peer_ttl_60_point").getJSONObject("input"))),
        )

        // Correlated GPS error floor: five identical 10 m fixes stay 10 m, not 10 / sqrt(5).
        val floor = byId.getValue("correlated_floor_five_10m").getJSONObject("expected")
        assertEquals("correlated floor", 10.0, floor.getDouble("accuracyM"), tolerance)
        val corrPlot = plotFor(plotById.getValue("correlated_accuracy_floor").getJSONObject("input"))
        assertTrue("correlated plot is a point", corrPlot is Radar6Plot.Point)
        val corrPoint = corrPlot as Radar6Plot.Point
        assertTrue("own accuracy floor", corrPoint.own.accuracyM >= 10.0 - tolerance)
        assertTrue("peer accuracy floor", corrPoint.peer.accuracyM >= 10.0 - tolerance)
    }

    @Test
    fun pickRangeMVectorsReplayExactly() {
        val cases = loadVectors().getJSONArray("range")
        for (i in 0 until cases.length()) {
            val c = cases.getJSONObject(i)
            val input = if (c.isNull("input")) null else c.getDouble("input")
            assertEquals("range for $input", c.getInt("expected"), Radar6.pickRangeM(input))
        }
    }

    @Test
    fun plotVectorsReplayExactly() {
        val vectors = loadVectors()
        val tolerance = tol(vectors)
        val cases = vectors.getJSONArray("plot")
        for (i in 0 until cases.length()) {
            val c = cases.getJSONObject(i)
            val id = c.getString("id")
            val exp = c.getJSONObject("expected")
            val plot = plotFor(c.getJSONObject("input"))

            assertEquals("$id kind", exp.getString("kind"), kindOf(plot))
            assertEquals("$id source", exp.getString("source"), sourceOf(plot))
            assertEquals("$id label", exp.getString("label"), labelOf(plot))

            if (exp.getString("kind") == "point") {
                val point = plot as Radar6Plot.Point
                assertEquals("$id labelKind", exp.getString("labelKind"), point.labelKind)
                assertEquals("$id rssiOverride", exp.getBoolean("rssiOverride"), point.rssiOverride)
                assertEquals("$id bearingKnown", exp.getBoolean("bearingKnown"), point.bearingKnown)
                assertEquals("$id clamped", exp.getBoolean("clamped"), point.clamped)
                assertNear(exp.getDouble("bearingDeg"), point.bearingDeg, "$id bearing", tolerance)
                assertNear(exp.getDouble("distanceM"), point.distanceM, "$id distance", tolerance)
                assertNear(exp.getDouble("trueDistanceM"), point.trueDistanceM, "$id trueDistance", tolerance)
                assertNear(exp.getDouble("haloM"), point.haloM, "$id halo", tolerance)
                if (exp.isNull("rangeM")) {
                    assertNull("$id rangeM", point.rangeM)
                } else {
                    assertEquals("$id rangeM", exp.getInt("rangeM"), point.rangeM)
                }
                assertNear(exp.getJSONObject("own").getDouble("lat"), point.own.lat, "$id own lat", tolerance)
                assertNear(exp.getJSONObject("own").getDouble("lon"), point.own.lon, "$id own lon", tolerance)
                assertNear(
                    exp.getJSONObject("own").getDouble("accuracyM"),
                    point.own.accuracyM,
                    "$id own accuracy",
                    tolerance,
                )
                assertEquals("$id own samples", exp.getJSONObject("own").getInt("samples"), point.own.samples)
                assertEquals("$id own reset", exp.getJSONObject("own").getBoolean("reset"), point.own.reset)
                assertNear(exp.getJSONObject("peer").getDouble("lat"), point.peer.lat, "$id peer lat", tolerance)
                assertNear(exp.getJSONObject("peer").getDouble("lon"), point.peer.lon, "$id peer lon", tolerance)
                assertNear(
                    exp.getJSONObject("peer").getDouble("accuracyM"),
                    point.peer.accuracyM,
                    "$id peer accuracy",
                    tolerance,
                )
                assertEquals("$id peer samples", exp.getJSONObject("peer").getInt("samples"), point.peer.samples)
                assertEquals("$id peer reset", exp.getJSONObject("peer").getBoolean("reset"), point.peer.reset)
            } else {
                val entry = plot as Radar6Plot.ListEntry
                if (exp.isNull("distanceM")) {
                    assertNull("$id list distance", entry.distanceM)
                } else {
                    assertEquals(
                        "$id list distance",
                        exp.getDouble("distanceM"),
                        entry.distanceM!!,
                        tolerance,
                    )
                }
            }
        }
    }

    @Test
    fun neverReturnsARingAndHaloIsTheRssCombination() {
        val vectors = loadVectors()
        val tolerance = tol(vectors)
        val cases = vectors.getJSONArray("plot")
        for (i in 0 until cases.length()) {
            val c = cases.getJSONObject(i)
            val id = c.getString("id")
            val exp = c.getJSONObject("expected")
            val plot = plotFor(c.getJSONObject("input"))

            // r6 §1: the kind equality (point/list) already proves the old ring/wedge is gone.
            assertEquals("$id never a ring", exp.getString("kind"), kindOf(plot))

            if (plot is Radar6Plot.Point && exp.getString("kind") == "point") {
                val sum = exp.getJSONObject("own").getDouble("accuracyM") +
                    exp.getJSONObject("peer").getDouble("accuracyM")
                assertTrue("$id: halo ${plot.haloM} must be < sum $sum", plot.haloM < sum - 1e-9)
                if (plot.clamped) {
                    assertNotNull("$id: clamped point needs a range", plot.rangeM)
                    assertEquals("$id: clamped at the rim", plot.rangeM!!.toDouble(), plot.distanceM, tolerance)
                    assertTrue("$id: true distance beyond range", plot.trueDistanceM > plot.rangeM!!)
                    assertFalse("$id: clamped never beyond the range", plot.distanceM > plot.trueDistanceM)
                }
            }
        }
    }

    @Test
    fun clampedVectorsCoverEveryRange() {
        val vectors = loadVectors()
        val tolerance = tol(vectors)
        val cases = vectors.getJSONArray("plot")
        val clampedRanges = HashSet<Int>()
        for (i in 0 until cases.length()) {
            val c = cases.getJSONObject(i)
            val id = c.getString("id")
            val exp = c.getJSONObject("expected")
            if (exp.getString("kind") != "point" || !exp.getBoolean("clamped")) continue

            // Assert on the MODEL output, not only on the vector's own fields.
            val plot = plotFor(c.getJSONObject("input"))
            assertTrue("$id: clamped vector must produce a point", plot is Radar6Plot.Point)
            val point = plot as Radar6Plot.Point
            assertTrue("$id: model reports clamped", point.clamped)
            assertNotNull("$id: clamped point needs a range", point.rangeM)
            assertEquals("$id: distance is the range", point.rangeM!!.toDouble(), point.distanceM, tolerance)
            assertTrue("$id: true distance beyond the range", point.trueDistanceM > point.rangeM!!)
            clampedRanges.add(point.rangeM!!)
        }
        // The model must actually clamp at 25 / 50 / 250 m (r6 §5 auto-zoom).
        assertTrue("expected clamped points for 25/50/250", clampedRanges.containsAll(listOf(25, 50, 250)))
    }

    private fun kindOf(plot: Radar6Plot): String = when (plot) {
        is Radar6Plot.Point -> "point"
        is Radar6Plot.ListEntry -> "list"
    }

    private fun sourceOf(plot: Radar6Plot): String = when (plot) {
        is Radar6Plot.Point -> "gps"
        is Radar6Plot.ListEntry -> "rssi"
    }

    private fun labelOf(plot: Radar6Plot): String = when (plot) {
        is Radar6Plot.Point -> plot.label
        is Radar6Plot.ListEntry -> plot.label
    }
}

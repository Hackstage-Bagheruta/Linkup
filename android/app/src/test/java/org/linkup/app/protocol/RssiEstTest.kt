package org.linkup.app.protocol

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import kotlin.math.abs

/**
 * LOC-RSSI-EST Android: replays **every** vector from `core/radar/traces/rssi_est_vectors.json`
 * (15 `walk` cases, 11 `turn` cases) at the vector's own `float_tolerance` (1e-4), and mirrors the
 * calibration gates from `core/radar/rssi_est.test.mjs` (≥ 80 % inside the stated accuracy / cone).
 */
class RssiEstTest {
    private fun loadVectors(): JSONObject {
        val candidates = listOf(
            File("../../core/radar/traces/rssi_est_vectors.json"),
            File("../core/radar/traces/rssi_est_vectors.json"),
            File("core/radar/traces/rssi_est_vectors.json"),
        )
        val file = candidates.firstOrNull { it.exists() }
            ?: error("Could not locate rssi_est_vectors.json from ${File(".").absolutePath}")
        return JSONObject(file.readText(Charsets.UTF_8))
    }

    private fun tol(vectors: JSONObject): Double = vectors.getDouble("float_tolerance")

    private fun assertNear(expected: Double, actual: Double?, message: String, tol: Double) {
        assertNotNull(message, actual)
        assertTrue("$message: $actual != $expected (tol $tol)", abs(expected - actual!!) <= tol)
    }

    /** Vector samples use `{t, rssi}` (the JS alias parsing is folded into the typed port). */
    private fun walkSamples(array: JSONArray): List<RssiEst.RssiSample> =
        (0 until array.length()).map { i ->
            val s = array.getJSONObject(i)
            RssiEst.RssiSample(atSec = s.getDouble("t"), rssiDbm = s.getDouble("rssi"))
        }

    private fun ownTrack(array: JSONArray): List<RssiEst.OwnTrackPoint> =
        (0 until array.length()).map { i ->
            val p = array.getJSONObject(i)
            RssiEst.OwnTrackPoint(
                atSec = p.getDouble("t"),
                lat = p.getDouble("lat"),
                lon = p.getDouble("lon"),
                accM = if (p.has("accM") && !p.isNull("accM")) p.getDouble("accM") else null,
            )
        }

    private fun turnSamples(array: JSONArray): List<RssiEst.TurnSample> =
        (0 until array.length()).map { i ->
            val s = array.getJSONObject(i)
            RssiEst.TurnSample(headingDeg = s.getDouble("headingDeg"), rssiDbm = s.getDouble("rssi"))
        }

    private fun angleDiffDeg(a: Double, b: Double): Double {
        val d = abs(org.linkup.app.signal.GeoMath.normalizeDeg(a) - org.linkup.app.signal.GeoMath.normalizeDeg(b))
        return if (d > 180) 360 - d else d
    }

    @Test
    fun constantsMatchTheGoldenVectorContract() {
        val constants = loadVectors().getJSONObject("constants")
        assertEquals(constants.getDouble("earthRadiusM"), RssiEst.EARTH_RADIUS_M, 0.0)
        assertEquals(constants.getDouble("txPowerDbm"), RssiEst.TX_POWER_DBM, 0.0)
        assertEquals(constants.getDouble("pathLossN"), RssiEst.PATH_LOSS_N, 0.0)
        assertEquals(constants.getDouble("rssiSigmaDb"), RssiEst.RSSI_SIGMA_DB, 0.0)
        assertEquals(constants.getDouble("huberK"), RssiEst.HUBER_K, 0.0)
        assertEquals(constants.getInt("minWalkSamples"), RssiEst.MIN_WALK_SAMPLES)
        assertEquals(constants.getDouble("minTrackApertureM"), RssiEst.MIN_TRACK_APERTURE_M, 0.0)
        assertEquals(constants.getDouble("maxSampleTrackGapSec"), RssiEst.MAX_SAMPLE_TRACK_GAP_SEC, 0.0)
        assertEquals(constants.getDouble("maxWalkWindowSec"), RssiEst.MAX_WALK_WINDOW_SEC, 0.0)
        assertEquals(constants.getDouble("minAccM"), RssiEst.MIN_ACC_M, 0.0)
        assertEquals(constants.getDouble("maxAccM"), RssiEst.MAX_ACC_M, 0.0)
        assertEquals(constants.getDouble("maxAmbiguousAccM"), RssiEst.MAX_AMBIGUOUS_ACC_M, 0.0)
        assertEquals(constants.getDouble("defaultOwnAccM"), RssiEst.DEFAULT_OWN_ACC_M, 0.0)
        assertEquals(constants.getDouble("coarseStepM"), RssiEst.COARSE_STEP_M, 0.0)
        assertEquals(constants.getDouble("fineStepM"), RssiEst.FINE_STEP_M, 0.0)
        assertEquals(constants.getInt("minTurnSamples"), RssiEst.MIN_TURN_SAMPLES)
        assertEquals(constants.getInt("turnSectorCount"), RssiEst.TURN_SECTOR_COUNT)
        assertEquals(constants.getDouble("minTurnCoverageDeg"), RssiEst.MIN_TURN_COVERAGE_DEG, 0.0)
        assertEquals(constants.getDouble("minTurnContrastDb"), RssiEst.MIN_TURN_CONTRAST_DB, 0.0)
        assertEquals(constants.getDouble("minSpreadDeg"), RssiEst.MIN_SPREAD_DEG, 0.0)
        assertEquals(constants.getDouble("maxSpreadDeg"), RssiEst.MAX_SPREAD_DEG, 0.0)
        assertEquals(constants.getDouble("minValidRssiDbm"), RssiEst.MIN_VALID_RSSI_DBM, 0.0)
        assertEquals(constants.getDouble("maxValidRssiDbm"), RssiEst.MAX_VALID_RSSI_DBM, 0.0)
        // Same frozen Earth radius as RADAR-3 / RADAR-6.
        assertEquals(org.linkup.app.signal.GeoMath.RADAR_EARTH_RADIUS_M, RssiEst.EARTH_RADIUS_M, 0.0)
    }

    @Test
    fun walkVectorsReplayExactlyAndStayCalibrated() {
        val vectors = loadVectors()
        val t = tol(vectors)
        val cases = vectors.getJSONArray("walk")
        assertEquals(15, cases.length())
        var known = 0
        var withinAcc = 0
        for (i in 0 until cases.length()) {
            val case = cases.getJSONObject(i)
            val id = case.getString("id")
            val got = RssiEst.estimateFromWalk(walkSamples(case.getJSONArray("samples")), ownTrack(case.getJSONArray("ownTrack")))
            if (case.isNull("expected")) {
                assertNull("$id: expected no estimate", got)
                continue
            }
            assertNotNull("$id: expected a walk estimate", got)
            val expected = case.getJSONObject("expected")
            assertNear(expected.getDouble("lat"), got!!.lat, "$id lat", t)
            assertNear(expected.getDouble("lon"), got.lon, "$id lon", t)
            assertNear(expected.getDouble("accM"), got.accM, "$id accM", t)
            assertEquals("$id samplesUsed", expected.getInt("samplesUsed"), got.samplesUsed)
            assertNear(expected.getDouble("apertureM"), got.apertureM, "$id apertureM", t)
            assertTrue(
                "$id: accM ${got.accM} out of realistic bounds",
                got.accM >= RssiEst.MIN_ACC_M && got.accM <= RssiEst.MAX_ACC_M,
            )
            val truth = case.getJSONObject("trueFriend")
            val errM = Radar3.haversineMeters(got.lat, got.lon, truth.getDouble("lat"), truth.getDouble("lon"))
            known += 1
            if (errM <= got.accM) withinAcc += 1
        }
        assertTrue("expected >= 10 known-position walk cases, got $known", known >= 10)
        val hitRate = withinAcc.toDouble() / known
        assertTrue("walk-aperture calibration $withinAcc/$known below 80 % acceptance", hitRate >= 0.8)
    }

    @Test
    fun turnVectorsReplayExactlyAndStayCalibrated() {
        val vectors = loadVectors()
        val t = tol(vectors)
        val cases = vectors.getJSONArray("turn")
        assertEquals(11, cases.length())
        var known = 0
        var withinSpread = 0
        for (i in 0 until cases.length()) {
            val case = cases.getJSONObject(i)
            val id = case.getString("id")
            val got = RssiEst.estimateBearingFromTurn(turnSamples(case.getJSONArray("samples")))
            if (case.isNull("expected")) {
                assertNull("$id: expected no bearing", got)
                continue
            }
            assertNotNull("$id: expected a turn bearing estimate", got)
            val expected = case.getJSONObject("expected")
            assertNear(expected.getDouble("bearingDeg"), got!!.bearingDeg, "$id bearingDeg", t)
            assertNear(expected.getDouble("spreadDeg"), got.spreadDeg, "$id spreadDeg", t)
            assertEquals("$id samplesUsed", expected.getInt("samplesUsed"), got.samplesUsed)
            assertNear(expected.getDouble("coverageDeg"), got.coverageDeg, "$id coverageDeg", t)
            assertNear(expected.getDouble("contrastDb"), got.contrastDb, "$id contrastDb", t)
            assertTrue(
                "$id: spreadDeg ${got.spreadDeg} out of [30, 60]",
                got.spreadDeg >= RssiEst.MIN_SPREAD_DEG && got.spreadDeg <= RssiEst.MAX_SPREAD_DEG,
            )
            // A body-turn estimate is a cone: the type has no lat/lon at all, which is the port's
            // compile-time version of the JS "must not emit lat/lon" assertion.
            val errDeg = angleDiffDeg(got.bearingDeg, case.getDouble("trueBearingDeg"))
            known += 1
            if (errDeg <= got.spreadDeg) withinSpread += 1
        }
        assertTrue("expected >= 8 known-bearing turn cases, got $known", known >= 8)
        val hitRate = withinSpread.toDouble() / known
        assertTrue("body-turn calibration $withinSpread/$known below 80 % acceptance", hitRate >= 0.8)
    }

    @Test
    fun walkRejectsInvalidOrInsufficientInputs() {
        assertNull(RssiEst.estimateFromWalk(null, emptyList()))
        assertNull(RssiEst.estimateFromWalk(emptyList(), null))
        assertNull(RssiEst.estimateFromWalk(emptyList(), emptyList()))
        // Out-of-range RSSI and non-finite coordinates are dropped -> too few usable samples.
        val badSamples = (0 until 10).map {
            RssiEst.RssiSample(atSec = it.toDouble(), rssiDbm = if (it % 2 == 0) Double.NaN else 50.0)
        }
        val track = listOf(
            RssiEst.OwnTrackPoint(0.0, 43.9245, 28.6365),
            RssiEst.OwnTrackPoint(10.0, 43.9247, 28.6367),
        )
        assertNull(RssiEst.estimateFromWalk(badSamples, track))
        // A stationary finder has no aperture (track smaller than minTrackApertureM): honest null,
        // never a guessed position.
        val stationaryTrack = listOf(
            RssiEst.OwnTrackPoint(0.0, 43.9245, 28.6365),
            RssiEst.OwnTrackPoint(10.0, 43.9245001, 28.6365001),
        )
        val stationary = (0 until 10).map { RssiEst.RssiSample(it.toDouble(), -60.0) }
        assertNull(RssiEst.estimateFromWalk(stationary, stationaryTrack))
    }

    @Test
    fun turnRejectsInvalidOrInsufficientInputs() {
        assertNull(RssiEst.estimateBearingFromTurn(null))
        assertNull(RssiEst.estimateBearingFromTurn(emptyList()))
        assertNull(RssiEst.estimateBearingFromTurn(listOf(RssiEst.TurnSample(Double.NaN, -60.0))))
    }

    @Test
    fun toFuseSourceFeedsMethodCAndFusesCleanly() {
        val vectors = loadVectors()
        val walk = (0 until vectors.getJSONArray("walk").length())
            .map { vectors.getJSONArray("walk").getJSONObject(it) }
            .first { !it.isNull("expected") }
        val est = RssiEst.estimateFromWalk(
            walkSamples(walk.getJSONArray("samples")),
            ownTrack(walk.getJSONArray("ownTrack")),
        )!!
        val now = 1_797_100_050.0
        val source = RssiEst.toFuseSource(est, now)!!
        assertEquals(LocFuse.SOURCE_RSSI, source.source)
        assertNear(est.lat, source.lat, "source lat", 0.0)
        assertNear(est.lon, source.lon, "source lon", 0.0)
        assertNear(est.accM, source.accM, "source accM", 0.0)
        assertNear(now, source.at, "source at", 0.0)
        assertNull(RssiEst.toFuseSource(null, now))

        // Alone, and with BLE agreeing + one NET outlier.
        val alone = LocFuse.fuseLocations(listOf(source), now)!!
        assertEquals(listOf(LocFuse.SOURCE_RSSI), alone.used)
        assertTrue(alone.rejected.isEmpty())

        val truth = walk.getJSONObject("trueFriend")
        val ble = LocFuse.Source(LocFuse.SOURCE_BLE, truth.getDouble("lat"), truth.getDouble("lon"), 5.0, now - 2.0)
        val net = LocFuse.Source(LocFuse.SOURCE_NET, truth.getDouble("lat") + 0.002, truth.getDouble("lon") + 0.002, 6.0, now - 5.0)
        val fused = LocFuse.fuseLocations(listOf(ble, net, source), now)!!
        assertTrue(fused.used.contains(LocFuse.SOURCE_RSSI))
        assertTrue(fused.used.contains(LocFuse.SOURCE_BLE))
        assertEquals(listOf(LocFuse.SOURCE_NET), fused.rejected)
    }

    // -----------------------------------------------------------------------------------------
    // ANDROID-VECTOR-GROUP-PARITY (573f3bb1): group list derived from the file, not from this class.
    // -----------------------------------------------------------------------------------------

    private val REPLAYED_GROUPS = setOf("constants", "walk", "turn", "turn_lag")

    /** Groups that cannot be replayed on Android, with the reason. Empty is the good state. */
    private val NOT_REPLAYED_GROUPS = mapOf<String, String>()

    private val VECTOR_FILE_METADATA = setOf("schema", "float_tolerance")

    private fun vectorGroups(doc: JSONObject): Set<String> =
        doc.keys().asSequence().filter { it !in VECTOR_FILE_METADATA }.toSet()

    @Test
    fun everyVectorGroupInTheFileIsReplayedOrExplicitlySkipped() {
        val groups = vectorGroups(loadVectors())
        val covered = REPLAYED_GROUPS + NOT_REPLAYED_GROUPS.keys
        assertEquals(
            "rssi_est_vectors.json groups vs groups this suite proves: " +
                "unverified=${(groups - covered).sorted()} stale=${(covered - groups).sorted()}",
            groups.sorted(),
            covered.sorted(),
        )
        assertEquals(
            "iterated group count must equal the group count in the file",
            groups.size,
            REPLAYED_GROUPS.size + NOT_REPLAYED_GROUPS.size,
        )
        for ((group, reason) in NOT_REPLAYED_GROUPS) {
            println("SKIP rssi_est group '$group': $reason")
        }
    }

    /**
     * `turn_lag` (core/radar/rssi_est.test.mjs): a real 10 Hz compass over a 12 s turn, once with
     * the raw heading and once with a filtered one. The raw trace tracks the turn (<= 15 deg error);
     * the filtered trace lags it (>= 30 deg), which is the regression proof that the estimator must
     * NOT smooth the heading before fitting the cone, and that the lag bias stays observable.
     */
    @Test
    fun turnLagVectorsReplayExactlyAndShowTheFilterBias() {
        val vectors = loadVectors()
        val t = tol(vectors)
        val cases = vectors.getJSONArray("turn_lag")
        assertEquals("rssi_est_vectors.json turn_lag cases", 4, cases.length())

        for (i in 0 until cases.length()) {
            val case = cases.getJSONObject(i)
            val id = case.getString("id")
            val got = RssiEst.estimateBearingFromTurn(turnSamples(case.getJSONArray("samples")))
            assertNotNull("$id: expected a body-turn bearing", got)
            val expected = case.getJSONObject("expected")
            assertNear(expected.getDouble("bearingDeg"), got!!.bearingDeg, "$id bearingDeg", 1e-4)
            assertNear(expected.getDouble("spreadDeg"), got.spreadDeg, "$id spreadDeg", t)
            assertEquals("$id samplesUsed", expected.getInt("samplesUsed"), got.samplesUsed)

            val errorDeg = expected.getDouble("errorDeg")
            // The vector stores errorDeg rounded to 3 dp (94.5745 deg -> 4.575), so this is a
            // bookkeeping cross-check at the vector's own precision, not at bearing precision.
            assertNear(
                errorDeg,
                angleDiffDeg(got.bearingDeg, case.getDouble("trueBearingDeg")),
                "$id errorDeg",
                1e-3,
            )
            when (case.getString("input")) {
                "raw" -> assertTrue("$id: raw heading must track the turn, error $errorDeg", errorDeg <= 15.0)
                "filtered" -> assertTrue(
                    "$id: a filtered heading must show the lag bias (>= 30 deg), error $errorDeg",
                    errorDeg >= 30.0,
                )
                else -> error("$id: unexpected input kind ${case.getString("input")}")
            }
        }
    }

    @Test
    fun expectedRssiClampsDistanceBelowOneMetre() {
        assertEquals(RssiEst.TX_POWER_DBM, RssiEst.expectedRssiDbm(0.1), 0.0)
        assertEquals(RssiEst.TX_POWER_DBM, RssiEst.expectedRssiDbm(1.0), 0.0)
        assertTrue(RssiEst.expectedRssiDbm(10.0) < RssiEst.TX_POWER_DBM)
    }
}

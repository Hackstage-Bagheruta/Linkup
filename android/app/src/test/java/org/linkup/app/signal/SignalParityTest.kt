package org.linkup.app.signal

import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import kotlin.math.abs

/**
 * Full Kotlin parity test suite against core/signal/ (main @ 1587acc):
 * - Recorded RSSI traces (core/signal/traces/rssi_traces.json)
 * - Golden 64-bit hash: hash64("AA:BB:CC:DD:EE:FF") == 0xaf8dd0b76162d85fUL
 * - Gate 1 TEST_MATRIX F2-04, F2-05, F3-01, F3-02, F3-04
 */
class SignalParityTest {

    private fun loadTracesDoc(): JSONObject {
        val candidates = listOf(
            File("../../core/signal/traces/rssi_traces.json"),
            File("../core/signal/traces/rssi_traces.json"),
            File("core/signal/traces/rssi_traces.json"),
        )
        val file = candidates.firstOrNull { it.exists() }
            ?: error("Could not find core/signal/traces/rssi_traces.json")
        return JSONObject(file.readText(Charsets.UTF_8))
    }

    private fun variance(values: List<Double>): Double {
        val mean = values.sum() / values.size
        return values.sumOf { (it - mean) * (it - mean) } / values.size
    }

    private fun syntheticBleMac(index: Int, prefix: Int = 0xa4): String {
        val b1 = prefix and 0xff
        val b2 = (index ushr 24) and 0xff
        val b3 = (index ushr 16) and 0xff
        val b4 = (index ushr 8) and 0xff
        val b5 = index and 0xff
        val b6 = ((index * 37) xor 0x5a) and 0xff
        return "%02x:%02x:%02x:%02x:%02x:%02x".format(b1, b2, b3, b4, b5, b6)
    }

    @Test
    fun rssiToDistanceMatchesLogDistanceFormulaAndClamps() {
        assertTrue(abs(SignalKalman.rssiToDistanceMeters(-59.0) - 1.0) < 1e-12)
        assertTrue(abs(SignalKalman.rssiToDistanceMeters(-81.0) - 10.0) < 1e-12)
        assertEquals(0.1, SignalKalman.rssiToDistanceMeters(0.0), 1e-12)
        assertEquals(100.0, SignalKalman.rssiToDistanceMeters(-127.0), 1e-12)
        assertEquals(ProximityBucket.IMMEDIATE, SignalKalman.distanceToProximityBucket(1.5))
        assertEquals(ProximityBucket.NEAR, SignalKalman.distanceToProximityBucket(5.0))
        assertEquals(ProximityBucket.FAR, SignalKalman.distanceToProximityBucket(20.0))
        assertEquals(ProximityBucket.OUT_OF_RANGE, SignalKalman.distanceToProximityBucket(45.0))
    }

    @Test
    fun rssiKalmanFilterPassesAllRecordedTraces() {
        val doc = loadTracesDoc()
        val cfgObj = doc.getJSONObject("config")
        val cfg = KalmanConfig(
            txPowerDbm = cfgObj.getDouble("txPowerDbm"),
            pathLossExponent = cfgObj.getDouble("pathLossExponent"),
        )
        val traces = doc.getJSONArray("traces")
        assertEquals(4, traces.length())

        for (i in 0 until traces.length()) {
            val trace = traces.getJSONObject(i)
            val name = trace.getString("name")
            val samplesArr = trace.getJSONArray("samples_dbm")
            val samples = (0 until samplesArr.length()).map { samplesArr.getDouble(it) }

            val kf = RssiKalmanFilter(cfg)
            assertNull(kf.state())
            val filtered = ArrayList<Double>(samples.size)
            val distances = ArrayList<Double>(samples.size)
            lateinit var last: KalmanEstimate
            for (s in samples) {
                last = kf.update(s)
                filtered.add(last.filteredRssiDbm)
                distances.add(last.distanceM)
            }

            val rawVar = variance(samples)
            val filtVar = variance(filtered)

            when (name) {
                "stationary_1m_noisy" -> {
                    assertTrue("variance ratio must be < 30%", filtVar < rawVar * 0.30)
                    val range = trace.getJSONArray("expected_distance_range_m")
                    assertTrue(last.distanceM in range.getDouble(0)..range.getDouble(1))
                    assertEquals(trace.getString("expected_final_proximity"), last.proximity.name)
                }
                "stationary_5m_multipath_spike" -> {
                    assertTrue("multipath -95 dBm dip must stay > -80.0 dBm", filtered.min() > -80.0)
                    val range = trace.getJSONArray("expected_distance_range_m")
                    assertTrue(last.distanceM in range.getDouble(0)..range.getDouble(1))
                    assertEquals(trace.getString("expected_final_proximity"), last.proximity.name)
                }
                "walk_away_1m_to_15m" -> {
                    assertTrue(distances.first() <= trace.getDouble("expected_start_distance_max_m"))
                    assertTrue(last.distanceM >= trace.getDouble("expected_end_distance_min_m"))
                    assertTrue(last.distanceM > distances.first() * 5.0)
                    assertEquals(trace.getString("expected_final_proximity"), last.proximity.name)
                }
                "walk_closer_15m_to_1m" -> {
                    assertTrue(distances.first() >= trace.getDouble("expected_start_distance_min_m"))
                    assertTrue(last.distanceM <= trace.getDouble("expected_end_distance_max_m"))
                    assertTrue(last.distanceM < distances.first() / 5.0)
                }
            }
        }
    }

    @Test
    fun gate1F204KalmanVarianceAndStepConvergenceQ0125R4() {
        val kfJitter = RssiKalmanFilter()
        val raw = ArrayList<Double>(60)
        val filt = ArrayList<Double>(60)
        for (i in 0 until 60) {
            val noise = (if (i % 2 == 0) 1.0 else -1.0) * (6 + (i % 5))
            val z = -65.0 + noise
            raw.add(z)
            filt.add(kfJitter.update(z).filteredRssiDbm)
        }
        val varRatio = variance(filt.subList(10, 60)) / variance(raw.subList(10, 60))
        assertTrue("F2-04 variance ratio $varRatio must be < 0.30", varRatio < 0.30)

        val kfStep = RssiKalmanFilter()
        repeat(20) { kfStep.update(-55.0) }
        var n90: Int? = null
        for (i in 1..15) {
            val v = kfStep.update(-80.0).filteredRssiDbm
            val pct = ((-55.0 - v) / (-55.0 - -80.0)) * 100.0
            if (n90 == null && pct >= 90.0) n90 = i
        }
        assertTrue("F2-04 step must reach >=90% within <=15 samples (n90=$n90)", n90 != null && n90 <= 15)
    }

    @Test
    fun gate1F205CompassWrapAroundHysteresisAndCircularEma() {
        assertEquals(0.0, CompassMath.normalizeAngleDeg(360.0), 1e-12)
        assertEquals(350.0, CompassMath.normalizeAngleDeg(-10.0), 1e-12)
        assertEquals(10.0, CompassMath.shortestSignedAngleDiffDeg(355.0, 5.0), 1e-12)
        assertEquals(-10.0, CompassMath.shortestSignedAngleDiffDeg(5.0, 355.0), 1e-12)

        val aligned = CompassMath.isWithinBearingWindow(5.0, 355.0, 22.5)
        assertEquals(10.0, aligned.absErrorDeg, 1e-12)
        assertTrue(aligned.inGate)

        val opposite = CompassMath.isWithinBearingWindow(175.0, 355.0, 22.5)
        assertEquals(180.0, opposite.absErrorDeg, 1e-12)
        assertFalse(opposite.inGate)

        val gate = CompassGate(CompassGateConfig(halfWindowDeg = 22.5, hysteresisDeg = 3.0))
        assertFalse(gate.evaluate(0.0, 24.0).inGate)
        assertTrue(gate.evaluate(0.0, 20.0).inGate)
        assertTrue(gate.evaluate(0.0, 24.5).inGate) // within 22.5 + 3.0
        assertFalse(gate.evaluate(0.0, 26.0).inGate) // > 25.5 exits
        assertFalse(gate.evaluate(0.0, 24.0).inGate) // stays out until <= 22.5
        assertTrue(gate.evaluate(0.0, 22.0).inGate)

        val smoothed = CompassMath.circularEmaStepDeg(358.0, 2.0, 0.5)
        assertTrue(CompassMath.angularDistanceDeg(smoothed, 0.0) < 1e-9)
    }

    @Test
    fun goldenHash64MatchesCoreSignalReferenceBitForBit() {
        val a = HllHash.normalizeBleAddress("aa:bb:cc:dd:ee:ff")
        val b = HllHash.normalizeBleAddress("AA-BB-CC-DD-EE-FF")
        val c = HllHash.normalizeBleAddress("  AABBCCDDEEFF  ")
        assertArrayEquals(a, b)
        assertArrayEquals(b, c)

        val golden = HllHash.hash64(HllHash.normalizeBleAddress("AA:BB:CC:DD:EE:FF"))
        assertEquals(0xaf8dd0b76162d85fUL, golden)
    }

    @Test
    fun gate1F301F302Hll10kAccuracyZeroDupDriftAndConstantMemory() {
        val hll = HyperLogLog(11)
        assertEquals(2048, hll.memoryBytes())
        assertEquals(2049, hll.serializedBytes())

        val n = 10_000
        for (i in 0 until n) {
            hll.add(syntheticBleMac(i, 0x7e))
        }
        val regsBefore = hll.registersCopy()
        val estBefore = hll.estimate()

        // 5,000 duplicates in mixed case/delimiters -> 0 drift
        for (i in 0 until 5_000) {
            hll.add(syntheticBleMac((i * 2) % n, 0x7e).replace(':', '-').uppercase())
        }
        assertArrayEquals(regsBefore, hll.registersCopy())
        assertEquals(estBefore, hll.estimate(), 0.0)
        assertTrue("F3-01 est=$estBefore must be in 9500..10500", estBefore in 9500.0..10500.0)

        // F3-02: up to 50k IDs -> constant 2048 B
        for (i in n until 50_000) {
            hll.add(syntheticBleMac(i, 0x7e))
        }
        assertEquals(2048, hll.memoryBytes())
    }

    @Test
    fun gate1F304HllSerializationMergeAndStageCrowdAggregator() {
        val full = HyperLogLog(11)
        val partA = HyperLogLog(11)
        val partB = HyperLogLog(11)
        for (i in 0 until 6_000) {
            val mac = syntheticBleMac(i, 0x11)
            full.add(mac); partA.add(mac)
        }
        for (i in 4_000 until 10_000) {
            val mac = syntheticBleMac(i, 0x11)
            full.add(mac); partB.add(mac)
        }
        val wire = partB.toBytes()
        assertEquals(2049, wire.size)
        partA.merge(HyperLogLog.fromBytes(wire))
        assertArrayEquals(full.registersCopy(), partA.registersCopy())
        assertEquals(full.estimate(), partA.estimate(), 1e-9)

        // F3-04: Main 4k + 4k (2k overlap = 6k), Tent B = 1.5k
        val agg = StageCrowdAggregator(precision = 11)
        for (i in 0 until 4_000) agg.observe("Main", syntheticBleMac(i, 0x33))
        val main2 = HyperLogLog(11)
        for (i in 2_000 until 6_000) main2.add(syntheticBleMac(i, 0x33))
        for (i in 0 until 1_500) agg.observe("Tent B", syntheticBleMac(i, 0x44))

        agg.mergeStageSketch("Main", main2)
        val mainEst = agg.estimateStage("Main")
        val tentEst = agg.estimateStage("Tent B")
        assertTrue("Main est=${mainEst.estimatedCount}", mainEst.estimatedCount in 5_700..6_300)
        assertTrue("Tent B est=${tentEst.estimatedCount}", tentEst.estimatedCount in 1_425..1_575)
        assertEquals(CrowdLevel.PACKED, mainEst.crowdLevel)
        assertEquals(CrowdLevel.PACKED, tentEst.crowdLevel)
    }
}

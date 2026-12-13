package org.linkup.app.signal

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.ble.StageWidgetStore
import java.io.File
import java.util.Locale
import kotlin.math.abs
import kotlin.math.max

/**
 * CAL-1 Android unit & cross-platform parity tests (dcda5ca5):
 * - Replays ALL shared vectors from `core/signal/traces/windowed_hll_vectors.json`
 *   (15 round_people_vectors, 10 display_vectors, 5 multi-step scenarios — bit-exact
 *   parity with JS `core/signal/windowed_hll.mjs` & Swift `WindowedCrowd.swift`).
 * - Verifies 6h RPA rotation non-inflation, 30s fast view, bucket-aligned peer merge,
 *   ForegroundScanTracker, and StageWidgetStore windowed integration.
 */
class Cal1WindowedHllTest {

    /**
     * Reads the shared file itself, never a copy. The single `../core/...` candidate this used to try
     * never resolves under Gradle (cwd = `android/app`, so it looked for `android/core/...`), which is
     * why the bundled `windowed_hll_vectors.json` in `app/src/test/resources/` was the de facto source;
     * that copy is now deleted so a case added to core can no longer pass unnoticed here.
     */
    private fun resolveRepoFile(relativePath: String): File {
        val candidates = listOf(
            File("../../$relativePath"), // cwd = android/app (Gradle :app:testDebugUnitTest)
            File("../$relativePath"),    // cwd = android
            File(relativePath),          // cwd = repo root
        )
        return candidates.firstOrNull { it.exists() }
            ?: error("Could not locate $relativePath in ${candidates.map { it.path }}")
    }

    private fun loadVectorsJson(): JSONObject =
        JSONObject(resolveRepoFile("core/signal/traces/windowed_hll_vectors.json").readText(Charsets.UTF_8))

    @Test
    fun parityRoundPeopleVectorsExact() {
        val root = loadVectorsJson()
        val arr = root.getJSONArray("round_people_vectors")
        assertTrue(arr.length() >= 15)
        for (i in 0 until arr.length()) {
            val item = arr.getJSONObject(i)
            val value = item.getDouble("value")
            val expected = item.getInt("expected")
            assertEquals("roundPeople($value)", expected, CrowdPeopleEstimator.roundPeople(value))
        }
    }

    @Test
    fun parityDisplayVectorsExact() {
        val root = loadVectorsJson()
        val arr = root.getJSONArray("display_vectors")
        assertTrue(arr.length() >= 10)
        for (i in 0 until arr.length()) {
            val item = arr.getJSONObject(i)
            val est = item.getDouble("estimate")
            val fg = item.getDouble("foreground_sec")
            val expected = item.getJSONObject("expected")
            val actual = CrowdPeopleEstimator.estimateFromRaw(est, fg)
            assertEquals("devices[$i]", expected.getInt("devices"), actual.deviceCount)
            when (expected.getString("state")) {
                "insufficient" -> {
                    assertFalse("state[$i] expected insufficient", actual.available)
                    assertEquals(CrowdCalibration.UNAVAILABLE_LABEL, actual.displayText)
                }
                "range" -> {
                    assertTrue("state[$i] expected range", actual.available)
                    assertEquals("low[$i]", expected.getInt("low"), actual.peopleLow)
                    assertEquals("high[$i]", expected.getInt("high"), actual.peopleHigh)
                    assertEquals("text[$i]", expected.getString("text"), actual.displayText)
                }
                else -> throw AssertionError("Unknown state in vector $i")
            }
        }
    }

    @Test
    fun parityAllFiveScenariosExact() {
        val root = loadVectorsJson()
        val scenarios = root.getJSONArray("scenarios")
        assertEquals(5, scenarios.length())

        for (sIdx in 0 until scenarios.length()) {
            val scenario = scenarios.getJSONObject(sIdx)
            val id = scenario.getString("id")
            val steps = scenario.getJSONArray("steps")
            val ring = WindowedHll()

            for (stepIdx in 0 until steps.length()) {
                val st = steps.getJSONObject(stepIdx)
                when (val op = st.getString("op")) {
                    "scan" -> {
                        ring.recordScanInterval(st.getDouble("start"), st.getDouble("end"))
                    }
                    "add_range" -> {
                        val t = st.getDouble("t")
                        val first = st.getInt("first")
                        val count = st.getInt("count")
                        for (i in first until (first + count)) {
                            val addr = String.format(
                                Locale.US,
                                "02:00:01:%02x:%02x:%02x",
                                (i shr 16) and 0xFF,
                                (i shr 8) and 0xFF,
                                i and 0xFF,
                            )
                            ring.add(addr, t)
                        }
                    }
                    "check" -> {
                        val now = st.getDouble("now")
                        val expectedEst = st.getDouble("estimate")
                        val actualEst = ring.estimate(now)
                        val relErr = abs(actualEst - expectedEst) / max(1.0, abs(expectedEst))
                        assertTrue(
                            "$id step $stepIdx estimate mismatch: expected=$expectedEst actual=$actualEst relErr=$relErr",
                            relErr <= 1e-9,
                        )
                        assertEquals(
                            "$id step $stepIdx foreground_sec",
                            st.getDouble("foreground_sec"),
                            ring.foregroundSec(now),
                            1e-9,
                        )
                        val disp = ring.display(now)
                        assertEquals("$id step $stepIdx devices", st.getInt("devices"), disp.deviceCount)
                        val expDisp = st.getJSONObject("display")
                        if (expDisp.getString("state") == "insufficient") {
                            assertFalse("$id step $stepIdx expected insufficient", disp.available)
                        } else {
                            assertTrue("$id step $stepIdx expected range", disp.available)
                            assertEquals("$id step $stepIdx low", expDisp.getInt("low"), disp.peopleLow)
                            assertEquals("$id step $stepIdx high", expDisp.getInt("high"), disp.peopleHigh)
                            assertEquals("$id step $stepIdx text", expDisp.getString("text"), disp.displayText)
                        }
                    }
                    else -> throw AssertionError("Unknown scenario op: $op")
                }
            }
        }
    }

    @Test
    fun windowedHllEliminatesSixHourRpaRotationInflation() {
        val ring = WindowedHll()
        // 100 devices rotating MAC every 15 min over 6 hours (2,400 total MACs) -> 2-min window stays ~100
        var t = 0L
        for (epoch in 0 until 24) {
            for (tickInEpoch in 0 until 10) {
                t = epoch * 900L + tickInEpoch * 90L
                for (dev in 0 until 100) {
                    ring.add("E%01X:%02X:00:00:%02X:%02X".format(epoch and 0xF, epoch, dev / 256, dev % 256), t)
                }
            }
        }
        val estNow = ring.estimate(t)
        assertTrue("Expected ~100 devices in 2-min window, got $estNow", estNow in 80.0..130.0)
    }

    @Test
    fun fastEstimateAndBucketAlignedPeerMerge() {
        val ring = WindowedHll()
        for (i in 0 until 15) ring.add("B1:00:00:00:00:%02X".format(i), 150L)
        for (i in 0 until 10) ring.add("B2:00:00:00:00:%02X".format(i), 225L)

        assertTrue(abs(ring.estimate(230L) - 25.0) <= 3.0)
        assertTrue(abs(ring.fastEstimate(230L) - 10.0) <= 2.0)

        val peerSketch = HyperLogLog()
        for (i in 0 until 10) peerSketch.add("P3:00:00:00:00:%02X".format(i))
        assertTrue(ring.mergeBucket(bucketId = 15L, other = peerSketch, nowSec = 230L))
        assertTrue(abs(ring.estimate(230L) - 35.0) <= 4.0)
        assertFalse(ring.mergeBucket(bucketId = 5L, other = peerSketch, nowSec = 230L))
    }

    @Test
    fun foregroundScanTrackerAndMinSampleGates() {
        val tracker = ForegroundScanTracker()
        assertEquals(0.0, tracker.activeSecondsInWindow(100.0), 0.001)

        tracker.setForegroundScanning(true, 100.0)
        assertEquals(20.0, tracker.activeSecondsInWindow(120.0), 0.001)
        assertFalse(CrowdPeopleEstimator.estimate(50, tracker.activeSecondsInWindow(120.0)).available)

        // 35 s active, N=4 -> insufficient
        assertFalse(CrowdPeopleEstimator.estimate(4, tracker.activeSecondsInWindow(135.0)).available)
        // 35 s active, N=5 -> available ("About 6–16 people around")
        val ok = CrowdPeopleEstimator.estimate(5, tracker.activeSecondsInWindow(135.0))
        assertTrue(ok.available)
        assertEquals("About 6\u201316 people around", ok.displayText)

        // Pause at t=140, advance to t=250 (epoch 16, window buckets 9..16 -> only bucket 9 [135..140] = 5 s left)
        tracker.setForegroundScanning(false, 140.0)
        assertEquals(5.0, tracker.activeSecondsInWindow(250.0), 0.001)
        assertFalse(CrowdPeopleEstimator.estimate(100, tracker.activeSecondsInWindow(250.0)).available)
    }

    @Test
    fun stageWidgetStoreUsesWindowedHllAndExportsPeopleRange() {
        var nowSec = 1000L
        val agg = WindowedStageCrowdAggregator(
            clockSec = { nowSec },
            clockDoubleSec = { nowSec.toDouble() },
        )
        val store = StageWidgetStore(windowedAggregator = agg)
        store.loadSeedJson("""{"stages":[{"stage":"Main Stage","act":"Signal Coast","queue_min":10,"crowd":3}]}""")

        store.setForegroundScanning(true, 1000.0)
        for (i in 0 until 10) {
            store.observePassiveDevice("Main Stage", "CC:00:00:00:00:%02X".format(i), nowSec = 1005L)
        }
        val early = store.snapshot(1010L).single()
        assertFalse(early.peopleEstimate.available)
        assertEquals("\u2014", early.peopleEstimate.displayText)

        val ready = store.snapshot(1040L).single()
        assertTrue(ready.peopleEstimate.available)
        assertNotNull(ready.peopleEstimate.peopleLow)
        assertTrue(store.toWidgetSummaryJson(1040L).contains("\"people_range\":\"About "))

        val decayed = store.snapshot(1200L).single()
        assertEquals(0, decayed.localHllCount)
        assertFalse(decayed.peopleEstimate.available)
        assertNull(decayed.peopleEstimate.peopleLow)
    }
}

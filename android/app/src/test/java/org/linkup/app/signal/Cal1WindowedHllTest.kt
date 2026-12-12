package org.linkup.app.signal

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.ble.StageWidgetStore
import kotlin.math.abs

/**
 * CAL-1 Android unit tests (dcda5ca5):
 * - WindowedHll 8x15s ring (2-minute sliding union, p=11, 16 KB/scope, wall-clock floor(t/15))
 * - Expiry after 120 s (no cumulative RPA inflation across hours)
 * - Fast 30 s view (last 2 buckets) & bucket-aligned cross-phone merge
 * - ForegroundScanTracker (<30 s active scanning or N<5 -> "—")
 * - CrowdPeopleEstimator device-to-people range conversion & rounding ("About 800–2,000 people around")
 * - StageWidgetStore windowed integration & widget summary JSON export
 */
class Cal1WindowedHllTest {

    @Test
    fun windowedHllRingGeometryAndWallClockRotation() {
        val ring = WindowedHll()
        assertEquals(8, ring.bucketCount)
        assertEquals(15L, ring.bucketDurationSec)
        assertEquals(120L, ring.windowDurationSec())
        assertEquals(11, ring.precision)
        assertEquals(8 * 2048, ring.memoryBytes())

        // Bucket 0: t = 0..14 -> add 20 devices
        for (i in 0 until 20) {
            ring.add("AA:00:00:00:00:%02X".format(i), nowSec = 5L)
        }
        assertEquals(1, ring.activeBucketCount(10L))
        assertTrue(abs(ring.estimate(10L) - 20.0) <= 2.0)

        // Bucket 4: t = 60..74 -> add 20 more distinct devices
        for (i in 20 until 40) {
            ring.add("AA:00:00:00:00:%02X".format(i), nowSec = 65L)
        }
        assertEquals(2, ring.activeBucketCount(70L))
        assertTrue(abs(ring.estimate(70L) - 40.0) <= 3.0)

        // At t = 125 (bucket 8): bucket 0 (t=5) has fallen out of [1..8] -> only bucket 4 remains (~20)
        assertEquals(1, ring.activeBucketCount(125L))
        assertTrue(abs(ring.estimate(125L) - 20.0) <= 2.0)

        // At t = 200 (bucket 13): both bucket 0 and bucket 4 have expired -> 0
        assertEquals(0, ring.activeBucketCount(200L))
        assertEquals(0.0, ring.estimate(200L), 0.001)
    }

    @Test
    fun windowedHllEliminatesSixHourRpaRotationInflation() {
        val ring = WindowedHll()
        // Simulate 100 real devices rotating MAC every 15 min over 6 hours (24 rotations = 2,400 MACs total).
        // Cumulative HLL would report ~2,400; 2-min WindowedHll must stay near 100.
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
        // Bucket 10 (t=150): 15 devices; Bucket 15 (t=225): 10 devices
        for (i in 0 until 15) ring.add("B1:00:00:00:00:%02X".format(i), 150L)
        for (i in 0 until 10) ring.add("B2:00:00:00:00:%02X".format(i), 225L)

        // Full 2-min window at t=230 includes buckets 8..15 -> ~25
        assertTrue(abs(ring.estimate(230L) - 25.0) <= 3.0)
        // Fast 30-sec view (last 2 buckets: 14..15) -> ~10
        assertTrue(abs(ring.fastEstimate(230L) - 10.0) <= 2.0)

        // Peer sketch for matching bucket 15 merges cleanly
        val peerSketch = HyperLogLog()
        for (i in 0 until 10) peerSketch.add("P3:00:00:00:00:%02X".format(i))
        assertTrue(ring.mergeBucket(bucketId = 15L, other = peerSketch, nowSec = 230L))
        assertTrue(abs(ring.estimate(230L) - 35.0) <= 4.0)

        // Stale peer bucket (bucket 5 < 8) is rejected so cumulative drift cannot re-enter
        assertFalse(ring.mergeBucket(bucketId = 5L, other = peerSketch, nowSec = 230L))
    }

    @Test
    fun foregroundScanTrackerAndMinSampleGates() {
        val tracker = ForegroundScanTracker(windowSec = 120.0)
        assertEquals(0.0, tracker.activeSecondsInWindow(100.0), 0.001)

        // Active 20 s -> below 30 s gate -> unavailable "—"
        tracker.setForegroundScanning(true, 100.0)
        assertEquals(20.0, tracker.activeSecondsInWindow(120.0), 0.001)
        val underTime = CrowdPeopleEstimator.estimate(deviceCount = 50, activeForegroundSec = tracker.activeSecondsInWindow(120.0))
        assertFalse(underTime.available)
        assertEquals("\u2014", underTime.displayText)

        // Active 35 s, but N = 4 (< 5) -> unavailable "—"
        val underN = CrowdPeopleEstimator.estimate(deviceCount = 4, activeForegroundSec = tracker.activeSecondsInWindow(135.0))
        assertFalse(underN.available)
        assertEquals("\u2014", underN.displayText)

        // Active 35 s, N = 5 -> available!
        val ok = CrowdPeopleEstimator.estimate(deviceCount = 5, activeForegroundSec = tracker.activeSecondsInWindow(135.0))
        assertTrue(ok.available)
        assertNotNull(ok.peopleLow)
        assertNotNull(ok.peopleHigh)
        assertTrue(ok.displayText.startsWith("About ") && ok.displayText.endsWith(" people around"))

        // Pause at t=140 (40 s active), wait until t=250 -> only [130..140] = 10 s remains in [130..250] window
        tracker.setForegroundScanning(false, 140.0)
        assertEquals(10.0, tracker.activeSecondsInWindow(250.0), 0.001)
        assertFalse(CrowdPeopleEstimator.estimate(100, tracker.activeSecondsInWindow(250.0)).available)
    }

    @Test
    fun peopleRangeConversionMatchesCalibrationReportExample() {
        // crowd-calibration.md §1 & §4.4: N = 700 with a in [0.35, 1.0], p_det = 0.9 -> "About 800–2,000 people around"
        val est = CrowdPeopleEstimator.estimate(deviceCount = 700, activeForegroundSec = 60.0)
        assertTrue(est.available)
        assertEquals(800, est.peopleLow)
        assertEquals(2000, est.peopleHigh)
        assertEquals("About 800\u20132,000 people around", est.displayText)

        // Static beacons subtracted before dividing
        val withStatic = CrowdPeopleEstimator.estimate(deviceCount = 700, activeForegroundSec = 60.0, staticDevices = 698.0)
        assertTrue(withStatic.available)
        assertTrue(withStatic.peopleLow!! < 10)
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

        // Foreground scan starts at t=1000; 10 devices seen
        store.setForegroundScanning(true, 1000.0)
        for (i in 0 until 10) {
            store.observePassiveDevice("Main Stage", "CC:00:00:00:00:%02X".format(i), nowSec = 1005L)
        }
        // At t=1010 (10 s fg < 30 s) -> people_range is "—"
        val early = store.snapshot(1010L).single()
        assertFalse(early.peopleEstimate.available)
        assertEquals("\u2014", early.peopleEstimate.displayText)

        // At t=1040 (40 s fg >= 30 s, N ~ 10 >= 5) -> people_range populated
        val ready = store.snapshot(1040L).single()
        assertTrue(ready.peopleEstimate.available)
        assertTrue(ready.peopleEstimate.displayText.startsWith("About "))
        assertTrue(store.toWidgetSummaryJson(1040L).contains("\"people_range\":\"About "))

        // At t=1200 (>120 s after last observation at 1005) -> windowed count decays back to 0 -> "—"
        val decayed = store.snapshot(1200L).single()
        assertEquals(0, decayed.localHllCount)
        assertFalse(decayed.peopleEstimate.available)
        assertNull(decayed.peopleEstimate.peopleLow)
    }
}

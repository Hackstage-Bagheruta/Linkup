package org.linkup.app.protocol

import kotlin.math.cos
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * LOC-RSSI-EST C2 body-turn buffer: the 20 s aging window, the sample/coverage gates, and the
 * "stop keeps the cone / start clears it" UI contract. The estimator's own vectors stay in
 * RssiEstTest; this file only checks that the service-side buffer calls it at the right moment.
 */
class Radar6TurnCaptureTest {
    @Test
    fun fewerThanMinSamplesShowsProgressButNoEstimate() {
        val capture = Radar6TurnCapture()
        capture.start(0.0)
        addTurn(capture, headings = listOf(0.0, 30.0, 60.0))

        val estimate = capture.estimate(0.2)
        assertNull("3 samples is below MIN_TURN_SAMPLES", estimate)

        val progress = capture.progress(0.2)!!
        assertEquals(3, progress.samples)
        assertEquals(18, progress.targetSamples)
        assertEquals(90.0, progress.coverageDeg, 0.0)
    }

    @Test
    fun insufficientCoverageShowsProgressButNoEstimate() {
        val capture = Radar6TurnCapture()
        capture.start(0.0)
        // 8 samples, but only the first half of the circle (180 deg < MIN_TURN_COVERAGE_DEG).
        addTurn(capture, headings = listOf(0.0, 30.0, 60.0, 90.0, 120.0, 150.0, 180.0, 180.0))

        assertNull(capture.estimate(0.2))

        val progress = capture.progress(0.2)!!
        assertEquals(8, progress.samples)
        assertEquals(180.0, progress.coverageDeg, 0.0)
    }

    @Test
    fun fullTurnProducesBearingConeAndKeepsItAfterStop() {
        val capture = Radar6TurnCapture()
        capture.start(0.0)
        addFullTurn(capture, peakDeg = 90.0)

        val estimate = capture.estimate(1.2)
        assertNotNull("a full, high-contrast turn must produce a cone", estimate)
        val cone = estimate!!
        assertEquals(90.0, cone.bearingDeg, 1e-6)
        assertEquals(360.0, cone.coverageDeg, 0.0)
        assertEquals(12, cone.samplesUsed)
        assertTrue("spread stays inside the documented [30, 60] cone", cone.spreadDeg in 30.0..60.0)
        assertTrue("contrast gate", cone.contrastDb >= RssiEst.MIN_TURN_CONTRAST_DB)

        capture.stop()
        assertNull("progress stops with the capture", capture.progress(1.3))
        assertEquals("the cone survives stop so Find can show it", cone, capture.estimate(1.3))

        capture.start(2.0)
        assertNull("a new turn starts from a clean circle", capture.estimate(2.0))
    }

    @Test
    fun samplesOlderThanThe20sWindowAgeOut() {
        val capture = Radar6TurnCapture()
        capture.start(0.0)
        addFullTurn(capture, peakDeg = 90.0)

        assertEquals(12, capture.progress(1.2)!!.samples)
        assertEquals(0, capture.progress(21.1)!!.samples)
        assertNull(capture.estimate(21.1))
    }

    @Test
    fun inactiveCaptureIgnoresSamplesAndEstimates() {
        val capture = Radar6TurnCapture()
        assertFalse(capture.add(0.0, -60.0, 0.0))
        assertNull(capture.estimate(0.0))
        assertNull(capture.progress(0.0))
    }

    private fun addTurn(capture: Radar6TurnCapture, headings: List<Double>, peakDeg: Double = 0.0) {
        headings.forEachIndexed { i, heading ->
            val rssi = -70.0 + 12.0 * cos(Math.toRadians(heading - peakDeg))
            assertTrue(capture.add(heading, rssi, i * 0.1))
        }
    }

    private fun addFullTurn(capture: Radar6TurnCapture, peakDeg: Double) {
        // One sample per 30 deg sector centre keeps the cardioid fit exactly aligned with the bins.
        addTurn(capture, headings = (0 until 12).map { it * 30.0 + 15.0 }, peakDeg = peakDeg)
    }
}

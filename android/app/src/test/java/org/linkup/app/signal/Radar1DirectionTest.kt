package org.linkup.app.signal

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.ble.PeerSessionRegistry
import org.linkup.app.protocol.Bytes8
import org.linkup.app.protocol.PeerIdentity
import org.linkup.app.ui.ReleaseWording
import kotlin.math.abs

/** RADAR-1 Android: honest direction policy, heading cone accuracy and relative bearing. */
class Radar1DirectionTest {

    private fun estimate(
        source: DirectionSource,
        bearing: Double = 90.0,
        selfAcc: Double = 5.0,
        peerAcc: Double = 5.0,
        distance: Double = 50.0,
    ) = DirectionEstimate(bearing, source, selfAcc, peerAcc, distance)

    @Test
    fun uwbIsAlwaysReliable() {
        assertTrue(DirectionReliability.isReliable(estimate(DirectionSource.UWB, distance = 0.5, selfAcc = 99.0, peerAcc = 99.0)))
    }

    @Test
    fun gpsNeedsAccuracyMuchSmallerThanDistance() {
        // 5 m + 5 m accuracy, 50 m distance: 10 < 50 -> reliable.
        assertTrue(DirectionReliability.isReliable(estimate(DirectionSource.GPS)))
        // 30 m accuracy, 50 m distance: 60 < 50 is false -> unknown.
        assertFalse(DirectionReliability.isReliable(estimate(DirectionSource.GPS, selfAcc = 30.0, peerAcc = 30.0)))
        // Boundary: 25 m * 2 == 50 -> not strictly smaller -> unknown.
        assertFalse(DirectionReliability.isReliable(estimate(DirectionSource.GPS, selfAcc = 25.0, peerAcc = 25.0)))
    }

    @Test
    fun invalidDirectionsAreNeverReliable() {
        assertFalse(DirectionReliability.isReliable(estimate(DirectionSource.GPS, distance = 0.0)))
        assertFalse(DirectionReliability.isReliable(estimate(DirectionSource.GPS, distance = -3.0)))
        assertFalse(DirectionReliability.isReliable(estimate(DirectionSource.GPS, bearing = Double.NaN)))
        assertFalse(DirectionReliability.isReliable(estimate(DirectionSource.GPS, selfAcc = Double.NaN)))
    }

    @Test
    fun everyGpsAccuracyIsValidatedOnItsOwnSide() {
        // A good value on one phone must not hide a bad value on the other.
        assertFalse(
            "negative self accuracy",
            DirectionReliability.isReliable(estimate(DirectionSource.GPS, selfAcc = -1.0, peerAcc = 5.0)),
        )
        assertFalse(
            "negative peer accuracy",
            DirectionReliability.isReliable(estimate(DirectionSource.GPS, selfAcc = 5.0, peerAcc = -1.0)),
        )
        assertFalse(
            "NaN self accuracy",
            DirectionReliability.isReliable(estimate(DirectionSource.GPS, selfAcc = Double.NaN, peerAcc = 5.0)),
        )
        assertFalse(
            "NaN peer accuracy",
            DirectionReliability.isReliable(estimate(DirectionSource.GPS, selfAcc = 5.0, peerAcc = Double.NaN)),
        )
        assertFalse(
            "zero accuracy is not a valid fix",
            DirectionReliability.isReliable(estimate(DirectionSource.GPS, selfAcc = 0.0, peerAcc = 5.0)),
        )
    }

    @Test
    fun unknownDirectionSlotsAreEvenlySpreadAndStartAtBottom() {
        assertEquals(emptyList<Double>(), RadarHeading.unknownDirectionSlotAngles(0))
        assertEquals(listOf(90.0), RadarHeading.unknownDirectionSlotAngles(1))
        assertEquals(listOf(90.0, 180.0, 270.0, 0.0), RadarHeading.unknownDirectionSlotAngles(4))
        // Stable for the same count (not derived from userId or a bearing).
        assertEquals(
            RadarHeading.unknownDirectionSlotAngles(3),
            RadarHeading.unknownDirectionSlotAngles(3),
        )
    }

    @Test
    fun headingSmoothingWrapsAcross359To0() {
        val next = CompassMath.circularEmaStepDeg(359.0, 1.0, 0.25)
        // Short way across north: 359.5, not the long way through 180.
        assertTrue(abs(CompassMath.shortestSignedAngleDiffDeg(next, 359.5)) < 1e-6)
        assertEquals(0.0, CompassMath.normalizeAngleDeg(360.0), 1e-9)
    }

    @Test
    fun bearingIsRelativeWhenHeadingUpAndAbsoluteWhenNorthUp() {
        assertEquals(90.0, RadarHeading.relativeBearingDeg(180.0, 90.0, headingUp = true), 1e-9)
        assertEquals(-90.0, RadarHeading.relativeBearingDeg(0.0, 90.0, headingUp = true), 1e-9)
        assertEquals(180.0, RadarHeading.relativeBearingDeg(180.0, 90.0, headingUp = false), 1e-9)
    }

    @Test
    fun coneWidensAsCompassAccuracyDrops() {
        assertEquals(10.0, CompassAccuracy.coneHalfAngleDeg(CompassAccuracy.HIGH), 1e-9)
        assertEquals(20.0, CompassAccuracy.coneHalfAngleDeg(CompassAccuracy.MEDIUM), 1e-9)
        assertEquals(35.0, CompassAccuracy.coneHalfAngleDeg(CompassAccuracy.LOW), 1e-9)
        assertEquals(60.0, CompassAccuracy.coneHalfAngleDeg(CompassAccuracy.UNRELIABLE), 1e-9)
    }

    @Test
    fun releaseWordingIsExplicitAndHonest() {
        assertEquals("Direction unknown \u2014 move apart or go outdoors", ReleaseWording.DIRECTION_UNKNOWN)
        assertEquals("Direction unknown", ReleaseWording.directionLabel(reliable = false))
        assertEquals(ReleaseWording.CONNECTED_DIRECTLY, ReleaseWording.directionLabel(reliable = true))
    }

    @Test
    fun registryNeverInventsABearingForAPeerWithoutARealSource() {
        val registry = PeerSessionRegistry(clockMs = { 1_000_000L })
        val uid = Bytes8(ByteArray(8) { 0x11 })
        registry.onIdentityResolved("AA:BB:CC:DD:EE:FF", PeerIdentity(uid, "Ana"), rssi = -60)

        val before = registry.snapshots().single()
        assertNull("no fake userId-derived azimuth", before.bearingDeg)
        assertFalse(before.directionReliable)

        registry.setPeerDirection(uid, estimate(DirectionSource.UWB, bearing = 42.0))
        val after = registry.snapshots().single()
        assertEquals(42.0, after.bearingDeg!!, 1e-9)
        assertTrue(after.directionReliable)
    }
}

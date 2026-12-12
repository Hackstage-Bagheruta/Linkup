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
import kotlin.math.atan2
import kotlin.math.cos
import kotlin.math.sin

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
    fun unknownDirectionSlotsAreEvenlySpread() {
        assertEquals(emptyList<Double>(), RadarHeading.unknownDirectionSlotAngles(0))
        // Canvas: 0=right, 90=down. One friend = bottom; two = left/right.
        assertEquals(listOf(90.0), RadarHeading.unknownDirectionSlotAngles(1))
        assertEquals(listOf(180.0, 0.0), RadarHeading.unknownDirectionSlotAngles(2))
        // N>=3: 360/N starting at left (180).
        assertEquals(listOf(180.0, 270.0, 0.0, 90.0), RadarHeading.unknownDirectionSlotAngles(4))
        assertEquals(listOf(180.0, 300.0, 60.0), RadarHeading.unknownDirectionSlotAngles(3))
        // Stable for the same count (not derived from userId or a bearing).
        assertEquals(
            RadarHeading.unknownDirectionSlotAngles(3),
            RadarHeading.unknownDirectionSlotAngles(3),
        )
    }

    @Test
    fun headingSmoothingWrapsAcross359To0() {
        val next = CompassMath.circularEmaStepDeg(359.0, 1.0, 0.25)
        // Circular EMA is the atan2 of the averaged sin/cos vectors; the exact value is
        // NOT the arithmetic 359.5 (that is only the linear-angle approximation). Compute
        // the mathematically correct vector average and require an exact match.
        val alpha = 0.25
        val prev = Math.toRadians(359.0)
        val new = Math.toRadians(1.0)
        val expected = CompassMath.normalizeAngleDeg(
            Math.toDegrees(
                atan2(
                    (1.0 - alpha) * sin(prev) + alpha * sin(new),
                    (1.0 - alpha) * cos(prev) + alpha * cos(new),
                ),
            ),
        )
        assertEquals(expected, next, 1e-12)
        assertTrue("result must be wrapped into [0,360): $next", next >= 0.0 && next < 360.0)
        // Short way across north, not the long way through 180.
        assertTrue(abs(CompassMath.shortestSignedAngleDiffDeg(next, 0.0)) < 1.0)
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

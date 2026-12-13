package org.linkup.app.uwbspike

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * UWB-SPIKE-ANDROID (task `e05cecdc`), deliverable 4: the gate, the shared-rules verdict and the
 * counter.
 *
 * The decisive case is [deviceWithoutDirectionSurfacesNoDirectionAndNoArrow]: a phone that ranges but
 * reports no azimuth must produce a distance and **no** direction value and **no** arrow — the
 * "distance only" outcome `UWB-FINDING` REQ-C allows, and the one Apple's own sample cannot
 * distinguish from an arrow-capable one.
 */
class UwbSpikeContractTest {

    private fun jetpack(
        direction: Boolean = true,
        distance: Boolean = true,
        apiLevel: Int = 34,
        permission: String = "granted",
    ) = UwbCapability(
        mode = UwbMode.ANDROID_JETPACK,
        apiLevel = apiLevel,
        hardware = true,
        permission = permission,
        distance = distance,
        direction = direction,
    )

    // ------------------------------------------------------------------ the gate

    @Test
    fun deviceWithoutDirectionSurfacesNoDirectionAndNoArrow() {
        val reading = UwbSpikeFinding.declare(
            distanceMeters = 3.2f,
            directionDeg = null,
            directionSampledAtMillis = null,
            nowMillis = 1_000L,
        )

        assertEquals(UwbSpikeReading.SpikeMode.LOOK_AROUND, reading.mode)
        assertEquals(UwbSpikeReading.SpikeReason.UWB_DIRECTION_MISSING, reading.reason)
        assertNull("no direction value may be surfaced", reading.arrowDeg)
        assertNull("and no arrow may be drawn", reading.arrowDeg)
        assertEquals(3.2f, reading.distanceMeters!!, 0.001f)
        assertTrue(
            "the label must say direction unknown: ${reading.label}",
            reading.label.endsWith(UwbSpikeFinding.DIRECTION_UNKNOWN_SUFFIX),
        )
    }

    @Test
    fun aMeasuredFreshDirectionIsTheOnlyWayToAnArrow() {
        val reading = UwbSpikeFinding.declare(
            distanceMeters = 3.2f,
            directionDeg = 42.5f,
            directionSampledAtMillis = 10_000L,
            nowMillis = 10_500L,
        )

        assertEquals(UwbSpikeReading.SpikeMode.ARROW, reading.mode)
        assertEquals(UwbSpikeReading.SpikeReason.OK, reading.reason)
        assertNotNull(reading.arrowDeg)
        assertEquals(42.5, reading.arrowDeg!!, 0.0001)
        assertFalse("an arrow carries no 'direction unknown'", reading.label.contains("direction unknown"))
    }

    @Test
    fun theDirectionIsHeldForExactlyTheFindCompassArrowExit() {
        assertEquals("FIND-COMPASS arrowExitSec", 5L, UwbSpikeFinding.DIRECTION_HOLD_SEC)

        val atHold = UwbSpikeFinding.declare(2f, 90f, 1_000L, 1_000L + 5_000L)
        assertEquals("5 s is still inside the hold", UwbSpikeReading.SpikeMode.ARROW, atHold.mode)

        val pastHold = UwbSpikeFinding.declare(2f, 90f, 1_000L, 1_000L + 5_001L)
        assertEquals(UwbSpikeReading.SpikeMode.LOOK_AROUND, pastHold.mode)
        assertEquals(UwbSpikeReading.SpikeReason.DIRECTION_STALE, pastHold.reason)
        assertNull("a stale bearing must not be drawn", pastHold.arrowDeg)
        assertTrue(pastHold.label.endsWith(UwbSpikeFinding.DIRECTION_UNKNOWN_SUFFIX))
    }

    @Test
    fun aFutureBearingIsNeverAnArrow() {
        // A timestamp further ahead than the hold is not "very fresh": it is unusable.
        val future = UwbSpikeFinding.declare(2f, 90f, 10_000L, 10_000L - 5_001L)
        assertNull(future.arrowDeg)

        val barelyFuture = UwbSpikeFinding.declare(2f, 90f, 10_000L, 10_000L - 100L)
        assertEquals(UwbSpikeReading.SpikeMode.ARROW, barelyFuture.mode)
    }

    @Test
    fun noDistanceMeansNoDataAtAll() {
        val reading = UwbSpikeFinding.declare(null, 90f, 1_000L, 1_000L)
        assertEquals(UwbSpikeReading.SpikeMode.NO_DATA, reading.mode)
        assertEquals(UwbSpikeReading.SpikeReason.UWB_DISTANCE_UNAVAILABLE, reading.reason)
        assertNull(reading.arrowDeg)
        assertNull(reading.distanceMeters)
    }

    @Test
    fun gateRefusesAPhoneThatCannotMeasureDistance() {
        val refused = UwbSpikeGate.decide(jetpack(distance = false), jetpack())
        assertEquals(
            UwbSpikeGate.GateDecision.SpikeRefused(UwbSpikeGate.GateRefusal.LOCAL_NO_DISTANCE),
            refused,
        )

        val peerRefused = UwbSpikeGate.decide(jetpack(), jetpack(distance = false))
        assertEquals(
            UwbSpikeGate.GateDecision.SpikeRefused(UwbSpikeGate.GateRefusal.PEER_NO_DISTANCE),
            peerRefused,
        )
    }

    @Test
    fun gatePredictsADirectionOnlyWhenBothEndsReportIt() {
        val both = UwbSpikeGate.decide(jetpack(direction = true), jetpack(direction = true))
        assertEquals(UwbSpikeGate.GateDecision.Proceed(directionExpected = true), both)

        val oneSided = UwbSpikeGate.decide(jetpack(direction = true), jetpack(direction = false))
        assertEquals(UwbSpikeGate.GateDecision.Proceed(directionExpected = false), oneSided)
    }

    @Test
    fun gateRefusesThisPhonesOwnCode() {
        val refused = UwbSpikeGate.decide(jetpack(), jetpack(), peerIsSelf = true)
        assertEquals(UwbSpikeGate.GateDecision.SpikeRefused(UwbSpikeGate.GateRefusal.PEER_IS_SELF), refused)
    }

    // ------------------------------------------------------------------ core/uwb parity

    @Test
    fun androidPairIsOkOnlyWithOutOfBandAuthentication() {
        val noOob = UwbSpikeContract.negotiate(jetpack(), jetpack())
        assertFalse("authenticatedOob defaults to false, as in uwb.mjs", noOob.useUwb)
        assertEquals(UwbReason.OOB, noOob.reason)

        val ok = UwbSpikeContract.negotiate(jetpack(), jetpack(), authenticatedOob = true)
        assertTrue(ok.useUwb)
        assertEquals(UwbMode.ANDROID_JETPACK, ok.mode)
        assertEquals(UwbReason.OK, ok.reason)
        assertTrue(ok.distance)
        assertTrue(ok.direction)
    }

    @Test
    fun everyDenyReasonKeepsItsContractString() {
        assertEquals(UwbReason.FOREGROUND_ONLY, UwbSpikeContract.negotiate(jetpack(), jetpack(), appForeground = false, authenticatedOob = true).reason)
        assertEquals(UwbReason.FOREGROUND_ONLY, UwbSpikeContract.negotiate(jetpack(), jetpack(), radarOpen = false, authenticatedOob = true).reason)
        assertEquals(UwbReason.CONSENT, UwbSpikeContract.negotiate(jetpack(), jetpack(), consent = false, authenticatedOob = true).reason)
        assertEquals(UwbReason.PERMISSION, UwbSpikeContract.negotiate(jetpack(permission = "denied"), jetpack(), authenticatedOob = true).reason)
        assertEquals(
            UwbReason.MODE_MISMATCH,
            UwbSpikeContract.negotiate(jetpack(), jetpack().copy(mode = UwbMode.APPLE_NI_PEER), authenticatedOob = true).reason,
        )
        assertEquals(
            UwbReason.UNSUPPORTED,
            UwbSpikeContract.negotiate(jetpack(apiLevel = 30), jetpack(), authenticatedOob = true).reason,
        )
        assertEquals(
            UwbReason.UNSUPPORTED,
            UwbSpikeContract.negotiate(jetpack().copy(hardware = false), jetpack(), authenticatedOob = true).reason,
        )
        assertEquals(
            UwbReason.SECURITY_REVIEW,
            UwbSpikeContract.negotiate(
                jetpack().copy(mode = UwbMode.NI_ACCESSORY_COMPATIBLE, apiLevel = 36, securityApproved = false),
                jetpack().copy(mode = UwbMode.NI_ACCESSORY_COMPATIBLE, apiLevel = 36, securityApproved = true),
                authenticatedOob = true,
            ).reason,
        )
    }

    @Test
    fun theContractNumbersAreTheOnesCoreUwbPublishes() {
        assertEquals("UWB.minAndroidApi", 31, UwbSpikeContract.MIN_ANDROID_API)
        assertEquals("UWB.minAccessoryApi", 36, UwbSpikeContract.MIN_ACCESSORY_API)
        assertEquals("UWB.maxFixAgeSec", 3, UwbSpikeContract.MAX_FIX_AGE_SEC)
        assertEquals(listOf("granted", "denied", "unknown"), UwbSpikeContract.PERMISSIONS)
        assertEquals(
            listOf(
                "ok",
                "foreground_only",
                "consent",
                "oob",
                "permission",
                "unsupported",
                "mode_mismatch",
                "security_review",
            ),
            UwbReason.entries.map { it.wire },
        )
        assertEquals(
            listOf("android-jetpack", "apple-ni-peer", "ni-accessory-compatible", "none"),
            UwbMode.entries.map { it.wire },
        )
    }

    // ------------------------------------------------------------------ the decisive number

    @Test
    fun theCounterSeparatesSamplesFromSamplesWithADirection() {
        var tally = UwbSpikeTally()
        tally = tally.record(3.2f, null)
        tally = tally.record(3.1f, null)
        assertEquals(2L, tally.samples)
        assertEquals("distance-only samples must not be counted as direction", 0L, tally.samplesWithDirection)

        tally = tally.record(3.0f, 42f)
        assertEquals(3L, tally.samples)
        assertEquals(1L, tally.samplesWithDirection)

        // A direction with no distance is still a measured direction: the radio did report one.
        tally = tally.record(null, 41f)
        assertEquals(4L, tally.samples)
        assertEquals(2L, tally.samplesWithDirection)

        // A sample carrying nothing at all is not a sample.
        tally = tally.record(null, null)
        assertEquals(4L, tally.samples)
    }
}

package org.linkup.app.ble

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * RADAR-PRECISION F9: pure rule tests for provider mixing / ordering. No Android classes.
 */
class LocationFixPolicyTest {
    private fun sample(nanos: Long, gps: Boolean, accuracyM: Float) =
        FixSample(elapsedRealtimeNanos = nanos, fromGps = gps, accuracyM = accuracyM)

    @Test
    fun firstFixIsAlwaysAccepted() {
        assertTrue(LocationFixPolicy.shouldAccept(null, sample(1_000, true, 30f)))
    }

    @Test
    fun invalidAccuracyIsRejected() {
        assertFalse(LocationFixPolicy.shouldAccept(null, sample(1_000, true, 0f)))
        assertFalse(LocationFixPolicy.shouldAccept(null, sample(1_000, true, Float.NaN)))
    }

    @Test
    fun outOfOrderFixDoesNotMoveThePositionBackwards() {
        val prev = sample(10_000_000_000L, true, 5f)
        val older = sample(9_000_000_000L, true, 4f)
        assertFalse(LocationFixPolicy.shouldAccept(prev, older))
    }

    @Test
    fun coarseNetworkDoesNotOverwriteFreshPreciseGps() {
        val gps = sample(10_000_000_000L, true, 5f)
        val network = sample(12_000_000_000L, false, 40f)
        assertFalse(LocationFixPolicy.shouldAccept(gps, network))
    }

    @Test
    fun staleGpsIsReplacedByNetwork() {
        val gps = sample(10_000_000_000L, true, 5f)
        val network = sample(30_000_000_000L, false, 40f)
        assertTrue(LocationFixPolicy.shouldAccept(gps, network))
    }

    @Test
    fun betterFreshFixIsAccepted() {
        val network = sample(10_000_000_000L, false, 40f)
        val gps = sample(11_000_000_000L, true, 6f)
        assertTrue(LocationFixPolicy.shouldAccept(network, gps))
    }

    @Test
    fun muchWorseFreshFixIsRejected() {
        val prev = sample(10_000_000_000L, true, 4f)
        val bad = sample(11_000_000_000L, false, 60f)
        assertFalse(LocationFixPolicy.shouldAccept(prev, bad))
    }

    @Test
    fun similarQualityFreshFixIsAccepted() {
        val prev = sample(10_000_000_000L, true, 8f)
        val next = sample(11_000_000_000L, true, 9f)
        assertTrue(LocationFixPolicy.shouldAccept(prev, next))
    }
}

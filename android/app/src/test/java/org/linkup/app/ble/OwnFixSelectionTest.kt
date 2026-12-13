package org.linkup.app.ble

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** LOC-FAR (6db53ab1): a coarser NETWORK/PASSIVE fix must not replace a fresher, better GPS fix. */
class OwnFixSelectionTest {
    @Test
    fun firstFixIsAlwaysTaken() {
        assertTrue(OwnFixSelection.shouldReplace(null, null, 1_000L, 80f))
    }

    @Test
    fun coarseNetworkFixDoesNotReplaceFreshGps() {
        // GPS 6 m at t=100 s, NETWORK 60 m at t=101 s (the indoor case): keep GPS.
        assertFalse(OwnFixSelection.shouldReplace(100_000L, 6f, 101_000L, 60f))
        // ...still kept 10 s later (boundary inclusive).
        assertFalse(OwnFixSelection.shouldReplace(100_000L, 6f, 110_000L, 60f))
    }

    @Test
    fun coarseFixWinsOnceGpsIsOlderThanTenSeconds() {
        assertTrue(OwnFixSelection.shouldReplace(100_000L, 6f, 110_001L, 60f))
    }

    @Test
    fun equalOrBetterAccuracyReplaces() {
        assertTrue(OwnFixSelection.shouldReplace(100_000L, 6f, 101_000L, 6f))
        assertTrue(OwnFixSelection.shouldReplace(100_000L, 30f, 101_000L, 5f))
    }

    @Test
    fun olderFixNeverReplaces() {
        assertFalse(OwnFixSelection.shouldReplace(100_000L, 60f, 99_000L, 3f))
    }

    @Test
    fun unknownAccuracy() {
        assertTrue("prev unknown", OwnFixSelection.shouldReplace(100_000L, null, 101_000L, 50f))
        assertFalse("new unknown, prev fresh", OwnFixSelection.shouldReplace(100_000L, 8f, 101_000L, null))
        assertTrue("new unknown, prev stale", OwnFixSelection.shouldReplace(100_000L, 8f, 111_000L, null))
    }
}

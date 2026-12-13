package org.linkup.app.ble

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * BUGHUNT-2 (BH2-04): a stranger's `FRIEND_REQ` must not be able to turn the urgent-delivery path
 * into a stop+start storm, and a failed scan must recover instead of staying dead forever.
 */
class ScanRestartPolicyTest {

    @Test
    fun firstRestartIsAlwaysAllowed() {
        assertTrue(ScanRestartPolicy.mayRestartNow(nowMs = 1_000L, lastStartMs = null))
    }

    @Test
    fun backToBackFriendRequestsAreCoalesced() {
        val lastStart = 10_000L
        // Second FRIEND_REQ 50 ms later: must not restart the scanner again.
        assertFalse(ScanRestartPolicy.mayRestartNow(lastStart + 50L, lastStart))
        assertFalse(ScanRestartPolicy.mayRestartNow(lastStart + 1_999L, lastStart))
        // At the interval boundary a restart is allowed again.
        assertTrue(ScanRestartPolicy.mayRestartNow(lastStart + 2_000L, lastStart))
    }

    @Test
    fun coalescingWindowIsConfigurableAndZeroDisablesIt() {
        assertTrue(ScanRestartPolicy.mayRestartNow(10_000L, 10_000L, minIntervalMs = 0L))
        assertFalse(ScanRestartPolicy.mayRestartNow(10_500L, 10_000L, minIntervalMs = 5_000L))
    }

    @Test
    fun aBackwardsStampNeverBlocksARestart() {
        // elapsedRealtime is monotonic; if a stamp ever went backwards we must still be able to scan.
        assertTrue(ScanRestartPolicy.mayRestartNow(nowMs = 1_000L, lastStartMs = 5_000L))
    }

    @Test
    fun failureBackoffDoublesAndIsCapped() {
        assertEquals(0L, ScanRestartPolicy.failureBackoffMs(0))
        assertEquals(5_000L, ScanRestartPolicy.failureBackoffMs(1))
        assertEquals(10_000L, ScanRestartPolicy.failureBackoffMs(2))
        assertEquals(20_000L, ScanRestartPolicy.failureBackoffMs(3))
        assertEquals(40_000L, ScanRestartPolicy.failureBackoffMs(4))
        // Capped so a phone in a bag does not wait an hour after a transient failure.
        assertEquals(60_000L, ScanRestartPolicy.failureBackoffMs(5))
        assertEquals(60_000L, ScanRestartPolicy.failureBackoffMs(500))
    }

    @Test
    fun recoveryDelayIsBoundedBelowToo() {
        assertTrue(ScanRestartPolicy.failureBackoffMs(1, baseMs = 0L) >= 1L)
    }

    @Test
    fun recoveryIsBoundedInAttemptsNotJustInDelay() {
        // BH2-04 (review): a capped *delay* is not a capped *retry loop*. A phone whose scan can never
        // start (adapter stuck, vendor quota) keeps doubling to 60 s and then retries every 60 s for the
        // rest of the service lifetime, because no start ever succeeds to reset the streak.
        assertTrue("first attempts are worth making", ScanRestartPolicy.shouldKeepRetrying(0))
        assertTrue(ScanRestartPolicy.shouldKeepRetrying(1))
        assertTrue(ScanRestartPolicy.shouldKeepRetrying(ScanRestartPolicy.MAX_RECOVERY_ATTEMPTS - 1))
        assertFalse(
            "at the cap the transport stays down until an explicit start",
            ScanRestartPolicy.shouldKeepRetrying(ScanRestartPolicy.MAX_RECOVERY_ATTEMPTS),
        )
        assertFalse(ScanRestartPolicy.shouldKeepRetrying(1_000))
        // Re-review 8490: the streak must survive a start that "succeeded", so the cap is reachable for a scan
        // that fails asynchronously. Only evidence resets it.
        assertEquals(1, ScanRestartPolicy.nextFailureStreak(0, ranForMs = 0, sawResult = false))
        assertEquals(2, ScanRestartPolicy.nextFailureStreak(1, ranForMs = 0, sawResult = false))
        assertEquals(6, ScanRestartPolicy.nextFailureStreak(5, ranForMs = 0, sawResult = false))
        assertEquals(1, ScanRestartPolicy.nextFailureStreak(5, ranForMs = 0, sawResult = true))
        assertEquals(1, ScanRestartPolicy.nextFailureStreak(5, ranForMs = ScanRestartPolicy.STABLE_SCAN_MS, sawResult = false))
        assertEquals(6, ScanRestartPolicy.nextFailureStreak(5, ranForMs = null, sawResult = false))
        // Defensive: a nonsense carried-in streak cannot jump the cap.
        assertEquals(1, ScanRestartPolicy.nextFailureStreak(-5, ranForMs = 0, sawResult = false))
        // Defensive: a nonsense cap must not disable recovery entirely.
        assertTrue(ScanRestartPolicy.shouldKeepRetrying(0, maxAttempts = 0))
    }
}

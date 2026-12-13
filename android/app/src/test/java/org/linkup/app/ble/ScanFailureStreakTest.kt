package org.linkup.app.ble

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * BUGHUNT-2 (BH2-04, re-review 8490): the streak bookkeeping itself.
 *
 * This test exists because the first version of the fix put the rule in `LinkUpGattClient` and the rule was
 * wrong (`startScan()` returning was treated as evidence), and the harness in `ScanDesiredStateGuardTest`
 * *mirrored* the rule instead of driving it — so re-introducing the defect in the client changed nothing that
 * any test could see. Here the production object is driven directly: breaking it breaks these tests.
 */
class ScanFailureStreakTest {

    @Test
    fun aRecoveryStartDoesNotResetTheStreak() {
        val streak = ScanFailureStreak()
        streak.noteStartRequested(isRecovery = false) // explicit start
        assertEquals(1, streak.noteFailure(ranForMs = 0))
        // Every subsequent recovery start keeps the streak: this is what makes the cap reachable for a radio
        // that "starts" and fails asynchronously.
        for (expected in 2..ScanRestartPolicy.MAX_RECOVERY_ATTEMPTS) {
            streak.noteStartRequested(isRecovery = true)
            assertEquals(expected, streak.noteFailure(ranForMs = 0))
        }
        assertFalse("the cap must be reached, not looped", streak.shouldKeepRetrying())
    }

    @Test
    fun anExplicitStartIsAFreshChance() {
        val streak = ScanFailureStreak()
        streak.noteStartRequested(isRecovery = false)
        repeat(ScanRestartPolicy.MAX_RECOVERY_ATTEMPTS) { streak.noteFailure(ranForMs = 0) }
        assertFalse(streak.shouldKeepRetrying())

        // The user taps Start: a deliberate action deserves a fresh curve.
        streak.noteStartRequested(isRecovery = false)
        assertEquals(0, streak.current)
        assertTrue(streak.shouldKeepRetrying())
        assertEquals(1, streak.noteFailure(ranForMs = 0))
    }

    @Test
    fun aResultResetsTheStreakAndTheFlagBelongsToTheCurrentScan() {
        val streak = ScanFailureStreak()
        streak.noteStartRequested(isRecovery = false)
        streak.noteFailure(ranForMs = 0)
        streak.noteFailure(ranForMs = 0)
        assertEquals(2, streak.current)

        streak.noteResult()
        assertEquals("a working scan resets the backoff", 0, streak.current)
        assertTrue(streak.sawResultSinceStart)

        // A new start must clear the evidence flag: the previous scan's health says nothing about this one.
        streak.noteStartRequested(isRecovery = true)
        assertFalse(streak.sawResultSinceStart)
        assertEquals(1, streak.noteFailure(ranForMs = 0))
    }

    @Test
    fun aLongEnoughRunCountsAsEvidence() {
        val streak = ScanFailureStreak()
        streak.noteStartRequested(isRecovery = false)
        streak.noteFailure(ranForMs = 0)
        streak.noteFailure(ranForMs = 0)
        assertEquals(2, streak.current)
        // Ran for 30 s before failing: the radio works, so this failure starts a fresh streak.
        assertEquals(1, streak.noteFailure(ranForMs = ScanRestartPolicy.STABLE_SCAN_MS))
    }
}

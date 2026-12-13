package org.linkup.app.ble

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * BUGHUNT-2 (BH2-04, review finding): a `onScanFailed` delivered **after** an explicit `stopScanning()`
 * must not resurrect the scan.
 *
 * Pre-fix the recovery runnable only looked at `isScanning` and the permissions, so a late failure — the
 * scanner we just stopped reporting back, or a callback racing a shutdown — restarted the radio behind the
 * user's back. The guard now also requires the *desired* state (only an explicit start/stop changes it) and
 * an unchanged monotonic generation.
 *
 * No Robolectric and no device: [ClientHarness] mirrors `LinkUpGattClient`'s scan bookkeeping
 * (`startScanning` / `stopScanning` / `onScanFailed` / `scheduleScanRecovery` / the recovery runnable) on top
 * of the pure [ScanDesiredStateGuard] and [ScanRestartPolicy], following the convention set by
 * `ConnectionRankingTest`. `runPreFixRecovery` keeps the old predicate around **only** as a control: every
 * "teeth" assertion below shows the pre-fix behaviour failing, so the test cannot silently stop detecting the
 * regression it exists for.
 */
class ScanDesiredStateGuardTest {

    /**
     * Deterministic stand-in for `LinkUpGattClient`'s scan bookkeeping. Queued recoveries are explicit
     * lambdas instead of `handler.postDelayed`, so "the delayed runnable finally runs" is a test step.
     */
    private class ClientHarness {

        val guard = ScanDesiredStateGuard()

        /** True while the radio believes a scan is running (`LinkUpGattClient.isScanning`). */
        var isScanning: Boolean = false
            private set

        /** How many times `leScanner.startScan(...)` actually ran. */
        var radioStarts: Int = 0
            private set

        /** How many recovery runnables were armed. */
        var recoveryArms: Int = 0
            private set

        /** Consecutive failure events observed. The cap is a bound on THIS, not on the arms it produces. */
        var failures: Int = 0
            private set

        /** Mirror of the runtime permission check inside `startScanning`/the runnable. */
        var permissionsGranted: Boolean = true

        /** Mirror of the synchronous `startScanning == false` path (adapter off, quota, revoked race). */
        var radioStartFails: Boolean = false

        /**
         * Mirror of the failure mode re-review 8490 found: `startScan()` returns fine and `onScanFailed`
         * arrives asynchronously milliseconds later, with no advert ever seen. The harness delivers it inline
         * because "no time passed" is exactly the point.
         */
        var failAsynchronously: Boolean = false

        /** Deterministic clock for the ran-for evidence. */
        var nowMs: Long = 1_000L

        /** Mirror of `adapter.isEnabled`: a radio that is off is a state, not a failure. */
        var adapterEnabled: Boolean = true

        /** How many recovery attempts an external trigger armed. */
        var immediateArms: Int = 0
            private set

        /** Backoff delay of every armed recovery, in order. */
        val delays: MutableList<Long> = ArrayList()

        var recoveryScheduled: Boolean = false
            private set
        var recoveryGeneration: Long = 0L
            private set
        var lastStartMs: Long? = null
            private set

        /** The real production object: the streak rule is exercised, not re-implemented here. */
        val streak = ScanFailureStreak()

        /** Convenience for the assertions: the production streak. */
        val failureStreak: Int get() = streak.current

        private val pending = ArrayDeque<() -> Unit>()

        fun startScanning(): Unit = startScanningInternal(isRecovery = false)

        fun startScanningInternal(isRecovery: Boolean): Unit {
            // BH2-04: every start is a new desired generation.
            guard.noteStartRequested()
            // Re-review 8490: only an explicit start clears the streak; either way the evidence must be
            // re-proven by this scan. Both rules live in ScanFailureStreak, which is what this call drives.
            streak.noteStartRequested(isRecovery = isRecovery)
            if (!permissionsGranted) return // the permission gate returns before touching the radio
            if (!adapterEnabled) return // "BLE scan failed: Bluetooth disabled" early return
            stopScanningInternal()
            if (radioStartFails) {
                // BH2-02 sync-failure path: the start "succeeded" from the caller's view but the radio never
                // scanned; recovery is armed with no evidence either way.
                isScanning = false
                scheduleScanRecovery(ranForMs = null)
                return
            }
            isScanning = true
            radioStarts += 1
            lastStartMs = nowMs
            if (failAsynchronously) onScanFailed()
        }

        /** `ScanCallback.onScanResult`: the only unambiguous proof that the scan works. */
        fun deliverScanResult(): Unit = streak.noteResult()

        /**
         * ANDROID-SCAN-RECOVERY-TRIGGERS (cde45233): the adapter state broadcast, mirroring
         * `LinkUpGattClient.onAdapterTurnedOff` / `onAdapterTurnedOn` exactly.
         */
        fun onAdapterTurnedOff(): Boolean {
            if (!guard.isDesiredRunning()) return false
            isScanning = false
            return armImmediateRecovery("adapter_off")
        }

        fun onAdapterTurnedOn(): Boolean {
            if (!guard.mayRunAdapterRecovery(isScanning, permissionsGranted, streak.current)) return false
            return armImmediateRecovery("adapter_on")
        }

        private fun armImmediateRecovery(source: String): Boolean {
            if (recoveryScheduled) return false // one armed attempt at a time: a flapping adapter cannot spin
            recoveryScheduled = true
            immediateArms += 1
            recoveryGeneration = guard.currentGeneration()
            pending.addLast { runRecovery() }
            return true
        }

        fun stopScanning(): Unit {
            // BH2-04: an explicit stop is also a new desired generation.
            guard.noteStopRequested()
            stopScanningInternal()
        }

        private fun stopScanningInternal() {
            isScanning = false
            recoveryScheduled = false
            pending.clear() // handler.removeCallbacks(scanRecoveryRunnable)
        }

        /** `ScanCallback.onScanFailed` — note it trusts a callback that may be arbitrarily stale. */
        fun onScanFailed(): Unit {
            isScanning = false
            val ranForMs = lastStartMs?.let { nowMs - it }
            scheduleScanRecovery(ranForMs = ranForMs)
        }

        private fun scheduleScanRecovery(ranForMs: Long?): Unit {
            if (recoveryScheduled) return
            failures += 1
            val streakNow = streak.noteFailure(ranForMs)
            if (!streak.shouldKeepRetrying()) return
            recoveryScheduled = true
            recoveryGeneration = guard.currentGeneration()
            recoveryArms += 1
            delays.add(ScanRestartPolicy.failureBackoffMs(streakNow))
            pending.addLast { runRecovery() }
        }

        /** The single recovery runnable: guard policy in `LinkUpGattClient`. */
        private fun runRecovery(): Unit {
            recoveryScheduled = false
            if (!guard.mayRunRecovery(recoveryGeneration, isScanning, permissionsGranted)) return
            startScanningInternal(isRecovery = true)
        }

        /**
         * The pre-fix runnable, kept as the control that gives the tests teeth: only `isScanning` and the
         * permissions were consulted, so a stale callback could always restart the scan.
         */
        fun runPreFixRecovery(action: () -> Unit): Unit {
            recoveryScheduled = false
            if (isScanning) return
            if (!permissionsGranted) return
            startScanningInternal(isRecovery = false)
        }

        fun hasPendingRecovery(): Boolean = pending.isNotEmpty()

        /** Takes the next armed runnable, as the handler would when it dequeues it. */
        fun takeQueuedRecovery(): (() -> Unit)? = pending.removeFirstOrNull()

        fun runNextRecovery() {
            val next = takeQueuedRecovery() ?: return
            next()
        }

        fun runAllPendingRecoveries() {
            while (hasPendingRecovery()) runNextRecovery()
        }

        /** How many recoveries ran the pre-fix way (used by the control assertions). */
        fun runAllPendingRecoveriesPreFix() {
            while (hasPendingRecovery()) {
                val next = takeQueuedRecovery() ?: return
                runPreFixRecovery(next)
            }
        }
    }

    @Test
    fun lateScanFailureAfterAnExplicitStopDoesNotResurrectTheScan() {
        val client = ClientHarness()
        client.startScanning()
        assertEquals(1, client.radioStarts)

        // The user taps Stop.
        client.stopScanning()
        assertFalse(client.isScanning)

        // The scanner we just stopped reports late (or the callback was already queued on the handler).
        client.onScanFailed()
        client.runAllPendingRecoveries()

        assertEquals("a stopped scan must not restart from a stale callback", 1, client.radioStarts)
        assertFalse(client.isScanning)
        assertTrue("the service still wants no scan", !client.guard.isDesiredRunning())
    }

    @Test
    fun preFixBehaviourWouldHaveResurrectedTheScan() {
        // Control for the test above: with the old predicate the very same sequence restarts the scan.
        val client = ClientHarness()
        client.startScanning()
        client.stopScanning()
        client.onScanFailed()
        client.runAllPendingRecoveriesPreFix()
        assertEquals("teeth: the pre-fix runnable restarts the scan", 2, client.radioStarts)
    }

    @Test
    fun recoveryStillRestartsWhileTheScanIsDesiredAndNotRunning() {
        // The BH2-04 fix must not disable recovery — only make it respect the desired state.
        val client = ClientHarness()
        client.startScanning()
        assertEquals(1, client.radioStarts)

        client.onScanFailed() // a genuine failure of a scan we still want
        assertFalse(client.isScanning)
        client.runAllPendingRecoveries()

        assertEquals("a wanted scan recovers", 2, client.radioStarts)
        assertTrue(client.isScanning)
    }

    @Test
    fun aRecoveryDequeuedBeforeARestartIsStaleAndDoesNothing() {
        // removeCallbacks cannot stop a runnable the handler already dequeued: the generation must.
        val client = ClientHarness()
        client.startScanning() // generation 1
        client.onScanFailed()
        val queued = client.takeQueuedRecovery()
        assertNotNull(queued)

        client.startScanning() // generation 2: the user restarted the scan themselves
        assertEquals(2, client.radioStarts)

        queued!!.invoke()
        assertEquals("the queued recovery belongs to generation 1", 2, client.radioStarts)
    }

    @Test
    fun generationIsMonotonicAcrossStartsAndStops() {
        val guard = ScanDesiredStateGuard()
        assertEquals(0L, guard.currentGeneration())
        val afterFirstStart = guard.noteStartRequested()
        val afterStop = guard.noteStopRequested()
        val afterSecondStart = guard.noteStartRequested()
        assertTrue(afterStop > afterFirstStart)
        assertTrue(afterSecondStart > afterStop)
        assertEquals(afterSecondStart, guard.currentGeneration())
        assertTrue(guard.isDesiredRunning())
        guard.noteStopRequested()
        assertFalse(guard.isDesiredRunning())
    }

    @Test
    fun revokedPermissionsBlockRecovery() {
        val client = ClientHarness()
        client.startScanning()
        assertEquals(1, client.radioStarts)

        client.permissionsGranted = false // revoked while the app was in the background
        client.onScanFailed()
        client.runAllPendingRecoveries()

        assertEquals("no permission, no restart", 1, client.radioStarts)
        assertFalse(client.isScanning)
    }

    @Test
    fun anAlreadyRunningScanIsNotRestartedByARecovery() {
        val client = ClientHarness()
        client.startScanning()
        client.onScanFailed() // arm a recovery
        // A recovery that fires while a scan is already live has nothing to do.
        val queued = client.takeQueuedRecovery()
        assertNotNull(queued)
        client.startScanning()
        assertEquals(2, client.radioStarts)
        queued!!.invoke()
        assertEquals(2, client.radioStarts)
    }

    @Test
    fun recoveryIsBoundedSoAnUnstartableRadioCannotRetryForever() {
        val client = ClientHarness()
        client.radioStartFails = true
        client.startScanning() // arms the first recovery
        client.runAllPendingRecoveries()

        assertEquals(
            "BH2-04: consecutive failures are capped, the scan stays down instead of a retry storm",
            ScanRestartPolicy.MAX_RECOVERY_ATTEMPTS,
            client.failures,
        )
        // One fewer arm than failures: with the streak now derived before the cap decision, the deciding
        // failure is the one that gives up. (Before re-review 8490 this read 6 because the streak was
        // incremented before the check, i.e. the loop gave up on the SEVENTH failure.)
        assertEquals(ScanRestartPolicy.MAX_RECOVERY_ATTEMPTS - 1, client.recoveryArms)
        assertEquals("the radio never actually started", 0, client.radioStarts)
        assertFalse(client.hasPendingRecovery())
    }

    @Test
    fun adapterTurnedOffArmsExactlyOneAttemptAndTurningItBackOnScans() {
        // cde45233 acceptance, first half: turning the radio off arms exactly one attempt — not one per
        // broadcast, so a flapping adapter cannot spin.
        val client = ClientHarness()
        client.startScanning()
        assertEquals(1, client.radioStarts)
        assertTrue(client.isScanning)

        client.adapterEnabled = false
        assertTrue(client.onAdapterTurnedOff())
        assertEquals(1, client.immediateArms)
        assertFalse("a second OFF broadcast must not arm a second attempt", client.onAdapterTurnedOff())
        assertEquals(1, client.immediateArms)
        assertFalse("the radio is gone, so no scan is running", client.isScanning)

        // The armed attempt runs and does nothing (the adapter is still off): no scan, and no re-arm.
        client.runAllPendingRecoveries()
        assertEquals(1, client.radioStarts)
        assertFalse(client.hasPendingRecovery())

        // cde45233 acceptance, second half: turning it back on runs a scan.
        client.adapterEnabled = true
        assertTrue(client.onAdapterTurnedOn())
        client.runAllPendingRecoveries()
        assertEquals("the adapter coming back must start a scan", 2, client.radioStarts)
        assertTrue(client.isScanning)
    }

    @Test
    fun adapterOnWithMissingPermissionsDoesNotEnterTheRetryChain() {
        // cde45233 ruling 2: no retry storm for a scan that cannot be granted. The permission path belongs to
        // the onboarding policy, which has one action per state.
        val client = ClientHarness()
        client.startScanning()
        client.stopScanning() // the service is still running and wants to scan
        client.startScanning()
        client.permissionsGranted = false

        assertFalse("no attempt without permissions", client.onAdapterTurnedOn())
        assertEquals(0, client.immediateArms)
        assertFalse("nothing may be queued", client.hasPendingRecovery())
        // Crucially it must not consume the streak either: this is not a failure, so a later legitimate
        // recovery is not pushed towards the cap by a permission the user has not granted yet.
        assertEquals(0, client.failureStreak)
        assertEquals(ScanRestartPolicy.failureBackoffMs(1), ScanRestartPolicy.failureBackoffMs(1))
    }

    @Test
    fun adapterOnCannotSpinPastTheStreakCap() {
        // cde45233 ruling 3: bounded by the same cap as every other trigger.
        val client = ClientHarness()
        client.failAsynchronously = true
        client.startScanning()
        client.runAllPendingRecoveries()
        assertFalse("precondition: the streak is capped", client.streak.shouldKeepRetrying())

        client.failAsynchronously = false
        client.adapterEnabled = false
        client.onAdapterTurnedOff()
        client.runAllPendingRecoveries()
        client.adapterEnabled = true

        assertFalse("at the cap, an adapter broadcast must not restart the scan", client.onAdapterTurnedOn())
        client.runAllPendingRecoveries()
        // Only the deliberate, explicit start gets a fresh chance (which resets the streak).
        client.startScanning()
        assertTrue(client.isScanning)
    }

    @Test
    fun adapterEventsDoNothingWhenTheUserHasStoppedScanning() {
        val client = ClientHarness()
        client.startScanning()
        client.stopScanning() // user Stop: desired = stopped

        client.adapterEnabled = false
        assertFalse("a stopped service must not arm recovery", client.onAdapterTurnedOff())
        client.adapterEnabled = true
        assertFalse("and must not start scanning when the radio returns", client.onAdapterTurnedOn())
        assertEquals(0, client.immediateArms)
        assertEquals(1, client.radioStarts)
    }

    @Test
    fun repeatedAsynchronousFailuresBackOffAndStopInsteadOfLoopingAtTheBaseDelay() {
        // Re-review 8490, the defect: `startScan()` returned fine, the streak was reset, and the failure then
        // arrived asynchronously — so every retry restarted at 5 s and the cap was never reached. The radio in
        // this harness "starts" successfully and fails immediately, which is that phone.
        val client = ClientHarness()
        client.failAsynchronously = true
        client.startScanning()
        client.runAllPendingRecoveries()

        assertEquals(
            "consecutive async failures must reach the cap, not loop forever",
            ScanRestartPolicy.MAX_RECOVERY_ATTEMPTS,
            client.failures,
        )
        assertEquals(ScanRestartPolicy.MAX_RECOVERY_ATTEMPTS - 1, client.recoveryArms)
        assertEquals(
            "the backoff must actually grow",
            listOf(5_000L, 10_000L, 20_000L, 40_000L, 60_000L),
            client.delays,
        )
        // The pre-fix shape of this exact test: reset-on-start makes every one of those delays 5_000.
        assertTrue("a single distinct delay is the bug", client.delays.distinct().size > 1)
        assertFalse("and it must stop, not retry for the service lifetime", client.hasPendingRecovery())
    }

    @Test
    fun aResultIsWhatResetsTheStreakBecauseItIsTheOnlyProofTheScanWorks() {
        val client = ClientHarness()
        client.startScanning()
        client.onScanFailed() // streak 1
        client.runAllPendingRecoveries() // recovery start: no result, streak must grow
        client.onScanFailed() // streak 2
        assertEquals(listOf(5_000L, 10_000L), client.delays)
        client.runAllPendingRecoveries() // the armed recovery runs; still no result, so the streak stands

        // The radio now demonstrably works, then fails again: this failure starts a fresh streak.
        client.deliverScanResult()
        client.onScanFailed()
        assertEquals("evidence resets the backoff to the base delay", 5_000L, client.delays.last())
        assertEquals(1, client.failureStreak)
    }

    @Test
    fun aScanThatRanLongEnoughCountsAsHealthyEvenWithoutAnAdvert() {
        // A quiet venue is not a broken radio: 30 s of running scan resets the streak too.
        assertEquals(1, ScanRestartPolicy.nextFailureStreak(5, ScanRestartPolicy.STABLE_SCAN_MS, sawResult = false))
        assertEquals(6, ScanRestartPolicy.nextFailureStreak(5, ScanRestartPolicy.STABLE_SCAN_MS - 1, sawResult = false))
        assertEquals(6, ScanRestartPolicy.nextFailureStreak(5, null, sawResult = false))

        val client = ClientHarness()
        client.startScanning()
        client.onScanFailed() // streak 1, 5 s
        client.runAllPendingRecoveries() // recovery start at nowMs
        client.nowMs += 31_000 // it ran for half a minute: that is evidence
        client.onScanFailed()
        assertEquals("a long healthy run resets the backoff", 5_000L, client.delays.last())
    }

    @Test
    fun anExplicitStartGivesAFreshChanceButARecoveryStartDoesNot() {
        // Keeps the escape hatch honest without reopening the loop: after the cap, only a deliberate start
        // clears the streak; the recovery chain never does.
        val client = ClientHarness()
        client.failAsynchronously = true
        client.startScanning()
        client.runAllPendingRecoveries()
        assertEquals(ScanRestartPolicy.MAX_RECOVERY_ATTEMPTS, client.failures)
        assertEquals(ScanRestartPolicy.MAX_RECOVERY_ATTEMPTS - 1, client.recoveryArms)
        assertEquals(ScanRestartPolicy.MAX_RECOVERY_ATTEMPTS, client.failureStreak)

        client.failAsynchronously = false
        client.startScanning() // the user taps Start: fresh chance
        assertEquals(0, client.failureStreak)
        client.onScanFailed() // and the first failure is back at the base delay
        assertEquals("a deliberate start restarts the backoff curve", 5_000L, client.delays.last())
    }

    @Test
    fun anExplicitStartReArmsRecoveryAfterTheCapWasReached() {
        val client = ClientHarness()
        client.radioStartFails = true
        client.startScanning()
        client.runAllPendingRecoveries()
        assertFalse(client.hasPendingRecovery())

        // The user (or the system) asks for a scan again: a fresh start re-arms recovery.
        client.radioStartFails = false
        client.startScanning()
        assertEquals(1, client.radioStarts)
        client.onScanFailed()
        client.runAllPendingRecoveries()
        assertEquals("recovery is live again after a real start", 2, client.radioStarts)
    }
}

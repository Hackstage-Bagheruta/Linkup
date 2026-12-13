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

        /** Mirror of the runtime permission check inside `startScanning`/the runnable. */
        var permissionsGranted: Boolean = true

        /** Mirror of the synchronous `startScanning == false` path (adapter off, quota, revoked race). */
        var radioStartFails: Boolean = false

        private var recoveryScheduled: Boolean = false
        private var recoveryGeneration: Long = 0L
        private var failureStreak: Int = 0
        private val pending = ArrayDeque<() -> Unit>()

        fun startScanning(): Unit {
            // BH2-04: every explicit start is a new desired generation.
            guard.noteStartRequested()
            if (!permissionsGranted) return // the permission gate returns before touching the radio
            stopScanningInternal()
            if (radioStartFails) {
                // BH2-02 sync-failure path: the start "succeeded" from the caller's view but the radio
                // never scanned; only ADAPTER_OFF-ish causes arm recovery today, and the streak is kept.
                isScanning = false
                scheduleScanRecovery()
                return
            }
            isScanning = true
            radioStarts += 1
            failureStreak = 0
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
            scheduleScanRecovery()
        }

        private fun scheduleScanRecovery(): Unit {
            if (recoveryScheduled) return
            if (!ScanRestartPolicy.shouldKeepRetrying(failureStreak)) return
            recoveryScheduled = true
            failureStreak += 1
            recoveryGeneration = guard.currentGeneration()
            recoveryArms += 1
            pending.addLast { runRecovery() }
        }

        /** The single recovery runnable: guard policy in `LinkUpGattClient`. */
        private fun runRecovery(): Unit {
            recoveryScheduled = false
            if (!guard.mayRunRecovery(recoveryGeneration, isScanning, permissionsGranted)) return
            startScanning()
        }

        /**
         * The pre-fix runnable, kept as the control that gives the tests teeth: only `isScanning` and the
         * permissions were consulted, so a stale callback could always restart the scan.
         */
        fun runPreFixRecovery(action: () -> Unit): Unit {
            recoveryScheduled = false
            if (isScanning) return
            if (!permissionsGranted) return
            startScanning()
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
            "BH2-04: the streak is capped, the scan stays down instead of a retry storm",
            ScanRestartPolicy.MAX_RECOVERY_ATTEMPTS,
            client.recoveryArms,
        )
        assertEquals("the radio never actually started", 0, client.radioStarts)
        assertFalse(client.hasPendingRecovery())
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

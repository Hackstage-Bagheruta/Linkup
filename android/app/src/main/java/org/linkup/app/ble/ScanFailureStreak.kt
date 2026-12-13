package org.linkup.app.ble

/**
 * BUGHUNT-2 (BH2-04, re-review 8490): the consecutive-failure bookkeeping for scan recovery, as an object
 * `LinkUpGattClient` delegates to.
 *
 * The defect the review found was a one-line wiring bug that no test could see: `startScanning()` reset the
 * streak to zero right after `startScan()` returned, so a scan that "started" and then failed *asynchronously*
 * — the only failure mode that matters, since `onScanFailed` is a callback — restarted at the base 5 s delay
 * forever and never reached `ScanRestartPolicy.MAX_RECOVERY_ATTEMPTS`. The cap was unreachable on exactly the
 * phones it exists for.
 *
 * Extracting it here is the same move that made the generation rule testable ([ScanDesiredStateGuard]): the
 * rule lives in one object the tests drive directly, so it cannot rot back into prose. The unit tests
 * (`ScanFailureStreakTest`) exercise THIS class, not a copy of it in a harness.
 *
 * The rule:
 *  - only an **explicit** start clears the streak (a deliberate start is a fresh chance, and the honest escape
 *    hatch once the cap is reached); a recovery start keeps it, which is what makes the cap reachable;
 *  - any start clears the *evidence* flag, because health must be proven by this scan, not the previous one;
 *  - real evidence resets the streak: a scan result, or a scan that ran for
 *    [ScanRestartPolicy.STABLE_SCAN_MS] (see [ScanRestartPolicy.nextFailureStreak]).
 *
 * Threading: touched from the BLE handler thread (callbacks, recovery runnable) and from the service's
 * start/stop path, so everything is @Synchronized.
 */
internal class ScanFailureStreak {

    /** Consecutive failures, i.e. the backoff step. Guarded by the monitor; readable from any thread. */
    @Volatile
    var current: Int = 0
        private set

    /** Whether the current scan produced a result (evidence that it works). */
    @Volatile
    var sawResultSinceStart: Boolean = false
        private set

    /**
     * Records a start.
     *
     * @param isRecovery true when the recovery runnable is restarting the scan (never an explicit start)
     */
    @Synchronized
    fun noteStartRequested(isRecovery: Boolean) {
        if (!isRecovery) current = 0
        sawResultSinceStart = false
    }

    /** Records a scan result: the only unambiguous proof that this scan works. */
    @Synchronized
    fun noteResult() {
        sawResultSinceStart = true
        current = 0
    }

    /**
     * Records a failure and returns the streak to back off from.
     *
     * @param ranForMs how long the failed scan had been running, or `null` when it never started
     */
    @Synchronized
    fun noteFailure(ranForMs: Long?): Int {
        current = ScanRestartPolicy.nextFailureStreak(current, ranForMs, sawResultSinceStart)
        return current
    }

    /** True while another recovery attempt is still justified. */
    @Synchronized
    fun shouldKeepRetrying(): Boolean = ScanRestartPolicy.shouldKeepRetrying(current)
}
